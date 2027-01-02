import { createHash } from "node:crypto";
import { Router, type IRouter, type Request, type Response } from "express";
import { getAdminClient } from "../lib/supabaseAdmin.js";
import { logger } from "../lib/logger.js";
import { normalizeSurfAdDestination } from "../lib/telegram-surf-ad-url.js";
import { notifySurfAdCompletion } from "../lib/telegram-surf-ad-bot.js";
import { verifyToken } from "../lib/supabaseAdmin.js";
import { ISO_COUNTRY_CODES } from "../lib/iso-country-codes.js";

const router: IRouter = Router();
const TOKEN = /^[0-9a-f]{64}$/;
const PUBLIC_CAMPAIGN_ID = /^\d{9}$/;

function requestToken(value: unknown): string | null {
  return typeof value === "string" && TOKEN.test(value) ? value : null;
}

function tokenHash(token: string): string {
  return createHash("sha256").update(token).digest("hex");
}

function publicCampaignId(value: unknown): string | null {
  return typeof value === "string" && PUBLIC_CAMPAIGN_ID.test(value) ? value : null;
}

router.post("/surf-ad/country/verify", async (req: Request, res: Response) => {
  res.setHeader("Cache-Control", "private, no-store");
  try {
    const user = await verifyToken(req.headers.authorization);
    const rawCountry = req.get("x-vercel-ip-country")?.trim().toUpperCase();
    if (!rawCountry || !ISO_COUNTRY_CODES.has(rawCountry)) {
      res.status(422).json({
        success: false,
        reason: "country_unavailable",
        error: "Your country could not be verified from this connection.",
      });
      return;
    }
    const { data, error } = await getAdminClient().rpc("persist_server_verified_country", {
      p_profile_id: user.id,
      p_country_code: rawCountry,
      p_source: "vercel_ip_country",
    });
    if (error) throw error;
    res.json(data);
  } catch (error) {
    const status = error && typeof error === "object" && "status" in error &&
      typeof error.status === "number" ? error.status : 500;
    logger.warn({ err: error }, "Surf Ad country verification failed");
    res.status(status).json({
      success: false,
      error: status === 401 ? "Authentication is required." : "Country verification failed.",
    });
  }
});

router.post("/surf-ad/visit/start", async (req: Request, res: Response) => {
  res.setHeader("Cache-Control", "private, no-store");
  res.setHeader("Referrer-Policy", "no-referrer");
  const token = requestToken(req.body?.token);
  const publicId = publicCampaignId(req.body?.publicCampaignId);
  const mode = req.body?.mode;
  if (!token || !publicId || (mode !== "iframe" && mode !== "new_tab")) {
    res.status(400).json({ error: "Invalid Surf Ad visit authorization." });
    return;
  }
  try {
    const { data, error } = await getAdminClient().rpc("start_telegram_surf_ad_visit_by_public_id", {
      p_public_campaign_id: publicId,
      p_token_hash: tokenHash(token),
      p_expected_mode: mode,
    });
    if (error) throw error;
    if (!data || typeof data !== "object" || Array.isArray(data)) throw new Error("Invalid Surf Ad visit response.");
    const result = data as Record<string, unknown>;
    if (result.success !== true || result.public_campaign_id !== publicId ||
        typeof result.destination_url !== "string") {
      throw new Error("Surf Ad visit is no longer available.");
    }
    res.json({
      destinationUrl: await normalizeSurfAdDestination(result.destination_url),
      publicCampaignId: publicId,
      viewingMode: mode,
      viewingDurationSeconds: Number(result.viewing_duration_seconds),
      startedAt: result.started_at,
    });
  } catch (error) {
    logger.warn({ err: error }, "Surf Ad visit could not be authorized");
    res.status(410).json({ error: "This Surf Ad visit has expired or is no longer available." });
  }
});

router.post("/surf-ad/visit/heartbeat", async (req: Request, res: Response) => {
  res.setHeader("Cache-Control", "private, no-store");
  res.setHeader("Referrer-Policy", "no-referrer");
  const token = requestToken(req.body?.token);
  const publicId = publicCampaignId(req.body?.publicCampaignId);
  if (!token || !publicId) {
    res.status(400).json({ error: "Invalid Surf Ad visit authorization." });
    return;
  }
  const { data, error } = await getAdminClient().rpc("heartbeat_telegram_surf_ad_visit", {
    p_public_campaign_id: publicId,
    p_token_hash: tokenHash(token),
  });
  if (error || !data || typeof data !== "object" || (data as Record<string, unknown>).success !== true) {
    res.status(410).json({ error: "This Surf Ad visit has expired or is no longer active." });
    return;
  }
  res.json({ success: true, serverTime: (data as Record<string, unknown>).server_time });
});

router.post("/surf-ad/visit/complete", async (req: Request, res: Response) => {
  res.setHeader("Cache-Control", "private, no-store");
  res.setHeader("Referrer-Policy", "no-referrer");
  const token = requestToken(req.body?.token);
  const publicId = publicCampaignId(req.body?.publicCampaignId);
  if (!token || !publicId) {
    res.status(400).json({ error: "Invalid Surf Ad visit authorization." });
    return;
  }
  try {
    const { data, error } = await getAdminClient().rpc("complete_telegram_surf_ad_visit_by_public_id", {
      p_public_campaign_id: publicId,
      p_token_hash: tokenHash(token),
    });
    if (error) throw error;
    if (!data || typeof data !== "object" || Array.isArray(data)) throw new Error("Invalid Surf Ad completion response.");
    const result = data as Record<string, unknown>;
    if (result.success !== true) throw new Error("Surf Ad completion was not accepted.");
    const duplicate = result.duplicate === true;
    if (duplicate) {
      const { data: session, error: sessionError } = await getAdminClient()
        .from("telegram_surf_ad_visit_sessions")
        .select("id,task_id,profile_id,telegram_user_id")
        .eq("public_campaign_id", publicId)
        .eq("token_hash", tokenHash(token))
        .maybeSingle();
      if (!sessionError && session) {
        const { data: completion, error: completionError } = await getAdminClient()
          .from("task_completions")
          .select("reward_amount")
          .eq("task_id", session.task_id)
          .eq("user_id", session.profile_id)
          .maybeSingle();
        if (!completionError && completion) {
          await notifySurfAdCompletion(
            String(session.profile_id),
            Number(session.telegram_user_id),
            String(session.id),
            Number(completion.reward_amount),
          );
        }
      }
    } else {
      await notifySurfAdCompletion(
        String(result.profile_id),
        Number(result.telegram_user_id),
        String(result.visit_session_id),
        Number(result.reward_fcx),
      );
    }
    res.json({ success: true, duplicate, rewardFcx: Number(result.reward_fcx) || null });
  } catch (error) {
    logger.warn({ err: error }, "Surf Ad visit completion was not accepted");
    res.status(409).json({ error: "This Surf Ad visit has not met its server-verified completion requirements." });
  }
});

export default router;
