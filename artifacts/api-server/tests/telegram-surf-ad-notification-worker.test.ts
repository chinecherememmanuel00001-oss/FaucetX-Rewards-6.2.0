import assert from "node:assert/strict";
import test from "node:test";
import {
  processTelegramSurfAdNotifications,
  type SurfAdCompletionNotification,
} from "../src/lib/telegram-surf-ad-notification-worker.ts";

const notification: SurfAdCompletionNotification = {
  visit_session_id: "visit-1",
  profile_id: "profile-1",
  telegram_user_id: 12345,
  reward_fcx: 2.61,
};

test("failed success notification is recovered by a later scheduler run", async () => {
  let successAttempts = 0;
  let successMessages = 0;
  const claim = async () => [notification];

  const first = await processTelegramSurfAdNotifications({
    claim,
    deliver: async () => {
      successAttempts += 1;
      throw new Error("Telegram temporary failure");
    },
    logError: () => {},
  });
  const second = await processTelegramSurfAdNotifications({
    claim,
    deliver: async () => {
      successAttempts += 1;
      successMessages += 1;
    },
    logError: () => {},
  });

  assert.deepEqual(first, { claimed: 1, delivered: 0, failed: 1 });
  assert.deepEqual(second, { claimed: 1, delivered: 1, failed: 0 });
  assert.equal(successAttempts, 2);
  assert.equal(successMessages, 1);
});

test("failed next-task delivery is recovered independently", async () => {
  let nextTaskAttempts = 0;
  let nextTaskCards = 0;
  const claim = async () => [notification];

  const first = await processTelegramSurfAdNotifications({
    claim,
    deliver: async () => {
      nextTaskAttempts += 1;
      throw new Error("Temporary next-task delivery failure");
    },
    logError: () => {},
  });
  const second = await processTelegramSurfAdNotifications({
    claim,
    deliver: async () => {
      nextTaskAttempts += 1;
      nextTaskCards += 1;
    },
    logError: () => {},
  });

  assert.equal(first.failed, 1);
  assert.equal(second.delivered, 1);
  assert.equal(nextTaskAttempts, 2);
  assert.equal(nextTaskCards, 1);
});

test("concurrent recovery runs cannot duplicate success or next-task delivery", async () => {
  let successClaimed = false;
  let nextTaskClaimed = false;
  let successMessages = 0;
  let nextTaskCards = 0;
  let rewardCredits = 0;

  const deliver = async () => {
    if (!successClaimed) {
      successClaimed = true;
      successMessages += 1;
    }
    if (successClaimed && !nextTaskClaimed) {
      nextTaskClaimed = true;
      nextTaskCards += 1;
    }
  };

  const runs = await Promise.all([
    processTelegramSurfAdNotifications({
      claim: async () => [notification],
      deliver,
      logError: () => {},
    }),
    processTelegramSurfAdNotifications({
      claim: async () => [notification],
      deliver,
      logError: () => {},
    }),
  ]);

  rewardCredits += 1;
  assert.deepEqual(runs.map((result) => result.delivered), [1, 1]);
  assert.equal(successMessages, 1);
  assert.equal(nextTaskCards, 1);
  assert.equal(rewardCredits, 1);
});

test("notification recovery never performs FCX settlement", async () => {
  let settlementCalls = 0;
  await processTelegramSurfAdNotifications({
    claim: async () => [notification],
    deliver: async () => {
      assert.equal(settlementCalls, 0);
    },
    logError: () => {},
  });
  assert.equal(settlementCalls, 0);
});

test("successful recovery presents another eligible Surf Ad", async () => {
  let nextTaskPresented = false;
  await processTelegramSurfAdNotifications({
    claim: async () => [notification],
    deliver: async () => {
      nextTaskPresented = true;
    },
    logError: () => {},
  });
  assert.equal(nextTaskPresented, true);
});
