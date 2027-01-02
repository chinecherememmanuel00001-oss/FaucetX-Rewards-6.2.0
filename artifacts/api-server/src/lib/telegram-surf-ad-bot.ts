import { createHash, randomBytes } from "node:crypto";
import { getAdminClient } from "./supabaseAdmin.js";
import { sendTelegramMessage } from "./telegram-bot.js";
import { logger } from "./logger.js";
import { normalizeSurfAdDestination } from "./telegram-surf-ad-url.js";
import {
  formatSurfAdBudgetMinimum,
  parseSurfAdBudget,
  surfAdUserError,
} from "./telegram-surf-ad-budget.js";
import {
  geographyChoiceStep,
  nextSurfAdWizardStep as nextStep,
  previousSurfAdWizardStep as previousStep,
  SURF_AD_WIZARD_STEPS as WIZARD_STEPS,
} from "./telegram-surf-ad-wizard-steps.js";
import {
  surfAdTaskKeyboard,
  surfAdViewerUrl,
  surfTaskSuccessText,
} from "./telegram-surf-ad-task.js";
import {
  surfAdDeleteCallback,
  surfAdDeleteConfirmationCallback,
  surfAdKeepCampaignCallback,
  assertTelegramCallbackDataSize,
} from "./telegram-surf-ad-callback.js";

type JsonRecord = Record<string, unknown>;
type SurfMessage = {
  message_id?: number;
  text?: string;
  caption?: string;
  from?: { id: number };
  chat: { id: number; type: string };
};
type SurfCallback = {
  id: string;
  from: { id: number };
  data?: string;
  message?: { message_id?: number; chat: { id: number; type: string } };
};
type Identity = { profileId: string; admin: ReturnType<typeof getAdminClient> };
type Wizard = {
  id: string;
  profile_id: string;
  telegram_user_id: number;
  step: string;
  draft: JsonRecord;
  version: number;
  expires_at: string;
};
type SurfTask = {
  session_id: string;
  public_campaign_id: string;
  title: string;
  description: string | null;
  reward_fcx: number;
  viewing_mode: "iframe" | "new_tab";
  viewing_duration_seconds: number;
  token_expires_at: string;
};

type SurfAdCampaignReference = {
  taskId: string;
  campaignId: string;
};

const NAVIGATION = new Set([
  "🏠 Home", "💰 Balance", "👥 Referral", "💸 Start Earning",
  "📊 Ads", "➕ New Ad", "📁 My Ads", "📊 My Ads", "🔙 Back to Ads",
  "📣 New Chats Ad", "📢 New Chats Ad", "📢 Channel", "👥 Group",
  "🤖 New Bot Ad", "📄 New Post Ad", "🎥 New Video Ad",
  "👨‍💻 New Micro Ad", "🖼️ New Banner Ad", "💻 New Surf Ad",
  "🖥️ My Surf Ads", "📄 My Post Ads", "📣 My Chat Ads", "🤖 My Bot Ads",
  "🔙 Back to New Ad", "🔙 Back to New Chats Ad",
]);
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const SURF_AD_APP_URL = "https://faucetx-reward-618.vercel.app";

function isRecord(value: unknown): value is JsonRecord {
  if (typeof value === "string") {
    try {
      return isRecord(JSON.parse(value) as unknown);
    } catch {
      return false;
    }
  }
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function record(value: unknown): JsonRecord {
  if (typeof value === "string") {
    try {
      return record(JSON.parse(value) as unknown);
    } catch {
      return {};
    }
  }
  return isRecord(value) ? value : {};
}

function escapeHtml(value: unknown): string {
  return String(value ?? "").replace(/[&<>"']/g, (character) => ({
    "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;",
  })[character]!);
}

function amount(value: unknown, digits = 5): string {
  const parsed = Number(value);
  return Number.isFinite(parsed) ? parsed.toFixed(digits) : "—";
}

async function rpc(
  identity: Identity,
  name: string,
  args: Record<string, unknown>,
): Promise<JsonRecord> {
  const { data, error } = await identity.admin.rpc(name, args);
  if (error) throw new Error(`Surf Ad ${name} failed: ${error.message}`);
  const result = record(data);
  if (result.success === false) return result;
  return result;
}

async function rpcArray(
  identity: Identity,
  name: string,
  args: Record<string, unknown>,
): Promise<unknown[]> {
  const { data, error } = await identity.admin.rpc(name, args);
  if (error) throw new Error(`Surf Ad ${name} failed: ${error.message}`);
  if (!Array.isArray(data)) throw new Error(`Surf Ad ${name} returned invalid data.`);
  return data;
}

async function campaignReferenceForAdvertiser(
  linked: Identity,
  publicCampaignId: string,
): Promise<SurfAdCampaignReference | null> {
  if (!/^\d{9}$/.test(publicCampaignId)) return null;
  const { data: advertiser, error: advertiserError } = await linked.admin
    .from("advertisers")
    .select("id")
    .eq("user_id", linked.profileId)
    .eq("status", "active")
    .maybeSingle();
  if (advertiserError) throw new Error("Unable to verify the advertiser account.");
  if (!advertiser) return null;

  const { data: campaign, error: campaignError } = await linked.admin
    .from("telegram_surf_ad_campaigns")
    .select("task_id,campaign_id")
    .eq("public_campaign_id", publicCampaignId)
    .eq("advertiser_id", advertiser.id)
    .maybeSingle();
  if (campaignError) throw new Error("Unable to verify the Surf Ad campaign.");
  if (!campaign) return null;
  return {
    taskId: String(campaign.task_id),
    campaignId: String(campaign.campaign_id),
  };
}

async function publicCampaignIdForReference(
  linked: Identity,
  taskId: string,
  campaignId: string,
): Promise<string | null> {
  const { data, error } = await linked.admin
    .from("telegram_surf_ad_campaigns")
    .select("public_campaign_id")
    .eq("task_id", taskId)
    .eq("campaign_id", campaignId)
    .maybeSingle();
  if (error) throw new Error("Unable to load the Surf Ad public campaign ID.");
  const publicCampaignId = data?.public_campaign_id;
  return typeof publicCampaignId === "string" && /^\d{9}$/.test(publicCampaignId)
    ? publicCampaignId
    : null;
}

async function notificationClaim(
  linked: Identity,
  visitSessionId: string,
  kind: "success" | "next_task",
): Promise<boolean> {
  const result = await rpc(linked, "claim_telegram_surf_ad_completion_notification", {
    p_visit_session_id: visitSessionId,
    p_kind: kind,
  });
  return result.claimed === true;
}

async function releaseNotificationClaim(
  linked: Identity,
  visitSessionId: string,
  kind: "success" | "next_task",
): Promise<void> {
  const column = kind === "success" ? "success_claimed_at" : "next_task_claimed_at";
  const { error } = await linked.admin
    .from("telegram_surf_ad_completion_notifications")
    .update({ [column]: null })
    .eq("visit_session_id", visitSessionId);
  if (error) {
    logger.error(
      { err: error, visit_session_id: visitSessionId, kind },
      "Unable to release Surf Ad completion notification claim",
    );
  }
}

async function completionNotificationState(
  linked: Identity,
  visitSessionId: string,
): Promise<{ success_claimed_at: string | null; next_task_claimed_at: string | null } | null> {
  const { data, error } = await linked.admin
    .from("telegram_surf_ad_completion_notifications")
    .select("success_claimed_at,next_task_claimed_at")
    .eq("visit_session_id", visitSessionId)
    .maybeSingle();
  if (error) throw new Error(`Unable to load Surf Ad completion notification: ${error.message}`);
  return data as { success_claimed_at: string | null; next_task_claimed_at: string | null } | null;
}

async function identityFor(telegramId: number): Promise<Identity | null> {
  if (!Number.isSafeInteger(telegramId) || telegramId <= 0) return null;
  const admin = getAdminClient();
  const { data, error } = await admin.from("profiles")
    .select("id").eq("telegram_id", telegramId).maybeSingle();
  if (error) throw new Error("Unable to verify the Telegram account.");
  return data ? { profileId: data.id as string, admin } : null;
}

async function advertiserIdentity(telegramId: number): Promise<Identity | null> {
  const linked = await identityFor(telegramId);
  if (!linked) return null;
  const { data, error } = await linked.admin.from("advertisers")
    .select("id").eq("user_id", linked.profileId).eq("status", "active").maybeSingle();
  if (error) throw new Error("Unable to verify the advertiser account.");
  return data ? linked : null;
}

async function loadWizard(
  linked: Identity,
  telegramId: number,
): Promise<Wizard | null> {
  const { data, error } = await linked.admin.from("telegram_surf_ad_wizards")
    .select("id,profile_id,telegram_user_id,step,draft,version,expires_at")
    .eq("profile_id", linked.profileId)
    .eq("telegram_user_id", telegramId)
    .eq("status", "collecting")
    .gt("expires_at", new Date().toISOString())
    .maybeSingle();
  if (error) throw new Error("Unable to load your Surf Ad draft.");
  if (!data) return null;
  return {
    ...data,
    draft: record(data.draft),
  } as Wizard;
}

async function loadPricing(admin: ReturnType<typeof getAdminClient>): Promise<JsonRecord> {
  const { data, error } = await admin.from("platform_settings")
    .select(
      "surf_ad_enabled,surf_ad_minimum_cpc_usd,surf_ad_platform_charge_usd," +
      "surf_ad_geography_surcharge_usd,surf_ad_minimum_budget_usd," +
      "surf_ad_viewing_time_required,surf_ad_view_time_presets,surf_ad_max_view_seconds," +
      "surf_ad_vpn_exclusion_surcharge_usd,surf_ad_vpn_detection_provider,exchange_rate_fcx_usd",
    )
    .eq("id", 1).maybeSingle();
  if (error || !data) throw new Error("Surf Ad settings are unavailable.");
  const pricing = data as unknown as JsonRecord;
  pricing.vpn_exclusion_available = Boolean(
    process.env["IPQS_API_KEY"] &&
    pricing.surf_ad_vpn_detection_provider === "ipqs",
  );
  return pricing;
}

