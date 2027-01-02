export type SurfAdCompletionNotification = {
  visit_session_id: string;
  profile_id: string;
  telegram_user_id: number;
  reward_fcx: number;
};

type WorkerDependencies = {
  claim: () => Promise<SurfAdCompletionNotification[]>;
  deliver: (notification: SurfAdCompletionNotification) => Promise<void>;
  logError: (message: string, context: Record<string, unknown>) => void;
};

export async function processTelegramSurfAdNotifications(
  dependencies: WorkerDependencies,
): Promise<{ claimed: number; delivered: number; failed: number }> {
  const notifications = await dependencies.claim();
  let delivered = 0;
  let failed = 0;

  for (const notification of notifications) {
    try {
      await dependencies.deliver(notification);
      delivered += 1;
    } catch (error) {
      failed += 1;
      dependencies.logError("Telegram Surf Ad completion notification recovery failed", {
        visit_session_id: notification.visit_session_id,
        profile_id: notification.profile_id,
        telegram_user_id: notification.telegram_user_id,
        error: error instanceof Error ? error.message.slice(0, 1000) : "Unknown delivery error",
      });
    }
  }

  return { claimed: notifications.length, delivered, failed };
}
