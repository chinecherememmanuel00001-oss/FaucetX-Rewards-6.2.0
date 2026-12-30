BEGIN;

SELECT plan(48);

SET LOCAL request.jwt.claim.role = 'service_role';

INSERT INTO auth.users (id) VALUES
  ('00000000-0000-0000-0000-000000009501'),
  ('00000000-0000-0000-0000-000000009502'),
  ('00000000-0000-0000-0000-000000009503'),
  ('00000000-0000-0000-0000-000000009504'),
  ('00000000-0000-0000-0000-000000009505'),
  ('00000000-0000-0000-0000-000000009506');
INSERT INTO public.profiles (id, telegram_id, first_name, wallet_balance)
VALUES
  ('00000000-0000-0000-0000-000000009501', 99501, 'Advertiser', 0),
  ('00000000-0000-0000-0000-000000009502', 99502, 'Viewer One', 0),
  ('00000000-0000-0000-0000-000000009503', 99503, 'Viewer Two', 0),
  ('00000000-0000-0000-0000-000000009504', 99504, 'Viewer Banned', 0),
  ('00000000-0000-0000-0000-000000009505', 99505, 'Reviewer', 0),
  ('00000000-0000-0000-0000-000000009506', 99506, 'Second Advertiser', 0);
UPDATE public.profiles SET is_banned = true
WHERE id = '00000000-0000-0000-0000-000000009504';
INSERT INTO public.advertisers (user_id, wallet_balance, status)
VALUES
  ('00000000-0000-0000-0000-000000009501', 10, 'active'),
  ('00000000-0000-0000-0000-000000009506', 10, 'active');
INSERT INTO public.admin_users (user_id, role)
VALUES ('00000000-0000-0000-0000-000000009505', 'super_admin');

CREATE TEMP TABLE telegram_post_ad_test_state (
  key text PRIMARY KEY,
  value jsonb NOT NULL
);

DO $$
DECLARE
  v_result jsonb;
  v_campaign jsonb;
  v_open jsonb;
  v_claim jsonb;
  v_duplicate_claim jsonb;
  v_duplicate_submission jsonb;
  v_high_cost_submission jsonb;
  v_pricing_submission jsonb;
  v_below_minimum_reward jsonb;
  v_unauthorized jsonb;
  v_skip jsonb;
  v_report jsonb;
  v_browse_id uuid;
  v_version integer;
  v_task_id uuid;
  v_second_task_id uuid;
  v_session_id uuid;
  v_completion_id uuid;
  v_campaign_id uuid;