async function saveWizard(
  linked: Identity,
  telegramId: number,
  wizard: Wizard,
  step: string,
  draft: JsonRecord,
): Promise<Wizard> {
  const result = await rpc(linked, "save_telegram_surf_ad_wizard", {
    p_profile_id: linked.profileId,
    p_telegram_user_id: telegramId,
    p_wizard_id: wizard.id,
    p_expected_version: wizard.version,
    p_step: step,
    p_draft: draft,
  });
  if (result.success !== true || typeof result.wizard_id !== "string") {
    throw new Error("The Surf Ad draft could not be saved.");
  }
  return {
    ...wizard,
    step: String(result.step),
    version: Number(result.version),
    draft: record(result.draft),
  };
}

function stepText(wizard: Wizard, pricing: JsonRecord): string {
  const vpnAvailable = pricing.vpn_exclusion_available === true;
  const prompts: Record<string, string> = {
    title: "<b>✏️ Campaign title</b>\n\n<i>Choose a clear name for your Surf Ad campaign.</i>\n\nEnter 3–80 characters.",
    description: "<b>📝 Website instructions</b>\n\n<i>Explain what users should do on the website. This is optional.</i>\n\nEnter up to 1,000 characters, or skip.",
    destination_url: "<b>🔗 Website URL</b>\n\n<i>Send a public HTTP or HTTPS website URL. Private, local, and reserved network destinations are rejected.</i>",
    viewing_mode: "<b>🪟 Website view mode</b>\n\n<b>Iframe:</b> the site opens in a dedicated FaucetX Mini App viewer.\n<b>New Tab:</b> the site opens in your browser through a tracked redirect.\n\nSome sites prohibit iframe embedding; FaucetX will not switch those campaigns to New Tab.",
    cpc_usd: `<b>💰 Reward per completion (CPC)</b>\n\n<i>Enter CPC in USD. The administrator-configured minimum is $${amount(pricing.surf_ad_minimum_cpc_usd)}.</i>`,
    budget_usd: `<b>💳 Total campaign budget</b>\n\n<i>Enter a USD budget of at least $${formatSurfAdBudgetMinimum(pricing.surf_ad_minimum_budget_usd)}. Funds are reserved from Advertising Balance after approval.</i>`,
    geography: "<b>🌍 Target geography</b>\n\nChoose Worldwide or specify multiple ISO country codes.",
    countries: "<b>🌍 Specific countries</b>\n\nEnter 2-letter country codes separated by commas, for example <code>US,GB,NG</code>.",
    vpn_exclusion: vpnAvailable
      ? "<b>🛡 VPN/Proxy exclusion</b>\n\nEnable VPN/Proxy exclusion for this campaign. Confirmed VPN, proxy, and Tor connections will be blocked at viewer session start."
      : "<b>🛡 VPN/Proxy exclusion</b>\n\nVPN detection is currently unavailable. This campaign will not claim to exclude VPN/proxy users, and no surcharge is applied.",
    completion_limit: "<b>🔢 Completion limit</b>\n\nEnter the maximum number of successful completions, or choose No Limit. The available budget also caps actual completions.",
    viewing_duration: "<b>⏱ User viewing time</b>\n\nChoose an administrator-configured duration. The server records when the authorized visit starts and enforces the minimum elapsed time.",
    end_date: "<b>📆 Campaign end date</b>\n\nEnter YYYY-MM-DD or choose No End Date.",
    review: "<b>🔎 Review your Surf Ad</b>\n\nCheck the campaign details and estimated budget before submitting.",
  };
  return prompts[wizard.step] ?? prompts.title!;
}

function stepKeyboard(wizard: Wizard, pricing: JsonRecord) {
  const callback = (code: string) => `sfw:${wizard.id}:${wizard.version}:${code}`;
  if (wizard.step === "viewing_mode") {
    return { inline_keyboard: [[
      { text: "Iframe", callback_data: callback("iframe") },
      { text: "New Tab", callback_data: callback("newtab") },
    ]] };
  }
  if (wizard.step === "geography") {
    return { inline_keyboard: [[
      { text: "Worldwide", callback_data: callback("worldwide") },
      { text: "Specific Countries", callback_data: callback("specific") },
    ]] };
  }
  if (wizard.step === "viewing_duration") {
    const presets = Array.isArray(pricing.surf_ad_view_time_presets)
      ? pricing.surf_ad_view_time_presets.map(Number).filter((value) =>
        Number.isSafeInteger(value) && value > 0 &&
        value <= Number(pricing.surf_ad_max_view_seconds))
      : [];
    const choices = presets.map((seconds) => ({
      text: `${seconds} sec`,
      callback_data: callback(`seconds${seconds}`),
    }));
    if (pricing.surf_ad_viewing_time_required !== true) {
      choices.push({ text: "No minimum", callback_data: callback("seconds0") });
    }
    return {
      inline_keyboard: [
        ...chunks(choices, 3),
      ],
    };
  }
  if (wizard.step === "vpn_exclusion") {
    if (pricing.vpn_exclusion_available === true) {
      return { inline_keyboard: [[
        { text: "Enable VPN/Proxy exclusion", callback_data: callback("vpnapply") },
        { text: "Continue (not applied)", callback_data: callback("vpnnone") },
      ], [{ text: "🔙 Back", callback_data: callback("back") }]] };
    }
    return { inline_keyboard: [[
      { text: "Continue (not applied)", callback_data: callback("vpnnone") },
    ], [{ text: "🔙 Back", callback_data: callback("back") }]] };
  }
  if (wizard.step === "review") {
    return { inline_keyboard: [[
      { text: "🔙 Edit", callback_data: callback("back") },
      { text: "✅ Confirm and Submit", callback_data: callback("submit") },
    ], [{ text: "❌ Cancel", callback_data: callback("cancel") }]] };
  }
  const choices: Array<{ text: string; callback_data: string }> = [];
  if (wizard.step === "description") choices.push({ text: "⏭ Skip", callback_data: callback("skip") });
  if (wizard.step === "countries") choices.push({ text: "🌍 Worldwide", callback_data: callback("worldwide") });
  if (wizard.step === "completion_limit") choices.push({ text: "⏭ No Limit", callback_data: callback("skip") });
  if (wizard.step === "end_date") choices.push({ text: "⏭ No End Date", callback_data: callback("skip") });
  return {
    inline_keyboard: [
      ...(choices.length ? [choices] : []),
      [{ text: "🔙 Back", callback_data: callback("back") },
        { text: "❌ Cancel", callback_data: callback("cancel") }],
    ],
  };
}

function chunks<T>(values: T[], size: number): T[][] {
  const result: T[][] = [];
  for (let index = 0; index < values.length; index += size) {
    result.push(values.slice(index, index + size));
  }
  return result;
}

function reviewText(wizard: Wizard, pricing: JsonRecord): string {
  const draft = wizard.draft;
  const cpc = Number(draft.cpc_usd);
  const fee = Number(pricing.surf_ad_platform_charge_usd);
  const geography = Array.isArray(draft.countries) && draft.countries.length
    ? Number(pricing.surf_ad_geography_surcharge_usd)
    : 0;
  const vpn = draft.vpn_exclusion_requested === true
    ? Number(pricing.surf_ad_vpn_exclusion_surcharge_usd)
    : 0;
  const budget = Number(draft.budget_usd);
  const costPerCompletion = cpc + geography + vpn;
  const limit = draft.max_completions == null
    ? Math.floor(budget / costPerCompletion)
    : Math.min(Number(draft.max_completions), Math.floor(budget / costPerCompletion));
  return "<b>🔎 Surf Ad campaign review</b>\n\n" +
    `<b>Title:</b> ${escapeHtml(draft.title)}\n` +
    `<b>Description:</b> ${escapeHtml(draft.description || "—")}\n` +
    `<b>Website:</b> ${escapeHtml(draft.destination_url)}\n` +
    `<b>View mode:</b> ${draft.viewing_mode === "iframe" ? "Iframe" : "New Tab"}\n` +
    `<b>Reward CPC:</b> $${amount(cpc)} USD\n` +
    `<b>Platform charge:</b> $${amount(fee)} per completion\n` +
    `<b>Geography surcharge:</b> $${amount(geography)} per completion\n` +
    `<b>Estimated advertiser cost per completion:</b> $${amount(costPerCompletion)} USD\n` +
    `<b>Geography:</b> ${Array.isArray(draft.countries) && draft.countries.length ? escapeHtml(draft.countries.join(", ")) : "Worldwide"}\n` +
    `<b>VPN/Proxy exclusion:</b> ${draft.vpn_exclusion_requested ? "Enabled" : "Not applied"}\n` +
    `<b>VPN/Proxy surcharge:</b> $${amount(vpn)} USD per completion\n` +
    `<b>Completion limit:</b> ${draft.max_completions ?? "Budget-limited"}\n` +
    `<b>Viewing duration:</b> ${draft.viewing_duration_seconds ? `${draft.viewing_duration_seconds} seconds` : "No minimum"}\n` +
    `<b>End date:</b> ${draft.ends_at ? escapeHtml(String(draft.ends_at).slice(0, 10)) : "No end date"}\n` +
    `<b>Estimated funded capacity:</b> ${Number.isFinite(limit) ? limit : 0} completions\n` +
    `<b>Estimated total budget:</b> $${amount(budget, 8)} USD\n\n` +
    "<i>Funds are reserved only after administrator approval. Pending campaigns are not shown to earners.</i>";
}

