BEGIN;

UPDATE public.platform_settings
SET surf_ad_minimum_budget_usd = minimum_campaign_budget_usd
WHERE id = 1
  AND minimum_campaign_budget_usd = 0.15
  AND surf_ad_minimum_budget_usd = 0.799;

CREATE OR REPLACE FUNCTION public.save_telegram_surf_ad_wizard(
  p_profile_id uuid,
  p_telegram_user_id bigint,
  p_wizard_id uuid,
  p_expected_version integer,
  p_step text,
  p_draft jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $$
DECLARE
  v_row public.telegram_surf_ad_wizards%ROWTYPE;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role'
     OR p_step NOT IN (
       'title', 'description', 'destination_url', 'viewing_mode', 'cpc_usd',
       'budget_usd', 'geography', 'countries', 'vpn_exclusion', 'completion_limit',
       'viewing_duration', 'end_date', 'review'
     )
     OR jsonb_typeof(p_draft) <> 'object' THEN
    RAISE EXCEPTION 'Service authentication or Surf Ad wizard data is invalid';
  END IF;
  UPDATE public.telegram_surf_ad_wizards
  SET step = p_step, draft = p_draft, version = version + 1,
      expires_at = now() + interval '24 hours', updated_at = now()
  WHERE id = p_wizard_id AND profile_id = p_profile_id
    AND telegram_user_id = p_telegram_user_id AND status = 'collecting'
    AND expires_at > now() AND version = p_expected_version
  RETURNING * INTO v_row;
  IF NOT FOUND THEN RAISE EXCEPTION 'Surf Ad wizard expired, stale, or belongs to another user'; END IF;
  RETURN jsonb_build_object(
    'success', true, 'wizard_id', v_row.id, 'step', v_row.step,
    'draft', v_row.draft, 'version', v_row.version
  );
END;
$$;

COMMIT;