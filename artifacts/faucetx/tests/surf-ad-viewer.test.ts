import assert from "node:assert/strict";
import test from "node:test";
import {
  isValidPublicCampaignId,
  surfAdPublicCampaignId,
  surfAdVisitToken,
  surfAdNewTabCanComplete,
} from "../src/lib/surf-ad-route.ts";

test("Surf Ad public route accepts exactly nine numeric digits", () => {
  assert.equal(isValidPublicCampaignId("123456789"), true);
  assert.equal(isValidPublicCampaignId("12345678"), false);
  assert.equal(isValidPublicCampaignId("1234567890"), false);
  assert.equal(isValidPublicCampaignId("12A456789"), false);
  assert.equal(surfAdPublicCampaignId("/surfads/123456789"), "123456789");
  assert.equal(surfAdPublicCampaignId("/surfads/not-an-id"), "");
  assert.equal(surfAdPublicCampaignId("/earn"), null);
});

test("New Tab completion requires open, return, and visible state", () => {
  assert.equal(surfAdNewTabCanComplete(false, false, true), false);
  assert.equal(surfAdNewTabCanComplete(true, false, true), false);
  assert.equal(surfAdNewTabCanComplete(true, true, false), false);
  assert.equal(surfAdNewTabCanComplete(true, true, true), true);
});

test("Surf Ad visit token is accepted only from a 256-bit hex fragment", () => {
  const token = "f".repeat(64);
  assert.equal(surfAdVisitToken(`#token=${token}`), token);
  assert.equal(surfAdVisitToken("#token=short"), "");
  assert.equal(surfAdVisitToken("#token=" + "g".repeat(64)), "");
  assert.equal(surfAdVisitToken(""), "");
});
