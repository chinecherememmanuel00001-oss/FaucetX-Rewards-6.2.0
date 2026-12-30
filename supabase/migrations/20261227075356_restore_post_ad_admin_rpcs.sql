BEGIN;

CREATE TABLE IF NOT EXISTS private.post_ad_campaign_audit (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  campaign_id uuid NOT NULL REFERENCES public.campaigns(id) ON DELETE RESTRICT,
  task_id uuid NOT NULL REFERENCES public.sponsored_tasks(id) ON DELETE RESTRICT,
  admin_user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  action text NOT NULL CHECK (action IN ('approve', 'reject', 'pause', 'resume', 'refund')),
  reason text,
  created_at timestamptz NOT NULL DEFAULT now()
);

DO $$
DECLARE
  v_missing_columns text;
BEGIN
  SELECT string_agg(required.column_name, ', ' ORDER BY required.column_name)
  INTO v_missing_columns
  FROM unnest(ARRAY[
    'id', 'campaign_id', 'task_id', 'admin_user_id', 'action', 'reason', 'created_at'
  ]) AS required(column_name)
  WHERE NOT EXISTS (
    SELECT 1
    FROM information_schema.columns c
    WHERE c.table_schema = 'private'
      AND c.table_name = 'post_ad_campaign_audit'
      AND c.column_name = required.column_name
  );
  IF v_missing_columns IS NOT NULL THEN
    RAISE EXCEPTION 'Incompatible private.post_ad_campaign_audit; missing columns: %', v_missing_columns;
  END IF;
END;
$$;

ALTER TABLE private.post_ad_campaign_audit
  DROP CONSTRAINT IF EXISTS post_ad_campaign_audit_action_check,
  ADD CONSTRAINT post_ad_campaign_audit_action_check
  CHECK (action IN ('approve', 'reject', 'pause', 'resume', 'refund'));
ALTER TABLE private.post_ad_campaign_audit ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.post_ad_campaign_audit FROM PUBLIC, anon, authenticated;
GRANT ALL ON private.post_ad_campaign_audit TO service_role;

CREATE OR REPLACE FUNCTION public.post_ad_has_permission(p_permission text)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog
AS $$
  SELECT COALESCE((
    SELECT CASE p_permission
      WHEN 'post_ad.campaign.approve' THEN au.role IN ('admin', 'super_admin', 'moderator', 'advertiser_reviewer')
      WHEN 'post_ad.campaign.pause_resume' THEN au.role IN ('admin', 'super_admin', 'moderator')
      WHEN 'post_ad.campaign.reject' THEN au.role IN ('admin', 'super_admin', 'moderator')
      WHEN 'post_ad.advertiser_refund' THEN au.role IN ('admin', 'super_admin', 'finance', 'finance_admin')
      WHEN 'post_ad.settlement.inspect' THEN au.role IN ('admin', 'super_admin', 'finance', 'finance_admin')
      WHEN 'post_ad.campaign.read' THEN au.role IN (
        'admin', 'super_admin', 'moderator', 'advertiser_reviewer', 'finance', 'finance_admin'
      )
      ELSE false
    END
    FROM public.admin_users au
    WHERE au.user_id = auth.uid()
  ), false)
$$;

CREATE OR REPLACE FUNCTION private.post_ad_campaign_is_funded(
  p_campaign_id uuid,
  p_budget_usd numeric
)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog, public, private
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM private.post_ad_financial_ledger
    WHERE campaign_id = p_campaign_id
      AND entry_type = 'reservation'
      AND amount_usd = p_budget_usd
  )
$$;

