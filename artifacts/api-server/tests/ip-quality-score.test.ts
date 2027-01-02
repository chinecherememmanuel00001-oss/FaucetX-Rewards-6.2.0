import assert from "node:assert/strict";
import test from "node:test";
import {
  clearIpQualityScoreCache,
  inspectIpQualityScore,
  surfAdVpnExclusionApplies,
} from "../src/lib/ip-quality-score.ts";

const base = {
  success: true,
  proxy: false,
  vpn: false,
  tor: false,
  active_vpn: false,
  active_tor: false,
  fraud_score: 10,
  country_code: "US",
  connection_type: "Residential",
};

function response(payload: unknown, status = 200): typeof fetch {
  return (async () => new Response(JSON.stringify(payload), {
    status,
    headers: { "Content-Type": "application/json" },
  })) as typeof fetch;
}

test.beforeEach(() => {
  clearIpQualityScoreCache();
  process.env.IPQS_API_KEY = "test-key";
});

test.after(() => {
  delete process.env.IPQS_API_KEY;
});

test("clean IP remains eligible", async () => {
  const result = await inspectIpQualityScore("203.0.113.10", "Test Agent", {
    fetchImpl: response(base),
  });
  assert.equal(result.eligible, true);
});

test("confirmed VPN, proxy and Tor connections are blocked", async () => {
  for (const field of ["vpn", "proxy", "tor", "active_vpn", "active_tor"] as const) {
    const result = await inspectIpQualityScore(`203.0.113.${field === "vpn" ? 11 : 12}`, "Test Agent", {
      fetchImpl: response({ ...base, [field]: true }),
    });
    assert.equal(result.eligible, false);
  }
});

test("ordinary mobile ISP and high fraud score remain eligible", async () => {
  const result = await inspectIpQualityScore("203.0.113.13", "Test Agent", {
    fetchImpl: response({
      ...base,
      fraud_score: 95,
      connection_type: "Mobile",
    }),
  });
  assert.equal(result.eligible, true);
});

test("hosting/datacenter without confirmed VPN remains eligible", async () => {
  const result = await inspectIpQualityScore("203.0.113.14", "Test Agent", {
    fetchImpl: response({ ...base, connection_type: "Data Center" }),
  });
  assert.equal(result.eligible, true);
});

test("provider timeout, invalid response and quota exhaustion are unavailable", async () => {
  const timeout = await inspectIpQualityScore("203.0.113.15", "Test Agent", {
    fetchImpl: (async () => {
      throw new DOMException("timed out", "AbortError");
    }) as typeof fetch,
  });
  assert.equal(timeout.eligible, false);
  assert.equal(timeout.reason, "verification_unavailable");

  const invalid = await inspectIpQualityScore("203.0.113.16", "Test Agent", {
    fetchImpl: response({ success: true, proxy: "false" }),
  });
  assert.equal(invalid.eligible, false);
  assert.equal(invalid.reason, "verification_unavailable");

  const quota = await inspectIpQualityScore("203.0.113.17", "Test Agent", {
    fetchImpl: response({ success: false, message: "insufficient credits" }, 429),
  });
  assert.equal(quota.eligible, false);
  assert.equal(quota.reason, "verification_unavailable");
});

test("IPQS requests use the server key header and conservative parameters", async () => {
  let captured: Request | undefined;
  await inspectIpQualityScore("203.0.113.18", "Test Agent", {
    fetchImpl: (async (input, init) => {
      captured = input instanceof Request ? input : new Request(input, init);
      return response(base)(input, init);
    }) as typeof fetch,
  });
  assert.equal(captured?.headers.get("IPQS-KEY"), "test-key");
  assert.equal(captured?.headers.get("IPQS-KEY"), process.env.IPQS_API_KEY);
  assert.match(captured?.url ?? "", /strictness=0/);
  assert.match(captured?.url ?? "", /allow_public_access_points=true/);
});

test("country targeting and VPN exclusion remain independent inputs", async () => {
  const result = await inspectIpQualityScore("203.0.113.19", "Test Agent", {
    fetchImpl: response({ ...base, country_code: "NG" }),
  });
  assert.equal(result.eligible, true);
  if (result.eligible) assert.equal(result.result.country_code, "NG");
});

test("concurrent checks for one IP share one provider request", async () => {
  let requests = 0;
  const fetchImpl = (async () => {
    requests += 1;
    return response(base)(new Request("https://example.test"), {});
  }) as typeof fetch;
  const [first, second] = await Promise.all([
    inspectIpQualityScore("203.0.113.20", "Test Agent", { fetchImpl }),
    inspectIpQualityScore("203.0.113.20", "Test Agent", { fetchImpl }),
  ]);
  assert.equal(first.eligible, true);
  assert.equal(second.eligible, true);
  assert.equal(requests, 1);
});

test("Iframe and New Tab sessions both enforce VPN exclusion", () => {
  assert.equal(surfAdVpnExclusionApplies(true, "iframe"), true);
  assert.equal(surfAdVpnExclusionApplies(true, "new_tab"), true);
  assert.equal(surfAdVpnExclusionApplies(false, "iframe"), false);
});
