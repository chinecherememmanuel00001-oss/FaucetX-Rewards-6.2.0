import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";
import { notificationMessage } from "../src/lib/telegram-deposit-notification-message.ts";
import {
  parseTelegramFaucetPayDepositAmount,
  telegramFaucetPayAmountPrompt,
  telegramFaucetPayConfirmKeyboard,
  telegramFaucetPayDepositMessage,
  telegramFaucetPayDepositPageUrl,
  telegramFaucetPayPendingKeyboard,
  telegramFaucetPayPendingMessage,
} from "../src/lib/telegram-faucetpay-deposit.ts";

const faucetPayMigration = await readFile(
  new URL("../../../supabase/migrations/20261220132000_faucetpay_advertising_deposits.sql", import.meta.url),
  "utf8",
);
const depositNotificationMigration = await readFile(
  new URL("../../../supabase/migrations/20261215100000_telegram_crypto_deposit_checkout.sql", import.meta.url),
  "utf8",
);
const faucetPayRoute = await readFile(
  new URL("../src/routes/telegram-faucetpay-deposit.ts", import.meta.url),
  "utf8",
);
const depositNotificationWorker = await readFile(
  new URL("../src/lib/telegram-crypto-deposit-notifications.ts", import.meta.url),
  "utf8",
);

test("FaucetPay amount input enforces configured limits and two-decimal precision", () => {
  assert.equal(parseTelegramFaucetPayDepositAmount("1", 1, 100), 1);
  assert.equal(parseTelegramFaucetPayDepositAmount("50.25", 1, 100), 50.25);
  assert.equal(parseTelegramFaucetPayDepositAmount("0.99", 1, 100), null);
  assert.equal(parseTelegramFaucetPayDepositAmount("100.01", 1, 100), null);
  assert.equal(parseTelegramFaucetPayDepositAmount("1.001", 1, 100), null);
  assert.equal(parseTelegramFaucetPayDepositAmount("-1", 1, 100), null);
});

test("FaucetPay bot prompts and recovery buttons preserve the deposit reference", () => {
  const depositId = "16d52e4b-431f-421b-9a4c-a2e4ad55bd04";
  const appUrl = "https://faucetx.example/app/";
  assert.match(telegramFaucetPayAmountPrompt(1, 100), /Minimum FaucetPay deposit: <b>\$1\.00<\/b>/);
  assert.equal(
    telegramFaucetPayDepositPageUrl(appUrl, depositId),
    `https://faucetx.example/app/ad-deposit/faucetpay/${depositId}`,
  );
  const confirm = telegramFaucetPayConfirmKeyboard(appUrl, depositId);
  assert.equal(confirm.inline_keyboard[0][0].text, "✅ Confirm Deposit");
  assert.equal(
    confirm.inline_keyboard[0][0].web_app.url,
    `https://faucetx.example/app/ad-deposit/faucetpay/${depositId}`,
  );
  const pending = telegramFaucetPayPendingKeyboard(depositId, appUrl);
  assert.deepEqual(pending.inline_keyboard[0].map((button) => button.text), ["Continue", "Start a New"]);
  assert.equal(pending.inline_keyboard[0][1].callback_data, `wallet_faucetpay_new:${depositId}`);
  assert.match(telegramFaucetPayDepositMessage(5, "583104729"), /Deposit Reference: <code>583104729<\/code>/);
  assert.match(telegramFaucetPayPendingMessage(5, "583104729"), /late payment will still be reconciled/);
  assert.throws(() => telegramFaucetPayDepositPageUrl(appUrl, "not-a-uuid"));
  assert.throws(() => telegramFaucetPayDepositMessage(5, "1234"));
});

test("FaucetPay success notification contains the settled amount, numeric reference, and verified transaction ID", () => {
  const internalOrderId = "16d52e4b-431f-421b-9a4c-a2e4ad55bd04";
  const message = notificationMessage({
    payment_provider: "faucetpay",
    amount_usd: 25.5,
    numeric_reference: "583104729",
    transaction_id: "fp-tx-<verified>&1",
  }, internalOrderId);

  assert.match(message, /Payment Successful!/);
  assert.match(message, /Amount: \$25\.50 USD/);
  assert.match(message, /Deposit Reference: <code>583104729<\/code>/);
  assert.match(message, /FaucetPay Transaction ID: <code>fp-tx-&lt;verified&gt;&amp;1<\/code>/);
  assert.doesNotMatch(message, new RegExp(internalOrderId));
  assert.doesNotMatch(message, /token|verification/i);
  assert.throws(() => notificationMessage({
    payment_provider: "faucetpay",
    amount_usd: 25.5,
    numeric_reference: "583104729",
  }, internalOrderId), /payment details are invalid/);
});

test("FaucetPay settlement uses the per-deposit outbox and sends only after successful settlement", () => {
  assert.match(
    depositNotificationMigration,
    /CREATE TABLE IF NOT EXISTS private\.telegram_crypto_deposit_notification_outbox[\s\S]*deposit_id uuid NOT NULL UNIQUE/,
  );
  assert.match(
    faucetPayMigration,
    /INSERT INTO private\.telegram_crypto_deposit_notification_outbox\([\s\S]*ON CONFLICT \(deposit_id\) DO NOTHING/,
  );
  assert.match(depositNotificationMigration, /status = 'delivered'[\s\S]*attempts >= 10[\s\S]*dead_letter/);

  const ipnRoute = faucetPayRoute.slice(
    faucetPayRoute.indexOf('router.post("/advertiser/faucetpay-ipn"'),
  );
  const settlementSuccess = ipnRoute.indexOf('if (result["success"] !== true)');
  const drain = ipnRoute.indexOf("await drainTelegramDepositNotifications()", settlementSuccess);
  const response = ipnRoute.indexOf('res.status(200).type("text/plain").send("OK")', drain);
  assert.ok(settlementSuccess >= 0 && drain > settlementSuccess && response > drain);
  assert.match(faucetPayRoute, /FaucetPay payment notification processing failed/);
  assert.match(depositNotificationWorker, /\.eq\("payment_method", "faucetpay"\)[\s\S]*\.eq\("status", "confirmed"\)/);
  assert.match(depositNotificationWorker, /queued for retry/);
});