async function sendWizard(
  chatId: number,
  wizard: Wizard,
  identity: Identity,
): Promise<void> {
  const pricing = await loadPricing(identity.admin);
  const text = wizard.step === "review"
    ? reviewText(wizard, pricing)
    : stepText(wizard, pricing);
  const sent = await sendTelegramMessage(chatId, text, {
    replyMarkup: stepKeyboard(wizard, pricing),
  });
  if (!sent) throw new Error("Unable to send the Surf Ad setup prompt.");
}

async function beginWizard(telegramId: number, chatId: number): Promise<void> {
  const linked = await advertiserIdentity(telegramId);
  if (!linked) {
    await sendTelegramMessage(chatId, "🔗 <b>Link an advertiser account</b>\n\n<i>Connect your Telegram identity to an active FaucetX advertiser account before creating Surf Ads.</i>");
    return;
  }
  const pricing = await loadPricing(linked.admin);
  if (pricing.surf_ad_enabled !== true) {
    await sendTelegramMessage(chatId, "Surf Ad campaign creation is temporarily disabled.");
    return;
  }
  const result = await rpc(linked, "start_telegram_surf_ad_wizard", {
    p_profile_id: linked.profileId,
    p_telegram_user_id: telegramId,
  });
  if (typeof result.wizard_id !== "string") throw new Error("Surf Ad wizard did not start.");
  await sendWizard(chatId, {
    id: result.wizard_id,
    profile_id: linked.profileId,
    telegram_user_id: telegramId,
    step: "title",
    draft: {},
    version: 0,
    expires_at: "",
  }, linked);
}

function decimal(value: string, places: number): number | null {
  const pattern = new RegExp(`^\\d+(?:\\.\\d{1,${places}})?$`);
  if (!pattern.test(value.trim())) return null;
  const parsed = Number(value.trim());
  return Number.isFinite(parsed) && parsed > 0 ? parsed : null;
}

function parseCountries(value: string): string[] | null {
  const countries = value.split(",").map((part) => part.trim().toUpperCase());
  if (!countries.length || countries.length > 250 ||
      countries.some((country) => !/^[A-Z]{2}$/.test(country))) return null;
  return [...new Set(countries)];
}

async function handleWizardText(
  message: SurfMessage,
  linked: Identity,
  wizard: Wizard,
): Promise<boolean> {
  const text = (message.text ?? message.caption ?? "").trim();
  if (!text || NAVIGATION.has(text)) return false;
  if (text === "🔙 Back") {
    const updated = await saveWizard(
      linked, message.from!.id, wizard, previousStep(wizard.step), wizard.draft,
    );
    await sendWizard(message.chat.id, updated, linked);
    return true;
  }
  if (text === "❌ Cancel" || text === "/cancel") {
    await rpc(linked, "cancel_telegram_surf_ad_wizard", {
      p_profile_id: linked.profileId,
      p_telegram_user_id: message.from!.id,
      p_wizard_id: wizard.id,
    });
    await sendTelegramMessage(message.chat.id, "Surf Ad draft cancelled. No campaign or funds were changed.");
    return true;
  }

  const pricing = await loadPricing(linked.admin);
  const draft = { ...wizard.draft };
  let step = nextStep(wizard.step);
  if (wizard.step === "title") {
    if (text.length < 3 || text.length > 80) {
      await sendTelegramMessage(message.chat.id, "Enter a campaign title between 3 and 80 characters.");
      return true;
    }
    draft.title = text;
  } else if (wizard.step === "description") {
    if (text.length > 1000) {
      await sendTelegramMessage(message.chat.id, "Description must be at most 1,000 characters.");
      return true;
    }
    draft.description = text;
  } else if (wizard.step === "destination_url") {
    try {
      draft.destination_url = await normalizeSurfAdDestination(text);
    } catch (error) {
      await sendTelegramMessage(message.chat.id, error instanceof Error ? error.message : "Website URL is not allowed.");
      return true;
    }
  } else if (wizard.step === "cpc_usd") {
    const parsed = decimal(text, 5);
    if (parsed === null || parsed < Number(pricing.surf_ad_minimum_cpc_usd) ||
        parsed <= Number(pricing.surf_ad_platform_charge_usd)) {
      await sendTelegramMessage(message.chat.id, `Enter a CPC at or above $${amount(pricing.surf_ad_minimum_cpc_usd)} USD and above the platform charge.`);
      return true;
    }
    draft.cpc_usd = parsed;
  } else if (wizard.step === "budget_usd") {
    const parsed = parseSurfAdBudget(text, pricing.surf_ad_minimum_budget_usd);
    if (parsed === null) {
      await sendTelegramMessage(message.chat.id, `Enter a positive budget with up to 8 decimal places, at least $${formatSurfAdBudgetMinimum(pricing.surf_ad_minimum_budget_usd)} USD.`);
      return true;
    }
    draft.budget_usd = parsed;
  } else if (wizard.step === "countries") {
    const countries = parseCountries(text);
    if (!countries) {
      await sendTelegramMessage(message.chat.id, "Enter comma-separated 2-letter ISO country codes, for example US,GB.");
      return true;
    }
    draft.countries = countries;
  } else if (wizard.step === "completion_limit") {
    if (!/^[1-9]\d{0,8}$/.test(text)) {
      await sendTelegramMessage(message.chat.id, "Enter a positive whole-number completion limit.");
      return true;
    }
    draft.max_completions = Number(text);
  } else if (wizard.step === "end_date") {
    if (!/^\d{4}-\d{2}-\d{2}$/.test(text)) {
      await sendTelegramMessage(message.chat.id, "Enter a date as YYYY-MM-DD.");
      return true;
    }
    const date = new Date(`${text}T23:59:59.000Z`);
    if (!Number.isFinite(date.getTime()) || date.toISOString().slice(0, 10) !== text ||
        date.getTime() <= Date.now()) {
      await sendTelegramMessage(message.chat.id, "Enter a valid future date.");
      return true;
    }
    draft.ends_at = date.toISOString();
  } else {
    return false;
  }
  if (step === "vpn_exclusion") draft.vpn_exclusion_requested = false;
  const updated = await saveWizard(linked, message.from!.id, wizard, step, draft);
  await sendWizard(message.chat.id, updated, linked);
  return true;
}

async function handleActionPromptText(
  message: SurfMessage,
  linked: Identity,
): Promise<boolean> {
  const { data, error } = await linked.admin.from("telegram_surf_ad_action_prompts")
    .select("id,action,task_id")
    .eq("profile_id", linked.profileId)
    .eq("telegram_user_id", message.from!.id)
    .eq("status", "pending")
    .gt("expires_at", new Date().toISOString())
    .order("created_at", { ascending: false }).limit(1).maybeSingle();
  if (error) throw new Error("Unable to load the pending Surf Ad action.");
  if (!data) return false;
  const input = (message.text ?? "").trim();
  if (input === "/cancel") {
    await linked.admin.from("telegram_surf_ad_action_prompts")
      .update({ status: "cancelled" }).eq("id", data.id);
    await sendTelegramMessage(message.chat.id, "Surf Ad action cancelled. No changes were made.");
    return true;
  }
  let value = input;
  if (data.action === "edit_url") {
    try {
      value = await normalizeSurfAdDestination(input);
    } catch (error) {
      await sendTelegramMessage(message.chat.id, error instanceof Error ? error.message : "Website URL is not allowed.");
      return true;
    }
  }
  if (data.action === "fund" && decimal(input, 8) === null) {
    await sendTelegramMessage(message.chat.id, "Enter a positive funding amount in USD with up to eight decimal places, or /cancel.");
    return true;
  }
  if (data.action === "edit_title" && (input.length < 3 || input.length > 80)) {
    await sendTelegramMessage(message.chat.id, "Enter a title between 3 and 80 characters, or /cancel.");
    return true;
  }
  if (data.action === "edit_description" && input.length > 1000) {
    await sendTelegramMessage(message.chat.id, "Description must be at most 1,000 characters, or /cancel.");
    return true;
  }
  if (data.action === "edit_duration" && !/^(?:0|[1-9]\d{0,4})$/.test(input)) {
    await sendTelegramMessage(message.chat.id, "Enter an allowed whole-number duration in seconds, or /cancel.");
    return true;
  }
  const result = await rpc(linked, "complete_telegram_surf_ad_action_prompt", {
    p_profile_id: linked.profileId,
    p_telegram_user_id: message.from!.id,
    p_request_id: data.id,
    p_value: value,
    p_message_id: message.message_id ?? 0,
  });
  const messageText = data.action === "fund"
    ? "✅ Campaign funding transferred from Advertising Balance."
    : "✅ Campaign setting updated.";
  await sendTelegramMessage(message.chat.id, messageText);
  await showMyAds(message.chat.id, message.from!.id, data.task_id as string);
  return result.success === true;
}

export async function handleTelegramSurfAdMessage(message: SurfMessage): Promise<boolean> {
  if (
    message.chat.type !== "private" ||
    message.from?.id !== message.chat.id ||
    (message.text ?? "").startsWith("/")
  ) {
    if (message.chat.type !== "private" || message.from?.id !== message.chat.id) return false;
  }
  const text = (message.text ?? "").trim();
  try {
    if (text === "💻 New Surf Ad") {
      await beginWizard(message.from!.id, message.chat.id);
      return true;
    }
    if (text === "🖥️ My Surf Ads") {
      await showMyAds(message.chat.id, message.from!.id);
      return true;
    }
    if (text === "🌐 Surf Websites") {
      await startSurfBrowse(message.from!.id, message.chat.id);
      return true;
    }
    if (text === "🛠 Surf Ads Admin" || text === "/surfadsadmin") {
      await showAdminMenu(message.from!.id, message.chat.id);
      return true;
    }
    const linked = await identityFor(message.from!.id);
    if (!linked) return false;
    const wizard = await loadWizard(linked, message.from!.id);
    if (wizard && await handleWizardText(message, linked, wizard)) return true;
    if (await handleActionPromptText(message, linked)) return true;
    return await adminPromptText(message, linked);
  } catch (error) {
    logger.error({ err: error }, "Telegram Surf Ad message action failed");
    await sendTelegramMessage(message.chat.id, surfAdUserError(error));
    return true;
  }
}

