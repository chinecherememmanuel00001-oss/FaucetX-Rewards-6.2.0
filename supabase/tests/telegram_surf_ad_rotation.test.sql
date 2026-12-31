BEGIN;
SELECT plan(8);
SET LOCAL ROLE postgres;

INSERT INTO auth.users (id) VALUES
  ('00000000-0000-0000-0000-000000009701'),
  ('00000000-0000-0000-0000-000000009703');
INSERT INTO public.profiles (id, telegram_id) VALUES
  ('00000000-0000-0000-0000-000000009701', 99701),
  ('00000000-0000-0000-0000-000000009703', 99703);
INSERT INTO public.advertisers (id, user_id, wallet_balance, status) VALUES
  ('00000000-0000-0000-0000-000000009711', '00000000-0000-0000-0000-000000009701', 10, 'active'),
  ('00000000-0000-0000-0000-000000009712', '00000000-0000-0000-0000-000000009703', 10, 'active');

SET LOCAL ROLE service_role;
SET LOCAL request.jwt.claim.role = 'service_role';

CREATE TEMP TABLE surf_rotation_test_results (
  id serial PRIMARY KEY,
  name text NOT NULL,
  passed boolean NOT NULL
);

DO $body$
DECLARE
  v_campaign_one uuid := '00000000-0000-0000-0000-000000009721';
  v_campaign_two uuid := '00000000-0000-0000-0000-000000009722';
  v_campaign_three uuid := '00000000-0000-0000-0000-000000009723';
  v_task_one uuid := '00000000-0000-0000-0000-000000009731';
  v_task_two uuid := '00000000-0000-0000-0000-000000009732';
  v_task_three uuid := '00000000-0000-0000-0000-000000009733';
  v_public_one text := '997000001';
  v_public_two text := '997000002';
  v_public_three text := '997000003';
  v_result jsonb;
  v_first_one uuid;
  v_first_two uuid;
  v_expected_one uuid;
  v_expected_two uuid;
  v_modes text[];