BEGIN
  UPDATE public.platform_settings
  SET exchange_rate_fcx_usd = 0.001, minimum_campaign_budget_usd = 0.10
  WHERE id = 1;

  PERFORM set_config(
    'request.jwt.claim.sub', '00000000-0000-0000-0000-000000009501', true
  );
  v_below_minimum_reward := public.create_post_ad_campaign(
    'Below minimum cost', 'This total cost is below the configured minimum',
    'https://example.com/below-minimum-cost', NULL, 0.0049, 0.10, 7, NULL
  );
  INSERT INTO telegram_post_ad_test_state VALUES ('below_minimum_reward', v_below_minimum_reward);
  v_pricing_submission := public.create_post_ad_campaign(
    'Pricing and idempotency', 'Checks total cost and duplicate reservation',
    'https://example.com/pricing-idempotency', NULL, 0.005, 0.10, 7,
    '00000000-0000-0000-0000-000000009510'
  );
  INSERT INTO telegram_post_ad_test_state VALUES ('pricing_submission', v_pricing_submission);
  v_duplicate_submission := public.create_post_ad_campaign(
    'Pricing and idempotency', 'Checks total cost and duplicate reservation',
    'https://example.com/pricing-idempotency', NULL, 0.005, 0.10, 7,
    '00000000-0000-0000-0000-000000009510'
  );
  INSERT INTO telegram_post_ad_test_state VALUES ('duplicate_submission', v_duplicate_submission);
  v_high_cost_submission := public.create_post_ad_campaign(
    'Higher verified-view cost', 'A higher total cost must deduct the same fixed platform charge',
    'https://example.com/higher-cost', NULL, 0.01, 0.10, 7,
    '00000000-0000-0000-0000-000000009511'
  );
  INSERT INTO telegram_post_ad_test_state VALUES ('high_cost_submission', v_high_cost_submission);

  v_result := public.create_post_ad_campaign(
    'Telegram Post A', 'Description for Telegram Post Ad A',
    'https://example.com/telegram-post-a',
    NULL,
    0.0269, 0.10, 7, NULL
  );
  IF v_result->>'success' <> 'true' THEN RAISE EXCEPTION 'Fixture campaign A creation failed: %', v_result; END IF;
  INSERT INTO telegram_post_ad_test_state VALUES ('campaign_a', v_result);

  v_result := public.create_post_ad_campaign(
    'Telegram Post B', 'Description for Telegram Post Ad B',
    'https://example.com/telegram-post-b',
    NULL,
    0.0269, 0.10, 7, NULL
  );
  IF v_result->>'success' <> 'true' THEN RAISE EXCEPTION 'Fixture campaign B creation failed: %', v_result; END IF;
  INSERT INTO telegram_post_ad_test_state VALUES ('campaign_b', v_result);

  v_result := public.create_post_ad_campaign(
    'Pending Telegram Post', 'Unapproved campaign must not be delivered',
    'https://example.com/pending-telegram-post',
    NULL,
    0.0269, 0.10, 7, NULL
  );
  IF v_result->>'success' <> 'true' THEN RAISE EXCEPTION 'Fixture pending campaign creation failed: %', v_result; END IF;
  INSERT INTO telegram_post_ad_test_state VALUES ('campaign_pending', v_result);

  PERFORM set_config(
    'request.jwt.claim.sub', '00000000-0000-0000-0000-000000009505', true
  );
  FOR v_campaign IN
    SELECT value FROM telegram_post_ad_test_state
    WHERE key IN ('campaign_a', 'campaign_b')
  LOOP
    v_result := public.manage_post_ad_campaign(
      (v_campaign->>'task_id')::uuid, 'approve', NULL
    );
    IF v_result->>'success' <> 'true' THEN
      RAISE EXCEPTION 'Fixture campaign approval failed: %', v_result;
    END IF;
  END LOOP;

  UPDATE public.campaigns
  SET post_ad_view_seconds = 5
  WHERE id IN (
    (SELECT (value->>'campaign_id')::uuid FROM telegram_post_ad_test_state WHERE key = 'campaign_a'),
    (SELECT (value->>'campaign_id')::uuid FROM telegram_post_ad_test_state WHERE key = 'campaign_b')
  );
  UPDATE public.sponsored_tasks
  SET task_config = jsonb_set(task_config, '{post_ad,view_seconds}', '5'::jsonb)
  WHERE id IN (
    (SELECT (value->>'task_id')::uuid FROM telegram_post_ad_test_state WHERE key = 'campaign_a'),
    (SELECT (value->>'task_id')::uuid FROM telegram_post_ad_test_state WHERE key = 'campaign_b')
  );

  v_result := public.telegram_post_ad_start(99502);
  IF v_result->>'success' <> 'true' OR v_result->>'no_posts' = 'true' THEN
    RAISE EXCEPTION 'Linked viewer did not receive an approved campaign: %', v_result;
  END IF;
  v_campaign := v_result->'campaign';
  v_browse_id := (v_result->>'browse_id')::uuid;
  v_version := (v_result->>'version')::integer;
  v_task_id := (v_campaign->>'task_id')::uuid;
  v_campaign_id := (v_campaign->>'campaign_id')::uuid;
  INSERT INTO telegram_post_ad_test_state VALUES (
    'viewer_one_browse',
    jsonb_build_object(
      'browse_id', v_browse_id,
      'version', v_version,
      'task_id', v_task_id,
      'campaign_id', v_campaign_id,
      'campaign', v_campaign
    )
  );

  v_open := public.telegram_post_ad_open(99502, v_browse_id, v_version);
  IF v_open->>'success' <> 'true' THEN RAISE EXCEPTION 'Telegram session could not open: %', v_open; END IF;
  v_session_id := (v_open->>'session_id')::uuid;
  INSERT INTO telegram_post_ad_test_state VALUES ('viewer_one_open', v_open);

  v_claim := public.telegram_post_ad_claim(
    99502, v_browse_id, (v_open->>'version')::integer
  );
  INSERT INTO telegram_post_ad_test_state VALUES ('viewer_one_early_claim', v_claim);
  IF v_claim->>'success' <> 'false' THEN RAISE EXCEPTION 'Early Telegram claim unexpectedly succeeded'; END IF;

  UPDATE public.task_sessions
  SET action_opened_at = now() - interval '7 seconds'
  WHERE id = v_session_id;
  v_claim := public.telegram_post_ad_claim(
    99502, v_browse_id, (v_open->>'version')::integer
  );
  IF v_claim->>'success' <> 'true' THEN RAISE EXCEPTION 'Eligible Telegram claim failed: %', v_claim; END IF;
  INSERT INTO telegram_post_ad_test_state VALUES ('viewer_one_claim', v_claim);
  INSERT INTO telegram_post_ad_test_state VALUES (
    'campaign_a_spent_after_claim',
    jsonb_build_object('spent', (
      SELECT spent FROM public.campaigns
      WHERE id = (SELECT (value->>'campaign_id')::uuid
                  FROM telegram_post_ad_test_state WHERE key = 'campaign_a')
    ))
  );
  SELECT completion_id INTO v_completion_id FROM public.task_sessions WHERE id = v_session_id;
  INSERT INTO telegram_post_ad_test_state VALUES (
    'viewer_one_completion', jsonb_build_object('id', v_completion_id)
  );
  v_duplicate_claim := public.telegram_post_ad_claim(
    99502, v_browse_id, (v_open->>'version')::integer
  );
  INSERT INTO telegram_post_ad_test_state VALUES ('viewer_one_duplicate_claim', v_duplicate_claim);
  v_unauthorized := public.telegram_post_ad_claim(
    99503, v_browse_id, (v_open->>'version')::integer
  );
  INSERT INTO telegram_post_ad_test_state VALUES ('cross_user_claim', v_unauthorized);

  v_result := public.telegram_post_ad_start(99503);
  IF v_result->>'success' <> 'true' OR v_result->>'no_posts' = 'true' THEN
    RAISE EXCEPTION 'Second linked viewer did not receive an eligible campaign: %', v_result;
  END IF;
  v_browse_id := (v_result->>'browse_id')::uuid;
  v_version := (v_result->>'version')::integer;
  v_task_id := (v_result->'campaign'->>'task_id')::uuid;
  v_open := public.telegram_post_ad_open(99503, v_browse_id, v_version);
  IF v_open->>'success' <> 'true' THEN RAISE EXCEPTION 'Second viewer session could not open'; END IF;
  v_skip := public.telegram_post_ad_skip(
    99503, v_browse_id, (v_open->>'version')::integer
  );
  IF v_skip->>'success' <> 'true' OR v_skip->>'no_posts' = 'true' THEN
    RAISE EXCEPTION 'Skip did not advance to the next eligible post: %', v_skip;
  END IF;
  IF (v_skip->'campaign'->>'task_id')::uuid = v_task_id THEN
    RAISE EXCEPTION 'Skipped campaign was delivered again in the same sequence';
  END IF;
  INSERT INTO telegram_post_ad_test_state VALUES ('skip_result', v_skip);

  v_report := public.telegram_post_ad_report(
    99503,
    (v_skip->>'browse_id')::uuid,
    (v_skip->>'version')::integer,
    'broken'
  );
  IF v_report->>'success' <> 'true' OR v_report->>'report_recorded' <> 'true' THEN
    RAISE EXCEPTION 'Post Ad report was not recorded: %', v_report;
  END IF;
  INSERT INTO telegram_post_ad_test_state VALUES ('report_result', v_report);

  SELECT (value->>'task_id')::uuid INTO v_second_task_id
  FROM telegram_post_ad_test_state WHERE key = 'campaign_pending';
  IF EXISTS (
    SELECT 1
    FROM public.get_available_post_ads() AS available(campaign)
    WHERE (available.campaign->>'task_id')::uuid = v_second_task_id
  ) THEN
    RAISE EXCEPTION 'Unapproved campaign appeared in available Post Ads';
  END IF;

  v_result := public.telegram_post_ad_start(99503);
  IF v_result->>'success' <> 'true' OR v_result->>'no_posts' = 'true' THEN
    RAISE EXCEPTION 'Viewer could not open a campaign for the budget-exhaustion test';
  END IF;
  v_browse_id := (v_result->>'browse_id')::uuid;
  v_open := public.telegram_post_ad_open(
    99503, v_browse_id, (v_result->>'version')::integer
  );
  IF v_open->>'success' <> 'true' THEN
    RAISE EXCEPTION 'Budget-exhaustion test session could not open';
  END IF;
  UPDATE public.task_sessions
  SET action_opened_at = now() - interval '7 seconds'
  WHERE id = (v_open->>'session_id')::uuid;
  UPDATE public.campaigns SET spent = budget
  WHERE id IN (
    (SELECT (value->>'campaign_id')::uuid FROM telegram_post_ad_test_state WHERE key = 'campaign_a'),
    (SELECT (value->>'campaign_id')::uuid FROM telegram_post_ad_test_state WHERE key = 'campaign_b')
  );
  v_claim := public.telegram_post_ad_claim(
    99503, v_browse_id, (v_open->>'version')::integer
  );
  INSERT INTO telegram_post_ad_test_state VALUES ('budget_exhausted_claim', v_claim);
  IF v_claim->>'success' <> 'false' THEN
    RAISE EXCEPTION 'Budget-exhausted campaign paid a Telegram claim';
  END IF;
  v_result := public.telegram_post_ad_start(99502);
  IF v_result->>'success' <> 'true' OR v_result->>'no_posts' <> 'true' THEN
    RAISE EXCEPTION 'Budget-exhausted campaigns were still delivered: %', v_result;
  END IF;