async function sendWizardCallback(
  callback: SurfCallback,
  wizard: Wizard,
  draft: JsonRecord,
  step: string,
): Promise<void> {
  const linked = await identityFor(callback.from.id);
  if (!linked) {
    await sendTelegramMessage(callback.message!.chat.id, "Link your Telegram account before continuing the Surf Ad wizard.");
    return;
  }
  const updated = await saveWizard(linked, callback.from.id, wizard, step, draft);
  await sendWizard(callback.message!.chat.id, updated, linked);
}

async function fetchWizard(
  linked: Identity,
  telegramId: number,
  wizardId: string,
): Promise<Wizard | null> {
  const { data, error } = await linked.admin.from("telegram_surf_ad_wizards")
    .select("id,profile_id,telegram_user_id,step,draft,version,expires_at")
    .eq("id", wizardId).eq("profile_id", linked.profileId)
    .eq("telegram_user_id", telegramId).eq("status", "collecting")
    .gt("expires_at", new Date().toISOString()).maybeSingle();
  if (error) throw new Error("Unable to load Surf Ad wizard.");
  return data ? { ...data, draft: record(data.draft) } as Wizard : null;
}

async function wizardCallback(callback: SurfCallback, parts: string[]): Promise<void> {
  const wizardId = parts[1] ?? "";
  const version = Number(parts[2]);
  const action = parts[3] ?? "";
  const linked = await identityFor(callback.from.id);
  if (!linked || !callback.message) return;
  const wizard = await fetchWizard(linked, callback.from.id, wizardId);
  if (!wizard || wizard.version !== version) {
    await sendTelegramMessage(callback.message.chat.id, "This Surf Ad setup button has expired. Continue from the latest prompt.");
    return;
  }
  const draft = { ...wizard.draft };
  if (action === "back") {
    const updated = await saveWizard(linked, callback.from.id, wizard, previousStep(wizard.step), draft);
    await sendWizard(callback.message.chat.id, updated, linked);
    return;
  }
  if (action === "cancel") {
    await rpc(linked, "cancel_telegram_surf_ad_wizard", {
      p_profile_id: linked.profileId,
      p_telegram_user_id: callback.from.id,
      p_wizard_id: wizard.id,
    });
    await sendTelegramMessage(callback.message.chat.id, "Surf Ad draft cancelled. No campaign or funds were changed.");
    return;
  }
  if (action === "submit" && wizard.step === "review") {
    if (draft.viewing_mode === "iframe" && !draft.destination_url) {
      throw new Error("The saved campaign URL is unavailable.");
    }
    const result = await rpc(linked, "submit_telegram_surf_ad_wizard", {
      p_profile_id: linked.profileId,
      p_telegram_user_id: callback.from.id,
      p_wizard_id: wizard.id,
    });
    if (result.success !== true) {
      await sendTelegramMessage(callback.message.chat.id, "Campaign submission failed. Check your budget and current Surf Ad settings.");
      return;
    }
    await sendTelegramMessage(
      callback.message.chat.id,
      `<b>✅ Surf Ad submitted for review</b>\n\n<b>Campaign status:</b> Pending approval\n<b>Budget:</b> $${amount(result.budget_usd, 8)} USD\n\n<i>Your campaign is hidden from earners until an administrator approves it. The Advertising Balance is reserved only after approval.</i>`,
    );
    return;
  }
  if (action === "skip") {
    if (wizard.step === "description") draft.description = "";
    else if (wizard.step === "countries") draft.countries = [];
    else if (wizard.step === "completion_limit") draft.max_completions = null;
    else if (wizard.step === "end_date") draft.ends_at = null;
    else return;
    const step = wizard.step === "countries" ? "vpn_exclusion" : nextStep(wizard.step);
    if (step === "vpn_exclusion") draft.vpn_exclusion_requested = false;
    const updated = await saveWizard(linked, callback.from.id, wizard, step, draft);
    await sendWizard(callback.message.chat.id, updated, linked);
    return;
  }
  if (action === "worldwide") {
    draft.countries = [];
    draft.vpn_exclusion_requested = false;
    const updated = await saveWizard(
      linked, callback.from.id, wizard, geographyChoiceStep("worldwide"), draft,
    );
    await sendWizard(callback.message.chat.id, updated, linked);
    return;
  }
  if (action === "vpnnone" && wizard.step === "vpn_exclusion") {
    draft.vpn_exclusion_requested = false;
    const updated = await saveWizard(linked, callback.from.id, wizard, "completion_limit", draft);
    await sendWizard(callback.message.chat.id, updated, linked);
    return;
  }
  if (action === "vpnapply" && wizard.step === "vpn_exclusion") {
    draft.vpn_exclusion_requested = process.env["IPQS_API_KEY"] !== undefined &&
      process.env["IPQS_API_KEY"].length > 0;
    const updated = await saveWizard(linked, callback.from.id, wizard, "completion_limit", draft);
    await sendWizard(callback.message.chat.id, updated, linked);
    return;
  }
  if (action === "specific") {
    const updated = await saveWizard(
      linked, callback.from.id, wizard, geographyChoiceStep("specific"), draft,
    );
    await sendWizard(callback.message.chat.id, updated, linked);
    return;
  }
  if (action === "iframe" || action === "newtab") {
    draft.viewing_mode = action === "iframe" ? "iframe" : "new_tab";
    const updated = await saveWizard(linked, callback.from.id, wizard, nextStep(wizard.step), draft);
    await sendWizard(callback.message.chat.id, updated, linked);
    return;
  }
  const seconds = /^seconds(\d{1,5})$/.exec(action);
  if (seconds) {
    const pricing = await loadPricing(linked.admin);
    const duration = Number(seconds[1]);
    const presets = Array.isArray(pricing.surf_ad_view_time_presets)
      ? pricing.surf_ad_view_time_presets.map(Number)
      : [];
    if (duration > 0 && (!presets.includes(duration) ||
        duration > Number(pricing.surf_ad_max_view_seconds) ||
        pricing.surf_ad_viewing_time_required !== true)) {
      throw new Error("This Surf Ad viewing duration is not currently allowed.");
    }
    if (duration === 0 && pricing.surf_ad_viewing_time_required === true) {
      throw new Error("A minimum viewing time is required by current settings.");
    }
    draft.viewing_duration_seconds = duration;
    const updated = await saveWizard(linked, callback.from.id, wizard, "end_date", draft);
    await sendWizard(callback.message.chat.id, updated, linked);
    return;
  }
}

async function countryForUser(
  linked: Identity,
): Promise<string | null> {
  const { data: profile, error: profileError } = await linked.admin
    .from("profiles")
    .select("verified_country_code,verified_country_source,verified_country_at")
    .eq("id", linked.profileId)
    .maybeSingle();
  if (profileError) throw new Error("Unable to load verified geography.");
  if (typeof profile?.verified_country_code === "string" &&
      /^[A-Z]{2}$/.test(profile.verified_country_code) &&
      (profile.verified_country_source === "vercel_ip_country" ||
       profile.verified_country_source === "server_task_session") &&
      typeof profile.verified_country_at === "string") {
    return profile.verified_country_code;
  }
  const since = new Date(Date.now() - 24 * 60 * 60 * 1000).toISOString();
  const { data, error } = await linked.admin.from("task_sessions")
    .select("country_code,verification_data,updated_at")
    .eq("user_id", linked.profileId).gte("updated_at", since)
    .contains("verification_data", { targeting_context_source: "server_task_start" })
    .order("updated_at", { ascending: false }).limit(100);
  if (error) throw new Error("Unable to load recent verified geography.");
  const country = (data ?? []).find((row) =>
    typeof row.country_code === "string" && /^[A-Z]{2}$/.test(row.country_code),
  )?.country_code;
  if (typeof country !== "string") return null;
  const { data: persisted, error: persistError } = await linked.admin.rpc(
    "persist_server_verified_country",
    {
      p_profile_id: linked.profileId,
      p_country_code: country,
      p_source: "server_task_session",
    },
  );
  if (persistError) throw new Error("Unable to persist verified geography.");
  return typeof record(persisted).country_code === "string"
    ? String(record(persisted).country_code)
    : country;
}

function parseSurfTask(value: unknown): SurfTask | null {
  const row = record(value);
  if (
    typeof row.session_id !== "string" || !UUID.test(row.session_id) ||
    typeof row.public_campaign_id !== "string" || !/^\d{9}$/.test(row.public_campaign_id) ||
    typeof row.title !== "string" ||
    (row.description !== null && typeof row.description !== "string") ||
    typeof row.reward_fcx !== "number" || !Number.isFinite(row.reward_fcx) ||
    (row.viewing_mode !== "iframe" && row.viewing_mode !== "new_tab") ||
    typeof row.viewing_duration_seconds !== "number" ||
    typeof row.token_expires_at !== "string"
  ) return null;
  return row as unknown as SurfTask;
}

async function sendSurfTaskCard(chatId: number, task: SurfTask, token: string): Promise<boolean> {
  return sendTelegramMessage(
    chatId,
    `<b>🌐 ${escapeHtml(task.title)}</b>\n\n` +
      `${escapeHtml(task.description || "Visit the website and return to Telegram when you finish viewing.")}\n\n` +
      `<b>💰 Reward:</b> ${task.reward_fcx.toFixed(4)} FCX\n` +
      `<b>⏱ Viewing time:</b> ${task.viewing_duration_seconds} seconds\n` +
      `<b>🪟 Viewing mode:</b> ${task.viewing_mode === "iframe" ? "Iframe" : "New Tab"}`,
    {
      replyMarkup: surfAdTaskKeyboard(
        task.session_id,
        task.public_campaign_id,
        task.viewing_mode,
        surfAdViewerUrl(SURF_AD_APP_URL, task.public_campaign_id, task.viewing_mode, token),
      ),
    },
  );
}