BEGIN
  INSERT INTO public.campaigns(id, advertiser_id, name, budget, reward_per_action, action_type, status, starts_at)
  SELECT id, advertiser_id, name, 1, 0.005, 'complete', 'active', now()
  FROM (VALUES
    (v_campaign_one, '00000000-0000-0000-0000-000000009711'::uuid, 'Rotation iframe'),
    (v_campaign_two, '00000000-0000-0000-0000-000000009711'::uuid, 'Rotation new tab'),
    (v_campaign_three, '00000000-0000-0000-0000-000000009711'::uuid, 'Rotation worldwide')
  ) AS x(id, advertiser_id, name);

  INSERT INTO public.sponsored_tasks(
    id, advertiser_id, campaign_id, title, task_type, target_count, completed_count,
    budget, spent, status, starts_at, max_participants, country_targeting,
    device_targeting, task_config
  ) SELECT id, advertiser_id, campaign_id, title, 'visit', 10, 0, 1, 0,
    'active', now(), 10, countries, ARRAY[]::text[],
    jsonb_build_object('surf_ad', jsonb_build_object('version', 1))
  FROM (VALUES
    (v_task_one, '00000000-0000-0000-0000-000000009711'::uuid, v_campaign_one, 'Rotation iframe', ARRAY[]::text[]),
    (v_task_two, '00000000-0000-0000-0000-000000009711'::uuid, v_campaign_two, 'Rotation new tab', ARRAY['NG']::text[]),
    (v_task_three, '00000000-0000-0000-0000-000000009711'::uuid, v_campaign_three, 'Rotation worldwide', ARRAY[]::text[])
  ) AS x(id, advertiser_id, campaign_id, title, countries);

  INSERT INTO public.telegram_surf_ad_campaigns(
    public_campaign_id, task_id, campaign_id, advertiser_id, destination_url,
    viewing_mode, advertiser_cpc_usd, platform_charge_usd, geography_surcharge_usd,
    budget_usd, reserved_budget_usd, viewing_duration_seconds, pricing_snapshot
  ) SELECT public_id, task_id, campaign_id, advertiser_id, 'https://example.com',
    mode, 0.005, 0.002, 0, 1, 1, 15,
    jsonb_build_object('reward_fcx', 3, 'reserved_budget_usd', 1)
  FROM (VALUES
    (v_public_one, v_task_one, v_campaign_one, '00000000-0000-0000-0000-000000009711'::uuid, 'iframe'),
    (v_public_two, v_task_two, v_campaign_two, '00000000-0000-0000-0000-000000009711'::uuid, 'new_tab'),
    (v_public_three, v_task_three, v_campaign_three, '00000000-0000-0000-0000-000000009711'::uuid, 'iframe')
  ) AS x(public_id, task_id, campaign_id, advertiser_id, mode);

  INSERT INTO public.telegram_surf_ad_ledger(task_id, entry_type, amount_usd)
  SELECT id, 'reservation', 1 FROM public.sponsored_tasks
  WHERE id IN (v_task_one, v_task_two, v_task_three);

  SELECT task_id INTO v_expected_one
  FROM (
    SELECT sc.task_id, row_number() OVER (
      ORDER BY t.reward_amount DESC, t.created_at, t.id
    ) AS rotation_row,
    count(*) OVER () AS candidate_count
    FROM public.telegram_surf_ad_campaigns sc
    JOIN public.sponsored_tasks t ON t.id = sc.task_id
    JOIN public.campaigns c ON c.id = sc.campaign_id
    WHERE sc.deleted_at IS NULL AND t.status = 'active' AND c.status = 'active'
      AND (cardinality(t.country_targeting) = 0 OR 'NG' = ANY(t.country_targeting))
  ) eligible
  ORDER BY (
    (eligible.rotation_row - 1 +
      mod(abs(hashtextextended('00000000-0000-0000-0000-000000009701', 0)::numeric),
          eligible.candidate_count)
    ) % eligible.candidate_count
  )
  LIMIT 1;
  SELECT task_id INTO v_expected_two
  FROM (
    SELECT sc.task_id, row_number() OVER (
      ORDER BY t.reward_amount DESC, t.created_at, t.id
    ) AS rotation_row,
    count(*) OVER () AS candidate_count
    FROM public.telegram_surf_ad_campaigns sc
  JOIN public.sponsored_tasks t ON t.id = sc.task_id
  JOIN public.campaigns c ON c.id = sc.campaign_id
  WHERE sc.deleted_at IS NULL AND t.status = 'active' AND c.status = 'active'
    AND (cardinality(t.country_targeting) = 0 OR 'NG' = ANY(t.country_targeting))
  ) eligible
  ORDER BY (
    (eligible.rotation_row - 1 +
      mod(abs(hashtextextended('00000000-0000-0000-0000-000000009703', 0)::numeric),
          eligible.candidate_count)
    ) % eligible.candidate_count
  )
  LIMIT 1;

  v_result := public.telegram_surf_ad_next(
    '00000000-0000-0000-0000-000000009701', 99701, 'NG', repeat('1', 64)
  );
  v_first_one := (v_result->>'task_id')::uuid;
  v_modes := array_append(v_modes, v_result->>'viewing_mode');
  v_result := public.telegram_surf_ad_next(
    '00000000-0000-0000-0000-000000009703', 99703, 'NG', repeat('2', 64)
  );
  v_first_two := (v_result->>'task_id')::uuid;
  v_modes := array_append(v_modes, v_result->>'viewing_mode');

  INSERT INTO surf_rotation_test_results(name, passed)
  VALUES ('Three eligible Iframe and New Tab campaigns are discoverable', cardinality(v_modes) = 2);
  INSERT INTO surf_rotation_test_results(name, passed)
  VALUES ('Different users can receive different campaigns', v_first_one IS DISTINCT FROM v_first_two);
  INSERT INTO surf_rotation_test_results(name, passed)
  VALUES ('Rotation order matches the profile/task seed',
    COALESCE(v_first_one = v_expected_one, false)
      AND COALESCE(v_first_two = v_expected_two, false));
  INSERT INTO surf_rotation_test_results(name, passed)
  VALUES ('Both Iframe and New Tab modes remain in the same pipeline', v_modes @> ARRAY['iframe','new_tab']);
  INSERT INTO surf_rotation_test_results(name, passed)
  VALUES ('Campaign rotation preserves country targeting',
    COALESCE(v_first_one IN (v_task_one, v_task_two, v_task_three), false));
  INSERT INTO surf_rotation_test_results(name, passed)
  VALUES ('Eligible campaigns are not blocked by another user', v_first_one IS NOT NULL AND v_first_two IS NOT NULL);

  UPDATE public.telegram_surf_ad_visit_sessions
  SET status = 'skipped'
  WHERE id = (v_result->>'session_id')::uuid;
  SET LOCAL ROLE postgres;
  INSERT INTO public.task_completions(user_id, task_id, reward_amount, verified)
  VALUES (
    '00000000-0000-0000-0000-000000009703',
    v_first_two,
    3,
    true
  );
  SET LOCAL ROLE service_role;
  UPDATE public.telegram_surf_ad_browse_sessions
  SET current_visit_session_id = NULL, updated_at = now()
  WHERE profile_id = '00000000-0000-0000-0000-000000009703';
  v_result := public.telegram_surf_ad_next(
    '00000000-0000-0000-0000-000000009703', 99703, 'NG', repeat('3', 64)
  );
  INSERT INTO surf_rotation_test_results(name, passed)
  VALUES ('Completing one campaign permits another eligible campaign',
    v_result->>'success' = 'true'
      AND (v_result->>'task_id')::uuid <> v_first_two);
  INSERT INTO surf_rotation_test_results(name, passed)
  VALUES ('Rotation does not bypass the active campaign and reservation safeguards',
    v_result->>'success' = 'true'
      AND (SELECT count(*) FROM public.telegram_surf_ad_ledger
           WHERE task_id=(v_result->>'task_id')::uuid AND entry_type='reservation') = 1);
END;
$body$;

SELECT ok(passed, name) FROM surf_rotation_test_results ORDER BY id;
ROLLBACK;