END;
$$;

SELECT ok(
  (SELECT (result->>'success')::boolean = false
     AND result->>'error' = 'Link an active FaucetX account before viewing sponsored posts'
   FROM (SELECT public.telegram_post_ad_start(999999999) AS result) rejected),
  'unlinked Telegram users receive a safe rejection'
);
SELECT ok(
  (SELECT (result->>'success')::boolean = false
     AND result->>'error' = 'Link an active FaucetX account before viewing sponsored posts'
   FROM (SELECT public.telegram_post_ad_start(99504) AS result) rejected),
  'banned Telegram users receive a safe rejection'
);
SELECT ok(
  (SELECT value->'campaign'->>'original_post_url' IN (
      'https://example.com/telegram-post-a',
      'https://example.com/telegram-post-b'
    )
   FROM telegram_post_ad_test_state WHERE key = 'viewer_one_browse'),
  'bot receives the original public post URL'
);
SELECT ok(
  (SELECT value->'campaign'->>'post_image_url' IS NULL
   FROM telegram_post_ad_test_state WHERE key = 'viewer_one_browse'),
  'campaign delivery handles the optional absence of a post image'
);
SELECT is(
  (SELECT (value->'campaign'->>'view_seconds')::integer
   FROM telegram_post_ad_test_state WHERE key = 'viewer_one_browse'),
  5,
  'configured viewing duration is returned by the server'
);
SELECT is(
  (SELECT s.user_id::text || ':' || s.status
   FROM telegram_post_ad_test_state state
   JOIN public.task_sessions s ON s.id = (state.value->>'session_id')::uuid
   JOIN public.profiles p ON p.telegram_id = 99502
   WHERE state.key = 'viewer_one_open'),
  '00000000-0000-0000-0000-000000009502:rewarded',
  'Telegram view session is owned by the linked FaucetX profile'
);
SELECT ok(
  (SELECT value->>'success' = 'false'
     AND (value->>'remaining_seconds')::integer > 0
   FROM telegram_post_ad_test_state WHERE key = 'viewer_one_early_claim'),
  'server rejects early reward claims and returns remaining duration'
);
SELECT ok(
  (SELECT value->>'success' = 'true'
     AND (value->>'reward_fcx')::numeric = 25
   FROM telegram_post_ad_test_state WHERE key = 'viewer_one_claim'),
  'eligible view is settled through the existing Post Ad claim RPC'
);
SELECT is(
  (SELECT earned_balance FROM public.profiles WHERE telegram_id = 99502),
  25::numeric,
  'valid claim credits the existing Earned Balance'
);
SELECT is(
  (SELECT wallet_balance FROM public.profiles WHERE telegram_id = 99502),
  0::numeric,
  'Post Ad settlement does not also credit the wallet balance'
);
SELECT is(
  (SELECT count(*) FROM public.task_completions
   WHERE id = (SELECT (value->>'id')::uuid FROM telegram_post_ad_test_state WHERE key = 'viewer_one_completion')),
  1::bigint,
  'existing task completion record is written exactly once'
);
SELECT is(
  (SELECT count(*) FROM private.post_ad_financial_ledger
   WHERE entry_type = 'view_reward'
     AND reference_id = (SELECT (value->>'id')::uuid FROM telegram_post_ad_test_state WHERE key = 'viewer_one_completion')),
  1::bigint,
  'existing advertiser financial ledger is settled exactly once'
);
SELECT is(
  (SELECT amount_usd FROM private.post_ad_financial_ledger
   WHERE entry_type = 'view_reward'
     AND reference_id = (SELECT (value->>'id')::uuid FROM telegram_post_ad_test_state WHERE key = 'viewer_one_completion')),
  0.025::numeric,
  'new settlement records only the user reward USD amount'
);
SELECT is(
  (SELECT amount_usd FROM private.post_ad_financial_ledger
   WHERE entry_type = 'platform_charge'
     AND reference_id = (SELECT (value->>'id')::uuid FROM telegram_post_ad_test_state WHERE key = 'viewer_one_completion')),
  0.0019::numeric,
  'new settlement records only the platform charge'
);
SELECT is(
  (SELECT (value->>'spent')::numeric
   FROM telegram_post_ad_test_state WHERE key = 'campaign_a_spent_after_claim'),
  0.0269::numeric,
  'campaign settlement accounts the full advertiser cost per verified view'
);
SELECT ok(
  (SELECT value->>'success' = 'false'
   FROM telegram_post_ad_test_state WHERE key = 'viewer_one_duplicate_claim')
  AND
  (SELECT earned_balance = 25
   FROM public.profiles WHERE telegram_id = 99502),
  'replayed claim cannot issue a second reward'
);
SELECT ok(
  (SELECT value->>'success' = 'false'
   FROM telegram_post_ad_test_state WHERE key = 'cross_user_claim'),
  'a Telegram user cannot claim another profile’s viewing session'
);
SELECT ok(
  (SELECT value->>'success' = 'true'
   FROM telegram_post_ad_test_state WHERE key = 'skip_result'),
  'skip advances without awarding a reward'
);
SELECT is(
  (SELECT count(*) FROM public.telegram_task_reports
   WHERE category = 'post_ad'
     AND campaign_id = (SELECT (value->'campaign'->>'campaign_id')::uuid
                        FROM telegram_post_ad_test_state WHERE key = 'skip_result')
     AND user_id = '00000000-0000-0000-0000-000000009503'),
  1::bigint,
  'report records campaign, task and Telegram profile'
);
SELECT ok(
  (SELECT value->>'report_recorded' = 'true'
   FROM telegram_post_ad_test_state WHERE key = 'report_result'),
  'report is confirmed and the campaign is excluded from subsequent browsing'
);
SELECT ok(
  (SELECT value->>'success' = 'false'
   FROM telegram_post_ad_test_state WHERE key = 'budget_exhausted_claim')
  AND
  (SELECT earned_balance = 0
   FROM public.profiles WHERE telegram_id = 99503),
  'an exhausted campaign cannot issue a claim or overspend its budget'
);
SELECT ok(
  NOT has_function_privilege(
    'authenticated',
    'public.telegram_post_ad_claim(bigint,uuid,integer)',
    'EXECUTE'
  )
  AND NOT has_function_privilege(
    'anon',
    'public.telegram_post_ad_claim(bigint,uuid,integer)',
    'EXECUTE'
  ),
  'ordinary and anonymous database roles cannot invoke Telegram settlement RPC'
);
SELECT ok(
  has_function_privilege(
    'authenticated',
    'public.claim_post_ad_view_reward(uuid)',
    'EXECUTE'
  ),
  'existing mini-app settlement permissions remain independently defined'
);
SELECT ok(
  (SELECT value->>'success' = 'false'
      AND value->>'error_code' = 'post_ad_cost_below_minimum'
   FROM telegram_post_ad_test_state WHERE key = 'below_minimum_reward'),
  'total advertiser costs below the configured minimum are rejected'
);
SELECT ok(
  (SELECT value->>'success' = 'true'
      AND (value->>'max_views')::integer = 20
      AND (value->>'cost_per_view_usd')::numeric = 0.005
   FROM telegram_post_ad_test_state WHERE key = 'pricing_submission')
  AND
  (SELECT value->>'success' = 'true' AND value->>'duplicate' = 'true'
   FROM telegram_post_ad_test_state WHERE key = 'duplicate_submission')
  AND
  (SELECT count(*) = 1 FROM private.post_ad_financial_ledger
   WHERE submission_key = '00000000-0000-0000-0000-000000009510'
     AND entry_type = 'reservation'),
  'total advertiser cost determines maximum views and duplicate submits reserve once'
);
SELECT ok(
  (SELECT value->>'success' = 'true'
      AND (value->>'max_views')::integer = 10
      AND (value->>'reward_fcx')::numeric = 8.1
      AND (value->>'user_reward_usd')::numeric = 0.0081
      AND (value->>'platform_charge_per_view_usd')::numeric = 0.0019
   FROM telegram_post_ad_test_state WHERE key = 'high_cost_submission'),
  'a $0.0100 cost allocates $0.0081 to user reward and $0.0019 to platform charge'
);
SELECT is(
  (SELECT wallet_balance FROM public.advertisers
   WHERE user_id = '00000000-0000-0000-0000-000000009501'),
  10 - 0.1 - 0.1 - 0.1 - 0.1 - 0.1::numeric,
  'duplicate submission does not deduct advertiser funds twice'
);

