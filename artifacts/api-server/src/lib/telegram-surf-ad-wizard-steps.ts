export const SURF_AD_WIZARD_STEPS = [
  "title", "description", "destination_url", "viewing_mode", "cpc_usd",
  "budget_usd", "geography", "countries", "vpn_exclusion",
  "completion_limit", "viewing_duration", "end_date", "review",
] as const;

export function nextSurfAdWizardStep(step: string): string {
  const index = SURF_AD_WIZARD_STEPS.indexOf(step as (typeof SURF_AD_WIZARD_STEPS)[number]);
  return SURF_AD_WIZARD_STEPS[Math.min(index + 1, SURF_AD_WIZARD_STEPS.length - 1)] ?? "review";
}

export function previousSurfAdWizardStep(step: string): string {
  const index = SURF_AD_WIZARD_STEPS.indexOf(step as (typeof SURF_AD_WIZARD_STEPS)[number]);
  return SURF_AD_WIZARD_STEPS[Math.max(0, index - 1)] ?? "title";
}

export function geographyChoiceStep(choice: "worldwide" | "specific"): "vpn_exclusion" | "countries" {
  return choice === "worldwide" ? "vpn_exclusion" : "countries";
}
