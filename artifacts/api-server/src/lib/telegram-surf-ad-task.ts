export function surfAdViewerUrl(
  appUrl: string,
  publicCampaignId: string,
  viewingMode: "iframe" | "new_tab",
  token: string,
): string {
  if (!/^\d{9}$/.test(publicCampaignId) || !/^[0-9a-f]{64}$/.test(token)) {
    throw new Error("Invalid Surf Ad public campaign or visit token.");
  }
  const url = new URL(`/surfads/${publicCampaignId}`, appUrl);
  if (viewingMode === "new_tab") url.searchParams.set("mode", "new_tab");
  url.hash = `token=${encodeURIComponent(token)}`;
  return url.toString();
}

export function surfAdTaskKeyboard(
  sessionId: string,
  publicCampaignId: string,
  viewingMode: "iframe" | "new_tab",
  visitUrl: string,
) {
  if (!/^\d{9}$/.test(publicCampaignId)) {
    throw new Error("Invalid Surf Ad public campaign ID.");
  }
  return {
    inline_keyboard: [
      [{
        text: "🌐 Visit Website",
        ...(viewingMode === "iframe"
          ? { web_app: { url: visitUrl } }
          : { url: visitUrl }),
      }],
      [
        { text: "⏭ Skip", callback_data: `sfe:skip:${sessionId}` },
        { text: "🚩 Report", callback_data: `sfe:report:${sessionId}` },
      ],
    ],
  };
}

export function surfTaskSuccessText(rewardFcx: number): string {
  if (!Number.isFinite(rewardFcx)) return "";
  return `✅ <b>Surf Task Successful!</b>\n\nCongratulations! You successfully completed the website visit.\n\n` +
    `💰 Reward: +${rewardFcx.toFixed(4)} FCX\n\nYour reward has been credited to your Earned Balance.`;
}
