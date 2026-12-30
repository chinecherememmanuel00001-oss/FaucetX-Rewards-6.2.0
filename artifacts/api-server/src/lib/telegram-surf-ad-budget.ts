function usdUnits(value: unknown): bigint | null {
  const match = /^(\d+)(?:\.(\d{1,8}))?$/.exec(String(value ?? "").trim());
  if (!match) return null;
  return BigInt(match[1]!) * 100_000_000n + BigInt((match[2] ?? "").padEnd(8, "0") || "0");
}

export function parseSurfAdBudget(value: string, minimum: unknown): string | null {
  const budgetUnits = usdUnits(value);
  const minimumUnits = usdUnits(minimum);
  return budgetUnits !== null && budgetUnits > 0n && minimumUnits !== null &&
      budgetUnits >= minimumUnits
    ? value.trim()
    : null;
}

export function formatSurfAdBudgetMinimum(value: unknown): string {
  const parsed = Number(value);
  return Number.isFinite(parsed)
    ? parsed.toFixed(8).replace(/(\.\d*?[1-9])0+$|\.0+$/, "$1")
    : "—";
}

export function surfAdUserError(error: unknown): string {
  const detail = error instanceof Error ? error.message : "";
  if (/Advertising Balance is insufficient/i.test(detail)) {
    return "Insufficient Advertising Balance for this budget. Add funds or lower the campaign budget.";
  }
  if (/outside configured limits|Surf Ad viewing time is not an allowed preset/i.test(detail)) {
    return "Your campaign details no longer match current Surf Ad settings. Review the budget, CPC, geography, and viewing duration.";
  }
  if (/wizard expired, stale, or belongs to another user/i.test(detail)) {
    return "This Surf Ad setup has expired or changed. Start a new campaign to continue.";
  }
  if (/Service authentication or Surf Ad wizard data is invalid/i.test(detail)) {
    return "Your Surf Ad setup could not be saved because its workflow is out of sync. Start a new campaign or contact support.";
  }
  return "⚠️ Surf Ad action could not be completed. Please try again or contact support if it continues.";
}
