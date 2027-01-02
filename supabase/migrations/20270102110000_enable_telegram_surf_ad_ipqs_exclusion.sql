BEGIN;

ALTER TABLE public.telegram_surf_ad_campaigns
  DROP CONSTRAINT IF EXISTS telegram_surf_ad_campaigns_vpn_exclusion_requested_check;

ALTER TABLE public.platform_settings
  DROP CONSTRAINT IF EXISTS platform_settings_surf_ad_settings_check;

ALTER TABLE public.platform_settings
  ADD CONSTRAINT platform_settings_surf_ad_settings_check CHECK (
    surf_ad_minimum_cpc_usd > 0
    AND surf_ad_platform_charge_usd >= 0
    AND surf_ad_platform_charge_usd < surf_ad_minimum_cpc_usd
    AND surf_ad_geography_surcharge_usd >= 0
    AND surf_ad_minimum_budget_usd > 0
    AND surf_ad_max_view_seconds BETWEEN 1 AND 86400
    AND cardinality(surf_ad_view_time_presets) > 0
    AND array_position(surf_ad_view_time_presets, NULL) IS NULL
    AND 0 < ALL(surf_ad_view_time_presets)
    AND surf_ad_max_view_seconds >= ALL(surf_ad_view_time_presets)
    AND surf_ad_vpn_exclusion_surcharge_usd >= 0
    AND surf_ad_vpn_detection_provider IN ('unconfigured', 'ipqs')
  );

UPDATE public.platform_settings
SET surf_ad_vpn_detection_provider = 'ipqs'
WHERE id = 1;

