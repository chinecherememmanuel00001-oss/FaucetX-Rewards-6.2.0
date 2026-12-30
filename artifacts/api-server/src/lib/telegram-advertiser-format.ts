type JsonRecord = Record<string, unknown>;

type SummaryWizard = {
  campaign_type: "channel" | "group" | "bot";
};

export function escapeTelegramHtml(value: unknown): string {
  return String(value ?? "").replace(
    /[&<>"']/g,
    (character) =>
      ({
        "&": "&amp;",
        "<": "&lt;",
        ">": "&gt;",
        '"': "&quot;",
        "'": "&#39;",
      })[character]!,
  );
}

export function minimumCampaignBudgetMessage(minimum: number, entered: number): string {
  return [
    "⚠️ <b>MINIMUM CAMPAIGN BUDGET NOT MET</b>",
    "",
    `The minimum campaign budget is $${minimum.toFixed(2)} USD.`,
    "",
    `Your entered budget: $${entered.toFixed(2)} USD.`,
    "",
    `Please enter a campaign budget of at least $${minimum.toFixed(2)} USD to continue.`,
  ].join("\n");
}

export function insufficientAdvertisingBalanceMessage(
  required: number,
  available: number,
): string | null {
  if (
    !Number.isFinite(required) ||
    !Number.isFinite(available) ||
    required <= available ||
    available < 0
  ) return null;
  const additional = required - available;
  return [
    "⚠️ <b>INSUFFICIENT ADVERTISING BALANCE</b>",
    "",
    "Your advertising balance is insufficient to fund this campaign.",
    "",
    `Required campaign budget: $${required.toFixed(2)} USD`,
    `Available advertising balance: $${available.toFixed(2)} USD`,
    `Additional amount required: $${additional.toFixed(2)} USD`,
    "",
    `Please recharge your Advertising Balance with at least $${additional.toFixed(2)} USD and try submitting your campaign again.`,
  ].join("\n");
}

export function campaignStatusLabel(value: unknown): string {
  const labels: Record<string, string> = {
    draft: "Draft",
    pending_approval: "Pending approval",
    active: "Active",
    paused: "Paused",
    completed: "Completed",
    rejected: "Rejected",
    cancelled: "Cancelled",
  };
  return typeof value === "string"
    ? (labels[value] ?? "Status unavailable")
    : "Status unavailable";
}

export function formatCampaignDate(value: unknown): string {
  if (typeof value !== "string") return "Date unavailable";
  const date = new Date(value);
  return Number.isNaN(date.getTime())
    ? "Date unavailable"
    : `${date.toISOString().slice(0, 10)} UTC`;
}

export type TelegramPostAdCampaignView = {
  campaign_id: string;
  task_id: string;
  title: unknown;
  description: unknown;
  original_post_url: unknown;
  post_image_url: unknown;
  campaign_status: unknown;
  task_status: unknown;
  is_deleted?: unknown;
  budget_usd: unknown;
  reserved_usd: unknown;
  view_reward_spend_usd: unknown;
  platform_charge_spend_usd: unknown;
  refunded_usd: unknown;
  advertiser_cost_per_view_usd: unknown;
  user_reward_per_view_usd: unknown;
  platform_charge_per_view_usd: unknown;
  user_reward_per_view_fcx: unknown;
  max_views: unknown;
  completed_views: unknown;
  view_seconds: unknown;
  expires_at: unknown;
  today_view_reward_spend_usd: unknown;
  today_platform_charge_spend_usd: unknown;
  today_verified_views: unknown;
};

export function telegramPostAdCampaignFinancials(campaign: TelegramPostAdCampaignView) {
  const amount = (value: unknown) => {
    const parsed = Number(value);
    return Number.isFinite(parsed) && parsed > 0 ? parsed : 0;
  };
  const reservedUsd = amount(campaign.reserved_usd);
  const viewRewardSpendUsd = amount(campaign.view_reward_spend_usd);
  const platformChargeSpendUsd = amount(campaign.platform_charge_spend_usd);
  const refundedUsd = amount(campaign.refunded_usd);
  const todayViewRewardSpendUsd = amount(campaign.today_view_reward_spend_usd);
  const todayPlatformChargeSpendUsd = amount(campaign.today_platform_charge_spend_usd);
  return {
    reservedUsd,
    viewRewardSpendUsd,
    platformChargeSpendUsd,
    refundedUsd,
    spentUsd: viewRewardSpendUsd + platformChargeSpendUsd,
    remainingUsd: Math.max(0, reservedUsd - viewRewardSpendUsd - platformChargeSpendUsd - refundedUsd),
    todaySpentUsd: todayViewRewardSpendUsd + todayPlatformChargeSpendUsd,
    totalVerifiedViews: Math.max(0, Math.trunc(amount(campaign.completed_views))),
    todayVerifiedViews: Math.max(0, Math.trunc(amount(campaign.today_verified_views))),
  };
}

export function telegramPostAdCampaignStatus(
  campaignStatus: unknown,
  taskStatus: unknown,
  expiresAt: unknown,
  now = new Date(),
  completedViews = 0,
  maxViews = 0,
  isDeleted = false,
): string {
  if (isDeleted) return "Deleted";
  const campaign = typeof campaignStatus === "string" ? campaignStatus : "";
  const task = typeof taskStatus === "string" ? taskStatus : "";
  const expiration = typeof expiresAt === "string" ? Date.parse(expiresAt) : Number.NaN;
  if (campaign === "completed" || task === "completed" ||
      (maxViews > 0 && completedViews >= maxViews)) return "Completed";
  if (Number.isFinite(expiration) && expiration <= now.getTime() && campaign !== "rejected") {
    return "Expired";
  }
  const labels: Record<string, string> = {
    pending_approval: "Pending Approval",
    active: "Active",
    paused: "Paused",
    rejected: "Rejected",
  };
  return labels[campaign] ?? labels[task] ?? "Status unavailable";
}

export function telegramPostAdCampaignDashboard(
  campaign: TelegramPostAdCampaignView,
  managementCallbacks?: {
    pause: string;
    resume: string;
    edit: string;
    fund: string;
    delete: string;
  },
  now = new Date(),
): {
  text: string;
  replyMarkup?: { inline_keyboard: Array<Array<{ text: string; callback_data: string }>> };
} {
  const financials = telegramPostAdCampaignFinancials(campaign);
  const maxViews = Math.max(0, Math.trunc(Number(campaign.max_views) || 0));
  const progress = maxViews > 0
    ? Math.min(100, financials.totalVerifiedViews / maxViews * 100)
    : 0;
  const usd = (value: unknown) => {
    const amount = Number(value);
    return Number.isFinite(amount) ? amount.toFixed(4) : "0.0000";
  };
  const status = telegramPostAdCampaignStatus(
    campaign.campaign_status,
    campaign.task_status,
    campaign.expires_at,
    now,
    financials.totalVerifiedViews,
    maxViews,
    campaign.is_deleted === true,
  );
  const postUrl = typeof campaign.original_post_url === "string"
    ? campaign.original_post_url
    : "";
  const imageUrl = typeof campaign.post_image_url === "string"
    ? campaign.post_image_url
    : "";
  const text = [
    `<b>${escapeTelegramHtml(campaign.title || "Post Ad campaign")}</b>`,
    campaign.description
      ? `<b>Description:</b> ${escapeTelegramHtml(campaign.description)}`
      : "",
    `<b>Status:</b> ${status}`,
    `<b>Total budget:</b> $${usd(campaign.budget_usd)} USD`,
    `<b>Reserved:</b> $${financials.reservedUsd.toFixed(4)} USD`,
    `<b>Remaining campaign budget:</b> $${financials.remainingUsd.toFixed(4)} USD`,
    `<b>Total expenditure:</b> $${financials.spentUsd.toFixed(4)} USD`,
    `<b>Refunded:</b> $${financials.refundedUsd.toFixed(4)} USD`,
    `<b>Today's expenditure (UTC):</b> $${financials.todaySpentUsd.toFixed(4)} USD`,
    `<b>Today's verified views (UTC):</b> ${financials.todayVerifiedViews}`,
    `<b>Total verified views:</b> ${financials.totalVerifiedViews}`,
    `<b>Advertiser cost per verified view:</b> $${usd(campaign.advertiser_cost_per_view_usd)} USD`,
    `<b>User reward per view:</b> $${usd(campaign.user_reward_per_view_usd)} USD (${usd(campaign.user_reward_per_view_fcx)} FCX)`,
    `<b>Platform charge per view:</b> $${usd(campaign.platform_charge_per_view_usd)} USD`,
    `<b>Maximum available views:</b> ${maxViews}`,
    `<b>Campaign progress:</b> ${financials.totalVerifiedViews}/${maxViews} views (${progress.toFixed(1)}%)`,
    `<b>Viewing duration:</b> ${Math.max(0, Math.trunc(Number(campaign.view_seconds) || 0))} seconds`,
    `<b>Expires:</b> ${escapeTelegramHtml(formatCampaignDate(campaign.expires_at))}`,
    postUrl ? `<b>Original post:</b> <a href="${escapeTelegramHtml(postUrl)}">${escapeTelegramHtml(postUrl)}</a>` : "",
    imageUrl ? `<b>Post image:</b> <a href="${escapeTelegramHtml(imageUrl)}">Open image</a>` : "",
  ].filter(Boolean).join("\n");
  const statusValue = typeof campaign.campaign_status === "string"
    ? campaign.campaign_status
    : "";
  const taskStatus = typeof campaign.task_status === "string" ? campaign.task_status : "";
  const active = statusValue === "active" && taskStatus === "active";
  const paused = statusValue === "paused" && taskStatus === "paused";
  const pending = statusValue === "pending_approval" && taskStatus === "pending_approval";
  const rejected = statusValue === "rejected" && taskStatus === "rejected";
  const expired = status === "Expired";
  const actions: Array<{ text: string; callback_data: string }> = [];
  if (managementCallbacks && !campaign.is_deleted && (active || paused || pending || rejected)) {
    if (active && !expired) {
      actions.push({ text: "⏸ Pause", callback_data: managementCallbacks.pause });
    } else if (paused && !expired) {
      actions.push({ text: "▶️ Resume", callback_data: managementCallbacks.resume });
    }
    if (!expired && (active || paused || pending)) {
      actions.push({ text: "✏️ Edit", callback_data: managementCallbacks.edit });
    }
    if (!expired && (active || paused)) {
      actions.push({ text: "💰 Fund", callback_data: managementCallbacks.fund });
    }
    actions.push({ text: "🗑 Delete", callback_data: managementCallbacks.delete });
  }
  const actionRows: Array<Array<{ text: string; callback_data: string }>> = [];
  for (let index = 0; index < actions.length; index += 2) {
    actionRows.push(actions.slice(index, index + 2));
  }
  return {
    text,
    ...(actionRows.length
      ? { replyMarkup: { inline_keyboard: actionRows } }
      : {}),
  };
}

export function telegramAdvertiserSummary(
  wizard: SummaryWizard,
  draft: JsonRecord,
): string {
  const escapeHtml = escapeTelegramHtml;
  const type =
    wizard.campaign_type[0]!.toUpperCase() + wizard.campaign_type.slice(1);
  const countries =
    Array.isArray(draft.countries) && draft.countries.length
      ? draft.countries.map(escapeHtml).join(", ")
      : "Worldwide";
  const devices =
    Array.isArray(draft.devices) && draft.devices.length
      ? draft.devices.map(escapeHtml).join(", ")
      : "All supported devices";
  const destination = escapeHtml(draft.destination_url ?? "Not specified");
  const retention =
    draft.retention_required === false
      ? "No retention requirement — reward after successful membership verification"
      : `${escapeHtml(draft.retention_hours ?? "Not specified")} hours`;
  const expiry = draft.expires_at
    ? escapeHtml(formatCampaignDate(draft.expires_at))
    : "No scheduled end date";
  const pricing = draft.pricing_breakdown &&
      typeof draft.pricing_breakdown === "object" &&
      !Array.isArray(draft.pricing_breakdown)
    ? draft.pricing_breakdown as Record<string, unknown>
    : null;
  const common = [
    `<b>Campaign type:</b> ${escapeHtml(type)}`,
    `<b>Campaign title:</b> ${escapeHtml(draft.title ?? "Not specified")}`,
    `<b>Description:</b> ${escapeHtml(draft.description ?? "Not specified")}`,
    `<b>Destination:</b> <code>${destination}</code>`,
    ...(wizard.campaign_type === "group"
      ? [
          `<b>Group ID:</b> <code>${escapeHtml(draft.group_chat_id ?? "Not specified")}</code>`,
        ]
      : []),
    `<b>Campaign instructions:</b> ${escapeHtml(draft.instructions ?? "Not specified")}`,
    ...(wizard.campaign_type === "bot"
      ? [
          `<b>Objective:</b> ${escapeHtml(draft.objective ?? "Not specified")}`,
        ]
      : [`<b>Retention:</b> ${retention}`]),
    `<b>Geography:</b> ${countries}`,
    `<b>Devices:</b> ${devices}`,
    `<b>Budget:</b> $${escapeHtml(draft.budget_usd ?? "Not specified")} USD`,
    `<b>Daily limit:</b> ${draft.daily_budget_usd == null ? "No daily limit" : `$${escapeHtml(draft.daily_budget_usd)} USD (UTC)`}`,
    `<b>Advertiser CPC:</b> $${escapeHtml(draft.cpc_usd ?? "Not specified")} per verified completion`,
    ...(pricing
      ? [
          `<b>Participant reward:</b> $${escapeHtml(pricing.participant_reward_usd)} per completion`,
          `<b>Platform charge:</b> $${escapeHtml(pricing.platform_charge_usd)} per completion`,
          `<b>Geography surcharge:</b> $${escapeHtml(pricing.geography_surcharge_usd)} per completion`,
          `<b>Targeted campaign cost:</b> $${escapeHtml(pricing.targeted_cost_usd)} per completion`,
          `<b>Minimum CPC:</b> $${escapeHtml(pricing.minimum_cpc_usd)}`,
          ...(pricing.minimum_campaign_budget_usd !== undefined
            ? [`<b>Minimum campaign budget:</b> $${escapeHtml(pricing.minimum_campaign_budget_usd)} USD`]
            : []),
        ]
      : []),
    `<b>Expiry:</b> ${expiry}`,
  ];
  return (
    `<b>🔎 ${escapeHtml(type)} campaign review</b>\n\n${common.join("\n")}\n\n` +
    "<i>Submitting sends this campaign through FaucetX's existing approval and payment process. It will not become active until those requirements are met.</i>\n\nUse <code>/back</code> to edit or <code>/cancel</code> to close setup."
  );
}

export function telegramAdvertiserAdminVerificationMessage(botUsername: string): string {
  return (
    "<b>🤖 Add FaucetX Bot as an Administrator</b>\n\n" +
    `To allow FaucetX to verify whether users have joined your advertised channel or group, please add the official FaucetX Rewards bot <code>@${escapeTelegramHtml(botUsername)}</code> as an administrator.\n\n` +
    "<b>Why is this required?</b>\n\n" +
    "FaucetX needs administrator access to check users' membership status and process campaign verification correctly.\n\n" +
    "<b>What to do:</b>\n\n" +
    "1. Open your Telegram channel or group.\n" +
    "2. Open its administrator settings.\n" +
    "3. Add the official FaucetX Rewards bot as an administrator.\n" +
    "4. Enable administrator status for membership verification. The bot does not need permission to post, delete messages, or restrict users.\n" +
    "5. Return here and tap Verify.\n\n" +
    "<b>Important:</b> Your campaign cannot proceed until the bot's administrator status has been verified."
  );
}

export function telegramAdvertiserReviewKeyboard(wizardId: string, version: number) {
  return {
    inline_keyboard: [
      [
        { text: "🚀 Submit Campaign", callback_data: `adw:${wizardId}:${version}:submit` },
        { text: "💾 Save as Draft", callback_data: `adw:${wizardId}:${version}:draft` },
      ],
    ],
  };
}

export function telegramAdvertiserDraftLabel(campaignType: string, title: unknown): string {
  const type = campaignType === "group" ? "Group" : campaignType === "bot" ? "Bot" : "Channel";
  return `<b>${escapeTelegramHtml(title || `${type} draft`)}</b>\n<b>Type:</b> ${type} · <b>Status:</b> Draft`;
}

export function telegramAdvertiserCampaignList(
  campaigns: TelegramAdvertiserCampaignView[],
  tasks: TelegramAdvertiserTaskView[],
): string {
  if (campaigns.length === 0) {
    return "<b>📁 My Ads</b>\n\n<i>Your campaigns will appear here after you submit them.</i>\n\nYou have no campaigns in this category yet.";
  }
  return campaigns.map((campaign) => {
    const task = tasks.find((item) => item.id === campaign.task_id);
    if (!task) return "";
    const type = campaign.campaign_type
      ? campaign.campaign_type[0]!.toUpperCase() + campaign.campaign_type.slice(1)
      : "Telegram";
    return [
      `<b>${escapeTelegramHtml(task.title)}</b>`,
      `<b>Type:</b> ${escapeTelegramHtml(type)}`,
      `<b>Status:</b> ${escapeTelegramHtml(campaignStatusLabel(task.status))}`,
      `<b>Budget:</b> $${escapeTelegramHtml(campaign.budget_usd)} USD`,
      ...(campaign.campaign_type === "bot"
        ? []
        : [`<b>Retention:</b> ${campaign.retention_required === false ? "None" : `${escapeTelegramHtml(campaign.retention_hours)} hours`}`]),
      `<b>Destination:</b> <code>${escapeTelegramHtml(campaign.channel_url)}</code>`,
    ].join("\n");
  }).filter(Boolean).join("\n\n");
}

export type TelegramAdvertiserCampaignView = {
  task_id: string;
  campaign_type: "channel" | "group" | "bot" | null;
  budget_usd: unknown;
  reserved_budget_usd?: unknown;
  spent_usd?: unknown;
  released_usd?: unknown;
  daily_budget_usd?: unknown;
  pause_reason?: unknown;
  deleted_at?: unknown;
  live_pricing?: Record<string, unknown> | null;
  pricing_snapshot?: Record<string, unknown> | null;
  retention_hours: unknown;
  retention_required?: boolean;
  channel_url: unknown;
  bot_objective?: unknown;
};

export type TelegramAdvertiserTaskView = {
  id: string;
  title: string;
  status: string;
  created_at: string;
  expires_at?: string | null;
  completed_count?: number;
  max_participants?: number;
};

export type TelegramAdvertiserCampaignStats = {
  today_spent_usd: number;
  today_completions: number;
  total_completions: number;
};

export function telegramAdvertiserCampaignDashboard(
  campaign: TelegramAdvertiserCampaignView,
  task: TelegramAdvertiserTaskView,
  stats: TelegramAdvertiserCampaignStats,
): { text: string; replyMarkup: { inline_keyboard: Array<Array<{ text: string; callback_data: string }>> } } {
  const campaignType = campaign.campaign_type
    ? campaign.campaign_type[0]!.toUpperCase() + campaign.campaign_type.slice(1)
    : "Telegram";
  const pricing = campaign.live_pricing ?? campaign.pricing_snapshot ?? {};
  const advertiserCpc = Number(pricing.advertiser_cpc_usd ??
    (Number(pricing.targeted_cpc_usd ?? 0) - Number(pricing.geography_surcharge_usd ?? 0)));
  const platformCharge = Number(pricing.platform_charge_usd ?? pricing.base_commission_usd ?? 0);
  const participantReward = Number(pricing.participant_reward_usd ??
    (advertiserCpc - platformCharge));
  const geographySurcharge = Number(pricing.geography_surcharge_usd ?? 0);
  const reserved = Number(campaign.reserved_budget_usd ?? 0);
  const availableBudget = reserved > 0
    ? reserved
    : task.status === "pending_approval"
      ? Number(campaign.budget_usd ?? 0)
      : 0;
  const remaining = Math.max(
    0,
    availableBudget - Number(campaign.spent_usd ?? 0) -
      Number(campaign.released_usd ?? 0),
  );
  const dailyLimit = campaign.daily_budget_usd == null
    ? null
    : Number(campaign.daily_budget_usd);
  const dailyRemaining = dailyLimit === null
    ? null
    : Math.max(0, dailyLimit - stats.today_spent_usd);
  const progress = Number(campaign.budget_usd) > 0
    ? Math.min(100, Number(campaign.spent_usd ?? 0) / Number(campaign.budget_usd) * 100)
    : 0;
  const status = campaign.deleted_at
    ? "Deleted"
    : campaignStatusLabel(task.status);
  const pauseReason = campaign.pause_reason === "daily_limit"
    ? " — daily limit"
    : campaign.pause_reason === "budget_exhausted"
      ? " — insufficient budget"
      : campaign.pause_reason === "manual"
        ? " — manually paused"
        : "";
  const text =
    `<b>${escapeTelegramHtml(task.title)}</b>\n` +
    `<b>Type:</b> ${escapeTelegramHtml(campaignType)} · <b>Status:</b> ${escapeTelegramHtml(status + pauseReason)}\n` +
    `<b>Total budget:</b> $${escapeTelegramHtml(campaign.budget_usd)} · <b>Remaining:</b> $${remaining.toFixed(5)}\n` +
    `<b>Total spend:</b> $${Number(campaign.spent_usd ?? 0).toFixed(5)} · <b>Today's spend:</b> $${stats.today_spent_usd.toFixed(5)}\n` +
    `<b>Today's verified completions:</b> ${stats.today_completions} · <b>Total:</b> ${stats.total_completions}\n` +
    `<b>Advertiser CPC:</b> $${advertiserCpc.toFixed(5)} · <b>Participant reward:</b> $${participantReward.toFixed(5)}\n` +
    `<b>Platform charge:</b> $${platformCharge.toFixed(5)} · <b>Geography surcharge:</b> $${geographySurcharge.toFixed(5)}\n` +
    `<b>Daily limit:</b> ${dailyLimit === null ? "None" : `$${dailyLimit.toFixed(5)} · remaining $${dailyRemaining!.toFixed(5)}`}\n` +
    `<b>Progress:</b> ${progress.toFixed(1)}% · <b>End date:</b> ${task.expires_at ? escapeTelegramHtml(formatCampaignDate(task.expires_at)) : "No scheduled end date"}`;
  const taskId = encodeURIComponent(campaign.task_id);
  return {
    text,
    replyMarkup: {
      inline_keyboard: [
        [
          { text: "⏯ Pause / Resume", callback_data: `tcm:${taskId}:toggle` },
          { text: "✏️ Edit", callback_data: `tcm:${taskId}:edit` },
        ],
        [
          { text: "💰 Add Funds", callback_data: `tcm:${taskId}:fund` },
          { text: "🗑 Delete", callback_data: `tcm:${taskId}:delete` },
        ],
      ],
    },
  };
}
