import assert from "node:assert/strict";
import test from "node:test";
import {
  isPublicSurfAdAddress,
  normalizeSurfAdDestination,
} from "../src/lib/telegram-surf-ad-url.ts";

test("normalizes public HTTP and HTTPS destinations after DNS validation", async () => {
  for (const input of ["https://Example.COM/path", "http://example.com/"]) {
    const result = await normalizeSurfAdDestination(input, async () => [
      { address: "93.184.216.34", family: 4 },
    ]);
    assert.match(result, /^https?:\/\/example\.com\//);
  }
});

test("rejects local names, private DNS answers, and mixed public/private DNS answers", async () => {
  await assert.rejects(
    normalizeSurfAdDestination("http://localhost", async () => []),
    /public HTTP or HTTPS/,
  );
  await assert.rejects(
    normalizeSurfAdDestination("https://ads.example", async () => [
      { address: "10.0.0.8", family: 4 },
    ]),
    /private, reserved/,
  );
  await assert.rejects(
    normalizeSurfAdDestination("https://ads.example", async () => [
      { address: "93.184.216.34", family: 4 },
      { address: "192.168.1.3", family: 4 },
    ]),
    /private, reserved/,
  );
});

test("classifies reserved IPv4 and IPv6 destinations as non-public", () => {
  for (const address of [
    "127.0.0.1",
    "10.1.2.3",
    "172.20.0.1",
    "192.168.1.10",
    "169.254.1.1",
    "::1",
    "fc00::1",
    "fe80::1",
    "::ffff:127.0.0.1",
  ]) {
    assert.equal(isPublicSurfAdAddress(address), false, address);
  }
  assert.equal(isPublicSurfAdAddress("93.184.216.34"), true);
  assert.equal(isPublicSurfAdAddress("2606:4700:4700::1111"), true);
});