CREATE OR REPLACE FUNCTION public.manage_post_ad_campaign(
  p_task_id uuid,
  p_action text,
  p_reason text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, private
AS $$
DECLARE
  v_admin uuid := auth.uid();
  v_task public.sponsored_tasks%ROWTYPE;
  v_campaign public.campaigns%ROWTYPE;
BEGIN
  IF v_admin IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.admin_users WHERE user_id = v_admin
  ) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Administrator authorization required');
  END IF;
  IF p_action IS NULL OR p_action NOT IN ('approve', 'reject', 'pause', 'resume') THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unsupported campaign action');
  END IF;
  IF p_action = 'approve'
     AND NOT public.post_ad_has_permission('post_ad.campaign.approve') THEN
    RETURN jsonb_build_object('success', false, 'error', 'Campaign approval permission required');
  ELSIF p_action IN ('pause', 'resume')
     AND NOT public.post_ad_has_permission('post_ad.campaign.pause_resume') THEN
    RETURN jsonb_build_object('success', false, 'error', 'Campaign management permission required');
  ELSIF p_action = 'reject'
     AND NOT public.post_ad_has_permission('post_ad.campaign.reject') THEN
    RETURN jsonb_build_object('success', false, 'error', 'Campaign rejection permission required');
  END IF;
  SELECT * INTO v_task FROM public.sponsored_tasks WHERE id = p_task_id FOR UPDATE;
  IF NOT FOUND OR v_task.task_config->'post_ad'->>'version' IS DISTINCT FROM '1' THEN
    RETURN jsonb_build_object('success', false, 'error', 'Post Ad campaign not found');
  END IF;
  SELECT * INTO v_campaign FROM public.campaigns WHERE id = v_task.campaign_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Campaign record not found');
  END IF;

  IF p_action = 'approve' AND v_task.status = 'pending_approval'
     AND v_campaign.status = 'pending_approval'
     AND v_campaign.budget - v_campaign.spent - v_campaign.post_ad_refunded_usd >= v_campaign.post_ad_view_cost_usd
     AND private.post_ad_campaign_is_funded(v_campaign.id, v_campaign.budget) THEN
    UPDATE public.sponsored_tasks
    SET status = 'active', starts_at = now(), updated_at = now()
    WHERE id = v_task.id;
    UPDATE public.campaigns
    SET status = 'active', starts_at = now(),
        ends_at = now() + make_interval(days => v_campaign.post_ad_duration_days),
        updated_at = now()
    WHERE id = v_campaign.id;
    UPDATE public.sponsored_tasks
    SET starts_at = now(), expires_at = now() + make_interval(days => v_campaign.post_ad_duration_days),
        updated_at = now()
    WHERE id = v_task.id;
  ELSIF p_action = 'reject' AND v_task.status = 'pending_approval'
        AND length(btrim(COALESCE(p_reason, ''))) > 0 THEN
    UPDATE public.sponsored_tasks SET status = 'rejected', updated_at = now() WHERE id = v_task.id;
    UPDATE public.campaigns SET status = 'rejected', updated_at = now() WHERE id = v_campaign.id;
  ELSIF p_action = 'pause' AND v_task.status = 'active' AND v_campaign.status = 'active' THEN
    UPDATE public.sponsored_tasks SET status = 'paused', updated_at = now() WHERE id = v_task.id;
    UPDATE public.campaigns SET status = 'paused', updated_at = now() WHERE id = v_campaign.id;
    UPDATE public.task_sessions
    SET status = 'expired', last_error = 'Campaign paused', last_error_code = 'campaign_paused',
        updated_at = now()
    WHERE task_id = v_task.id AND status = 'in_progress';
  ELSIF p_action = 'resume' AND v_task.status = 'paused' AND v_campaign.status = 'paused'
        AND v_campaign.ends_at > now()
        AND v_task.completed_count < v_campaign.post_ad_max_views
        AND v_campaign.budget - v_campaign.spent >= v_campaign.post_ad_view_cost_usd THEN
    UPDATE public.sponsored_tasks SET status = 'active', updated_at = now() WHERE id = v_task.id;
    UPDATE public.campaigns SET status = 'active', updated_at = now() WHERE id = v_campaign.id;
  ELSE
    RETURN jsonb_build_object('success', false, 'error', 'Campaign cannot perform this action in its current state');
  END IF;

  INSERT INTO private.post_ad_campaign_audit(campaign_id, task_id, admin_user_id, action, reason)
  VALUES (v_campaign.id, v_task.id, v_admin, p_action, nullif(btrim(p_reason), ''));
  RETURN jsonb_build_object('success', true, 'action', p_action);
END;
$$;

CREATE OR REPLACE FUNCTION public.get_post_ad_admin_details(p_task_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, private
AS $$
DECLARE
  v_task public.sponsored_tasks%ROWTYPE;
  v_campaign public.campaigns%ROWTYPE;
  v_claims jsonb;
  v_claim_count bigint;
BEGIN
  IF auth.uid() IS NULL
     OR NOT public.post_ad_has_permission('post_ad.settlement.inspect') THEN
    RAISE EXCEPTION 'Post Ad settlement inspection permission required';
  END IF;
  SELECT * INTO v_task FROM public.sponsored_tasks WHERE id = p_task_id;
  IF NOT FOUND OR v_task.task_config->'post_ad'->>'version' IS DISTINCT FROM '1' THEN
    RAISE EXCEPTION 'Post Ad campaign not found';
  END IF;
  SELECT * INTO v_campaign FROM public.campaigns WHERE id = v_task.campaign_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Campaign record not found';
  END IF;
  SELECT count(*) INTO v_claim_count
  FROM public.task_completions tc
  JOIN public.transactions tx ON tx.reference_id = tc.id AND tx.type = 'task'
  WHERE tc.task_id = p_task_id;
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'user_id', recent.user_id,
    'reward_fcx', recent.reward_amount,
    'settlement_reference', recent.transaction_id,
    'settled_at', recent.settled_at
  ) ORDER BY recent.settled_at DESC), '[]'::jsonb)
  INTO v_claims
  FROM (
    SELECT tc.user_id, tc.reward_amount, tc.id, tc.created_at, tx.id AS transaction_id, tx.created_at AS settled_at
    FROM public.task_completions tc
    JOIN public.transactions tx ON tx.reference_id = tc.id AND tx.type = 'task'
    WHERE tc.task_id = p_task_id
    ORDER BY tx.created_at DESC
    LIMIT 50
  ) recent;
  RETURN jsonb_build_object(
    'campaign', jsonb_build_object(
      'campaign_id', v_campaign.id,
      'original_post_url', v_campaign.target_url,
      'post_image_url', v_campaign.post_image_url,
      'budget_usd', v_campaign.budget,
      'spent_usd', v_campaign.spent,
      'refunded_usd', v_campaign.post_ad_refunded_usd,
      'reward_fcx', v_campaign.post_ad_reward_fcx,
      'view_seconds', v_campaign.post_ad_view_seconds,
      'duration_days', v_campaign.post_ad_duration_days,
      'max_views', v_campaign.post_ad_max_views,
      'completed_views', v_task.completed_count,
      'ends_at', v_campaign.ends_at
    ),
    'claim_count', v_claim_count,
    'claims', v_claims
  );
END;
$$;

REVOKE ALL ON FUNCTION public.post_ad_has_permission(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_ad_has_permission(text) TO authenticated;
REVOKE ALL ON FUNCTION private.post_ad_campaign_is_funded(uuid, numeric)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.manage_post_ad_campaign(uuid, text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_post_ad_admin_details(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.manage_post_ad_campaign(uuid, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_post_ad_admin_details(uuid) TO authenticated;

NOTIFY pgrst, 'reload schema';
COMMIT;