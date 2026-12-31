BEGIN;
SELECT plan(7);
SET LOCAL ROLE postgres;

SELECT is(
  (SELECT surf_ad_minimum_budget_usd FROM public.platform_settings WHERE id = 1),
  (SELECT minimum_campaign_budget_usd FROM public.platform_settings WHERE id = 1),
  'Surf Ad minimum initializes from the general campaign minimum'
);

INSERT INTO auth.users (id) VALUES
  ('00000000-0000-0000-0000-000000009981'),
  ('00000000-0000-0000-0000-000000009982'),
  ('00000000-0000-0000-0000-000000009983'),
  ('00000000-0000-0000-0000-000000009984');
INSERT INTO public.profiles (id, telegram_id) VALUES
  ('00000000-0000-0000-0000-000000009981', 99881),
  ('00000000-0000-0000-0000-000000009982', 99882),
  ('00000000-0000-0000-0000-000000009983', 99883),
  ('00000000-0000-0000-0000-000000009984', 99884);
INSERT INTO public.advertisers (user_id, wallet_balance, status)
VALUES
  ('00000000-0000-0000-0000-000000009981', 0.8, 'active'),
  ('00000000-0000-0000-0000-000000009983', 0.1, 'active'),
  ('00000000-0000-0000-0000-000000009984', 1.0, 'active');
INSERT INTO public.admin_users (user_id, role)
VALUES ('00000000-0000-0000-0000-000000009982', 'admin');
UPDATE public.platform_settings
SET surf_ad_enabled = true,
    minimum_campaign_budget_usd = 0.15,
    surf_ad_minimum_cpc_usd = 0.02,
    surf_ad_platform_charge_usd = 0.01,
    surf_ad_geography_surcharge_usd = 0.02,
    surf_ad_minimum_budget_usd = 0.799,
    surf_ad_viewing_time_required = true,
    surf_ad_view_time_presets = ARRAY[1, 5, 10],
    surf_ad_max_view_seconds = 60,
    exchange_rate_fcx_usd = 0.001
WHERE id = 1;

UPDATE public.platform_settings
SET surf_ad_minimum_budget_usd = minimum_campaign_budget_usd
WHERE id = 1
  AND minimum_campaign_budget_usd = 0.15
  AND surf_ad_minimum_budget_usd = 0.799;
SELECT is(
  (SELECT surf_ad_minimum_budget_usd FROM public.platform_settings WHERE id = 1),
  0.15::numeric,
  'forward repair replaces the inherited $0.799 Surf Ad minimum'
);

UPDATE public.platform_settings
SET surf_ad_minimum_budget_usd = 0.23
WHERE id = 1;
SELECT is(
  (SELECT surf_ad_minimum_budget_usd FROM public.platform_settings WHERE id = 1),
  0.23::numeric,
  'Surf Ad minimum remains independently administrator-configurable'
);
UPDATE public.platform_settings
SET surf_ad_minimum_budget_usd = 0.15
WHERE id = 1;

SELECT is(
  (SELECT minimum_campaign_budget_usd FROM public.platform_settings WHERE id = 1),
  0.15::numeric,
  'general campaign minimum remains at $0.15'
);
SELECT is(
  (SELECT telegram_channel_min_budget_usd FROM public.platform_settings WHERE id = 1),
  0.799::numeric,
  'Channel and Bot Ads minimum remains unchanged'
);
SELECT is(
  (SELECT post_ad_minimum_campaign_budget_usd FROM public.platform_settings WHERE id = 1),
  0.1::numeric,
  'Post Ad minimum remains unchanged'
);