DO $$
DECLARE
  v_result jsonb;
  v_dashboard jsonb;
  v_control_task_id uuid;
  v_draft_id uuid;
BEGIN
  PERFORM set_config(
    'request.jwt.claim.sub', '00000000-0000-0000-0000-000000009506', true
  );
  v_result := public.create_post_ad_campaign(
    'Second advertiser campaign', 'Campaign used to verify advertiser isolation',
    'https://example.com/second-advertiser', NULL, 0.005, 0.10, 7, NULL
  );
  IF v_result->>'success' <> 'true' THEN
    RAISE EXCEPTION 'Second advertiser test campaign creation failed: %', v_result;
  END IF;
  INSERT INTO telegram_post_ad_test_state VALUES ('second_advertiser_campaign', v_result);

  PERFORM set_config(
    'request.jwt.claim.sub', '00000000-0000-0000-0000-000000009501', true
  );
  v_result := public.create_post_ad_campaign(
    'Advertiser dashboard controls', 'Campaign used to test advertiser pause and resume',
    'https://example.com/advertiser-dashboard-controls', NULL, 0.005, 0.10, 7, NULL
  );
  IF v_result->>'success' <> 'true' THEN
    RAISE EXCEPTION 'Advertiser dashboard control campaign creation failed: %', v_result;
  END IF;
  INSERT INTO telegram_post_ad_test_state VALUES ('advertiser_dashboard_controls', v_result);
  v_control_task_id := (v_result->>'task_id')::uuid;

  PERFORM set_config(
    'request.jwt.claim.sub', '00000000-0000-0000-0000-000000009505', true
  );
  v_result := public.manage_post_ad_campaign(v_control_task_id, 'approve', NULL);
  IF v_result->>'success' <> 'true' THEN
    RAISE EXCEPTION 'Dashboard control campaign approval failed: %', v_result;
  END IF;

  PERFORM set_config(
    'request.jwt.claim.sub', '00000000-0000-0000-0000-000000009501', true
  );
  v_dashboard := public.get_telegram_post_ad_advertiser_dashboard(
    '00000000-0000-0000-0000-000000009501', 99501
  );
  INSERT INTO telegram_post_ad_test_state VALUES ('advertiser_dashboard', v_dashboard);

  INSERT INTO public.telegram_advertiser_wizards(
    profile_id, telegram_user_id, campaign_type, step, draft, status
  ) VALUES (
    '00000000-0000-0000-0000-000000009501', 99501, 'post_ad', 'review',
    '{"title":"Saved Post Ad"}'::jsonb, 'saved_draft'
  ) RETURNING id INTO v_draft_id;
  v_result := public.resume_telegram_advertiser_wizard(
    '00000000-0000-0000-0000-000000009501', 99501, v_draft_id, 0
  );
  INSERT INTO telegram_post_ad_test_state VALUES ('post_ad_draft_resume', v_result);