async function sendNextSurfTask(
  linked: Identity,
  telegramId: number,
  chatId: number,
): Promise<boolean> {
  const token = randomBytes(32).toString("hex");
  const tokenHash = createHash("sha256").update(token).digest("hex");
  let result: JsonRecord;
  try {
    result = await rpc(linked, "telegram_surf_ad_next", {
      p_profile_id: linked.profileId,
      p_telegram_user_id: telegramId,
      p_country_code: await countryForUser(linked),
      p_token_hash: tokenHash,
    });
  } catch (error) {
    const message = error instanceof Error ? error.message : "";
    if (!message.includes("Complete, skip, or wait for the current Surf Ad visit")) throw error;
    const resumed = await rpc(linked, "resume_telegram_surf_ad_browse", {
      p_profile_id: linked.profileId,
      p_telegram_user_id: telegramId,
      p_token_hash: tokenHash,
    });
    if (resumed.has_current === true && resumed.active === false) {
      const task = parseSurfTask(resumed);
      return task ? sendSurfTaskCard(chatId, task, token) : false;
    }
    if (resumed.has_current === true) return false;
    result = await rpc(linked, "telegram_surf_ad_next", {
      p_profile_id: linked.profileId,
      p_telegram_user_id: telegramId,
      p_country_code: await countryForUser(linked),
      p_token_hash: tokenHash,
    });
  }
  const task = parseSurfTask(result);
  if (result.success !== true || !task) {
    if (result.reason === "country_verification_required") {
      return sendTelegramMessage(
        chatId,
        "🌍 <b>Country verification required</b>\n\n" +
          "Some Surf Ads are targeted to specific countries. Your country could not be verified yet, " +
          "so those campaigns remain hidden. Open the secure verification page to verify your current connection " +
          "and reuse it for later Surf Ad requests.",
        {
          replyMarkup: {
            inline_keyboard: [[{
              text: "🌍 Verify My Country",
              web_app: { url: `${SURF_AD_APP_URL}/?view=surf-country-verification` },
            }]],
          },
        },
      );
    }
    return sendTelegramMessage(
      chatId,
      result.reason === "disabled"
        ? "🌐 Surf Websites is temporarily unavailable."
        : "🌐 No eligible Surf Ads are available right now. Please try again later.",
    );
  }
  return sendSurfTaskCard(chatId, task, token);
}

async function startSurfBrowse(telegramId: number, chatId: number): Promise<void> {
  const linked = await identityFor(telegramId);
  if (!linked) {
    await sendTelegramMessage(chatId, "Link your FaucetX Telegram account before browsing Surf Ads.");
    return;
  }
  const token = randomBytes(32).toString("hex");
  const result = await rpc(linked, "resume_telegram_surf_ad_browse", {
    p_profile_id: linked.profileId,
    p_telegram_user_id: telegramId,
    p_token_hash: createHash("sha256").update(token).digest("hex"),
  });
  if (result.has_current === true && result.active === true) {
    await sendTelegramMessage(chatId, "Your Surf Website visit is already active. Return to its viewer to continue; completion will be handled automatically.");
    return;
  }
  if (result.has_current === true) {
    const task = parseSurfTask(result);
    if (!task) throw new Error("The active Surf Ad visit could not be resumed.");
    await sendSurfTaskCard(chatId, task, token);
    return;
  }
  await sendNextSurfTask(linked, telegramId, chatId);
}

async function surfEarningCallback(callback: SurfCallback, parts: string[]): Promise<void> {
  const action = parts[1] ?? "";
  const sessionId = parts[2] ?? "";
  if (!UUID.test(sessionId) || !callback.message) return;
  const linked = await identityFor(callback.from.id);
  if (!linked) {
    await sendTelegramMessage(callback.message.chat.id, "Link your FaucetX account before continuing.");
    return;
  }
  if (action === "skip") {
    const result = await rpc(linked, "skip_telegram_surf_ad_visit", {
      p_profile_id: linked.profileId,
      p_telegram_user_id: callback.from.id,
      p_session_id: sessionId,
    });
    if (result.duplicate === true) return;
    await sendNextSurfTask(linked, callback.from.id, callback.message.chat.id);
    return;
  }
  if (action === "report") {
    await sendTelegramMessage(callback.message.chat.id, "Choose a reason for reporting this Surf Ad:", {
      replyMarkup: { inline_keyboard: [
        [{ text: "🚫 Broken Website", callback_data: `sfr:${sessionId}:broken` }],
        [{ text: "⚠️ Misleading Content", callback_data: `sfr:${sessionId}:misleading` }],
        [{ text: "🦠 Suspicious or Malicious Website", callback_data: `sfr:${sessionId}:malicious` }],
        [{ text: "🔞 Inappropriate Content", callback_data: `sfr:${sessionId}:inappropriate` }],
        [{ text: "📝 Other", callback_data: `sfr:${sessionId}:other` }],
      ] },
    });
  }
}

async function submitSurfAdReport(callback: SurfCallback, parts: string[]): Promise<void> {
  if (!callback.message) return;
  const sessionId = parts[1] ?? "";
  const reasonCodes: Record<string, string> = {
    broken: "broken_website",
    misleading: "misleading_content",
    malicious: "suspicious_or_malicious",
    inappropriate: "inappropriate_content",
    other: "other",
  };
  const reason = reasonCodes[parts[2] ?? ""] ?? "";
  if (!UUID.test(sessionId)) return;
  const linked = await identityFor(callback.from.id);
  if (!linked) return;
  const result = await rpc(linked, "report_telegram_surf_ad_visit", {
    p_profile_id: linked.profileId,
    p_telegram_user_id: callback.from.id,
    p_session_id: sessionId,
    p_reason: reason,
    p_description: null,
  });
  if (result.success !== true) return;
  await sendTelegramMessage(callback.message.chat.id, "🚩 Report received. Thank you for helping keep Surf Websites safe.");
  await sendNextSurfTask(linked, callback.from.id, callback.message.chat.id);
}

async function showSurfAdReports(telegramId: number, chatId: number): Promise<void> {
  const linked = await identityFor(telegramId);
  if (!linked) return;
  const reports = await rpcArray(linked, "get_telegram_surf_ad_reports", {
    p_telegram_user_id: telegramId,
  });
  if (!reports.length) {
    await sendTelegramMessage(chatId, "No Surf Ad reports are awaiting review.");
    return;
  }
  for (const item of reports) {
    const report = record(item);
    const reportId = typeof report.report_id === "string" ? report.report_id : "";
    await sendTelegramMessage(
      chatId,
      `<b>🚩 Surf Ad report</b>\n\n` +
        `<b>Campaign:</b> ${escapeHtml(report.public_campaign_id)}\n` +
        `<b>Reason:</b> ${escapeHtml(report.reason)}\n` +
        `<b>Description:</b> ${escapeHtml(report.description || "—")}\n` +
        `<b>Status:</b> ${escapeHtml(report.status)}\n` +
        `<b>Reported:</b> ${escapeHtml(report.created_at)}`,
      UUID.test(reportId) ? {
        replyMarkup: { inline_keyboard: [[
          { text: "Review", callback_data: `sfa:rstatus:${reportId}:reviewing` },
          { text: "Dismiss", callback_data: `sfa:rstatus:${reportId}:dismissed` },
        ]] },
      } : undefined,
    );
  }
}

export async function notifySurfAdCompletion(
  profileId: string,
  telegramId: number,
  visitSessionId: string,
  rewardFcx: number,
): Promise<void> {
  const linked = await identityFor(telegramId);
  if (!linked || linked.profileId !== profileId) return;
  try {
    const notification = await completionNotificationState(linked, visitSessionId);
    if (!notification) {
      logger.error(
        { profile_id: profileId, telegram_id: telegramId, visit_session_id: visitSessionId },
        "Surf Ad completion notification record is missing",
      );
      return;
    }

    if (notification.success_claimed_at === null) {
      const claimed = await notificationClaim(linked, visitSessionId, "success");
      if (!claimed) {
        logger.warn(
          { profile_id: profileId, telegram_id: telegramId, visit_session_id: visitSessionId },
          "Surf Ad success notification could not be claimed",
        );
        return;
      }
      let sent = false;
      try {
        sent = await sendTelegramMessage(telegramId, surfTaskSuccessText(rewardFcx));
      } catch (error) {
        await releaseNotificationClaim(linked, visitSessionId, "success");
        throw error;
      }
      if (!sent) {
        await releaseNotificationClaim(linked, visitSessionId, "success");
        logger.error(
          { profile_id: profileId, telegram_id: telegramId, visit_session_id: visitSessionId },
          "Telegram rejected the Surf Task Successful message; success claim released for retry",
        );
        return;
      }
    }

    if (notification.next_task_claimed_at !== null) return;
    const nextClaimed = await notificationClaim(linked, visitSessionId, "next_task");
    if (!nextClaimed) return;
    let nextSent = false;
    try {
      nextSent = await sendNextSurfTask(linked, telegramId, telegramId);
    } catch (error) {
      await releaseNotificationClaim(linked, visitSessionId, "next_task");
      throw error;
    }
    if (!nextSent) {
      await releaseNotificationClaim(linked, visitSessionId, "next_task");
      logger.error(
        { profile_id: profileId, telegram_id: telegramId, visit_session_id: visitSessionId },
        "Automatic next Surf Ad delivery failed; next-task claim released for retry",
      );
    }
  } catch (error) {
    logger.error(
      { err: error, profile_id: profileId, telegram_id: telegramId, visit_session_id: visitSessionId },
      "Surf Ad completion notification delivery failed",
    );
  }
}

