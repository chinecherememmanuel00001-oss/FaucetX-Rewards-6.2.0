export function isValidPublicCampaignId(value: unknown): value is string {
  return typeof value === "string" && /^\d{9}$/.test(value);
}

export function surfAdPublicCampaignId(pathname: string): string | null {
  const match = pathname.match(/^\/surfads\/([^/]+)\/?$/);
  if (!match) return null;
  try {
    const value = decodeURIComponent(match[1] ?? "");
    return isValidPublicCampaignId(value) ? value : "";
  } catch {
    return "";
  }
}

export function surfAdVisitToken(hash: string): string {
  const params = new URLSearchParams(hash.replace(/^#/, ""));
  const token = params.get("token") ?? "";
  return /^[0-9a-f]{64}$/.test(token) ? token : "";
}

export function surfAdNewTabCanComplete(opened: boolean, returned: boolean, visible: boolean): boolean {
  return opened && returned && visible;
}