CREATE OR REPLACE FUNCTION public.test_set_invalid_surf_ad_state(p_task_id uuid, p_task_status text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
BEGIN
  IF p_task_status NOT IN ('active', 'paused') THEN
    RAISE EXCEPTION 'Unsupported test task status';
  END IF;
  ALTER TABLE public.sponsored_tasks DISABLE TRIGGER telegram_surf_ad_task_activation_guard;
  UPDATE public.sponsored_tasks SET status = p_task_status, starts_at = NULL WHERE id = p_task_id;
  ALTER TABLE public.sponsored_tasks ENABLE TRIGGER telegram_surf_ad_task_activation_guard;
END;
$$;
REVOKE ALL ON FUNCTION public.test_set_invalid_surf_ad_state(uuid, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.test_set_invalid_surf_ad_state(uuid, text) TO service_role;

SET LOCAL ROLE service_role;
SET LOCAL request.jwt.claim.role = 'service_role';

SELECT lives_ok(
  $test$
DO $body$
DECLARE
  v_wizard jsonb;
  v_result jsonb;
  v_task_id uuid;
  v_session_id uuid;
  v_token_hash text := repeat('a', 64);
  v_reward numeric;
  v_balance numeric;
  v_version integer;
  v_step text;
  v_draft jsonb;
  v_public_campaign_id text;
  v_paused_task_id uuid;
  v_paused_public_id text;
BEGIN
  v_wizard := public.start_telegram_surf_ad_wizard(
    '00000000-0000-0000-0000-000000009981', 99881
  );
  v_draft := jsonb_build_object(
    'title', 'Surf lifecycle test',
    'description', 'Visit the test advertiser website.',
    'destination_url', 'https://example.com/surf',
    'viewing_mode', 'iframe',
    'cpc_usd', 0.1,
    'budget_usd', 0.149,
    'countries', jsonb_build_array('US', 'GB'),
    'max_completions', 4,
    'viewing_duration_seconds', 1,
    'vpn_exclusion_requested', false
  );
  v_version := 0;
  FOREACH v_step IN ARRAY ARRAY[
    'description', 'destination_url', 'viewing_mode', 'cpc_usd',
    'budget_usd', 'geography', 'countries', 'vpn_exclusion', 'completion_limit',
    'viewing_duration', 'end_date', 'review'
  ] LOOP
    v_result := public.save_telegram_surf_ad_wizard(
      '00000000-0000-0000-0000-000000009981', 99881,
      (v_wizard->>'wizard_id')::uuid, v_version, v_step, v_draft
    );
    IF v_result->>'success' <> 'true' OR v_result->>'step' <> v_step THEN
      RAISE EXCEPTION 'Surf Ad wizard could not advance to %: %', v_step, v_result;
    END IF;
    v_version := (v_result->>'version')::integer;
  END LOOP;
  IF v_result->>'step' <> 'review' THEN
    RAISE EXCEPTION 'Complete Surf Ad wizard did not reach review';
  END IF;

  BEGIN
    PERFORM public.submit_telegram_surf_ad_wizard(
      '00000000-0000-0000-0000-000000009981', 99881,
      (v_wizard->>'wizard_id')::uuid
    );
    RAISE EXCEPTION 'A $0.149 campaign unexpectedly met the $0.15 minimum';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM = 'A $0.149 campaign unexpectedly met the $0.15 minimum' THEN RAISE; END IF;
    IF SQLERRM NOT LIKE '%outside configured limits%' THEN RAISE; END IF;
  END;

  v_draft := jsonb_set(v_draft, '{budget_usd}', '0.150'::jsonb);
  v_result := public.save_telegram_surf_ad_wizard(
    '00000000-0000-0000-0000-000000009981', 99881,
    (v_wizard->>'wizard_id')::uuid, v_version, 'budget_usd', v_draft
  );
  v_version := (v_result->>'version')::integer;
  FOREACH v_step IN ARRAY ARRAY[
    'geography', 'countries', 'vpn_exclusion', 'completion_limit',
    'viewing_duration', 'end_date', 'review'
  ] LOOP
    v_result := public.save_telegram_surf_ad_wizard(
      '00000000-0000-0000-0000-000000009981', 99881,
      (v_wizard->>'wizard_id')::uuid, v_version, v_step, v_draft
    );
    IF v_result->>'success' <> 'true' OR v_result->>'step' <> v_step THEN
      RAISE EXCEPTION 'Surf Ad wizard could not advance to %: %', v_step, v_result;
    END IF;
    v_version := (v_result->>'version')::integer;
  END LOOP;

  v_result := public.submit_telegram_surf_ad_wizard(
    '00000000-0000-0000-0000-000000009981', 99881,
    (v_wizard->>'wizard_id')::uuid
  );
  IF v_result->>'status' <> 'pending_approval' THEN
    RAISE EXCEPTION 'New Surf Ad did not enter pending approval: %', v_result;
  END IF;
  v_task_id := (v_result->>'task_id')::uuid;
  IF (SELECT status FROM public.sponsored_tasks WHERE id = v_task_id)
       <> 'pending_approval' THEN
    RAISE EXCEPTION 'New Surf Ad is not pending approval';
  END IF;
  SELECT public_campaign_id INTO v_public_campaign_id
  FROM public.telegram_surf_ad_campaigns WHERE task_id = v_task_id;
  IF v_public_campaign_id !~ '^[0-9]{9}$' THEN
    RAISE EXCEPTION 'Surf Ad public campaign ID is not exactly nine digits';
  END IF;
  IF (SELECT wallet_balance FROM public.advertisers
      WHERE user_id = '00000000-0000-0000-0000-000000009981') <> 0.8 THEN
    RAISE EXCEPTION 'Surf Ad budget was reserved before administrator approval';
  END IF;

  v_result := public.persist_server_verified_country(
    '00000000-0000-0000-0000-000000009981', 'NG', 'vercel_ip_country'
  );
  IF v_result->>'country_code' <> 'NG' OR v_result->>'reused' <> 'false' THEN
    RAISE EXCEPTION 'Server-validated country evidence was not persisted: %', v_result;
  END IF;
  v_result := public.persist_server_verified_country(
    '00000000-0000-0000-0000-000000009981', 'US', 'vercel_ip_country'
  );
  IF v_result->>'country_code' <> 'NG'
     OR v_result->>'reused' <> 'true'
     OR (SELECT verified_country_code FROM public.profiles
         WHERE id = '00000000-0000-0000-0000-000000009981') <> 'NG' THEN
    RAISE EXCEPTION 'Existing verified country evidence was overwritten: %', v_result;
  END IF;
  UPDATE public.profiles
  SET verified_country_code = NULL,
      verified_country_source = NULL,
      verified_country_at = NULL
  WHERE id = '00000000-0000-0000-0000-000000009981';

  v_result := public.telegram_surf_ad_next(
    '00000000-0000-0000-0000-000000009981', 99881, 'US', repeat('b', 64)
  );
  IF v_result->>'success' <> 'false' THEN
    RAISE EXCEPTION 'Pending Surf Ad was discoverable before approval';
  END IF;

  PERFORM public.test_set_invalid_surf_ad_state(v_task_id, 'active');
  v_result := public.get_telegram_surf_ad_discovery_diagnostics(99882, NULL);
  IF v_result::text NOT LIKE '%awaiting_approval%'
     OR v_result::text NOT LIKE '%missing_start_time%'
     OR v_result::text NOT LIKE '%missing_pricing_snapshot%'
     OR v_result::text NOT LIKE '%missing_budget_reservation%'
     OR v_result::text NOT LIKE '%earner_country_unknown%' THEN
    RAISE EXCEPTION 'Admin diagnostics omitted invalid Surf Ad reasons: %', v_result;
  END IF;
  v_result := public.restore_telegram_surf_ad_pending_approval(99882, v_public_campaign_id);
  IF v_result->>'success' <> 'true' OR v_result->>'status' <> 'pending_approval'
     OR v_result->>'balance_sufficient' <> 'true'
     OR (SELECT wallet_balance FROM public.advertisers
         WHERE user_id = '00000000-0000-0000-0000-000000009981') <> 0.8
     OR (SELECT count(*) FROM public.telegram_surf_ad_ledger WHERE task_id = v_task_id) <> 0 THEN
    RAISE EXCEPTION 'Safe Surf Ad recovery changed financial state or failed: %', v_result;
  END IF;
  v_result := public.restore_telegram_surf_ad_pending_approval(99882, v_public_campaign_id);
  IF v_result->>'duplicate' <> 'true' THEN
    RAISE EXCEPTION 'Surf Ad recovery is not idempotent: %', v_result;
  END IF;

  BEGIN
    UPDATE public.sponsored_tasks SET status = 'active', starts_at = now() WHERE id = v_task_id;
    RAISE EXCEPTION 'Direct activation bypassed the Surf Ad approval guard';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM = 'Direct activation bypassed the Surf Ad approval guard' THEN RAISE; END IF;
    IF SQLERRM NOT LIKE '%Surf Ad task activation requires%' THEN RAISE; END IF;
  END;

  UPDATE public.advertisers SET wallet_balance = 0.1
  WHERE user_id = '00000000-0000-0000-0000-000000009981';
  BEGIN
    PERFORM public.review_telegram_surf_ad(99882, v_task_id, 'approve', NULL);
    RAISE EXCEPTION 'Surf Ad approval unexpectedly passed with insufficient balance';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM = 'Surf Ad approval unexpectedly passed with insufficient balance' THEN RAISE; END IF;
    IF SQLERRM NOT LIKE '%lacks Advertising Balance%' THEN RAISE; END IF;
  END;
  IF (SELECT status FROM public.sponsored_tasks WHERE id = v_task_id) <> 'pending_approval'
     OR (SELECT status FROM public.campaigns WHERE id =
       (SELECT campaign_id FROM public.telegram_surf_ad_campaigns WHERE task_id = v_task_id)) <> 'draft'
     OR (SELECT count(*) FROM public.telegram_surf_ad_ledger WHERE task_id = v_task_id) <> 0 THEN
    RAISE EXCEPTION 'Failed Surf Ad approval did not roll back atomically';
  END IF;
  UPDATE public.advertisers SET wallet_balance = 0.8
  WHERE user_id = '00000000-0000-0000-0000-000000009981';

  v_wizard := public.start_telegram_surf_ad_wizard(
    '00000000-0000-0000-0000-000000009984', 99884
  );
  v_draft := jsonb_build_object(
    'title', 'Surf $0.799 budget test',
    'description', '',
    'destination_url', 'https://example.com/surf',
    'viewing_mode', 'iframe',
    'cpc_usd', 0.1,
    'budget_usd', 0.799,
    'countries', jsonb_build_array(),
    'max_completions', 1,
    'viewing_duration_seconds', 1,
    'vpn_exclusion_requested', false
  );
  v_result := public.save_telegram_surf_ad_wizard(
    '00000000-0000-0000-0000-000000009984', 99884,
    (v_wizard->>'wizard_id')::uuid, 0, 'review', v_draft
  );
  v_result := public.submit_telegram_surf_ad_wizard(
    '00000000-0000-0000-0000-000000009984', 99884,
    (v_wizard->>'wizard_id')::uuid
  );
  IF v_result->>'status' <> 'pending_approval'
     OR (SELECT wallet_balance FROM public.advertisers
         WHERE user_id = '00000000-0000-0000-0000-000000009984') <> 1.0 THEN
    RAISE EXCEPTION '$0.799 campaign did not submit or reserved funds before approval: %', v_result;
  END IF;
  v_paused_task_id := (v_result->>'task_id')::uuid;
  SELECT public_campaign_id INTO v_paused_public_id
  FROM public.telegram_surf_ad_campaigns WHERE task_id = v_paused_task_id;
  PERFORM public.test_set_invalid_surf_ad_state(v_paused_task_id, 'paused');
  v_result := public.restore_telegram_surf_ad_pending_approval(99882, v_paused_public_id);
  IF v_result->>'success' <> 'true' OR v_result->>'status' <> 'pending_approval'
     OR (SELECT wallet_balance FROM public.advertisers
         WHERE user_id = '00000000-0000-0000-0000-000000009984') <> 1.0
     OR (SELECT count(*) FROM public.telegram_surf_ad_ledger WHERE task_id = v_paused_task_id) <> 0 THEN
    RAISE EXCEPTION 'Paused Surf Ad recovery changed financial state or failed: %', v_result;
  END IF;

  v_wizard := public.start_telegram_surf_ad_wizard(
    '00000000-0000-0000-0000-000000009983', 99883
  );
  v_draft := jsonb_build_object(
    'title', 'Insufficient balance test',
    'description', '',
    'destination_url', 'https://example.com/surf',
    'viewing_mode', 'iframe',
    'cpc_usd', 0.1,
    'budget_usd', 0.15,
    'countries', jsonb_build_array(),
    'max_completions', 1,
    'viewing_duration_seconds', 1,
    'vpn_exclusion_requested', false
  );
  v_result := public.save_telegram_surf_ad_wizard(
    '00000000-0000-0000-0000-000000009983', 99883,
    (v_wizard->>'wizard_id')::uuid, 0, 'review', v_draft
  );
  BEGIN
    PERFORM public.submit_telegram_surf_ad_wizard(
      '00000000-0000-0000-0000-000000009983', 99883,
      (v_wizard->>'wizard_id')::uuid
    );
    RAISE EXCEPTION 'Insufficient Advertising Balance unexpectedly submitted';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM = 'Insufficient Advertising Balance unexpectedly submitted' THEN RAISE; END IF;
    IF SQLERRM NOT LIKE '%Advertising Balance is insufficient%' THEN RAISE; END IF;
  END;

  v_wizard := public.start_telegram_surf_ad_wizard(
    '00000000-0000-0000-0000-000000009981', 99881
  );
  v_draft := jsonb_build_object('countries', jsonb_build_array());
  v_result := public.save_telegram_surf_ad_wizard(
    '00000000-0000-0000-0000-000000009981', 99881,
    (v_wizard->>'wizard_id')::uuid, 0, 'geography', v_draft
  );
  IF v_result->>'success' <> 'true' OR v_result->>'step' <> 'geography' THEN
    RAISE EXCEPTION 'Worldwide choice did not reach geography: %', v_result;
  END IF;
  v_result := public.save_telegram_surf_ad_wizard(
    '00000000-0000-0000-0000-000000009981', 99881,
    (v_wizard->>'wizard_id')::uuid, 1, 'vpn_exclusion', v_draft
  );
  IF v_result->>'success' <> 'true' OR v_result->>'step' <> 'vpn_exclusion'
     OR jsonb_array_length(v_result->'draft'->'countries') <> 0 THEN
    RAISE EXCEPTION 'Worldwide geography choice did not advance correctly: %', v_result;
  END IF;

  v_result := public.telegram_surf_ad_next(
    '00000000-0000-0000-0000-000000009981', 99881, 'US', v_token_hash
  );
  IF v_result->>'success' <> 'false' THEN
    RAISE EXCEPTION 'Pending Surf Ad was available to earners: %', v_result;
  END IF;

  v_result := public.review_telegram_surf_ad(
    99882, v_task_id, 'approve', NULL
  );
  IF v_result->>'status' <> 'active' THEN
    RAISE EXCEPTION 'Surf Ad approval failed: %', v_result;
  END IF;
  IF (SELECT wallet_balance FROM public.advertisers
      WHERE user_id = '00000000-0000-0000-0000-000000009981') <> 0.65 THEN
    RAISE EXCEPTION 'Surf Ad budget was not reserved at approval';
  END IF;
  IF (SELECT status FROM public.campaigns WHERE id =
      (SELECT campaign_id FROM public.telegram_surf_ad_campaigns WHERE task_id = v_task_id)) <> 'active'
     OR (SELECT starts_at FROM public.sponsored_tasks WHERE id = v_task_id) IS NULL
     OR (SELECT starts_at FROM public.campaigns WHERE id =
       (SELECT campaign_id FROM public.telegram_surf_ad_campaigns WHERE task_id = v_task_id)) IS NULL
     OR (SELECT pricing_snapshot IS NULL FROM public.telegram_surf_ad_campaigns WHERE task_id = v_task_id)
     OR (SELECT count(*) FROM public.telegram_surf_ad_ledger
         WHERE task_id = v_task_id AND entry_type = 'reservation') <> 1
     OR (SELECT max_participants FROM public.sponsored_tasks WHERE id = v_task_id) <> 1
     OR (SELECT target_count FROM public.sponsored_tasks WHERE id = v_task_id) <> 1 THEN
    RAISE EXCEPTION 'Initial Surf Ad capacity did not reflect the reserved budget';
  END IF;

  v_result := public.review_telegram_surf_ad(99882, v_task_id, 'approve', NULL);
  IF v_result->>'duplicate' <> 'true'
     OR (SELECT wallet_balance FROM public.advertisers
         WHERE user_id = '00000000-0000-0000-0000-000000009981') <> 0.65
     OR (SELECT count(*) FROM public.telegram_surf_ad_ledger
         WHERE task_id = v_task_id AND entry_type = 'reservation') <> 1 THEN
    RAISE EXCEPTION 'Duplicate Surf Ad approval changed funding or ledger state';
  END IF;
  PERFORM public.manage_telegram_surf_ad(
    '00000000-0000-0000-0000-000000009981', 99881, v_task_id,
    'pause', NULL, NULL, NULL
  );
  PERFORM public.manage_telegram_surf_ad(
    '00000000-0000-0000-0000-000000009981', 99881, v_task_id,
    'resume', NULL, NULL, NULL
  );
  IF (SELECT status FROM public.sponsored_tasks WHERE id = v_task_id) <> 'active'
     OR (SELECT status FROM public.campaigns WHERE id =
       (SELECT campaign_id FROM public.telegram_surf_ad_campaigns WHERE task_id = v_task_id)) <> 'active' THEN
    RAISE EXCEPTION 'Funded Surf Ad could not safely resume';
  END IF;

  v_result := public.manage_telegram_surf_ad(
    '00000000-0000-0000-0000-000000009981', 99881, v_task_id,
    'fund', 0.24, NULL,
    format('surf-fund:%s:%s:%s', v_task_id, 99881, 1)
  );
  IF v_result->>'success' <> 'true'
    OR (SELECT max_participants FROM public.sponsored_tasks WHERE id = v_task_id) <> 3 THEN
    RAISE EXCEPTION 'Additional Surf Ad funding did not increase completion capacity';
  END IF;

  v_result := public.manage_telegram_surf_ad(
    '00000000-0000-0000-0000-000000009981', 99881, v_task_id,
    'fund', 0.24, NULL,
    format('surf-fund:%s:%s:%s', v_task_id, 99881, 2)
  );
  IF v_result->>'success' <> 'true'
     OR (SELECT max_participants FROM public.sponsored_tasks WHERE id = v_task_id) <> 4 THEN
    RAISE EXCEPTION 'Surf Ad funding exceeded the advertiser completion limit';
  END IF;

  v_result := public.telegram_surf_ad_next(
    '00000000-0000-0000-0000-000000009981', 99881, 'CA', repeat('c', 64)
  );
  IF v_result->>'success' <> 'false' THEN
    RAISE EXCEPTION 'Specific-country Surf Ad ignored geography targeting';
  END IF;

  UPDATE public.sponsored_tasks
  SET country_targeting = ARRAY['NG']::text[]
  WHERE id = v_task_id;
  v_result := public.telegram_surf_ad_next(
    '00000000-0000-0000-0000-000000009981', 99881, NULL, repeat('1', 64)
  );
  IF v_result->>'success' <> 'false'
     OR v_result->>'reason' <> 'country_verification_required' THEN
    RAISE EXCEPTION 'Unknown-country targeted Surf Ad did not request verification: %', v_result;
  END IF;
  UPDATE public.sponsored_tasks
  SET country_targeting = ARRAY[]::text[]
  WHERE id = v_task_id;
  v_result := public.telegram_surf_ad_next(
    '00000000-0000-0000-0000-000000009981', 99881, NULL, repeat('2', 64)
  );
  IF v_result->>'success' <> 'true' THEN
    RAISE EXCEPTION 'Unknown-country earner could not discover an unrestricted Surf Ad: %', v_result;
  END IF;
  UPDATE public.telegram_surf_ad_visit_sessions
  SET status = 'skipped'
  WHERE id = (v_result->>'session_id')::uuid;
  UPDATE public.telegram_surf_ad_browse_sessions
  SET current_visit_session_id = NULL, updated_at = now()
  WHERE profile_id = '00000000-0000-0000-0000-000000009981';
  UPDATE public.sponsored_tasks
  SET country_targeting = ARRAY['US', 'GB']::text[]
  WHERE id = v_task_id;
  UPDATE public.sponsored_tasks
  SET country_targeting = ARRAY['NG']::text[]
  WHERE id = v_task_id;
  PERFORM public.persist_server_verified_country(
    '00000000-0000-0000-0000-000000009981', 'NG', 'vercel_ip_country'
  );
  v_result := public.telegram_surf_ad_next(
    '00000000-0000-0000-0000-000000009981', 99881, 'NG', repeat('3', 64)
  );
  IF v_result->>'success' <> 'true' THEN
    RAISE EXCEPTION 'Verified Nigerian earner could not discover an NG Surf Ad: %', v_result;
  END IF;
  UPDATE public.telegram_surf_ad_visit_sessions
  SET status = 'skipped'
  WHERE id = (v_result->>'session_id')::uuid;
  UPDATE public.telegram_surf_ad_browse_sessions
  SET current_visit_session_id = NULL, updated_at = now()
  WHERE profile_id = '00000000-0000-0000-0000-000000009981';
  v_result := public.telegram_surf_ad_next(
    '00000000-0000-0000-0000-000000009981', 99881, 'US', repeat('4', 64)
  );
  IF v_result->>'success' <> 'false' THEN
    RAISE EXCEPTION 'Verified earner from another country could discover an NG Surf Ad';
  END IF;
  UPDATE public.sponsored_tasks
  SET country_targeting = ARRAY['US', 'GB']::text[]
  WHERE id = v_task_id;

  v_result := public.telegram_surf_ad_next(
    '00000000-0000-0000-0000-000000009981', 99881, 'US', v_token_hash
  );
  IF v_result->>'success' <> 'true'
     OR v_result->>'viewing_mode' <> 'iframe' THEN
    RAISE EXCEPTION 'Approved Surf Ad was not discoverable in its saved mode: %', v_result;
  END IF;
  UPDATE public.telegram_surf_ad_visit_sessions
  SET status = 'skipped'
  WHERE id = (v_result->>'session_id')::uuid;
  UPDATE public.telegram_surf_ad_browse_sessions
  SET current_visit_session_id = NULL, updated_at = now()
  WHERE profile_id = '00000000-0000-0000-0000-000000009981';
  UPDATE public.telegram_surf_ad_campaigns
  SET viewing_mode = 'new_tab'
  WHERE task_id = v_task_id;
  UPDATE public.telegram_surf_ad_visit_sessions
  SET status = 'skipped'
  WHERE id = (v_result->>'session_id')::uuid;
  UPDATE public.telegram_surf_ad_browse_sessions
  SET current_visit_session_id = NULL, updated_at = now()
  WHERE profile_id = '00000000-0000-0000-0000-000000009981';
  v_token_hash := repeat('f', 64);
  v_result := public.telegram_surf_ad_next(
    '00000000-0000-0000-0000-000000009981', 99881, 'US', repeat('e', 64)
  );
  IF v_result->>'success' <> 'true'
     OR v_result->>'viewing_mode' <> 'new_tab' THEN
    RAISE EXCEPTION 'Approved New Tab Surf Ad was not discoverable: %', v_result;
  END IF;
  UPDATE public.telegram_surf_ad_campaigns
  SET viewing_mode = 'iframe'
  WHERE task_id = v_task_id;
  UPDATE public.telegram_surf_ad_visit_sessions
  SET status = 'skipped'
  WHERE id = (v_result->>'session_id')::uuid;
  UPDATE public.telegram_surf_ad_browse_sessions
  SET current_visit_session_id = NULL, updated_at = now()
  WHERE profile_id = '00000000-0000-0000-0000-000000009981';
  v_result := public.telegram_surf_ad_next(
    '00000000-0000-0000-0000-000000009981', 99881, 'US', v_token_hash
  );
  IF v_result->>'success' <> 'true'
     OR v_result->>'viewing_mode' <> 'iframe' THEN
    RAISE EXCEPTION 'Approved Iframe Surf Ad was not rediscoverable after New Tab check: %', v_result;
  END IF;
  v_session_id := (v_result->>'session_id')::uuid;
  IF (SELECT public_campaign_id FROM public.telegram_surf_ad_visit_sessions WHERE id = v_session_id)
       <> v_public_campaign_id THEN
    RAISE EXCEPTION 'Surf Ad visit was not bound to its public campaign ID';
  END IF;

  INSERT INTO public.telegram_surf_ad_reports(
    task_id, public_campaign_id, profile_id, telegram_user_id, reason
  ) VALUES (
    v_task_id, v_public_campaign_id,
    '00000000-0000-0000-0000-000000009981', 99881, 'broken_website'
  );
  BEGIN
    INSERT INTO public.telegram_surf_ad_reports(
      task_id, public_campaign_id, profile_id, telegram_user_id, reason
    ) VALUES (
      v_task_id, v_public_campaign_id,
      '00000000-0000-0000-0000-000000009981', 99881, 'misleading_content'
    );
    RAISE EXCEPTION 'Duplicate active Surf Ad report unexpectedly accepted';
  EXCEPTION WHEN unique_violation THEN
    NULL;
  END;

  v_result := public.start_telegram_surf_ad_visit(v_token_hash, 'iframe');
  IF v_result->>'success' <> 'true' THEN
    RAISE EXCEPTION 'Authorized Surf Ad viewer session did not start: %', v_result;
  END IF;
  v_result := public.heartbeat_telegram_surf_ad_visit(v_public_campaign_id, v_token_hash);
  IF v_result->>'success' <> 'true' THEN
    RAISE EXCEPTION 'Authorized Surf Ad heartbeat did not update the visit: %', v_result;
  END IF;
  BEGIN
    PERFORM public.complete_telegram_surf_ad_visit(
      '00000000-0000-0000-0000-000000009981', 99881, v_session_id
    );
    RAISE EXCEPTION 'Surf Ad completed before the server-side viewing duration elapsed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM = 'Surf Ad completed before the server-side viewing duration elapsed' THEN
      RAISE;
    END IF;
  END;

  UPDATE public.telegram_surf_ad_visit_sessions
  SET started_at = now() - interval '2 seconds'
  WHERE id = v_session_id;
  v_result := public.complete_telegram_surf_ad_visit_by_public_id(
    v_public_campaign_id, v_token_hash
  );
  IF v_result->>'success' <> 'true' THEN
    RAISE EXCEPTION 'Eligible Surf Ad completion failed: %', v_result;
  END IF;
  v_reward := (v_result->>'reward_fcx')::numeric;
  SELECT earned_balance INTO v_balance FROM public.profiles
  WHERE id = '00000000-0000-0000-0000-000000009981';
  IF v_balance <> v_reward THEN
    RAISE EXCEPTION 'Surf Ad reward was not credited exactly once';
  END IF;

  v_result := public.complete_telegram_surf_ad_visit_by_public_id(
    v_public_campaign_id, v_token_hash
  );
  IF v_result->>'duplicate' <> 'true'
     OR (SELECT earned_balance FROM public.profiles
         WHERE id = '00000000-0000-0000-0000-000000009981') <> v_reward THEN
    RAISE EXCEPTION 'Duplicate Surf Ad completion credited another reward';
  END IF;
  v_result := public.telegram_surf_ad_next(
    '00000000-0000-0000-0000-000000009981', 99881, 'US', repeat('d', 64)
  );
  IF v_result->>'success' <> 'false' THEN
    RAISE EXCEPTION 'Completed Surf Ad was rediscovered for the same user';
  END IF;

  v_result := public.create_telegram_surf_ad_deletion_confirmation(
    '00000000-0000-0000-0000-000000009981', 99881, v_task_id,
    (SELECT campaign_id FROM public.telegram_surf_ad_campaigns WHERE task_id = v_task_id),
    'delete'
  );
  IF v_result->>'success' <> 'true' THEN
    RAISE EXCEPTION 'Surf Ad deletion confirmation was not created';
  END IF;
  v_result := public.manage_telegram_surf_ad(
    '00000000-0000-0000-0000-000000009981', 99881, v_task_id,
    'delete', NULL, NULL, NULL,
    (SELECT campaign_id FROM public.telegram_surf_ad_campaigns WHERE task_id = v_task_id),
    (v_result->>'token')::uuid
  );
  IF (v_result->>'refunded_usd')::numeric <> 0.51
     OR (SELECT wallet_balance FROM public.advertisers
         WHERE user_id = '00000000-0000-0000-0000-000000009981') <> 0.68 THEN
    RAISE EXCEPTION 'Surf Ad deletion did not refund the unused budget exactly once';
  END IF;
END;
$body$;
  $test$,
  'Surf Ad campaign approval, funding, visit verification, reward, and refund are atomic'
);

SELECT * FROM finish();
ROLLBACK;