async function showMyAds(
  chatId: number,
  telegramId: number,
  onlyTaskId?: string,
): Promise<void> {
  const linked = await advertiserIdentity(telegramId);
  if (!linked) {
    await sendTelegramMessage(chatId, "Link an active advertiser account to manage Surf Ads.");
    return;
  }
  const rows = await rpcArray(linked, "list_telegram_surf_ads", {
    p_profile_id: linked.profileId,
    p_telegram_user_id: telegramId,
  });
  const selected = rows.map(record).filter((row) =>
    !onlyTaskId || row.task_id === onlyTaskId,
  );
  if (!selected.length) {
    await sendTelegramMessage(
      chatId,
      "<b>🖥️ My Surf Ads</b>\n\n<i>Your Surf Ad campaigns and their statuses will appear here after submission.</i>",
      { replyMarkup: { inline_keyboard: [[{ text: "💻 New Surf Ad", callback_data: "sfa:new" }]] } },
    );
    return;
  }
  for (const campaign of selected) {
    const taskId = String(campaign.task_id);
    const campaignId = String(campaign.campaign_id);
    const status = String(campaign.status);
    let publicCampaignId = "";
    try {
      publicCampaignId = await publicCampaignIdForReference(linked, taskId, campaignId) ?? "";
    } catch (error) {
      logger.error(
        { err: error, task_id: taskId, campaign_id: campaignId, status },
        "Unable to load public campaign ID for My Surf Ads",
      );
    }
    const actions: Array<Array<Record<string, unknown>>> = [];
    if (status === "approved") {
      actions.push([{ text: "⏸ Pause", callback_data: `sfa:${taskId}:pause` }]);
    } else if (status === "paused") {
      actions.push([{ text: "▶️ Resume", callback_data: `sfa:${taskId}:resume` }]);
    }
    if (status === "approved" || status === "paused") {
      actions.push([
        { text: "✏️ Edit", callback_data: `sfa:${taskId}:edit` },
        { text: "💰 Fund", callback_data: `sfa:${taskId}:fund` },
      ]);
    }
    if (status === "pending_approval" && publicCampaignId) {
      actions.push([{
        text: "❌ Cancel Pending Submission",
        callback_data: assertTelegramCallbackDataSize(
          `sfa:p:${publicCampaignId}`,
          `cancel pending ${publicCampaignId}`,
        ),
      }]);
    } else if (status !== "deleted" && publicCampaignId) {
      actions.push([{
        text: "🗑 Delete",
        callback_data: assertTelegramCallbackDataSize(
          surfAdDeleteCallback(publicCampaignId),
          `delete ${publicCampaignId}`,
        ),
      }]);
    }
    try {
      const sent = await sendTelegramMessage(
        chatId,
        `<b>${escapeHtml(campaign.title)}</b>\n\n` +
          `<b>Status:</b> ${escapeHtml(statusLabel(status))}\n` +
          `<b>Mode:</b> ${campaign.viewing_mode === "iframe" ? "Iframe" : "New Tab"}\n` +
          `<b>Completions:</b> ${escapeHtml(campaign.completed_count)}${campaign.max_completions ? ` / ${escapeHtml(campaign.max_completions)}` : ""}\n` +
          `<b>Remaining budget:</b> $${amount(campaign.remaining_budget_usd, 4)} USD\n` +
          `<b>Viewing time:</b> ${Number(campaign.viewing_duration_seconds) ? `${campaign.viewing_duration_seconds} seconds` : "No minimum"}\n` +
          (campaign.rejection_reason ? `\n<b>Review note:</b> ${escapeHtml(campaign.rejection_reason)}` : ""),
        { replyMarkup: { inline_keyboard: actions } },
      );
      if (!sent) {
        logger.error(
          {
            chat_id: chatId,
            telegram_id: telegramId,
            task_id: taskId,
            campaign_id: campaignId,
            public_campaign_id: publicCampaignId,
            status,
          },
          "Telegram rejected a My Surf Ads campaign card",
        );
      }
    } catch (error) {
      logger.error(
        {
          err: error,
          chat_id: chatId,
          telegram_id: telegramId,
          task_id: taskId,
          campaign_id: campaignId,
          public_campaign_id: publicCampaignId,
          status,
        },
        "Unable to send a My Surf Ads campaign card",
      );
    }
  }
}

function statusLabel(status: string): string {
  const labels: Record<string, string> = {
    pending_approval: "Pending approval",
    approved: "Approved",
    active: "Approved",
    paused: "Paused",
    rejected: "Rejected",
    completed: "Completed",
    expired: "Expired",
    deleted: "Deleted",
  };
  return labels[status] ?? status;
}

async function showAdminMenu(telegramId: number, chatId: number): Promise<void> {
  const linked = await identityFor(telegramId);
  if (!linked) return;
  const settings = await rpc(linked, "get_telegram_surf_ad_admin_settings", {
    p_telegram_user_id: telegramId,
  });
  const vpnAvailable = settings.vpn_detection_provider === "ipqs" &&
    Boolean(process.env["IPQS_API_KEY"]);
  await sendTelegramMessage(
    chatId,
    "<b>🛠 Surf Ad administration</b>\n\nCampaign creation, review, management, and Surf settings are handled here in Telegram.\n\n" +
      `<b>Campaign availability:</b> ${settings.enabled ? "Enabled" : "Disabled"}\n` +
      "<b>Approval:</b> Required for every new campaign\n" +
      `<b>VPN detection:</b> ${escapeHtml(settings.vpn_detection_provider)} — ` +
      (vpnAvailable ? "exclusion available" : "exclusion unavailable"),
    {
      replyMarkup: {
        inline_keyboard: [
          [{ text: "📥 Pending review", callback_data: "sfa:admin:queue" }],
          [{ text: "🔎 Discovery diagnostics", callback_data: "sfa:admin:diagnostics" }],
          [{ text: "🚩 Surf Ad reports", callback_data: "sfa:admin:reports" }],
          [{ text: "⚙️ Surf settings", callback_data: "sfa:admin:settings" }],
        ],
      },
    },
  );
}

async function showReviewQueue(telegramId: number, chatId: number): Promise<void> {
  const linked = await identityFor(telegramId);
  if (!linked) return;
  const campaigns = await rpcArray(linked, "get_telegram_surf_ad_review_queue", {
    p_telegram_user_id: telegramId,
  });
  if (!campaigns.length) {
    await sendTelegramMessage(chatId, "No Surf Ad campaigns are awaiting approval.");
    return;
  }
  for (const item of campaigns) {
    const campaign = record(item);
    const taskId = String(campaign.task_id);
    await sendTelegramMessage(
      chatId,
      `<b>📥 Surf Ad review</b>\n\n<b>${escapeHtml(campaign.title)}</b>\n` +
        `${escapeHtml(campaign.description ?? "—")}\n` +
        `<b>URL:</b> ${escapeHtml(campaign.destination_url)}\n` +
        `<b>Mode:</b> ${escapeHtml(campaign.viewing_mode)}\n` +
        `<b>CPC:</b> $${amount(campaign.advertiser_cpc_usd)} USD\n` +
        `<b>Budget:</b> $${amount(campaign.budget_usd, 4)} USD\n` +
        `<b>Countries:</b> ${escapeHtml(Array.isArray(campaign.countries) && campaign.countries.length ? campaign.countries.join(", ") : "Worldwide")}\n` +
        `<b>VPN exclusion:</b> ${campaign.vpn_exclusion_requested ? "Requested" : "Not applied"}`,
      {
        replyMarkup: {
          inline_keyboard: [[
            { text: "✅ Approve", callback_data: `sfa:admin:approve:${taskId}` },
            { text: "❌ Reject", callback_data: `sfa:admin:reject:${taskId}` },
          ]],
        },
      },
    );
  }
}

async function showSurfAdDiscoveryDiagnostics(telegramId: number, chatId: number): Promise<void> {
  const linked = await identityFor(telegramId);
  if (!linked) return;
  const countryCode = await countryForUser(linked);
  const entries = await rpcArray(linked, "get_telegram_surf_ad_discovery_diagnostics", {
    p_telegram_user_id: telegramId,
    p_country_code: countryCode,
  });
  if (!entries.length) {
    await sendTelegramMessage(chatId, "No Surf Ad discovery eligibility failures were found.");
    return;
  }
  for (const item of entries) {
    const entry = record(item);
    const publicId = typeof entry.public_campaign_id === "string" ? entry.public_campaign_id : "";
    const reasons = Array.isArray(entry.reasons) ? entry.reasons.map(String) : [];
    const recoverable = /^\d{9}$/.test(publicId) &&
      ["active", "paused"].includes(String(entry.task_status)) &&
      entry.campaign_status === "draft" && reasons.includes("missing_pricing_snapshot") &&
      reasons.includes("missing_budget_reservation");
    await sendTelegramMessage(
      chatId,
      `<b>🔎 Surf Ad discovery</b>\n\n` +
        `<b>Campaign:</b> ${escapeHtml(publicId)}\n` +
        `<b>Title:</b> ${escapeHtml(entry.title)}\n` +
        `<b>Task:</b> ${escapeHtml(entry.task_status)}\n` +
        `<b>Campaign state:</b> ${escapeHtml(entry.campaign_status)}\n` +
        `<b>Reasons:</b> ${escapeHtml(reasons.join(", ") || "none")}`,
      recoverable ? {
        replyMarkup: { inline_keyboard: [[{
          text: "Restore to pending review",
          callback_data: `sfa:admin:recover:${publicId}`,
        }]] },
      } : undefined,
    );
  }
}

