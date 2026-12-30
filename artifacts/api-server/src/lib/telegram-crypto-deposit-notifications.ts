import { getAdminClient } from "./supabaseAdmin.js";
import { sendTelegramCampaignMessage } from "./telegram-bot.js";
import { notificationMessage } from "./telegram-deposit-notification-message.js";
import { logger } from "./logger.js";

type JsonRecord = Record<string, unknown>;

function isRecord(value: unknown): value is JsonRecord {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

export async function processTelegramCryptoDepositNotifications(): Promise<{
  claimed: number;
  delivered: number;
  retrying: number;
}> {
  const admin = getAdminClient();
  const { data, error } = await admin.rpc("claim_telegram_crypto_deposit_notifications", {
    p_limit: 10,
  });
  if (error || !Array.isArray(data)) {
    throw new Error(error?.message ?? "Could not claim Telegram deposit notifications");
  }

  let delivered = 0;
  let retrying = 0;
  for (const raw of data) {
    if (
      !isRecord(raw) ||
      typeof raw.notification_id !== "string" ||
      typeof raw.deposit_id !== "string" ||
      (typeof raw.telegram_id !== "number" && typeof raw.telegram_id !== "string") ||
      !isRecord(raw.payload)
    ) {
      throw new Error("Claimed Telegram deposit notification has an invalid shape");
    }

    let deliveryError: string | null = null;
    try {
      let payload = raw.payload;
      if (payload["payment_provider"] === "faucetpay") {
        const { data: deposit, error: depositError } = await admin
          .from("advertiser_deposits")
          .select("amount_usd,numeric_order_reference,faucetpay_transaction_id,status,payment_method")
          .eq("id", raw.deposit_id)
          .eq("payment_method", "faucetpay")
          .eq("status", "confirmed")
          .maybeSingle();
        if (depositError || !deposit) {
          throw new Error("Settled FaucetPay deposit details are unavailable");
        }
        payload = {
          ...payload,
          amount_usd: Number(deposit.amount_usd),
          numeric_reference: deposit.numeric_order_reference,
          transaction_id: deposit.faucetpay_transaction_id,
        };
      }
      await sendTelegramCampaignMessage(
        raw.telegram_id,
        notificationMessage(payload, raw.deposit_id),
      );
    } catch (error) {
      deliveryError = error instanceof Error ? error.message.slice(0, 1000) : "Telegram delivery failed";
    }

    const sent = deliveryError === null;
    if (deliveryError !== null) {
      logger.error(
        { notification_id: raw.notification_id, attempts: raw.attempts, error: deliveryError },
        "Telegram deposit notification delivery failed; queued for retry",
      );
    }
    const { error: completionError } = await admin.rpc(
      "complete_telegram_crypto_deposit_notification",
      {
        p_notification_id: raw.notification_id,
        p_delivered: sent,
        p_error: deliveryError,
      },
    );
    if (completionError) {
      throw new Error(completionError.message);
    }
    if (sent) delivered += 1;
    else retrying += 1;
  }
  return { claimed: data.length, delivered, retrying };
}
