BEGIN;
SELECT plan(8);
SET LOCAL ROLE postgres;

INSERT INTO auth.users (id) VALUES
  ('00000000-0000-0000-0000-000000009901'),
  ('00000000-0000-0000-0000-000000009902');
INSERT INTO public.profiles (id, telegram_id) VALUES
  ('00000000-0000-0000-0000-000000009901', 99901),
  ('00000000-0000-0000-0000-000000009902', 99902);
INSERT INTO public.advertisers (id, user_id, wallet_balance, status) VALUES
  ('00000000-0000-0000-0000-000000009911', '00000000-0000-0000-0000-000000009901', 1, 'active'),
  ('00000000-0000-0000-0000-000000009912', '00000000-0000-0000-0000-000000009902', 1, 'active');

SET LOCAL ROLE service_role;
SET LOCAL request.jwt.claim.role = 'service_role';

CREATE TEMP TABLE surf_deletion_test_results (
  id serial PRIMARY KEY,
  name text NOT NULL,
  passed boolean NOT NULL
);

DO $body$
DECLARE
  v_pending_campaign_id uuid := '00000000-0000-0000-0000-000000009921';
  v_pending_task_id uuid := '00000000-0000-0000-0000-000000009931';
  v_mismatch_task_id uuid := '00000000-0000-0000-0000-000000009932';
  v_mismatch_campaign_id uuid := '00000000-0000-0000-0000-000000009922';
  v_active_campaign_id uuid := '00000000-0000-0000-0000-000000009923';
  v_active_task_id uuid := '00000000-0000-0000-0000-000000009933';
  v_token uuid;
  v_result jsonb;
  v_failed boolean;
  v_refund numeric;