END;
$$;

SELECT ok(
  EXISTS (
    SELECT 1
    FROM jsonb_array_elements(
      (SELECT value FROM telegram_post_ad_test_state WHERE key = 'advertiser_dashboard')
    ) campaign
    WHERE campaign->>'task_id' =
      (SELECT value->>'task_id' FROM telegram_post_ad_test_state WHERE key = 'advertiser_dashboard_controls')
  )
  AND NOT EXISTS (
    SELECT 1
    FROM jsonb_array_elements(
      (SELECT value FROM telegram_post_ad_test_state WHERE key = 'advertiser_dashboard')
    ) campaign
    WHERE campaign->>'task_id' =
      (SELECT value->>'task_id' FROM telegram_post_ad_test_state WHERE key = 'second_advertiser_campaign')
  ),
  'dashboard retrieval includes owned Post Ads and excludes another advertiser'
);
SELECT ok(
  (SELECT
    (campaign->>'completed_views')::integer = (
      SELECT count(*) FROM private.post_ad_financial_ledger l
      WHERE l.campaign_id = (
        SELECT (value->>'campaign_id')::uuid
        FROM telegram_post_ad_test_state WHERE key = 'campaign_a'
      )
        AND l.entry_type = 'view_reward'
    )
    AND (campaign->>'view_reward_spend_usd')::numeric = (
      SELECT COALESCE(sum(amount_usd), 0) FROM private.post_ad_financial_ledger l
      WHERE l.campaign_id = (
        SELECT (value->>'campaign_id')::uuid
        FROM telegram_post_ad_test_state WHERE key = 'campaign_a'
      )
        AND l.entry_type = 'view_reward'
    )
    AND (campaign->>'platform_charge_spend_usd')::numeric = (
      SELECT COALESCE(sum(amount_usd), 0) FROM private.post_ad_financial_ledger l
      WHERE l.campaign_id = (
        SELECT (value->>'campaign_id')::uuid
        FROM telegram_post_ad_test_state WHERE key = 'campaign_a'
      )
        AND l.entry_type = 'platform_charge'
    )
    AND (campaign->>'today_verified_views')::integer = (
      SELECT count(*) FROM private.post_ad_financial_ledger l
      WHERE l.campaign_id = (
        SELECT (value->>'campaign_id')::uuid
        FROM telegram_post_ad_test_state WHERE key = 'campaign_a'
      )
        AND l.entry_type = 'view_reward'
        AND l.created_at >= date_trunc('day', now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC'
    )
   FROM jsonb_array_elements(
     (SELECT value FROM telegram_post_ad_test_state WHERE key = 'advertiser_dashboard')
   ) campaign
   WHERE campaign->>'task_id' =
     (SELECT value->>'task_id' FROM telegram_post_ad_test_state WHERE key = 'campaign_a')),
  'dashboard spend and verified-view statistics match settled ledger entries'
);
SELECT throws_ok(
  $$SELECT public.get_telegram_post_ad_advertiser_dashboard(
      '00000000-0000-0000-0000-000000009501', 99502
    )$$,
  'P0001',
  'Authenticated advertiser Telegram identity required',
  'dashboard rejects a Telegram ID that does not match the authenticated profile'
);
SELECT ok(
  (SELECT value->>'success' = 'true'
      AND value->>'campaign_type' = 'post_ad'
   FROM telegram_post_ad_test_state WHERE key = 'post_ad_draft_resume')
  AND EXISTS (
    SELECT 1 FROM public.telegram_advertiser_wizards
    WHERE profile_id = '00000000-0000-0000-0000-000000009501'
      AND telegram_user_id = 99501
      AND campaign_type = 'post_ad'
      AND status = 'collecting'
      AND version = 1
      AND draft->>'title' = 'Saved Post Ad'
  ),
  'an owned, unexpired Post Ad draft can be resumed through the existing wizard RPC'
);
SELECT is(
  public.manage_telegram_post_ad_advertiser_campaign(
    '00000000-0000-0000-0000-000000009501', 99501,
    (SELECT (value->>'task_id')::uuid FROM telegram_post_ad_test_state
      WHERE key = 'advertiser_dashboard_controls'),
    'pause', 'post-ad-pause-key-01'
  )->>'success',
  'true',
  'advertiser can pause an active owned Post Ad'
);
SELECT ok(
  public.manage_telegram_post_ad_advertiser_campaign(
    '00000000-0000-0000-0000-000000009501', 99501,
    (SELECT (value->>'task_id')::uuid FROM telegram_post_ad_test_state
      WHERE key = 'advertiser_dashboard_controls'),
    'pause', 'post-ad-pause-key-01'
  )->>'duplicate' = 'true'
  AND (SELECT count(*) = 1 FROM private.post_ad_advertiser_campaign_audit
       WHERE request_key = 'post-ad-pause-key-01'),
  'repeating the pause callback is idempotent and creates one audit row'
);
SELECT is(
  public.manage_telegram_post_ad_advertiser_campaign(
    '00000000-0000-0000-0000-000000009501', 99501,
    (SELECT (value->>'task_id')::uuid FROM telegram_post_ad_test_state
      WHERE key = 'advertiser_dashboard_controls'),
    'resume', 'post-ad-resume-key-01'
  )->>'status',
  'active',
  'advertiser can resume a funded, unexpired owned Post Ad'
);
SELECT throws_ok(
  $$SELECT public.manage_telegram_post_ad_advertiser_campaign(
      '00000000-0000-0000-0000-000000009506', 99506,
      (SELECT (value->>'task_id')::uuid FROM telegram_post_ad_test_state
        WHERE key = 'advertiser_dashboard_controls'),
      'pause', 'post-ad-other-owner-key-01'
    )$$,
  'P0001',
  'Post Ad campaign not found for this advertiser',
  'campaign pause rejects a task belonging to another advertiser'
);
INSERT INTO telegram_post_ad_test_state VALUES (
  'advertiser_wallet_before_funding',
  jsonb_build_object('balance', (
    SELECT wallet_balance FROM public.advertisers
    WHERE user_id = '00000000-0000-0000-0000-000000009501'
  ))
);
SELECT is(
  public.manage_telegram_post_ad_advertiser_action(
    '00000000-0000-0000-0000-000000009501', 99501,
    (SELECT (value->>'task_id')::uuid FROM telegram_post_ad_test_state
      WHERE key = 'advertiser_dashboard_controls'),
    'fund_prompt', 'post-ad-fund-key-001', NULL, '{}'::jsonb
  )->>'status',
  'awaiting_amount',
  'advertiser can start an idempotent funding request for an active Post Ad'
);
SELECT is(
  public.manage_telegram_post_ad_advertiser_action(
    '00000000-0000-0000-0000-000000009501', 99501,
    (SELECT (value->>'task_id')::uuid FROM telegram_post_ad_test_state
      WHERE key = 'advertiser_dashboard_controls'),
    'complete_input', 'post-ad-fund-key-001', 0.05, '{}'::jsonb
  )->>'success',
  'true',
  'advertiser can fund a Post Ad from their Advertising Balance'
);
SELECT ok(
  (SELECT budget = 0.15 AND post_ad_max_views = 30
   FROM public.campaigns
   WHERE id = (SELECT (value->>'campaign_id')::uuid
               FROM telegram_post_ad_test_state WHERE key = 'advertiser_dashboard_controls'))
  AND (SELECT target_count = 30 AND max_participants = 30
       FROM public.sponsored_tasks
       WHERE id = (SELECT (value->>'task_id')::uuid
                   FROM telegram_post_ad_test_state WHERE key = 'advertiser_dashboard_controls'))
  AND (SELECT count(*) = 1 AND sum(amount_usd) = 0.05
       FROM private.post_ad_financial_ledger
       WHERE idempotency_key = 'post-ad-funding:post-ad-fund-key-001'
         AND entry_type = 'funding')
  AND (SELECT wallet_balance =
         (SELECT (value->>'balance')::numeric FROM telegram_post_ad_test_state
          WHERE key = 'advertiser_wallet_before_funding') - 0.05
       FROM public.advertisers WHERE user_id = '00000000-0000-0000-0000-000000009501'),
  'funding updates campaign capacity, task capacity, one ledger row, and wallet balance together'
);
SELECT ok(
  public.manage_telegram_post_ad_advertiser_action(
    '00000000-0000-0000-0000-000000009501', 99501,
    (SELECT (value->>'task_id')::uuid FROM telegram_post_ad_test_state
      WHERE key = 'advertiser_dashboard_controls'),
    'complete_input', 'post-ad-fund-key-001', 0.05, '{}'::jsonb
  )->>'duplicate' = 'true'
  AND (SELECT count(*) = 1 FROM private.post_ad_financial_ledger
       WHERE idempotency_key = 'post-ad-funding:post-ad-fund-key-001'),
  'repeated funding completion does not debit or ledger funds twice'
);
SELECT is(
  public.manage_telegram_post_ad_advertiser_action(
    '00000000-0000-0000-0000-000000009501', 99501,
    (SELECT (value->>'task_id')::uuid FROM telegram_post_ad_test_state
      WHERE key = 'advertiser_dashboard_controls'),
    'edit_prompt', 'post-ad-edit-key-001', NULL, '{"field":"title"}'::jsonb
  )->>'status',
  'awaiting_value',
  'advertiser can begin a supported non-financial campaign edit'
);
SELECT ok(
  public.manage_telegram_post_ad_advertiser_action(
    '00000000-0000-0000-0000-000000009501', 99501,
    (SELECT (value->>'task_id')::uuid FROM telegram_post_ad_test_state
      WHERE key = 'advertiser_dashboard_controls'),
    'complete_input', 'post-ad-edit-key-001', NULL,
    '{"value":"Updated advertiser dashboard controls"}'::jsonb
  )->>'success' = 'true'
  AND (SELECT name = 'Updated advertiser dashboard controls'
       FROM public.campaigns
       WHERE id = (SELECT (value->>'campaign_id')::uuid
                   FROM telegram_post_ad_test_state WHERE key = 'advertiser_dashboard_controls'))
  AND (SELECT title = 'Updated advertiser dashboard controls'
       FROM public.sponsored_tasks
       WHERE id = (SELECT (value->>'task_id')::uuid
                   FROM telegram_post_ad_test_state WHERE key = 'advertiser_dashboard_controls')),
  'editing synchronizes the campaign and Post Ad task without changing financial fields'
);
SELECT throws_ok(
  $$SELECT public.manage_telegram_post_ad_advertiser_action(
      '00000000-0000-0000-0000-000000009506', 99506,
      (SELECT (value->>'task_id')::uuid FROM telegram_post_ad_test_state
        WHERE key = 'advertiser_dashboard_controls'),
      'edit_menu', 'post-ad-other-owner-edit-01', NULL, '{}'::jsonb
    )$$,
  'P0001',
  'Post Ad campaign not found for this advertiser',
  'Post Ad edit menu rejects an advertiser who does not own the campaign'
);
SELECT is(
  public.manage_telegram_post_ad_advertiser_action(
    '00000000-0000-0000-0000-000000009501', 99501,
    (SELECT (value->>'task_id')::uuid FROM telegram_post_ad_test_state
      WHERE key = 'advertiser_dashboard_controls'),
    'delete_prompt', 'post-ad-delete-key-01', NULL, '{}'::jsonb
  )->>'status',
  'awaiting_confirmation',
  'deletion requires an explicit confirmation request'
);
WITH deleted AS (
  SELECT public.manage_telegram_post_ad_advertiser_action(
    '00000000-0000-0000-0000-000000009501', 99501,
    (SELECT (value->>'task_id')::uuid FROM telegram_post_ad_test_state
      WHERE key = 'advertiser_dashboard_controls'),
    'delete_confirm', 'post-ad-delete-key-01', NULL, '{}'::jsonb
) AS result
)
SELECT ok(
  (SELECT result->>'success' = 'true'
      AND (result->>'refunded_usd')::numeric = 0.15
   FROM deleted)
  AND (SELECT status = 'completed' AND post_ad_refunded_usd = 0.15
       FROM public.campaigns
       WHERE id = (SELECT (value->>'campaign_id')::uuid
                   FROM telegram_post_ad_test_state WHERE key = 'advertiser_dashboard_controls'))
  AND (SELECT status = 'cancelled'
       FROM public.sponsored_tasks
       WHERE id = (SELECT (value->>'task_id')::uuid
                   FROM telegram_post_ad_test_state WHERE key = 'advertiser_dashboard_controls'))
  AND (SELECT amount_usd = 0.15 AND entry_type = 'refund'
       FROM private.post_ad_financial_ledger
       WHERE idempotency_key = 'post-ad-delete-refund:' ||
         (SELECT (value->>'campaign_id') FROM telegram_post_ad_test_state
          WHERE key = 'advertiser_dashboard_controls')),
  'confirmed deletion stops task delivery and refunds only the unused campaign funds'
);
SELECT ok(
  public.manage_telegram_post_ad_advertiser_action(
    '00000000-0000-0000-0000-000000009501', 99501,
    (SELECT (value->>'task_id')::uuid FROM telegram_post_ad_test_state
      WHERE key = 'advertiser_dashboard_controls'),
    'delete_confirm', 'post-ad-delete-key-01', NULL, '{}'::jsonb
  )->>'duplicate' = 'true'
  AND (SELECT wallet_balance =
         (SELECT (value->>'balance')::numeric + 0.10 FROM telegram_post_ad_test_state
          WHERE key = 'advertiser_wallet_before_funding')
       FROM public.advertisers WHERE user_id = '00000000-0000-0000-0000-000000009501')
  AND (SELECT count(*) = 1 FROM private.post_ad_financial_ledger
       WHERE idempotency_key = 'post-ad-delete-refund:' ||
         (SELECT (value->>'campaign_id') FROM telegram_post_ad_test_state
          WHERE key = 'advertiser_dashboard_controls')),
  'repeated deletion confirmation does not issue a second refund'
);
SELECT ok(
  (SELECT campaign->>'is_deleted' = 'true'
     AND (campaign->>'reserved_usd')::numeric = 0.15
   FROM jsonb_array_elements(public.get_telegram_post_ad_advertiser_dashboard(
     '00000000-0000-0000-0000-000000009501', 99501
   )) campaign
   WHERE campaign->>'task_id' =
     (SELECT value->>'task_id' FROM telegram_post_ad_test_state
      WHERE key = 'advertiser_dashboard_controls')),
  'dashboard preserves deleted campaign history and includes funding in its funded total'
);
SELECT ok(
  has_function_privilege('authenticated', 'public.get_available_post_ads()', 'EXECUTE')
  AND has_function_privilege('authenticated', 'public.start_post_ad_view_session(uuid)', 'EXECUTE')
  AND has_function_privilege('authenticated', 'public.open_post_ad_view(uuid)', 'EXECUTE')
  AND has_function_privilege('authenticated', 'public.check_post_ad_view_eligibility(uuid)', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'public.get_available_post_ads()', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'public.start_post_ad_view_session(uuid)', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'public.open_post_ad_view(uuid)', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'public.check_post_ad_view_eligibility(uuid)', 'EXECUTE'),
  'restored serving RPCs are executable by authenticated users only'
);
SELECT ok(
  (
    SELECT count(*) = 5 AND bool_and(
      prosecdef
      AND proconfig @> ARRAY['search_path=pg_catalog, public, private']::text[]
    )
    FROM pg_proc
    WHERE oid IN (
      'private.finish_post_ad_campaign(uuid)'::regprocedure,
      'public.get_available_post_ads()'::regprocedure,
      'public.start_post_ad_view_session(uuid)'::regprocedure,
      'public.open_post_ad_view(uuid)'::regprocedure,
      'public.check_post_ad_view_eligibility(uuid)'::regprocedure
    )
  )
  AND NOT has_function_privilege(
    'authenticated', 'private.finish_post_ad_campaign(uuid)', 'EXECUTE'
  )
  AND NOT has_function_privilege(
    'anon', 'private.finish_post_ad_campaign(uuid)', 'EXECUTE'
  ),
  'serving functions use restricted SECURITY DEFINER settings and keep the refund helper private'
);

SELECT * FROM finish();
ROLLBACK;
