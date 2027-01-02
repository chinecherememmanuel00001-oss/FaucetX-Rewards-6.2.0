import { createHmac } from "node:crypto";

export type IpQualityScoreResult = {
  proxy: boolean;
  vpn: boolean;
  tor: boolean;
  active_vpn: boolean;
  active_tor: boolean;
  fraud_score: number;
  country_code: string | null;
  connection_type: string | null;
};

export type IpQualityScoreOutcome =
  | { eligible: true; result: IpQualityScoreResult }
  | { eligible: false; reason: "protected_connection"; result: IpQualityScoreResult }
  | { eligible: false; reason: "verification_unavailable"; error: string };

export function surfAdVpnExclusionApplies(
  requested: boolean,
  mode: "iframe" | "new_tab",
): boolean {
  return requested && (mode === "iframe" || mode === "new_tab");
}

type IpQualityScoreDependencies = {
  fetchImpl?: typeof fetch;
  now?: () => number;
};

const cache = new Map<string, { expiresAt: number; result: IpQualityScoreResult }>();
const inflight = new Map<string, Promise<IpQualityScoreResult>>();

function cacheKey(ip: string): string {
  const secret = process.env["IPQS_CACHE_KEY"] ?? process.env["SUPABASE_SERVICE_ROLE_KEY"] ?? "surf-ad-ip-cache";
  return createHmac("sha256", secret).update(ip).digest("hex");
}

function validateResult(value: unknown): IpQualityScoreResult | null {
  if (!value || typeof value !== "object" || Array.isArray(value)) return null;
  const row = value as Record<string, unknown>;
  if (row.success !== true) return null;
  for (const field of ["proxy", "vpn", "tor", "active_vpn", "active_tor"]) {
    if (typeof row[field] !== "boolean") return null;
  }
  if (typeof row.fraud_score !== "number" || !Number.isFinite(row.fraud_score)) return null;
  return {
    proxy: row.proxy as boolean,
    vpn: row.vpn as boolean,
    tor: row.tor as boolean,
    active_vpn: row.active_vpn as boolean,
    active_tor: row.active_tor as boolean,
    fraud_score: row.fraud_score,
    country_code: typeof row.country_code === "string" ? row.country_code : null,
    connection_type: typeof row.connection_type === "string" ? row.connection_type : null,
  };
}

async function requestIpQualityScore(
  ip: string,
  userAgent: string,
  fetchImpl: typeof fetch,
): Promise<IpQualityScoreResult> {
  const apiKey = process.env["IPQS_API_KEY"];
  if (!apiKey) throw new Error("IPQS_API_KEY is not configured");
  const url = new URL("https://ipqualityscore.com/api/json/ip");
  url.searchParams.set("ip", ip);
  url.searchParams.set("strictness", "0");
  url.searchParams.set("allow_public_access_points", "true");
  url.searchParams.set("lighter_penalties", "true");
  if (userAgent) url.searchParams.set("user_agent", userAgent);

  let lastError: unknown;
  for (let attempt = 0; attempt < 2; attempt += 1) {
    const controller = new AbortController();
    const timeout = setTimeout(() => controller.abort(), 2_500);
    try {
      const response = await fetchImpl(url, {
        method: "GET",
        headers: { "IPQS-KEY": apiKey },
        signal: controller.signal,
      });
      const payload: unknown = await response.json().catch(() => null);
      if (response.status === 429) throw new Error("IPQS quota exhausted");
      if (!response.ok) throw new Error(`IPQS request failed (${response.status})`);
      const result = validateResult(payload);
      if (!result) {
        const message = payload && typeof payload === "object" &&
          typeof (payload as Record<string, unknown>).message === "string"
          ? String((payload as Record<string, unknown>).message)
          : "invalid response";
        if (/insufficient|credit|quota/i.test(message)) throw new Error("IPQS quota exhausted");
        throw new Error("IPQS returned an invalid response");
      }
      return result;
    } catch (error) {
      lastError = error;
      const message = error instanceof Error ? error.message : "";
      if (/quota|invalid response/i.test(message)) throw error;
    } finally {
      clearTimeout(timeout);
    }
  }
  throw lastError instanceof Error ? lastError : new Error("IPQS request failed");
}

export async function inspectIpQualityScore(
  ip: string,
  userAgent: string,
  dependencies: IpQualityScoreDependencies = {},
): Promise<IpQualityScoreOutcome> {
  const fetchImpl = dependencies.fetchImpl ?? fetch;
  const now = dependencies.now ?? Date.now;
  const key = cacheKey(ip);
  const cached = cache.get(key);
  if (cached && cached.expiresAt > now()) {
    const confirmed = cached.result.proxy || cached.result.vpn || cached.result.tor ||
      cached.result.active_vpn || cached.result.active_tor;
    return confirmed
      ? { eligible: false, reason: "protected_connection", result: cached.result }
      : { eligible: true, result: cached.result };
  }

  let pending = inflight.get(key);
  if (!pending) {
    pending = requestIpQualityScore(ip, userAgent, fetchImpl)
      .then((result) => {
        cache.set(key, { expiresAt: now() + 15 * 60 * 1000, result });
        return result;
      })
      .finally(() => inflight.delete(key));
    inflight.set(key, pending);
  }

  try {
    const result = await pending;
    const confirmed = result.proxy || result.vpn || result.tor || result.active_vpn || result.active_tor;
    return confirmed
      ? { eligible: false, reason: "protected_connection", result }
      : { eligible: true, result };
  } catch (error) {
    return {
      eligible: false,
      reason: "verification_unavailable",
      error: error instanceof Error ? error.message : "IPQS verification failed",
    };
  }
}

export function clearIpQualityScoreCache(): void {
  cache.clear();
  inflight.clear();
}
