import assert from "node:assert/strict";
import test from "node:test";
import {
  surfAdDeleteCallback,
  surfAdDeleteConfirmationCallback,
  surfAdKeepCampaignCallback,
} from "../src/lib/telegram-surf-ad-callback.ts";

const publicCampaignId = "193646876";
const confirmationToken = "123e4567-e89b-12d3-a456-426614174000";

test("Surf Ad delete callbacks fit Telegram callback_data limits", () => {
  const callbacks = [
    surfAdDeleteCallback(publicCampaignId),
    surfAdDeleteConfirmationCallback(publicCampaignId, "delete_yes", confirmationToken),
    surfAdDeleteConfirmationCallback(publicCampaignId, "cancel_pending_yes", confirmationToken),
    surfAdKeepCampaignCallback(publicCampaignId),
  ];

  for (const callback of callbacks) {
    assert.ok(Buffer.byteLength(callback, "utf8") < 64, callback);
  }
});

test("Surf Ad delete callbacks retain public campaign and confirmation identifiers", () => {
  assert.equal(surfAdDeleteCallback(publicCampaignId), `sfa:d:${publicCampaignId}`);
  assert.equal(
    surfAdDeleteConfirmationCallback(publicCampaignId, "delete_yes", confirmationToken),
    `sfa:c:${publicCampaignId}:d:${confirmationToken}`,
  );
  assert.equal(
    surfAdKeepCampaignCallback(publicCampaignId),
    `sfa:k:${publicCampaignId}`,
  );
});