BEGIN
  INSERT INTO public.campaigns(
    id, advertiser_id, name, budget, reward_per_action, action_type, status
  ) VALUES (
    v_pending_campaign_id, '00000000-0000-0000-0000-000000009911',
    'Pending cancellation test', 0.2, 0.005, 'complete', 'draft'
  );
  INSERT INTO public.sponsored_tasks(
    id, advertiser_id, campaign_id, title, task_type, target_count,
    completed_count, budget, spent, status, max_participants, task_config
  ) VALUES (
    v_pending_task_id, '00000000-0000-0000-0000-000000009911',
    v_pending_campaign_id, 'Pending cancellation test', 'visit', 0, 0, 0, 0,
    'pending_approval', 0,
    jsonb_build_object('surf_ad', jsonb_build_object('version', 1))
  );
  INSERT INTO public.telegram_surf_ad_campaigns(
    public_campaign_id, task_id, campaign_id, advertiser_id, destination_url, viewing_mode,
    advertiser_cpc_usd, platform_charge_usd, geography_surcharge_usd,
    budget_usd, viewing_duration_seconds
  ) VALUES (
    '999000001', v_pending_task_id, v_pending_campaign_id, '00000000-0000-0000-0000-000000009911',
    'https://example.com', 'iframe', 0.005, 0.002, 0, 0.2, 15
  );

  INSERT INTO public.campaigns(
    id, advertiser_id, name, budget, reward_per_action, action_type, status
  ) VALUES (
    v_mismatch_campaign_id, '00000000-0000-0000-0000-000000009911',
    'Mismatch test', 0.2, 0.005, 'complete', 'draft'
  );
  INSERT INTO public.sponsored_tasks(
    id, advertiser_id, campaign_id, title, task_type, target_count,
    completed_count, budget, spent, status, max_participants
  ) VALUES (
    v_mismatch_task_id, '00000000-0000-0000-0000-000000009911',
    v_mismatch_campaign_id, 'Mismatch test', 'visit', 0, 0, 0, 0,
    'pending_approval', 0
  );
  INSERT INTO public.telegram_surf_ad_campaigns(
    public_campaign_id, task_id, campaign_id, advertiser_id, destination_url, viewing_mode,
    advertiser_cpc_usd, platform_charge_usd, geography_surcharge_usd,
    budget_usd, viewing_duration_seconds
  ) VALUES (
    '999000002', v_mismatch_task_id, v_mismatch_campaign_id, '00000000-0000-0000-0000-000000009911',
    'https://example.com', 'iframe', 0.005, 0.002, 0, 0.2, 15
  );

  v_failed := false;
  BEGIN
    PERFORM public.create_telegram_surf_ad_deletion_confirmation(
      '00000000-0000-0000-0000-000000009902', 99902,
      v_pending_task_id, v_pending_campaign_id, 'cancel_pending'
    );
  EXCEPTION WHEN others THEN
    v_failed := true;
  END;
  INSERT INTO surf_deletion_test_results(name, passed)
  VALUES ('Unauthorized advertisers cannot create deletion confirmations', v_failed);

  v_result := public.create_telegram_surf_ad_deletion_confirmation(
    '00000000-0000-0000-0000-000000009901', 99901,
    v_pending_task_id, v_pending_campaign_id, 'cancel_pending'
  );
  v_token := (v_result->>'token')::uuid;
  UPDATE public.telegram_surf_ad_deletion_confirmations
  SET expires_at = now() - interval '1 second'
  WHERE token = v_token;
  v_failed := false;
  BEGIN
    PERFORM public.manage_telegram_surf_ad(
      '00000000-0000-0000-0000-000000009901', 99901, v_pending_task_id,
      'cancel_pending', NULL, NULL, NULL, v_pending_campaign_id, v_token
    );
  EXCEPTION WHEN others THEN
    v_failed := true;
  END;
  INSERT INTO surf_deletion_test_results(name, passed)
  VALUES ('Stale deletion confirmations are rejected', v_failed);

  v_result := public.create_telegram_surf_ad_deletion_confirmation(
    '00000000-0000-0000-0000-000000009901', 99901,
    v_pending_task_id, v_pending_campaign_id, 'cancel_pending'
  );
  v_token := (v_result->>'token')::uuid;
  v_result := public.manage_telegram_surf_ad(
    '00000000-0000-0000-0000-000000009901', 99901, v_pending_task_id,
    'cancel_pending', NULL, NULL, NULL, v_pending_campaign_id, v_token
  );
  INSERT INTO surf_deletion_test_results(name, passed)
  VALUES (
    'Pending approval cancellation updates campaign/task states atomically',
    (SELECT status FROM public.sponsored_tasks WHERE id = v_pending_task_id) = 'cancelled'
      AND (SELECT status FROM public.campaigns WHERE id = v_pending_campaign_id) = 'completed'
      AND (SELECT deleted_at IS NOT NULL FROM public.telegram_surf_ad_campaigns WHERE task_id = v_pending_task_id)
  );
  INSERT INTO surf_deletion_test_results(name, passed)
  VALUES (
    'Pending cancellation audit records actor, IDs, statuses, action, reason and timestamp',
    EXISTS (
      SELECT 1 FROM public.audit_logs
      WHERE actor_id = '00000000-0000-0000-0000-000000009901'
        AND action = 'surf_ad_cancel_pending_submission'
        AND target_id = v_pending_campaign_id
        AND details->>'task_id' = v_pending_task_id::text
        AND details->>'previous_task_status' = 'pending_approval'
        AND details->>'reason' = 'advertiser_cancelled_pending_submission'
        AND (details->>'timestamp') IS NOT NULL
    )
  );

  v_failed := false;
  BEGIN
    PERFORM public.manage_telegram_surf_ad(
      '00000000-0000-0000-0000-000000009901', 99901, v_pending_task_id,
      'cancel_pending', NULL, NULL, NULL, v_pending_campaign_id, v_token
    );
  EXCEPTION WHEN others THEN
    v_failed := true;
  END;
  INSERT INTO surf_deletion_test_results(name, passed)
  VALUES ('Repeated deletion confirmations are rejected', v_failed);

  v_result := public.create_telegram_surf_ad_deletion_confirmation(
    '00000000-0000-0000-0000-000000009901', 99901,
    v_mismatch_task_id, v_mismatch_campaign_id, 'cancel_pending'
  );
  v_token := (v_result->>'token')::uuid;
  v_failed := false;
  BEGIN
    PERFORM public.manage_telegram_surf_ad(
      '00000000-0000-0000-0000-000000009901', 99901, v_mismatch_task_id,
      'cancel_pending', NULL, NULL, NULL, v_pending_campaign_id, v_token
    );
  EXCEPTION WHEN others THEN
    v_failed := true;
  END;
  INSERT INTO surf_deletion_test_results(name, passed)
  VALUES (
    'Mismatched task/campaign confirmations are rejected without partial updates',
    v_failed
      AND (SELECT status FROM public.sponsored_tasks WHERE id = v_mismatch_task_id) = 'pending_approval'
      AND (SELECT status FROM public.campaigns WHERE id = v_mismatch_campaign_id) = 'draft'
      AND NOT (SELECT deleted_at IS NOT NULL FROM public.telegram_surf_ad_campaigns
               WHERE task_id = v_mismatch_task_id)
  );

  INSERT INTO public.campaigns(
    id, advertiser_id, name, budget, reward_per_action, action_type, status, starts_at
  ) VALUES (
    v_active_campaign_id, '00000000-0000-0000-0000-000000009911',
    'Active deletion test', 0.2, 0.005, 'complete', 'draft', now()
  );
  INSERT INTO public.sponsored_tasks(
    id, advertiser_id, campaign_id, title, task_type, target_count,
    completed_count, budget, spent, status, starts_at, max_participants
  ) VALUES (
    v_active_task_id, '00000000-0000-0000-0000-000000009911',
    v_active_campaign_id, 'Active deletion test', 'visit', 1, 0, 0.2, 0,
    'pending_approval', now(), 1
  );
  INSERT INTO public.telegram_surf_ad_campaigns(
    public_campaign_id, task_id, campaign_id, advertiser_id, destination_url, viewing_mode,
    advertiser_cpc_usd, platform_charge_usd, geography_surcharge_usd,
    budget_usd, reserved_budget_usd, max_completions, viewing_duration_seconds,
    pricing_snapshot
  ) VALUES (
    '999000003', v_active_task_id, v_active_campaign_id, '00000000-0000-0000-0000-000000009911',
    'https://example.com', 'iframe', 0.005, 0.002, 0, 0.2, 0.2, 1, 15,
    jsonb_build_object('test', true)
  );
  INSERT INTO public.telegram_surf_ad_ledger(
    task_id, entry_type, amount_usd, idempotency_key
  ) VALUES (
    v_active_task_id, 'reservation', 0.2, 'test-active-reservation'
  );
  UPDATE public.campaigns SET status = 'active' WHERE id = v_active_campaign_id;
  UPDATE public.sponsored_tasks SET status = 'active' WHERE id = v_active_task_id;

  v_result := public.create_telegram_surf_ad_deletion_confirmation(
    '00000000-0000-0000-0000-000000009901', 99901,
    v_active_task_id, v_active_campaign_id, 'delete'
  );
  v_token := (v_result->>'token')::uuid;
  v_result := public.manage_telegram_surf_ad(
    '00000000-0000-0000-0000-000000009901', 99901, v_active_task_id,
    'delete', NULL, NULL, NULL, v_active_campaign_id, v_token
  );
  v_refund := (v_result->>'refunded_usd')::numeric;
  INSERT INTO surf_deletion_test_results(name, passed)
  VALUES (
    'Active campaign deletion preserves refund reconciliation',
    v_refund = 0.2
      AND (SELECT wallet_balance FROM public.advertisers
           WHERE id = '00000000-0000-0000-0000-000000009911') = 1.2
      AND (SELECT count(*) FROM public.telegram_surf_ad_ledger
           WHERE task_id = v_active_task_id AND entry_type = 'refund') = 1
  );
  INSERT INTO surf_deletion_test_results(name, passed)
  VALUES (
    'Surf Ad deletion audit records actor, IDs, statuses, action, reason and timestamp',
    EXISTS (
      SELECT 1 FROM public.audit_logs
      WHERE actor_id = '00000000-0000-0000-0000-000000009901'
        AND action = 'surf_ad_delete'
        AND target_id = v_active_campaign_id
        AND details->>'task_id' = v_active_task_id::text
        AND details->>'previous_task_status' = 'active'
        AND details->>'previous_campaign_status' = 'active'
        AND details->>'reason' = 'advertiser_deleted_campaign'
    )
  );
END;
$body$;

SELECT ok(passed, name)
FROM surf_deletion_test_results
ORDER BY id;

ROLLBACK;
