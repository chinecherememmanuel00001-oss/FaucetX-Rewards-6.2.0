import { Buffer } from "node:buffer";
import { randomUUID } from "node:crypto";
import type { SupabaseClient } from "@supabase/supabase-js";
import {
  deleteTelegramMessage,
  downloadTelegramFile,
  editTelegramMessageText,
  sendTelegramMessage,
  sendTelegramMessageWithId,
} from "./telegram-bot.js";
import { getAdminClient } from "./supabaseAdmin.js";
import { telegramAdvertiserMenu } from "./telegram-advertiser-menu.js";
import { telegramBotAdminState } from "./telegram-bot-admin-mode.js";
import { logger } from "./logger.js";
import {
  parseTelegramPostAdWizardCallback,
  telegramPostAdResumeDraftCallback,
} from "./telegram-advertiser-validation.js";
import {
  cleanupTelegramWizardMessages,
  trackTelegramWizardPrompt,
} from "./telegram-wizard-messages.js";

type JsonRecord = Record<string, unknown>;
type WizardStep =
  | "title"
  | "description"
  | "original_post_url"
  | "post_image"
  | "reward_fcx"
  | "view_seconds"
  | "budget_usd"
  | "duration_days"
  | "review";

type Wizard = {
  id: string;
  profile_id: string;
  telegram_user_id: number;
  step: WizardStep;
  draft: JsonRecord;
  version: number;
  setup_prompt_message_id?: number | null;
  status: string;
  expires_at: string;
  admin_test_mode?: boolean;
  bot_admin_mode_snapshot?: boolean;
};

type TelegramPhoto = { file_id: string; file_size?: number };
type TelegramPostAdMessage = {
  message_id?: number;
  text?: string;
  photo?: TelegramPhoto[];
  chat: { id: number; type: string };
};

const STEPS: WizardStep[] = [
  "title",
  "description",
  "original_post_url",
  "post_image",
  "reward_fcx",
  "view_seconds",
  "budget_usd",
  "duration_days",
  "review",
];
const NAVIGATION = new Set([
  "🏠 Home",
  "💰 Balance",
  "👥 Referral",
  "💸 Start Earning",
  "📊 Ads",
  "➕ New Ad",
  "📣 New Chats Ad",
  "📢 Channel",
  "👥 Group",
  "🤖 New Bot Ad",
  "💻 New Surf Ad",
  "🎥 New Video Ad",
  "👨‍💻 New Micro Ad",
  "🖼️ New Banner Ad",
  "📁 My Ads",
  "📊 My Ads",
  "📄 My Post Ads",
  "🔙 Back to Ads",
  "📄 New Post Ad",
]);
const STEP_PROMPTS: Record<WizardStep, string> = {
  title: "<b>✏️ Post Ad title</b>\n\n<i>Enter a clear campaign title (3–100 characters).</i>",
  description: "<b>📝 Post description</b>\n\n<i>Briefly explain the sponsored post (10–2,000 characters).</i>",
  original_post_url: "<b>🔗 Original post URL</b>\n\n<i>Send the publicly accessible HTTPS link to the original post.</i>\n\nExample: <code>https://example.com/public-post</code>",
  post_image: "<b>🖼️ Post image (optional)</b>\n\n<i>Upload a PNG, JPEG, or WebP image up to 5 MB, or choose Skip Image.</i>",
  reward_fcx: "<b>💰 Cost per verified view (USD)</b>\n\n<i>Enter the total USD amount you will pay for each verified view, including the platform charge, with up to 4 decimal places.</i>",
  view_seconds: "<b>⏱️ Required viewing duration</b>\n\n<i>Enter a whole number from 5 to 3,600 seconds.</i>",
  budget_usd: "<b>💳 Total campaign budget</b>\n\n<i>Enter the total USD budget. The maximum number of views is calculated server-side from the current exchange rate and reward.</i>",
  duration_days: "<b>📆 Campaign duration</b>\n\n<i>Enter how many days the approved campaign can run (1–90).</i>",
  review: "<b>🔎 Review your Post Ad campaign</b>\n\n<i>Check all details before submitting. Funds are reserved only after the server confirms the submission.</i>",
};
const POST_AD_IMAGE_FORMATS = [
  {
    type: "image/png",
    ext: "png",
    matches: (data: Uint8Array) => data.length >= 8 &&
      data[0] === 0x89 && data[1] === 0x50 && data[2] === 0x4e && data[3] === 0x47 &&
      data[4] === 0x0d && data[5] === 0x0a && data[6] === 0x1a && data[7] === 0x0a,
  },
  {
    type: "image/jpeg",
    ext: "jpg",
    matches: (data: Uint8Array) => data.length >= 3 &&
      data[0] === 0xff && data[1] === 0xd8 && data[2] === 0xff,
  },
  {
    type: "image/webp",
    ext: "webp",
    matches: (data: Uint8Array) => data.length >= 12 &&
      String.fromCharCode(...data.slice(0, 4)) === "RIFF" &&
      String.fromCharCode(...data.slice(8, 12)) === "WEBP",
  },
] as const;

