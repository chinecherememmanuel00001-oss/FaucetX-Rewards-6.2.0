const TELEGRAM_CALLBACK_DATA_MAX_UTF8_BYTES = 64;

export function surfAdDeleteCallback(publicCampaignId: string): string {
  return assertTelegramCallbackDataSize(`sfa:d:${publicCampaignId}`, "delete");
}

export function surfAdDeleteConfirmationCallback(
  publicCampaignId: string,
  action: "delete_yes" | "cancel_pending_yes",
  confirmationToken: string,
): string {
  const compactAction = action === "delete_yes" ? "d" : "c";
  return assertTelegramCallbackDataSize(
    `sfa:c:${publicCampaignId}:${compactAction}:${confirmationToken}`,
    "delete confirmation",
  );
}

export function surfAdKeepCampaignCallback(publicCampaignId: string): string {
  return assertTelegramCallbackDataSize(`sfa:k:${publicCampaignId}`, "keep campaign");
}

export function assertTelegramCallbackDataSize(callbackData: string, context: string): string {
  const byteLength = Buffer.byteLength(callbackData, "utf8");
  if (byteLength >= TELEGRAM_CALLBACK_DATA_MAX_UTF8_BYTES) {
    throw new Error(
      `${context} callback_data is ${byteLength} UTF-8 bytes (maximum ${TELEGRAM_CALLBACK_DATA_MAX_UTF8_BYTES - 1}).`,
    );
  }
  return callbackData;
}