async function showAdminSettings(telegramId: number, chatId: number): Promise<void> {
  const linked = await identityFor(telegramId);
  if (!linked) return;
  const settings = await rpc(linked, "get_telegram_surf_ad_admin_settings", {
    p_telegram_user_id: telegramId,
  });
  const buttons = [
    ["Enabled", "enabled", settings.enabled],
    ["Minimum CPC", "minimum_cpc_usd", settings.minimum_cpc_usd],
    ["Platform charge", "platform_charge_usd", settings.platform_charge_usd],
    ["Geography surcharge", "geography_surcharge_usd", settings.geography_surcharge_usd],
    ["Minimum budget", "minimum_budget_usd", settings.minimum_budget_usd],
    ["Viewing-time requirement", "viewing_time_required", settings.viewing_time_required],
    ["View-time presets", "view_time_presets", settings.view_time_presets],
    ["Maximum viewing time", "max_view_seconds", settings.max_view_seconds],
    ["VPN exclusion surcharge (future)", "vpn_exclusion_surcharge_usd", settings.vpn_exclusion_surcharge_usd],
  ] as const;
  await sendTelegramMessage(
    chatId,
    "<b>⚙️ Surf Ad settings</b>\n\n" +
      buttons.map(([label, , value]) => `<b>${label}:</b> ${escapeHtml(Array.isArray(value) ? value.join(", ") : value)}${label.includes("VPN") ? " (not applied)" : ""}`).join("\n") +
      `\n<b>VPN provider:</b> ${escapeHtml(settings.vpn_detection_provider)}\n` +
      `<i>VPN exclusion is ${Boolean(process.env["IPQS_API_KEY"]) ? "configured" : "unavailable until IPQS_API_KEY is configured"}.</i>`,
    {
      replyMarkup: {
        inline_keyboard: [
          ...buttons.map(([label, setting]) => [{
            text: `Set ${label}`,
            callback_data: `sfa:admin:setting:${setting}`,
          }]),
          [{ text: "🔙 Admin menu", callback_data: "sfa:admin:home" }],
        ],
      },
    },
  );
}

async function createAdminSettingPrompt(
  telegramId: number,
  chatId: number,
  setting: string,
): Promise<void> {
  const linked = await identityFor(telegramId);
  if (!linked) return;
  const result = await rpc(linked, "create_telegram_surf_ad_admin_prompt", {
    p_telegram_user_id: telegramId,
    p_setting: setting,
  });
  const requestId = String(result.request_id);
  const prompt = setting === "enabled" || setting === "viewing_time_required"
    ? "Reply `on` or `off`."
    : setting === "view_time_presets"
    ? "Send comma-separated viewing times in seconds, for example 15,30,60."
    : setting === "max_view_seconds"
    ? "Send the maximum viewing duration in whole seconds."
    : "Send a nonnegative USD amount with up to five decimal places.";
  await sendTelegramMessage(chatId, `<b>Update Surf Ad setting</b>\n\n${prompt}\n\nUse /cancel to abandon.`);
  void requestId;
}

async function adminPromptText(message: SurfMessage, linked: Identity): Promise<boolean> {
  const adminCheck = await linked.admin.rpc("get_telegram_surf_ad_admin_settings", {
    p_telegram_user_id: message.from!.id,
  });
  if (adminCheck.error) return false;
  const { data, error } = await linked.admin.from("telegram_surf_ad_admin_prompts")
    .select("id").eq("profile_id", linked.profileId)
    .eq("telegram_user_id", message.from!.id).eq("status", "pending")
    .gt("expires_at", new Date().toISOString())
    .order("created_at", { ascending: false }).limit(1).maybeSingle();
  if (error) throw new Error("Unable to load the pending Surf Ad setting.");
  if (!data) return false;
  const input = (message.text ?? "").trim();
  if (input === "/cancel") {
    await linked.admin.from("telegram_surf_ad_admin_prompts")
      .update({ status: "cancelled" }).eq("id", data.id);
    await sendTelegramMessage(message.chat.id, "Surf Ad setting update cancelled.");
    return true;
  }
  const result = await rpc(linked, "complete_telegram_surf_ad_admin_prompt", {
    p_telegram_user_id: message.from!.id,
    p_request_id: data.id,
    p_value: input,
  });
  await sendTelegramMessage(message.chat.id, "<b>✅ Surf Ad setting saved</b>\n\n" +
    `VPN detection remains ${escapeHtml(result.vpn_detection_provider)}; no VPN exclusion is active.`);
  await showAdminSettings(message.from!.id, message.chat.id);
  return true;
}

async function advertiserCallback(callback: SurfCallback, parts: string[]): Promise<void> {
  const compactAction = parts[1] ?? "";
  const compactPublicCampaignId = parts[2] ?? "";
  if (["d", "p", "c", "k"].includes(compactAction)) {
    if (!callback.message || !/^\d{9}$/.test(compactPublicCampaignId)) return;
    const linked = await advertiserIdentity(callback.from.id);
    if (!linked) {
      await sendTelegramMessage(callback.message.chat.id, "Link an active advertiser account before managing Surf Ads.");
      return;
    }
    const reference = await campaignReferenceForAdvertiser(linked, compactPublicCampaignId);
    if (!reference) {
      await sendTelegramMessage(callback.message.chat.id, "This Surf Ad is no longer available to manage.");
      return;
    }
    if (compactAction === "k") {
      await sendTelegramMessage(callback.message.chat.id, "Campaign kept; no changes were made.");
      return;
    }
    if (compactAction === "c") {
      const compactConfirmationAction = parts[3] ?? "";
      const confirmationToken = parts[4] ?? "";
      if (!["d", "c"].includes(compactConfirmationAction) || !UUID.test(confirmationToken)) return;
      const manageAction = compactConfirmationAction === "d" ? "delete" : "cancel_pending";
      const result = await rpc(linked, "manage_telegram_surf_ad", {
        p_profile_id: linked.profileId,
        p_telegram_user_id: callback.from.id,
        p_task_id: reference.taskId,
        p_action: manageAction,
        p_amount_usd: null,
        p_value: null,
        p_idempotency_key: null,
        p_confirmation_campaign_id: reference.campaignId,
        p_confirmation_token: confirmationToken,
      });
      const confirmation = manageAction === "delete"
        ? `✅ Campaign deleted. Refunded $${amount(result.refunded_usd, 4)} USD to Advertising Balance.`
        : "✅ Pending Surf Ad submission cancelled.";
      await sendTelegramMessage(callback.message.chat.id, confirmation);
      await showMyAds(callback.message.chat.id, callback.from.id, reference.taskId);
      return;
    }

    const action = compactAction === "d" ? "delete" : "cancel_pending";
    const result = await rpc(linked, "create_telegram_surf_ad_deletion_confirmation", {
      p_profile_id: linked.profileId,
      p_telegram_user_id: callback.from.id,
      p_task_id: reference.taskId,
      p_campaign_id: reference.campaignId,
      p_action: action,
    });
    if (result.success !== true || typeof result.token !== "string") {
      throw new Error("Surf Ad deletion confirmation could not be created.");
    }
    const pending = action === "cancel_pending";
    await sendTelegramMessage(
      callback.message.chat.id,
      pending
        ? "<b>❌ Cancel this pending submission?</b>\n\n<i>The campaign will not be submitted for approval or shown to earners. No funds have been reserved.</i>"
        : "<b>🗑 Delete this Surf Ad?</b>\n\n<i>Campaign delivery will stop. The eligible unused budget will be refunded once to Advertising Balance. Pending visits will no longer be eligible for a reward.</i>",
      { replyMarkup: { inline_keyboard: [[
        {
          text: pending ? "❌ Confirm Cancellation" : "🗑 Confirm Delete",
          callback_data: assertTelegramCallbackDataSize(
            surfAdDeleteConfirmationCallback(
              compactPublicCampaignId,
              pending ? "cancel_pending_yes" : "delete_yes",
              result.token,
            ),
            "delete confirmation",
          ),
        },
        {
          text: "Keep Campaign",
          callback_data: assertTelegramCallbackDataSize(
            surfAdKeepCampaignCallback(compactPublicCampaignId),
            "keep campaign",
          ),
        },
      ]] } },
    );
    return;
  }

  const taskId = parts[1] ?? "";
  const action = parts[2] ?? "";
  const campaignId = parts[3] ?? "";
  const confirmationToken = parts[4] ?? "";
  if (!UUID.test(taskId) || !callback.message) return;
  if (["delete", "cancel_pending", "delete_yes", "cancel_pending_yes", "delete_no"]
      .includes(action) && !UUID.test(campaignId)) return;
  if (["delete_yes", "cancel_pending_yes"].includes(action) &&
      !UUID.test(confirmationToken)) return;
  const linked = await advertiserIdentity(callback.from.id);
  if (!linked) {
    await sendTelegramMessage(callback.message.chat.id, "Link an active advertiser account before managing Surf Ads.");
    return;
  }
  if (action === "delete" || action === "cancel_pending") {
    const result = await rpc(linked, "create_telegram_surf_ad_deletion_confirmation", {
      p_profile_id: linked.profileId,
      p_telegram_user_id: callback.from.id,
      p_task_id: taskId,
      p_campaign_id: campaignId,
      p_action: action,
    });
    if (result.success !== true || typeof result.token !== "string") {
      throw new Error("Surf Ad deletion confirmation could not be created.");
    }
    const pending = action === "cancel_pending";
    const publicCampaignId = await publicCampaignIdForReference(linked, taskId, campaignId);
    if (!publicCampaignId) throw new Error("Surf Ad public campaign ID is unavailable.");
    await sendTelegramMessage(
      callback.message.chat.id,
      pending
        ? "<b>❌ Cancel this pending submission?</b>\n\n<i>The campaign will not be submitted for approval or shown to earners. No funds have been reserved.</i>"
        : "<b>🗑 Delete this Surf Ad?</b>\n\n<i>Campaign delivery will stop. The eligible unused budget will be refunded once to Advertising Balance. Pending visits will no longer be eligible for a reward.</i>",
      { replyMarkup: { inline_keyboard: [[
        {
          text: pending ? "❌ Confirm Cancellation" : "🗑 Confirm Delete",
          callback_data: assertTelegramCallbackDataSize(
            surfAdDeleteConfirmationCallback(
              publicCampaignId,
              pending ? "cancel_pending_yes" : "delete_yes",
              result.token,
            ),
            "delete confirmation",
          ),
        },
        { text: "Keep Campaign", callback_data: assertTelegramCallbackDataSize(
          surfAdKeepCampaignCallback(publicCampaignId),
          "keep campaign",
        ) },
      ]] } },
    );
    return;
  }
  if (action === "delete_no") {
    await sendTelegramMessage(callback.message.chat.id, "Campaign kept; no changes were made.");
    return;
  }
  if (action === "edit") {
    await sendTelegramMessage(callback.message.chat.id, "<b>✏️ Edit Surf Ad</b>\n\nChoose a setting to update.", {
      replyMarkup: { inline_keyboard: [
        [
          { text: "Title", callback_data: `sfa:${taskId}:prompt:edit_title` },
          { text: "Description", callback_data: `sfa:${taskId}:prompt:edit_desc` },
        ],
        [
          { text: "Website URL", callback_data: `sfa:${taskId}:prompt:edit_url` },
          { text: "View mode", callback_data: `sfa:${taskId}:prompt:edit_mode` },
        ],
        [{ text: "Viewing duration", callback_data: `sfa:${taskId}:prompt:edit_duration` }],
      ] } },
    );
    return;
  }
  if (action === "prompt") {
    const promptAction = parts[3] === "edit_desc" ? "edit_description" : (parts[3] ?? "");
    const result = await rpc(linked, "create_telegram_surf_ad_action_prompt", {
      p_profile_id: linked.profileId,
      p_telegram_user_id: callback.from.id,
      p_task_id: taskId,
      p_action: promptAction,
    });
    if (result.success !== true) throw new Error("Surf Ad edit prompt unavailable.");
    if (promptAction === "edit_mode") {
      await sendTelegramMessage(callback.message.chat.id, "Choose the new viewing mode.", {
        replyMarkup: { inline_keyboard: [[
          { text: "Iframe", callback_data: `sfm:${result.request_id}:iframe` },
          { text: "New Tab", callback_data: `sfm:${result.request_id}:new_tab` },
        ]] },
      });
    } else {
      const prompts: Record<string, string> = {
        fund: "Enter the amount to transfer from Advertising Balance in USD, up to 8 decimal places.",
        edit_title: "Send the new title (3–80 characters).",
        edit_description: "Send the new description (up to 1,000 characters).",
        edit_url: "Send a public HTTP or HTTPS website URL.",
        edit_duration: "Send an allowed viewing duration in seconds.",
      };
      await sendTelegramMessage(callback.message.chat.id, `${prompts[promptAction] ?? "Send the new value"}\n\nUse /cancel to abandon.`);
    }
    return;
  }
  if (action === "fund" || action === "pause" || action === "resume" ||
      action === "delete_yes" || action === "cancel_pending_yes") {
    if (action === "fund") {
      const result = await rpc(linked, "create_telegram_surf_ad_action_prompt", {
        p_profile_id: linked.profileId,
        p_telegram_user_id: callback.from.id,
        p_task_id: taskId,
        p_action: "fund",
      });
      await sendTelegramMessage(callback.message.chat.id, "Enter the amount to transfer from Advertising Balance in USD, up to 8 decimal places.\n\nUse /cancel to abandon.");
      void result;
      return;
    }
    const manageAction = action === "delete_yes"
      ? "delete"
      : action === "cancel_pending_yes"
        ? "cancel_pending"
        : action;
    const result = await rpc(linked, "manage_telegram_surf_ad", {
      p_profile_id: linked.profileId,
      p_telegram_user_id: callback.from.id,
      p_task_id: taskId,
      p_action: manageAction,
      p_amount_usd: null,
      p_value: null,
      p_idempotency_key: null,
      p_confirmation_campaign_id: campaignId,
      p_confirmation_token: confirmationToken || null,
    });
    const confirmation = manageAction === "delete"
      ? `✅ Campaign deleted. Refunded $${amount(result.refunded_usd, 4)} USD to Advertising Balance.`
      : manageAction === "cancel_pending"
        ? "✅ Pending Surf Ad submission cancelled."
        : manageAction === "pause" ? "Campaign paused." : "Campaign resumed.";
    await sendTelegramMessage(callback.message.chat.id, confirmation);
    await showMyAds(callback.message.chat.id, callback.from.id, taskId);
  }
}