CREATE OR REPLACE FUNCTION public.submit_telegram_surf_ad_wizard(
  p_profile_id uuid,
  p_telegram_user_id bigint,
  p_wizard_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $$
DECLARE
  w public.telegram_surf_ad_wizards%ROWTYPE;
  a public.advertisers%ROWTYPE;
  s public.platform_settings%ROWTYPE;
  v_budget numeric(20,8);
  v_cpc numeric(12,5);
  v_duration integer;
  v_mode text;
  v_countries text[];
  v_vpn_requested boolean;
  v_campaign_id uuid;
  v_task_id uuid;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'Service authentication required';
  END IF;
  SELECT * INTO STRICT w FROM public.telegram_surf_ad_wizards
  WHERE id = p_wizard_id AND profile_id = p_profile_id
    AND telegram_user_id = p_telegram_user_id FOR UPDATE;
  IF w.status = 'submitted' THEN
    RETURN jsonb_build_object('success', true, 'duplicate', true, 'task_id', w.task_id);
  END IF;
  IF w.status <> 'collecting' OR w.expires_at <= now() OR w.step <> 'review' THEN
    RAISE EXCEPTION 'Surf Ad wizard is not ready to submit';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.profiles p
    WHERE p.id = p_profile_id AND p.telegram_id = p_telegram_user_id
  ) THEN RAISE EXCEPTION 'Advertiser Telegram identity is no longer linked'; END IF;
  SELECT * INTO STRICT a FROM public.advertisers
  WHERE user_id = p_profile_id AND status = 'active' FOR UPDATE;
  SELECT * INTO STRICT s FROM public.platform_settings WHERE id = 1;
  IF NOT s.surf_ad_enabled THEN RAISE EXCEPTION 'Surf Ads are currently disabled'; END IF;

  v_budget := (w.draft->>'budget_usd')::numeric;
  v_cpc := (w.draft->>'cpc_usd')::numeric;
  v_duration := COALESCE(NULLIF(w.draft->>'viewing_duration_seconds', '')::integer, 0);
  v_mode := w.draft->>'viewing_mode';
  v_vpn_requested := COALESCE((w.draft->>'vpn_exclusion_requested')::boolean, false);
  v_countries := ARRAY(
    SELECT upper(country)
    FROM jsonb_array_elements_text(COALESCE(w.draft->'countries', '[]'::jsonb)) AS countries(country)
  );
  IF length(btrim(w.draft->>'title')) NOT BETWEEN 3 AND 80
     OR length(btrim(COALESCE(w.draft->>'description', ''))) > 1000
     OR w.draft->>'destination_url' IS NULL
     OR v_mode NOT IN ('iframe', 'new_tab')
     OR v_budget < s.surf_ad_minimum_budget_usd
     OR v_cpc < s.surf_ad_minimum_cpc_usd
     OR v_cpc <> round(v_cpc, 5)
     OR s.surf_ad_platform_charge_usd >= v_cpc
     OR (cardinality(v_countries) > 0 AND EXISTS (
       SELECT 1 FROM unnest(v_countries) country WHERE country !~ '^[A-Z]{2}$'
     ))
     OR (s.surf_ad_viewing_time_required AND
       (v_duration <= 0 OR v_duration > s.surf_ad_max_view_seconds))
     OR (NOT s.surf_ad_viewing_time_required AND v_duration <> 0)
     OR (v_vpn_requested AND s.surf_ad_vpn_detection_provider <> 'ipqs')
     OR (v_vpn_requested AND s.surf_ad_vpn_exclusion_surcharge_usd < 0) THEN
    RAISE EXCEPTION 'Surf Ad campaign data is outside configured limits';
  END IF;
  IF NOT (s.surf_ad_view_time_presets @> ARRAY[v_duration] OR
          (NOT s.surf_ad_viewing_time_required AND v_duration = 0)) THEN
    RAISE EXCEPTION 'Surf Ad viewing time is not an allowed preset';
  END IF;
  IF a.wallet_balance < v_budget THEN RAISE EXCEPTION 'Advertising Balance is insufficient for this campaign budget'; END IF;

  INSERT INTO public.campaigns(
    advertiser_id, name, description, budget, reward_per_action, action_type, status,
    starts_at, ends_at
  ) VALUES (
    a.id, btrim(w.draft->>'title'), NULLIF(btrim(w.draft->>'description'), ''),
    v_budget, v_cpc, 'complete', 'draft', NULL,
    NULLIF(w.draft->>'ends_at', '')::timestamptz
  ) RETURNING id INTO v_campaign_id;
  INSERT INTO public.sponsored_tasks(
    advertiser_id, campaign_id, title, description, task_type, target_count, completed_count,
    budget, spent, status, expires_at, starts_at, max_participants, country_targeting,
    device_targeting, task_config, instructions, category
  ) VALUES (
    a.id, v_campaign_id, btrim(w.draft->>'title'),
    NULLIF(btrim(w.draft->>'description'), ''), 'visit', 0, 0, 0, 0,
    'pending_approval', NULLIF(w.draft->>'ends_at', '')::timestamptz,
    NULL, 0, v_countries, ARRAY[]::text[],
    jsonb_build_object('surf_ad', jsonb_build_object(
      'version', 1,
      'vpn_exclusion_requested', v_vpn_requested,
      'vpn_exclusion_surcharge_usd',
        CASE WHEN v_vpn_requested THEN s.surf_ad_vpn_exclusion_surcharge_usd ELSE 0 END
    )),
    'Open the advertiser website and return to Telegram after viewing.',
    'website_visit'
  ) RETURNING id INTO v_task_id;
  INSERT INTO public.telegram_surf_ad_campaigns(
    task_id, campaign_id, advertiser_id, destination_url, viewing_mode,
    advertiser_cpc_usd, platform_charge_usd, geography_surcharge_usd,
    budget_usd, max_completions, viewing_duration_seconds, vpn_exclusion_requested
  ) VALUES (
    v_task_id, v_campaign_id, a.id, w.draft->>'destination_url', v_mode,
    v_cpc, s.surf_ad_platform_charge_usd,
    CASE WHEN cardinality(v_countries) > 0 THEN s.surf_ad_geography_surcharge_usd ELSE 0 END +
      CASE WHEN v_vpn_requested THEN s.surf_ad_vpn_exclusion_surcharge_usd ELSE 0 END,
    v_budget, NULLIF(w.draft->>'max_completions', '')::integer, v_duration, v_vpn_requested
  );
  UPDATE public.telegram_surf_ad_wizards
  SET status = 'submitted', task_id = v_task_id, updated_at = now()
  WHERE id = w.id;
  RETURN jsonb_build_object(
    'success', true, 'task_id', v_task_id, 'campaign_id', v_campaign_id,
    'status', 'pending_approval', 'budget_usd', v_budget
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.get_telegram_surf_ad_review_queue(p_telegram_user_id bigint)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth, extensions, pg_temp
AS $$
DECLARE
  v_rows jsonb;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role'
     OR private.telegram_surf_ad_admin_profile(p_telegram_user_id) IS NULL THEN
    RAISE EXCEPTION 'Telegram Surf Ad administrator authorization required';
  END IF;
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'task_id', t.id, 'title', t.title, 'description', t.description,
    'destination_url', c.destination_url, 'viewing_mode', c.viewing_mode,
    'advertiser_cpc_usd', c.advertiser_cpc_usd, 'budget_usd', c.budget_usd,
    'viewing_duration_seconds', c.viewing_duration_seconds,
    'countries', COALESCE(t.country_targeting, ARRAY[]::text[]),
    'vpn_exclusion_requested', c.vpn_exclusion_requested,
    'max_completions', c.max_completions, 'advertiser_id', c.advertiser_id
  ) ORDER BY t.created_at), '[]'::jsonb)
  INTO v_rows
  FROM public.telegram_surf_ad_campaigns c
  JOIN public.sponsored_tasks t ON t.id = c.task_id
  WHERE t.status = 'pending_approval' AND c.pricing_snapshot IS NULL
    AND c.deleted_at IS NULL;
  RETURN v_rows;
END;
$$;

COMMIT;
