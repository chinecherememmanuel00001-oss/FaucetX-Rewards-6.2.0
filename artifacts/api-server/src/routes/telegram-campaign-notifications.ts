import { Router } from "express";
import { getAdminClient } from "../lib/supabaseAdmin.js";
import { logger } from "../lib/logger.js";
import { hasValidCronAuthorization } from "../lib/cron-authorization.js";
import { sendTelegramCampaignMessage } from "../lib/telegram-bot.js";
import {
  processTelegramCampaignNotifications,
  telegramCampaignNotificationMessage,
  type TelegramCampaignNotification,
} from "../lib/telegram-campaign-notification-worker.js";
import { notifySurfAdCompletion } from "../lib/telegram-surf-ad-bot.js";
import {
  processTelegramSurfAdNotifications,
  type SurfAdCompletionNotification,
} from "../lib/telegram-surf-ad-notification-worker.js";

const router = Router();

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function parseNotification(value: unknown): TelegramCampaignNotification {
  if (!isRecord(value)) {
    throw new Error("Claimed campaign notification has an invalid shape.");
  }
  const row = value;
  if (
    typeof row.notification_id !== "string" ||
    typeof row.task_id !== "string" ||
    typeof row.event_type !== "string" ||
    typeof row.campaign_title !== "string" ||
    (typeof row.telegram_id !== "number" && typeof row.telegram_id !== "string" &&
      row.telegram_id !== null) ||
    !isRecord(row.payload) ||
    typeof row.attempts !== "number" || !Number.isInteger(row.attempts) ||
    row.attempts < 1
  ) {
    throw new Error("Claimed campaign notification has invalid fields.");
  }
  return {
    notification_id: row.notification_id,
    task_id: row.task_id,
    event_type: row.event_type,
    campaign_title: row.campaign_title,
    telegram_id: row.telegram_id,
    payload: row.payload,
    attempts: row.attempts,
  };
}

function parseSurfAdNotification(value: unknown): SurfAdCompletionNotification {
  if (!isRecord(value)) throw new Error("Claimed Surf Ad notification has an invalid shape.");
  const visitSessionId = value.visit_session_id;
  const profileId = value.profile_id;
  const telegramUserId = value.telegram_user_id;
  const rewardFcx = value.reward_fcx;
  if (
    typeof visitSessionId !== "string" ||
    typeof profileId !== "string" ||
    (typeof telegramUserId !== "number" && typeof telegramUserId !== "string") ||
    (typeof rewardFcx !== "number" && typeof rewardFcx !== "string")
  ) {
    throw new Error("Claimed Surf Ad notification has invalid fields.");
  }
  return {
    visit_session_id: visitSessionId,
    profile_id: profileId,
    telegram_user_id: Number(telegramUserId),
    reward_fcx: Number(rewardFcx),
  };
}

router.get("/internal/telegram-campaign-notifications", async (req, res) => {
  const cronSecret = process.env["CRON_SECRET"];
  if (!cronSecret) {
    logger.error("Campaign notification worker is not configured: CRON_SECRET is missing");
    res.status(503).json({ error: "Notification worker is not configured" });
    return;
  }
  if (!hasValidCronAuthorization(req.headers.authorization, cronSecret)) {
    res.status(401).json({ error: "Unauthorized" });
    return;
  }

  try {
    const admin = getAdminClient();
    const result = await processTelegramCampaignNotifications({
      claim: async () => {
        const { data, error } = await admin.rpc("claim_telegram_campaign_notifications", {
          p_limit: 5,
        });
        if (error || !Array.isArray(data)) {
          throw new Error(error?.message ?? "Unable to claim campaign notifications.");
        }
        return data.map(parseNotification);
      },
      deliver: async (notification) => {
        if (notification.telegram_id === null) {
          throw new Error("Advertiser Telegram destination is unavailable.");
        }
        const message = telegramCampaignNotificationMessage(notification);
        await sendTelegramCampaignMessage(
          notification.telegram_id,
          message.text,
          message.replyMarkup ? { replyMarkup: message.replyMarkup } : {},
        );
      },
      complete: async (notificationId, delivered, errorMessage) => {
        const { error } = await admin.rpc("complete_telegram_campaign_notification", {
          p_notification_id: notificationId,
          p_delivered: delivered,
          p_error: errorMessage ?? null,
        });
        if (error) throw new Error(error.message);
      },
      logError: (message, context) => logger.error(context, message),
    });
    const surfAdResult = await processTelegramSurfAdNotifications({
      claim: async () => {
        const { data, error } = await admin
          .from("telegram_surf_ad_completion_notifications")
          .select("visit_session_id,profile_id,telegram_user_id,reward_fcx")
          .or("success_claimed_at.is.null,next_task_claimed_at.is.null")
          .order("created_at", { ascending: true })
          .limit(25);
        if (error || !Array.isArray(data)) {
          throw new Error(error?.message ?? "Unable to claim Surf Ad notifications.");
        }
        return data.map(parseSurfAdNotification);
      },
      deliver: async (notification) => {
        await notifySurfAdCompletion(
          notification.profile_id,
          notification.telegram_user_id,
          notification.visit_session_id,
          notification.reward_fcx,
        );
      },
      logError: (message, context) => logger.error(context, message),
    });
    res.json({ ...result, surf_ad: surfAdResult });
  } catch (error) {
    logger.error(
      { error: error instanceof Error ? error.message : "Unknown worker error" },
      "Telegram campaign notification worker failed",
    );
    res.status(500).json({ error: "Unable to process campaign notifications" });
  }
});

export default router;