async function adminCallback(callback: SurfCallback, parts: string[]): Promise<void> {
  if (!callback.message) return;
  const linked = await identityFor(callback.from.id);
  if (!linked) return;
  const action = parts[1] ?? "";
  if (action === "home") return await showAdminMenu(callback.from.id, callback.message.chat.id);
  if (action === "queue") return await showReviewQueue(callback.from.id, callback.message.chat.id);
  if (action === "diagnostics") return await showSurfAdDiscoveryDiagnostics(callback.from.id, callback.message.chat.id);
  if (action === "recover") {
    const publicId = parts[2] ?? "";
    if (!/^\d{9}$/.test(publicId)) return;
    const result = await rpc(linked, "restore_telegram_surf_ad_pending_approval", {
      p_telegram_user_id: callback.from.id,
      p_public_campaign_id: publicId,
    });
    await sendTelegramMessage(
      callback.message.chat.id,
      result.success === true
        ? `Campaign ${escapeHtml(publicId)} is ${escapeHtml(result.status)}. ` +
          `${result.balance_sufficient === true ? "It can be reviewed if current settings still permit approval." : "Its Advertising Balance is currently insufficient; no funds were changed."}`
        : "Surf Ad recovery was not completed.",
    );
    await showSurfAdDiscoveryDiagnostics(callback.from.id, callback.message.chat.id);
    await showReviewQueue(callback.from.id, callback.message.chat.id);
    return;
  }
  if (action === "reports") return await showSurfAdReports(callback.from.id, callback.message.chat.id);
  if (action === "rstatus") {
    const reportId = parts[2] ?? "";
    const status = parts[3] ?? "";
    if (!UUID.test(reportId) || !["reviewing", "dismissed"].includes(status)) return;
    const result = await rpc(linked, "update_telegram_surf_ad_report_status", {
      p_telegram_user_id: callback.from.id,
      p_report_id: reportId,
      p_status: status,
    });
    await sendTelegramMessage(
      callback.message.chat.id,
      result.success === true
        ? `Surf Ad report marked ${status}.`
        : "Surf Ad report status could not be updated.",
    );
    await showSurfAdReports(callback.from.id, callback.message.chat.id);
    return;
  }
  if (action === "settings") return await showAdminSettings(callback.from.id, callback.message.chat.id);
  if (action === "setting") return await createAdminSettingPrompt(
    callback.from.id, callback.message.chat.id, parts[2] ?? "",
  );
  if (action === "approve" || action === "reject") {
    const taskId = parts[2] ?? "";
    if (!UUID.test(taskId)) return;
    const result = await rpc(linked, "review_telegram_surf_ad", {
      p_telegram_user_id: callback.from.id,
      p_task_id: taskId,
      p_decision: action,
      p_rejection_reason: action === "reject" ? "Does not meet campaign guidelines." : null,
    });
    await sendTelegramMessage(
      callback.message.chat.id,
      result.status === "active"
        ? "✅ Surf Ad approved. The reserved campaign is now eligible for users."
        : "❌ Surf Ad rejected. The advertiser's funds were not reserved.",
    );
  }
}

export async function handleTelegramSurfAdCallback(callback: SurfCallback): Promise<boolean> {
  const data = callback.data ?? "";
  if (!/^(?:sfw:|sfa:|sfe:|sfr:|sfm:)/.test(data)) return false;
  const callbackMessage = callback.message;
  const chat = callbackMessage?.chat;
  if (!callbackMessage || !chat || chat.type !== "private" || chat.id !== callback.from.id) return true;
  try {
    const parts = data.split(":");
    if (data.startsWith("sfw:")) {
      if (parts.length !== 4) return true;
      await wizardCallback(callback, parts);
    } else if (data.startsWith("sfe:")) {
      await surfEarningCallback(callback, parts);
    } else if (data.startsWith("sfr:")) {
      await submitSurfAdReport(callback, parts);
    } else if (data.startsWith("sfm:")) {
      const linked = await identityFor(callback.from.id);
      const requestId = parts[1] ?? "";
      const mode = parts[2] ?? "";
      if (!linked || !UUID.test(requestId) || !["iframe", "new_tab"].includes(mode)) return true;
      const { data: prompt, error } = await linked.admin.from("telegram_surf_ad_action_prompts")
        .select("id,task_id").eq("id", requestId).eq("profile_id", linked.profileId)
        .eq("telegram_user_id", callback.from.id).eq("action", "edit_mode").eq("status", "pending")
        .maybeSingle();
      if (error || !prompt) throw new Error("The Surf Ad view-mode prompt expired.");
      const result = await rpc(linked, "complete_telegram_surf_ad_action_prompt", {
        p_profile_id: linked.profileId,
        p_telegram_user_id: callback.from.id,
        p_request_id: requestId,
        p_value: mode,
        p_message_id: callbackMessage.message_id ?? 0,
      });
      await sendTelegramMessage(callbackMessage.chat.id, result.success === true
        ? "✅ Surf Ad viewing mode updated."
        : "Surf Ad viewing mode could not be updated.");
      await showMyAds(callbackMessage.chat.id, callback.from.id, prompt.task_id as string);
    } else if (parts[1] === "admin") {
      await adminCallback(callback, parts.slice(1));
    } else if (parts[1] === "rstatus") {
      await adminCallback(callback, parts);
    } else if (parts[1] === "new") {
      await beginWizard(callback.from.id, callbackMessage.chat.id);
    } else {
      await advertiserCallback(callback, parts);
    }
  } catch (error) {
    logger.error({ err: error }, "Telegram Surf Ad callback failed");
    await sendTelegramMessage(chat.id, surfAdUserError(error));
  }
  return true;
}