function isRecord(value: unknown): value is JsonRecord {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function escapeHtml(value: string): string {
  return value.replaceAll("&", "&amp;").replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;").replaceAll('"', "&quot;");
}

function formatAmount(value: unknown, digits = 4): string {
  const amount = Number(value);
  return Number.isFinite(amount)
    ? amount.toLocaleString("en-US", { maximumFractionDigits: digits })
    : "—";
}

function formatPerViewUsd(value: number): string {
  return value.toFixed(4);
}

function diagnosticText(value: unknown): string | undefined {
  if (typeof value !== "string" || !value.trim()) return undefined;
  let text = value.trim();
  for (const secret of [
    process.env["SUPABASE_SERVICE_ROLE_KEY"],
    process.env["TELEGRAM_BOT_TOKEN"],
    process.env["FAUCETX_INTERNAL_SERVICE_SECRET"],
  ]) {
    if (secret) text = text.split(secret).join("[REDACTED]");
  }
  return text
    .replace(/\bBearer\s+\S+/gi, "Bearer [REDACTED]")
    .replace(/((?:secret|token|password|api[_-]?key)\s*[=:]\s*)[^,\s;]+/gi, "$1[REDACTED]")
    .slice(0, 2000);
}

export function logTelegramPostAdFailure(
  error: unknown,
  context: {
    stage: string;
    functionName: string;
    telegramUserId: number;
    profileId?: string;
    errorCode?: string;
  },
): string {
  const record = isRecord(error) ? error : {};
  const nestedContext = isRecord(record.context) ? record.context : {};
  const referenceId = randomUUID();
  const errorMessage = error instanceof Error
    ? error.message
    : diagnosticText(record.message ?? error) ?? "Unknown error";
  const httpStatus = typeof record.status === "number"
    ? record.status
    : typeof nestedContext.status === "number"
    ? nestedContext.status
    : undefined;
  logger.error({
    error_reference_id: referenceId,
    timestamp: new Date().toISOString(),
    campaign_type: "post_ad",
    stage: context.stage,
    function_name: context.functionName,
    telegram_user_id: context.telegramUserId,
    ...(context.profileId ? { profile_id: context.profileId } : {}),
    ...(context.errorCode ? { application_error_code: context.errorCode } : {}),
    ...(typeof record.code === "string" ? { database_error_code: record.code } : {}),
    ...(diagnosticText(errorMessage) ? { error_message: diagnosticText(errorMessage) } : {}),
    ...(diagnosticText(record.details) ? { error_details: diagnosticText(record.details) } : {}),
    ...(diagnosticText(record.hint) ? { error_hint: diagnosticText(record.hint) } : {}),
    ...(httpStatus !== undefined ? { http_status: httpStatus } : {}),
  }, "Telegram Post Ad campaign submission failed");
  return referenceId;
}

export function telegramPostAdKnownSubmissionFailure(result: JsonRecord): string | null {
  const amount = (value: unknown) => {
    const number = Number(value);
    return Number.isFinite(number) ? `$${formatAmount(number)} USD` : null;
  };
  switch (result.error_code) {
    case "insufficient_advertising_balance": {
      const available = amount(result.available_advertising_balance_usd);
      const required = amount(result.required_budget_usd) ??
        (available && Number.isFinite(Number(result.shortfall_usd))
          ? `$${formatAmount(Number(result.available_advertising_balance_usd) + Number(result.shortfall_usd))} USD`
          : null);
      return [
        "<b>❌ Campaign submission failed</b>",
        "",
        "<b>Reason:</b> Your Advertising Balance is insufficient for this campaign.",
        ...(required ? [`<b>Required:</b> ${required}`] : []),
        ...(available ? [`<b>Available:</b> ${available}`] : []),
        "Please add advertising funds and try again.",
      ].join("\n");
    }
    case "minimum_campaign_budget_not_met":
      return `<b>❌ Campaign submission failed</b>\n\n<b>Reason:</b> The campaign budget is below the configured minimum of ${amount(result.minimum_budget_usd) ?? "the configured minimum"}.`;
    case "post_ad_cost_below_minimum":
      return `<b>❌ Campaign submission failed</b>\n\n<b>Reason:</b> The cost per verified view is below the configured minimum of ${amount(result.minimum_cost_per_view_usd) ?? "the configured minimum"}.`;
    case "invalid_campaign_values":
      if (result.error === "Platform charge must be less than the total cost per view" ||
          result.error === "The configured conversion does not produce a positive FCX reward") {
        return "<b>❌ Campaign submission failed</b>\n\n<b>Reason:</b> The cost per verified view is invalid. Review the cost and platform charge, then try again.";
      }
      if (result.error === "Cost per view, budget, or duration is invalid") {
        return "<b>❌ Campaign submission failed</b>\n\n<b>Reason:</b> The cost per verified view, campaign budget, or campaign duration is invalid. Review the campaign details and try again.";
      }
      return "<b>❌ Campaign submission failed</b>\n\n<b>Reason:</b> One or more campaign fields or pricing values are invalid. Review the campaign details and try again.";
    case "invalid_fields":
      return "<b>❌ Campaign submission failed</b>\n\n<b>Reason:</b> One or more campaign fields or pricing values are invalid. Review the campaign details and try again.";
    case "budget_below_view_cost":
      return "<b>❌ Campaign submission failed</b>\n\n<b>Reason:</b> The budget must cover at least one verified view at the selected cost.";
    case "pricing_unavailable":
      return "<b>❌ Campaign submission failed</b>\n\n<b>Reason:</b> Post Ad pricing settings are unavailable or invalid. Please try again later.";
    case "invalid_url":
    case "invalid_image_url":
    case "invalid_image_format":
      return `<b>❌ Campaign submission failed</b>\n\n<b>Reason:</b> ${escapeHtml(typeof result.error === "string" ? result.error : "The post URL or image is invalid.")}`;
    case "advertiser_unavailable":
      return "<b>❌ Campaign submission failed</b>\n\n<b>Reason:</b> An active advertiser account linked to this Telegram account could not be verified.";
    case "wizard_unavailable":
    case "wizard_stale":
      return "<b>❌ Campaign submission failed</b>\n\n<b>Reason:</b> This campaign review is no longer current. Reopen the latest Post Ad draft and submit it again.";
    case "idempotency_conflict":
      return "<b>❌ Campaign submission failed</b>\n\n<b>Reason:</b> This submission was already used for different campaign details. Reopen the draft and review its saved details.";
    case "unauthorized":
      return "<b>❌ Campaign submission failed</b>\n\n<b>Reason:</b> The submission could not be authenticated. Please reopen the Post Ad draft and try again.";
    default:
      return null;
  }
}

export function telegramPostAdUnexpectedFailureMessage(referenceId: string): string {
  return `<b>❌ Campaign submission failed</b>\n\n<b>Reason:</b> Campaign creation could not be completed because of an unexpected application or database failure.\n\n<b>Error reference:</b> <code>${referenceId}</code>\n\n<i>Your saved draft is unchanged. Check My Ads before retrying.</i>`;
}

function currentControls() {
  return {
    keyboard: [["🔙 Back", "❌ Cancel"], ["🏠 Home"]],
    resize_keyboard: true as const,
    is_persistent: true as const,
  };
}

function callbackData(wizard: Wizard, action: string): string {
  return `paw:${wizard.id}:${wizard.version}:${action}`;
}

function reviewMarkup(wizard: Wizard) {
  return {
    inline_keyboard: [
      [{ text: "✅ Submit Campaign", callback_data: callbackData(wizard, "submit") }],
      [{ text: "✏️ Edit Details", callback_data: callbackData(wizard, "edit") }],
      [{ text: "❌ Cancel", callback_data: callbackData(wizard, "cancel") }],
    ],
  };
}

function stepMarkup(step: WizardStep) {
  if (step === "review") return undefined;
  const keyboard = currentControls();
  return step === "post_image"
    ? { ...keyboard, keyboard: [["⏭️ Skip Image"], ...keyboard.keyboard] }
    : keyboard;
}

function escapeOptional(value: unknown): string {
  return typeof value === "string" && value.trim()
    ? escapeHtml(value.trim())
    : "Not provided";
}

export function telegramPostAdWizardSummary(
  draft: JsonRecord,
  testMode = false,
  pricing?: PostAdPricing,
): string {
  const image = typeof draft.post_image_url === "string" && draft.post_image_url
    ? "Uploaded"
    : "Not provided";
  const costPerViewUsd = pricing && typeof draft.cost_per_view_usd === "number"
    ? draft.cost_per_view_usd
    : null;
  const platformChargeUsd = pricing && costPerViewUsd !== null
    ? pricing.platformChargePerViewUsd
    : null;
  const rewardUsd = pricing && costPerViewUsd !== null && platformChargeUsd !== null
    ? Math.max(0, costPerViewUsd - platformChargeUsd)
    : null;
  const rewardFcx = pricing && rewardUsd !== null
    ? Math.round(rewardUsd / pricing.usdPerFcx * 10_000) / 10_000
    : null;
  const maxViews = costPerViewUsd && typeof draft.budget_usd === "number" && costPerViewUsd > 0
    ? Math.floor(draft.budget_usd / costPerViewUsd)
    : null;
  return [
    STEP_PROMPTS.review,
    "",
    `<b>Title:</b> ${escapeOptional(draft.title)}`,
    `<b>Description:</b> ${escapeOptional(draft.description)}`,
    `<b>Original post:</b> ${escapeOptional(draft.original_post_url)}`,
    `<b>Post image:</b> ${image}`,
    ...(costPerViewUsd === null || rewardUsd === null || rewardFcx === null ||
        platformChargeUsd === null || pricing === undefined
      ? []
      : [
          `<b>Cost per verified view:</b> $${formatPerViewUsd(costPerViewUsd)} USD`,
          `<b>User reward:</b> $${formatPerViewUsd(rewardUsd)} USD (${formatAmount(rewardFcx)} FCX)`,
          `<b>Platform charge:</b> $${formatPerViewUsd(platformChargeUsd)} USD`,
          `<b>Minimum cost per view:</b> $${formatPerViewUsd(pricing.minimumCostPerViewUsd)} USD`,
          `<b>Estimated maximum available views:</b> ${formatAmount(maxViews, 0)}`,
          `<b>Minimum campaign budget:</b> $${formatAmount(pricing.minimumCampaignBudgetUsd)} USD`,
        ]),
    `<b>Viewing duration:</b> ${formatAmount(draft.view_seconds, 0)} seconds`,
    `<b>Total budget:</b> $${formatAmount(draft.budget_usd)} USD`,
    `<b>Campaign duration:</b> ${formatAmount(draft.duration_days, 0)} days`,
    "",
    testMode
      ? "<i>Test only: this configuration is isolated, is never published, and does not reserve funds or credit rewards.</i>"
      : "<i>Maximum available views and the exact reservation are calculated and checked by the server.</i>",
  ].join("\n");
}

export function detectTelegramPostAdImageFormat(
  bytes: Uint8Array,
): { type: "image/png" | "image/jpeg" | "image/webp"; ext: "png" | "jpg" | "webp" } | null {
  const format = POST_AD_IMAGE_FORMATS.find(({ matches }) => matches(bytes));
  return format ? { type: format.type, ext: format.ext } : null;
}

export function telegramPostAdCostPerViewPrompt(minimumCostPerViewUsd: number): string {
  return `${STEP_PROMPTS.reward_fcx}\n\n<b>Minimum:</b> <b>${formatAmount(minimumCostPerViewUsd)} USD</b>`;
}

function prompt(wizard: Wizard, prefix = "", minimumCostPerViewUsd?: number): string {
  const existing = wizard.step === "reward_fcx"
    ? wizard.draft.cost_per_view_usd
    : wizard.draft[wizard.step];
  const value = typeof existing === "string" || typeof existing === "number"
    ? `\n\n<b>Saved value:</b> ${escapeHtml(String(existing))}`
    : "";
  const imageValue = wizard.step === "post_image" &&
      typeof wizard.draft.post_image_url === "string"
    ? "\n\n<b>Saved image:</b> Uploaded"
    : "";
  const stepPrompt = wizard.step === "reward_fcx" && minimumCostPerViewUsd !== undefined
    ? telegramPostAdCostPerViewPrompt(minimumCostPerViewUsd)
    : STEP_PROMPTS[wizard.step];
  return `${prefix}${stepPrompt}${value}${imageValue}`;
}

function publicHttpsUrl(value: string): string | null {
  try {
    const url = new URL(value.trim());
    if (
      url.protocol !== "https:" ||
      url.username ||
      url.password ||
      url.port ||
      !url.hostname.includes(".") ||
      url.hostname === "localhost" ||
      url.hostname.endsWith(".localhost") ||
      /^127\./.test(url.hostname) ||
      /^10\./.test(url.hostname) ||
      /^192\.168\./.test(url.hostname) ||
      /^172\.(1[6-9]|2\d|3[01])\./.test(url.hostname)
    ) return null;
    return url.toString();
  } catch {
    return null;
  }
}

export function parseTelegramPostAdWizardInput(
  step: WizardStep,
  text: string,
): { key: string; value: string | number | null } | string {
  const input = text.trim();
  if (step === "title") {
    return input.length >= 3 && input.length <= 100
      ? { key: "title", value: input }
      : "Enter a title between 3 and 100 characters.";
  }
  if (step === "description") {
    return input.length >= 10 && input.length <= 2000
      ? { key: "description", value: input }
      : "Enter a description between 10 and 2,000 characters.";
  }
  if (step === "original_post_url") {
    const url = publicHttpsUrl(input);
    return url ? { key: "original_post_url", value: url } : "Enter a public HTTPS URL.";
  }
  if (step === "post_image") {
    return input === "⏭️ Skip Image"
      ? { key: "post_image_url", value: null }
      : "Upload a PNG, JPEG, or WebP image, or choose Skip Image.";
  }
  if (step === "reward_fcx" || step === "budget_usd") {
    const pattern = step === "reward_fcx"
      ? /^\d{1,13}(?:\.\d{1,4})?$/
      : /^\d{1,9}(?:\.\d{1,4})?$/;
    const amount = Number(input);
    return pattern.test(input) && Number.isFinite(amount) && amount > 0
      ? { key: step === "reward_fcx" ? "cost_per_view_usd" : step, value: amount }
      : step === "reward_fcx"
      ? "Enter a positive USD cost with up to 4 decimal places."
      : "Enter a positive USD budget with up to 4 decimal places.";
  }
  if (step === "view_seconds" || step === "duration_days") {
    const value = Number(input);
    const minimum = step === "view_seconds" ? 5 : 1;
    const maximum = step === "view_seconds" ? 3600 : 90;
    return /^\d+$/.test(input) && Number.isSafeInteger(value) &&
        value >= minimum && value <= maximum
      ? { key: step, value }
      : step === "view_seconds"
      ? "Enter a whole number of seconds from 5 to 3,600."
      : "Enter a whole number of days from 1 to 90.";
  }
  return "Use the campaign review buttons to continue.";
}

function previousStep(step: WizardStep): WizardStep | null {
  const index = STEPS.indexOf(step);
  return index > 0 ? STEPS[index - 1]! : null;
}

type WizardIdentity = { admin: SupabaseClient; profileId: string; testMode: boolean };
type PostAdPricing = {
  minimumCostPerViewUsd: number;
  platformChargePerViewUsd: number;
  minimumCampaignBudgetUsd: number;
  usdPerFcx: number;
};

async function postAdPricing(admin: SupabaseClient): Promise<PostAdPricing> {
  const { data, error } = await admin.from("platform_settings")
    .select("post_ad_minimum_cost_per_view_usd,post_ad_platform_charge_per_view_usd,post_ad_minimum_campaign_budget_usd,exchange_rate_fcx_usd")
    .eq("id", 1)
    .single();
  if (error || !data) {
    console.error("Unable to load Telegram Post Ad pricing settings", {
      code: error?.code ?? "settings_missing",
    });
    throw new Error("Post Ad pricing is temporarily unavailable.");
  }
  const pricing = {
    minimumCostPerViewUsd: Number(data.post_ad_minimum_cost_per_view_usd),
    platformChargePerViewUsd: Number(data.post_ad_platform_charge_per_view_usd),
    minimumCampaignBudgetUsd: Number(data.post_ad_minimum_campaign_budget_usd),
    usdPerFcx: Number(data.exchange_rate_fcx_usd),
  };
  if (
    !Object.values(pricing).every(Number.isFinite) ||
    pricing.minimumCostPerViewUsd <= 0 ||
    pricing.platformChargePerViewUsd < 0 ||
    pricing.platformChargePerViewUsd >= pricing.minimumCostPerViewUsd ||
    pricing.minimumCampaignBudgetUsd <= 0 ||
    pricing.usdPerFcx <= 0
  ) {
    throw new Error("Post Ad pricing settings are invalid.");
  }
  return pricing;
}

async function linkedAdvertiser(
  telegramId: number,
  allowAdminTest = false,
): Promise<WizardIdentity | null> {
  if (!Number.isSafeInteger(telegramId) || telegramId <= 0) return null;
  const admin = getAdminClient();
  const { data: profile, error: profileError } = await admin.from("profiles")
    .select("id").eq("telegram_id", telegramId).maybeSingle();
  if (profileError) throw new Error("Unable to verify your linked FaucetX account.");
  if (!profile) return null;
  const adminState = allowAdminTest
    ? await telegramBotAdminState(telegramId, admin)
    : null;
  const { data: advertiser, error: advertiserError } = await admin.from("advertisers")
    .select("id,status").eq("user_id", profile.id).maybeSingle();
  if (advertiserError) throw new Error("Unable to verify your advertiser account.");
  const activeAdvertiser = advertiser?.status === "active";
  if (!activeAdvertiser && !adminState?.testModeEnabled) return null;
  return {
    admin,
    profileId: profile.id,
    testMode: Boolean(adminState?.testModeEnabled),
  };
}

async function activeWizard(
  linked: WizardIdentity,
  telegramId: number,
): Promise<Wizard | null> {
  const { data, error } = await linked.admin.from("telegram_advertiser_wizards")
    .select("id,profile_id,telegram_user_id,step,draft,version,status,admin_test_mode,bot_admin_mode_snapshot,setup_prompt_message_id")
    .eq("profile_id", linked.profileId)
    .eq("telegram_user_id", telegramId)
    .eq("campaign_type", "post_ad")
    .eq("status", "collecting")
    .gt("expires_at", new Date().toISOString())
    .maybeSingle();
  if (error) throw new Error("Unable to load your Post Ad draft.");
  if (!data || !isRecord(data.draft) || !STEPS.includes(data.step as WizardStep)) {
    return null;
  }
  console.info({
    event: "telegram_campaign_prompt_loaded",
    campaign_type: "post_ad",
    wizard_step: data.step,
    chat_id: telegramId,
    bot_prompt_message_id: data.setup_prompt_message_id ?? null,
    prompt_message_id_available: Number.isSafeInteger(data.setup_prompt_message_id),
  });
  return data as Wizard;
}

async function saveWizard(
  linked: WizardIdentity,
  telegramId: number,
  wizard: Wizard,
  step: WizardStep,
  draft: JsonRecord,
): Promise<Wizard> {
  const { data, error } = await linked.admin.rpc("save_telegram_post_ad_wizard", {
    p_profile_id: linked.profileId,
    p_telegram_user_id: telegramId,
    p_wizard_id: wizard.id,
    p_expected_version: wizard.version,
    p_step: step,
    p_draft: draft,
  });
  if (error || !isRecord(data) || data.success !== true ||
      !isRecord(data.draft) || typeof data.version !== "number") {
    throw new Error("Your Post Ad draft changed or expired. Please start again from Ads.");
  }
  return { ...wizard, step, draft: data.draft, version: data.version };
}

async function showWizard(
  chatId: number,
  wizard: Wizard,
  prefix = "",
  responseMessageId?: number,
  preserveCurrentPrompt = false,
): Promise<void> {
  let text: string;
  if (wizard.step === "review") {
    text = `${prefix}${telegramPostAdWizardSummary(
      wizard.draft,
      Boolean(wizard.admin_test_mode),
      await postAdPricing(getAdminClient()),
    )}`;
  } else if (wizard.step === "reward_fcx") {
    const pricing = await postAdPricing(getAdminClient());
    text = prompt(wizard, prefix, pricing.minimumCostPerViewUsd);
  } else {
    text = prompt(wizard, prefix);
  }
  if (
    preserveCurrentPrompt &&
    typeof wizard.setup_prompt_message_id === "number" &&
    await editTelegramMessageText(chatId, wizard.setup_prompt_message_id, text)
  ) {
    await cleanupTelegramWizardMessages(
      chatId,
      undefined,
      responseMessageId,
      deleteTelegramMessage,
      { campaignType: "post_ad", step: wizard.step },
    );
    return;
  }
  await cleanupTelegramWizardMessages(
    chatId,
    wizard.setup_prompt_message_id,
    responseMessageId,
    deleteTelegramMessage,
    { campaignType: "post_ad", step: wizard.step },
  );
  const sent = await sendTelegramMessageWithId(
    chatId,
    text,
    { replyMarkup: wizard.step === "review" ? reviewMarkup(wizard) : stepMarkup(wizard.step) },
  );
  if (!sent) throw new Error("Unable to send the next Post Ad setup question.");
  await trackTelegramWizardPrompt(getAdminClient(), wizard.id, sent.message_id, {
    campaignType: "post_ad",
    step: wizard.step,
    chatId,
  });
}

async function startWizard(
  chatId: number,
  telegramId: number,
): Promise<void> {
  const linked = await linkedAdvertiser(telegramId, true);
  if (!linked) {
    await sendTelegramMessage(
      chatId,
      "<b>🔗 Account required</b>\n\n<i>Link an active advertiser account, or enable Bot Admin Mode and Test Mode for an isolated administrator test.</i>",
      { replyMarkup: telegramAdvertiserMenu("📊 Ads")?.replyMarkup },
    );
    return;
  }
  const active = await activeWizard(linked, telegramId);
  if (active) {
    await showWizard(chatId, active, "<b>↩️ Resuming your saved Post Ad setup</b>\n\n");
    return;
  }
  const { data, error } = await linked.admin.rpc("start_telegram_post_ad_wizard", {
    p_profile_id: linked.profileId,
    p_telegram_user_id: telegramId,
  });
  if (error || !isRecord(data) || data.success !== true ||
      typeof data.wizard_id !== "string") {
    throw new Error("Unable to start your Post Ad setup.");
  }
  const wizard: Wizard = {
    id: data.wizard_id,
    profile_id: linked.profileId,
    telegram_user_id: telegramId,
    step: "title",
    draft: {},
    version: 0,
    status: "collecting",
    expires_at: new Date(Date.now() + 24 * 60 * 60 * 1000).toISOString(),
    admin_test_mode: linked.testMode,
    bot_admin_mode_snapshot: linked.testMode,
  };
  const sent = await sendTelegramMessageWithId(
    chatId,
    `<b>📄 Create a Post Ad in Telegram</b>\n\n<i>Your progress is saved as you go. Use Back to revisit details, or Cancel to stop without submitting.</i>\n\n${prompt(wizard)}`,
    { replyMarkup: stepMarkup(wizard.step) },
  );
  if (!sent) throw new Error("Unable to send the Post Ad setup question.");
  await trackTelegramWizardPrompt(linked.admin, wizard.id, sent.message_id, {
    campaignType: "post_ad",
    step: wizard.step,
    chatId,
  });
}

async function cancelWizard(
  chatId: number,
  telegramId: number,
  linked: WizardIdentity,
  wizard: Wizard,
  responseMessageId?: number,
): Promise<void> {
  const { error } = await linked.admin.rpc("cancel_telegram_post_ad_wizard", {
    p_profile_id: linked.profileId,
    p_telegram_user_id: telegramId,
    p_wizard_id: wizard.id,
  });
  if (error) throw new Error("Unable to cancel your Post Ad draft.");
  await cleanupTelegramWizardMessages(
    chatId,
    wizard.setup_prompt_message_id,
    responseMessageId,
    deleteTelegramMessage,
    { campaignType: "post_ad", step: wizard.step },
  );
  const menu = telegramAdvertiserMenu("📊 Ads");
  await sendTelegramMessage(
    chatId,
    "<b>❌ Post Ad setup cancelled</b>\n\n<i>No campaign was created and no advertising funds were reserved.</i>",
    { replyMarkup: menu?.replyMarkup },
  );
}

async function handleText(
  chatId: number,
  telegramId: number,
  text: string,
  linked: WizardIdentity,
  wizard: Wizard,
  responseMessageId?: number,
): Promise<boolean> {
  const input = text.trim();
  const command = input.split(/\s+/, 1)[0]?.toLowerCase().split("@")[0];
  if (input === "🏠 Home") {
    await cleanupTelegramWizardMessages(
      chatId,
      wizard.setup_prompt_message_id,
      responseMessageId,
      deleteTelegramMessage,
      { campaignType: "post_ad", step: wizard.step },
    );
    return false;
  }
  if (NAVIGATION.has(input) || command === "/start" || command === "/balance") return false;
  if (input === "❌ Cancel" || input.toLowerCase() === "/cancel") {
    await cancelWizard(chatId, telegramId, linked, wizard, responseMessageId);
    return true;
  }
  if (input === "🔙 Back" || input.toLowerCase() === "/back") {
    const previous = previousStep(wizard.step);
    if (!previous) {
      await sendTelegramMessage(
        chatId,
        "<b>↩️ You are at the first step</b>\n\n<i>Continue with the campaign title, or Cancel to close this setup.</i>",
        { replyMarkup: stepMarkup(wizard.step) },
      );
      return true;
    }
    const saved = await saveWizard(
      linked,
      telegramId,
      wizard,
      previous,
      wizard.draft,
    );
    await showWizard(chatId, saved, "<b>↩️ Previous details are preserved.</b>\n\n", responseMessageId);
    return true;
  }
  if (wizard.step === "review") {
    await showWizard(chatId, wizard);
    return true;
  }
  const parsed = parseTelegramPostAdWizardInput(wizard.step, input);
  if (typeof parsed === "string") {
    await showWizard(
      chatId,
      wizard,
      `<b>⚠️ Please check this entry</b>\n\n<i>${escapeHtml(parsed)}</i>\n\n`,
      responseMessageId,
      true,
    );
    return true;
  }
  let derivedRewardFcx: number | null = null;
  if (wizard.step === "reward_fcx" && typeof parsed.value === "number") {
    const pricing = await postAdPricing(linked.admin);
    if (pricing.platformChargePerViewUsd >= parsed.value) {
      await showWizard(
        chatId,
        wizard,
        "<b>⚠️ Cost is too low</b>\n\n<i>The total cost must be greater than the platform charge.</i>\n\n",
        responseMessageId,
        true,
      );
      return true;
    }
    if (parsed.value < pricing.minimumCostPerViewUsd) {
      await showWizard(
        chatId,
        wizard,
        `<b>⚠️ Cost below minimum</b>\n\n<i>The minimum total cost is $${formatAmount(pricing.minimumCostPerViewUsd)} USD per verified view.</i>\n\n`,
        responseMessageId,
        true,
      );
      return true;
    }
    derivedRewardFcx = Math.round(
      (parsed.value - pricing.platformChargePerViewUsd) / pricing.usdPerFcx * 10_000,
    ) / 10_000;
    if (!Number.isFinite(derivedRewardFcx) || derivedRewardFcx <= 0) {
      throw new Error("The configured USD-to-FCX conversion cannot produce a positive reward.");
    }
  }
  if (wizard.step === "budget_usd" && typeof parsed.value === "number") {
    const pricing = await postAdPricing(linked.admin);
    if (parsed.value < pricing.minimumCampaignBudgetUsd) {
      await showWizard(
        chatId,
        wizard,
        `<b>⚠️ Budget below minimum</b>\n\n<i>The minimum Post Ad campaign budget is $${formatAmount(pricing.minimumCampaignBudgetUsd)} USD.</i>\n\n`,
        responseMessageId,
        true,
      );
      return true;
    }
  }
  const draft: JsonRecord = {
    ...wizard.draft,
    [parsed.key]: parsed.value,
    ...(derivedRewardFcx === null ? {} : { reward_fcx: derivedRewardFcx }),
  };
  if (wizard.step === "post_image" && parsed.value === null) {
    draft.post_image_url = null;
  }
  const next = STEPS[STEPS.indexOf(wizard.step) + 1]!;
  const saved = await saveWizard(linked, telegramId, wizard, next, draft);
  await showWizard(chatId, saved, "", responseMessageId);
  return true;
}

async function handlePhoto(
  chatId: number,
  telegramId: number,
  photos: TelegramPhoto[],
  linked: WizardIdentity,
  wizard: Wizard,
  responseMessageId?: number,
): Promise<boolean> {
  if (wizard.step !== "post_image") return false;
  const photo = photos.at(-1);
  if (!photo?.file_id || (photo.file_size !== undefined && photo.file_size > 5_242_880)) {
    await showWizard(chatId, wizard, "<b>⚠️ Please upload an image no larger than 5 MB, or choose Skip Image.</b>\n\n", responseMessageId, true);
    return true;
  }
  const bytes = await downloadTelegramFile(photo.file_id);
  if (!bytes || bytes.byteLength === 0 || bytes.byteLength > 5_242_880) {
    await showWizard(chatId, wizard, "<b>⚠️ The image could not be downloaded or exceeds 5 MB. Please try another image.</b>\n\n", responseMessageId, true);
    return true;
  }
  const signature = detectTelegramPostAdImageFormat(bytes);
  if (!signature) {
    await showWizard(chatId, wizard, "<b>⚠️ Only valid PNG, JPEG, or WebP images are supported.</b>\n\n", responseMessageId, true);
    return true;
  }
  const path = `${linked.profileId}/post-ad/${wizard.id}.${signature.ext}`;
  const { error: uploadError } = await linked.admin.storage.from("task-banners").upload(
    path,
    Buffer.from(bytes),
    { contentType: signature.type, upsert: true, cacheControl: "31536000" },
  );
  if (uploadError) throw new Error("Unable to save the Post Ad image.");
  const { data } = linked.admin.storage.from("task-banners").getPublicUrl(path);
  const saved = await saveWizard(
    linked,
    telegramId,
    wizard,
    STEPS[STEPS.indexOf(wizard.step) + 1]!,
    { ...wizard.draft, post_image_url: data.publicUrl },
  );
  await showWizard(chatId, saved, "<b>✅ Image uploaded.</b>\n\n", responseMessageId);
  return true;
}

export async function handleTelegramPostAdWizardMessage(
  message: TelegramPostAdMessage,
  telegramId: number,
): Promise<boolean> {
  const text = message.text?.trim() ?? "";
  const testStart = text === "🧪 Test Post Ad";
  if (text !== "📄 New Post Ad" && !testStart && !message.photo?.length && !text) return false;
  if (message.chat.type !== "private" || message.chat.id !== telegramId) return false;
  if (testStart && !(await telegramBotAdminState(telegramId)).testModeEnabled) {
    await sendTelegramMessage(message.chat.id, "Bot Admin Mode and Test Mode must both be ON.");
    return true;
  }
  if (text === "📄 New Post Ad" || testStart) {
    await startWizard(message.chat.id, telegramId);
    return true;
  }
  const linked = await linkedAdvertiser(telegramId, true);
  if (!linked) return false;
  const wizard = await activeWizard(linked, telegramId);
  if (!wizard) return false;
  if (message.photo?.length) {
    return await handlePhoto(message.chat.id, telegramId, message.photo, linked, wizard, message.message_id);
  }
  if (text === "🏠 Home") {
    await cleanupTelegramWizardMessages(
      message.chat.id,
      wizard.setup_prompt_message_id,
      message.message_id,
      deleteTelegramMessage,
      { campaignType: "post_ad", step: wizard.step },
    );
    return false;
  }
  return await handleText(message.chat.id, telegramId, text, linked, wizard, message.message_id);
}

async function showSubmission(
  chatId: number,
  result: JsonRecord,
  wizard: Wizard,
): Promise<void> {
  if (result.success !== true) {
    if (result.admin_test === true && typeof result.admin_test_campaign_id === "string") {
      await sendTelegramMessage(
        chatId,
        `<b>✅ Isolated Post Ad test saved</b>\n\n<i>This test record is not a live campaign. It did not reserve funds, create a public task, or credit rewards.</i>\n\n<b>Test ID:</b> <code>${escapeHtml(result.admin_test_campaign_id)}</code>`,
        { replyMarkup: telegramAdvertiserMenu("📊 Ads")?.replyMarkup },
      );
      return;
    }
    const knownFailure = telegramPostAdKnownSubmissionFailure(result);
    if (knownFailure) {
      await sendTelegramMessage(chatId, knownFailure, { replyMarkup: reviewMarkup(wizard) });
      return;
    }
    const referenceId = logTelegramPostAdFailure(
      new Error(typeof result.error === "string" ? result.error : "Unrecognized submission result"),
      {
        stage: "submission_result",
        functionName: wizard.admin_test_mode
          ? "submit_telegram_admin_post_test_campaign"
          : "submit_telegram_post_ad_wizard",
        telegramUserId: wizard.telegram_user_id,
        profileId: wizard.profile_id,
        ...(typeof result.error_code === "string" ? { errorCode: result.error_code } : {}),
      },
    );
    await sendTelegramMessage(chatId, telegramPostAdUnexpectedFailureMessage(referenceId), {
      replyMarkup: reviewMarkup(wizard),
    });
    return;
  }
  const delivered = await sendTelegramMessage(
    chatId,
    `<b>✅ Post Ad submitted for approval</b>\n\n<i>Your campaign is pending administrator review. It is not visible to users earning rewards until approved.</i>\n\n<b>Status:</b> Pending approval\n<b>Campaign reference:</b> <code>${escapeHtml(String(result.campaign_id))}</code>\n<b>Campaign task:</b> <code>${escapeHtml(String(result.task_id))}</code>`,
    { replyMarkup: telegramAdvertiserMenu("📊 Ads")?.replyMarkup },
  );
  if (!delivered) {
    logTelegramPostAdFailure(new Error("Telegram success notification was not delivered"), {
      stage: "post_commit_notification",
      functionName: "sendMessage",
      telegramUserId: wizard.telegram_user_id,
      profileId: wizard.profile_id,
    });
  }
}

export async function handleTelegramPostAdWizardCallback(
  callback: {
    from: { id: number };
    data?: string;
    message?: { chat: { id: number; type: string } };
  },
): Promise<boolean> {
  const data = callback.data ?? "";
  if (!data.startsWith("paw:")) return false;
  const chat = callback.message?.chat;
  if (!chat || chat.type !== "private" || chat.id !== callback.from.id) return true;
  const parsed = parseTelegramPostAdWizardCallback(data);
  if (!parsed) {
    await sendTelegramMessage(chat.id, "This Post Ad button is invalid or expired.");
    return true;
  }
  const { wizardId, version, action } = parsed;
  const linked = await linkedAdvertiser(callback.from.id, true);
  if (!linked) {
    await sendTelegramMessage(chat.id, "Link an active FaucetX advertiser account before continuing.");
    return true;
  }
  const { data: row, error } = await linked.admin.from("telegram_advertiser_wizards")
    .select("id,profile_id,telegram_user_id,step,draft,version,status,expires_at,admin_test_mode,bot_admin_mode_snapshot,setup_prompt_message_id")
    .eq("id", wizardId)
    .eq("profile_id", linked.profileId)
    .eq("telegram_user_id", callback.from.id)
    .eq("campaign_type", "post_ad")
    .maybeSingle();
  if (error) throw new Error("Unable to verify this Post Ad action.");
  if (!row || !isRecord(row.draft) || !STEPS.includes(row.step as WizardStep)) {
    await sendTelegramMessage(chat.id, "This Post Ad draft is unavailable. Start a new one from Ads.");
    return true;
  }
  let wizard = row as Wizard;
  const currentAdminState = await telegramBotAdminState(callback.from.id);
  if (
    (Boolean(wizard.admin_test_mode) &&
      (!currentAdminState.modeEnabled || !currentAdminState.testModeEnabled)) ||
    (currentAdminState.modeEnabled && !currentAdminState.testModeEnabled) ||
    (currentAdminState.testModeEnabled && !wizard.admin_test_mode)
  ) {
    await sendTelegramMessage(chat.id, "Bot Admin Mode or Test Mode changed. This Post Ad draft cannot continue.");
    return true;
  }
  if (action === "resume") {
    if (
      !["collecting", "saved_draft"].includes(wizard.status) ||
      wizard.version !== version ||
      new Date(row.expires_at as string).getTime() <= Date.now()
    ) {
      await sendTelegramMessage(chat.id, "This Post Ad draft has expired or changed. Open My Post Ads to get the latest draft.");
      return true;
    }
    if (wizard.status === "saved_draft") {
      const { data: resumed, error: resumeError } = await linked.admin.rpc(
        "resume_telegram_advertiser_wizard",
        {
          p_profile_id: linked.profileId,
          p_telegram_user_id: callback.from.id,
          p_wizard_id: wizard.id,
          p_expected_version: version,
        },
      );
      if (resumeError || !isRecord(resumed) || resumed.success !== true ||
          typeof resumed.step !== "string" || !isRecord(resumed.draft) ||
          !Number.isSafeInteger(resumed.version)) {
        await sendTelegramMessage(chat.id, "Unable to resume this Post Ad draft. Finish or save any active campaign setup, then try again.");
        return true;
      }
      wizard = {
        ...wizard,
        status: "collecting",
        step: resumed.step as WizardStep,
        draft: resumed.draft,
        version: Number(resumed.version),
      };
    }
    await showWizard(chat.id, wizard);
    return true;
  }
  if (action !== "submit" && (
    wizard.status !== "collecting" || wizard.version !== version ||
    new Date(row.expires_at as string).getTime() <= Date.now()
  )) {
    await sendTelegramMessage(chat.id, "This Post Ad button has expired. Use the latest setup prompt.");
    return true;
  }
  if (action === "cancel") {
    await cancelWizard(chat.id, callback.from.id, linked, wizard);
    return true;
  }
  if (action === "back" || action === "edit") {
    const previous = action === "edit" ? "title" : previousStep(wizard.step);
    if (!previous) {
      await showWizard(chat.id, wizard);
      return true;
    }
    const saved = await saveWizard(linked, callback.from.id, wizard, previous, wizard.draft);
    await showWizard(chat.id, saved, "<b>↩️ Your saved details are preserved.</b>\n\n");
    return true;
  }
  if (action === "submit") {
    if (wizard.step !== "review" && wizard.status !== "submitted") {
      await sendTelegramMessage(chat.id, "Complete the campaign review before submitting.");
      return true;
    }
    const submitRpc = wizard.admin_test_mode
      ? "submit_telegram_admin_post_test_campaign"
      : "submit_telegram_post_ad_wizard";
    let result: unknown;
    let submitError: unknown;
    try {
      const response = await linked.admin.rpc(submitRpc, {
        p_profile_id: linked.profileId,
        p_telegram_user_id: callback.from.id,
        p_wizard_id: wizard.id,
        p_expected_version: version,
      });
      result = response.data;
      submitError = response.error;
    } catch (error) {
      const referenceId = logTelegramPostAdFailure(error, {
        stage: "rpc_transport",
        functionName: submitRpc,
        telegramUserId: callback.from.id,
        profileId: linked.profileId,
      });
      await sendTelegramMessage(
        chat.id,
        telegramPostAdUnexpectedFailureMessage(referenceId),
        { replyMarkup: reviewMarkup(wizard) },
      );
      return true;
    }
    if (submitError) {
      const referenceId = logTelegramPostAdFailure(submitError, {
        stage: "rpc",
        functionName: submitRpc,
        telegramUserId: callback.from.id,
        profileId: linked.profileId,
      });
      await sendTelegramMessage(
        chat.id,
        telegramPostAdUnexpectedFailureMessage(referenceId),
        { replyMarkup: reviewMarkup(wizard) },
      );
      return true;
    }
    if (!isRecord(result)) {
      const referenceId = logTelegramPostAdFailure(
        new Error("Submission RPC returned an invalid response"),
        {
          stage: "rpc_response",
          functionName: submitRpc,
          telegramUserId: callback.from.id,
          profileId: linked.profileId,
        },
      );
      await sendTelegramMessage(
        chat.id,
        telegramPostAdUnexpectedFailureMessage(referenceId),
        { replyMarkup: reviewMarkup(wizard) },
      );
      return true;
    }
    await showSubmission(chat.id, result, wizard);
    return true;
  }
  return true;
}
