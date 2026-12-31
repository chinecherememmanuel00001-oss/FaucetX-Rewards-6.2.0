BEGIN;

DROP FUNCTION IF EXISTS public.manage_telegram_surf_ad(
  uuid, bigint, uuid, text, numeric, text, text
);

CREATE TABLE public.telegram_surf_ad_deletion_confirmations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  token uuid NOT NULL UNIQUE DEFAULT gen_random_uuid(),
  profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  telegram_user_id bigint NOT NULL,
  advertiser_id uuid NOT NULL REFERENCES public.advertisers(id) ON DELETE CASCADE,
  task_id uuid NOT NULL REFERENCES public.sponsored_tasks(id) ON DELETE CASCADE,
  campaign_id uuid NOT NULL REFERENCES public.campaigns(id) ON DELETE CASCADE,
  action text NOT NULL CHECK (action IN ('delete', 'cancel_pending')),
  status text NOT NULL DEFAULT 'pending'
    CHECK (status IN ('pending', 'consumed', 'cancelled', 'expired')),
  expires_at timestamptz NOT NULL DEFAULT now() + interval '10 minutes',
  created_at timestamptz NOT NULL DEFAULT now(),
  consumed_at timestamptz
);

CREATE INDEX telegram_surf_ad_deletion_confirmation_pending_idx
  ON public.telegram_surf_ad_deletion_confirmations(profile_id, task_id, status, expires_at)
  WHERE status = 'pending';

ALTER TABLE public.telegram_surf_ad_deletion_confirmations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.telegram_surf_ad_deletion_confirmations
  FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.telegram_surf_ad_deletion_confirmations TO service_role;

CREATE OR REPLACE FUNCTION public.create_telegram_surf_ad_deletion_confirmation(
  p_profile_id uuid,
  p_telegram_user_id bigint,
  p_task_id uuid,
  p_campaign_id uuid,
  p_action text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $$
DECLARE
  c public.telegram_surf_ad_campaigns%ROWTYPE;
  t public.sponsored_tasks%ROWTYPE;
  v_token uuid;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'Service authentication required';
  END IF;
  SELECT sc.* INTO STRICT c
  FROM public.telegram_surf_ad_campaigns sc
  WHERE sc.task_id = p_task_id
    AND sc.campaign_id = p_campaign_id
    AND sc.advertiser_id IN (
      SELECT a.id
      FROM public.advertisers a
      JOIN public.profiles p ON p.id = a.user_id
      WHERE p.id = p_profile_id
        AND p.telegram_id = p_telegram_user_id
        AND a.status = 'active'
    )
  FOR UPDATE;
  SELECT * INTO STRICT t
  FROM public.sponsored_tasks
  WHERE id = p_task_id
    AND campaign_id = p_campaign_id
  FOR UPDATE;

  IF c.deleted_at IS NOT NULL THEN
    RAISE EXCEPTION 'Surf Ad has already been deleted';
  END IF;
  IF p_action = 'cancel_pending'
     AND t.status = 'pending_approval'
     AND c.pricing_snapshot IS NULL
     AND c.reserved_budget_usd = 0
     AND c.spent_usd = 0
     AND c.refunded_usd = 0
     AND NOT EXISTS (
       SELECT 1 FROM public.telegram_surf_ad_ledger l WHERE l.task_id = p_task_id
     ) THEN
    NULL;
  ELSIF p_action = 'delete'
     AND t.status IN ('active', 'paused', 'rejected', 'completed') THEN
    NULL;
  ELSE
    RAISE EXCEPTION 'Surf Ad deletion action does not match the campaign state';
  END IF;

  UPDATE public.telegram_surf_ad_deletion_confirmations
  SET status = 'cancelled', consumed_at = now()
  WHERE profile_id = p_profile_id
    AND task_id = p_task_id
    AND status = 'pending';

  INSERT INTO public.telegram_surf_ad_deletion_confirmations(
    profile_id, telegram_user_id, advertiser_id, task_id, campaign_id, action
  ) VALUES (
    p_profile_id, p_telegram_user_id, c.advertiser_id, p_task_id, p_campaign_id, p_action
  ) RETURNING token INTO v_token;

  RETURN jsonb_build_object(
    'success', true,
    'token', v_token,
    'action', p_action,
    'task_id', p_task_id,
    'campaign_id', p_campaign_id,
    'expires_at', now() + interval '10 minutes'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.create_telegram_surf_ad_deletion_confirmation(
  uuid, bigint, uuid, uuid, text
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.create_telegram_surf_ad_deletion_confirmation(
  uuid, bigint, uuid, uuid, text
) TO service_role;

CREATE OR REPLACE FUNCTION public.list_telegram_surf_ads(
  p_profile_id uuid,
  p_telegram_user_id bigint
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $$
DECLARE
  v_rows jsonb;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role'
     OR NOT EXISTS (SELECT 1 FROM public.profiles p
       WHERE p.id = p_profile_id AND p.telegram_id = p_telegram_user_id) THEN
    RAISE EXCEPTION 'Advertiser Telegram identity is invalid';
  END IF;
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'task_id', t.id, 'campaign_id', c.campaign_id,
    'title', t.title, 'description', t.description,
    'status', CASE
      WHEN c.deleted_at IS NOT NULL OR t.status = 'cancelled' THEN 'deleted'
      WHEN t.status = 'active' AND t.expires_at IS NOT NULL AND t.expires_at <= now() THEN 'expired'
      WHEN t.status = 'active' AND t.completed_count >= t.max_participants THEN 'completed'
      WHEN t.status = 'active' THEN 'approved'
      ELSE t.status
    END,
    'viewing_mode', c.viewing_mode, 'destination_url', c.destination_url,
    'completed_count', t.completed_count, 'max_completions', c.max_completions,
    'reserved_budget_usd', c.reserved_budget_usd, 'spent_usd', c.spent_usd,
    'remaining_budget_usd', GREATEST(0, c.reserved_budget_usd - c.spent_usd - c.refunded_usd),
    'advertiser_cpc_usd', c.advertiser_cpc_usd,
    'viewing_duration_seconds', c.viewing_duration_seconds,
    'rejection_reason', c.rejection_reason
  ) ORDER BY t.created_at DESC), '[]'::jsonb)
  INTO v_rows
  FROM public.telegram_surf_ad_campaigns c
  JOIN public.advertisers a ON a.id = c.advertiser_id AND a.user_id = p_profile_id
  JOIN public.sponsored_tasks t ON t.id = c.task_id
  WHERE a.status = 'active';
  RETURN v_rows;
END;
$$;

CREATE OR REPLACE FUNCTION public.manage_telegram_surf_ad(
  p_profile_id uuid,
  p_telegram_user_id bigint,
  p_task_id uuid,
  p_action text,
  p_amount_usd numeric DEFAULT NULL,
  p_value text DEFAULT NULL,
  p_idempotency_key text DEFAULT NULL,
  p_confirmation_campaign_id uuid DEFAULT NULL,
  p_confirmation_token uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth, extensions, pg_temp
AS $$
DECLARE
  c public.telegram_surf_ad_campaigns%ROWTYPE;
  t public.sponsored_tasks%ROWTYPE;
  a public.advertisers%ROWTYPE;
  d public.telegram_surf_ad_deletion_confirmations%ROWTYPE;
  v_remaining numeric(20,8);
  v_refund numeric(20,8);
  v_total_cost numeric(20,8);
  v_previous_campaign_status text;
  v_audit_action text;
  v_audit_reason text;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role'
     OR NOT EXISTS (SELECT 1 FROM public.profiles p
       WHERE p.id = p_profile_id AND p.telegram_id = p_telegram_user_id) THEN
    RAISE EXCEPTION 'Service authentication or advertiser identity is invalid';
  END IF;

  IF p_action IN ('delete', 'cancel_pending') THEN
    IF p_confirmation_token IS NULL OR p_confirmation_campaign_id IS NULL THEN
      RAISE EXCEPTION 'Surf Ad deletion requires a server-issued confirmation';
    END IF;
    SELECT * INTO STRICT d
    FROM public.telegram_surf_ad_deletion_confirmations
    WHERE token = p_confirmation_token
      AND profile_id = p_profile_id
      AND telegram_user_id = p_telegram_user_id
      AND task_id = p_task_id
      AND campaign_id = p_confirmation_campaign_id
      AND action = p_action
      AND status = 'pending'
      AND expires_at > now()
    FOR UPDATE;
  END IF;

  SELECT sc.* INTO STRICT c FROM public.telegram_surf_ad_campaigns sc
  WHERE sc.task_id = p_task_id
    AND sc.campaign_id = COALESCE(p_confirmation_campaign_id, sc.campaign_id)
    AND sc.advertiser_id IN (
      SELECT id FROM public.advertisers WHERE user_id = p_profile_id AND status = 'active'
    )
  FOR UPDATE;
  SELECT * INTO STRICT t FROM public.sponsored_tasks
  WHERE id = p_task_id
    AND campaign_id = c.campaign_id
  FOR UPDATE;
  SELECT * INTO STRICT a FROM public.advertisers WHERE id = c.advertiser_id FOR UPDATE;

  IF p_action IN ('delete', 'cancel_pending') THEN
    IF d.advertiser_id IS DISTINCT FROM c.advertiser_id
       OR d.campaign_id IS DISTINCT FROM c.campaign_id
       OR d.task_id IS DISTINCT FROM t.id THEN
      RAISE EXCEPTION 'Surf Ad deletion confirmation does not match the campaign';
    END IF;
  END IF;

  v_remaining := GREATEST(0, c.reserved_budget_usd - c.spent_usd - c.refunded_usd);
  SELECT status INTO v_previous_campaign_status
  FROM public.campaigns
  WHERE id = c.campaign_id;

  IF p_action = 'pause' THEN
    IF t.status <> 'active' OR c.deleted_at IS NOT NULL THEN RAISE EXCEPTION 'Campaign cannot be paused'; END IF;
    UPDATE public.sponsored_tasks SET status = 'paused' WHERE id = t.id;
    UPDATE public.campaigns SET status = 'paused', updated_at = now() WHERE id = c.campaign_id;
    RETURN jsonb_build_object('success', true, 'status', 'paused');
  ELSIF p_action = 'resume' THEN
    v_total_cost := c.advertiser_cpc_usd + c.geography_surcharge_usd;
    IF t.status <> 'paused' OR c.deleted_at IS NOT NULL OR c.pricing_snapshot IS NULL
       OR NOT private.telegram_surf_ad_financially_valid(p_task_id)
       OR v_remaining < v_total_cost
       OR t.completed_count >= t.max_participants
       OR (t.expires_at IS NOT NULL AND t.expires_at <= now()) THEN
      RAISE EXCEPTION 'Campaign cannot be resumed without available funded capacity';
    END IF;
    UPDATE public.campaigns
    SET status = 'active', starts_at = COALESCE(starts_at, now()), updated_at = now()
    WHERE id = c.campaign_id;
    UPDATE public.sponsored_tasks
    SET status = 'active', starts_at = COALESCE(starts_at, now())
    WHERE id = t.id;
    RETURN jsonb_build_object('success', true, 'status', 'active');
  ELSIF p_action = 'fund' THEN
    IF c.pricing_snapshot IS NULL OR c.deleted_at IS NOT NULL
       OR t.status NOT IN ('active', 'paused') OR p_amount_usd IS NULL
       OR p_amount_usd <= 0 OR p_amount_usd <> round(p_amount_usd, 8)
       OR p_amount_usd > 1000000000 OR p_idempotency_key IS NULL
       OR p_idempotency_key !~ '^surf-fund:[0-9a-f-]{36}:[0-9]+:[0-9]+$'
       OR NOT private.telegram_surf_ad_financially_valid(p_task_id) THEN
      RAISE EXCEPTION 'Funding amount or campaign state is invalid';
    END IF;
    IF EXISTS (SELECT 1 FROM public.telegram_surf_ad_ledger WHERE idempotency_key = p_idempotency_key) THEN
      RETURN jsonb_build_object('success', true, 'status', 'funded', 'duplicate', true);
    END IF;
    IF a.wallet_balance < p_amount_usd THEN RAISE EXCEPTION 'Advertising Balance is insufficient'; END IF;
    UPDATE public.advertisers SET wallet_balance = wallet_balance - p_amount_usd,
      updated_at = now() WHERE id = a.id AND wallet_balance >= p_amount_usd;
    IF NOT FOUND THEN RAISE EXCEPTION 'Advertising Balance changed before funding completed'; END IF;
    UPDATE public.telegram_surf_ad_campaigns
    SET budget_usd = budget_usd + p_amount_usd,
        reserved_budget_usd = reserved_budget_usd + p_amount_usd, updated_at = now()
    WHERE task_id = p_task_id;
    UPDATE public.campaigns SET budget = budget + p_amount_usd, updated_at = now()
    WHERE id = c.campaign_id;
    INSERT INTO public.telegram_surf_ad_ledger(
      task_id, entry_type, amount_usd, idempotency_key, metadata
    ) VALUES (
      p_task_id, 'funding', p_amount_usd, p_idempotency_key,
      jsonb_build_object('telegram_user_id', p_telegram_user_id)
    );
    RETURN jsonb_build_object('success', true, 'status', 'funded', 'amount_usd', p_amount_usd);
  ELSIF p_action = 'edit_title' THEN
    IF t.status NOT IN ('active', 'paused') OR c.deleted_at IS NOT NULL
       OR length(btrim(COALESCE(p_value, ''))) NOT BETWEEN 3 AND 80 THEN
      RAISE EXCEPTION 'Campaign title is invalid or cannot be edited in this state';
    END IF;
    UPDATE public.sponsored_tasks SET title = btrim(p_value) WHERE id = p_task_id;
    UPDATE public.campaigns SET name = btrim(p_value), updated_at = now() WHERE id = c.campaign_id;
  ELSIF p_action = 'edit_description' THEN
    IF t.status NOT IN ('active', 'paused') OR c.deleted_at IS NOT NULL
       OR length(COALESCE(p_value, '')) > 1000 THEN
      RAISE EXCEPTION 'Campaign description is invalid or cannot be edited in this state';
    END IF;
    UPDATE public.sponsored_tasks SET description = NULLIF(btrim(p_value), '') WHERE id = p_task_id;
    UPDATE public.campaigns SET description = NULLIF(btrim(p_value), ''), updated_at = now()
    WHERE id = c.campaign_id;
  ELSIF p_action = 'edit_url' THEN
    IF t.status NOT IN ('active', 'paused') OR c.deleted_at IS NOT NULL
       OR p_value IS NULL OR length(p_value) > 2048 THEN
      RAISE EXCEPTION 'Campaign URL is invalid or cannot be edited in this state';
    END IF;
    UPDATE public.telegram_surf_ad_campaigns SET destination_url = p_value, updated_at = now()
    WHERE task_id = p_task_id;
  ELSIF p_action = 'edit_mode' THEN
    IF t.status NOT IN ('active', 'paused') OR c.deleted_at IS NOT NULL
       OR p_value NOT IN ('iframe', 'new_tab') THEN
      RAISE EXCEPTION 'Viewing mode is invalid or cannot be edited in this state';
    END IF;
    UPDATE public.telegram_surf_ad_campaigns SET viewing_mode = p_value, updated_at = now()
    WHERE task_id = p_task_id;
  ELSIF p_action = 'edit_duration' THEN
    IF t.status NOT IN ('active', 'paused') OR c.deleted_at IS NOT NULL
       OR p_value !~ '^[0-9]{1,5}$' THEN RAISE EXCEPTION 'Viewing duration is invalid'; END IF;
    IF (p_value::integer > 0 AND NOT EXISTS (
      SELECT 1 FROM public.platform_settings
      WHERE id = 1 AND p_value::integer = ANY(surf_ad_view_time_presets)
        AND p_value::integer <= surf_ad_max_view_seconds AND surf_ad_viewing_time_required
    )) OR (p_value::integer = 0 AND EXISTS (
      SELECT 1 FROM public.platform_settings WHERE id = 1 AND surf_ad_viewing_time_required
    )) THEN RAISE EXCEPTION 'Viewing duration is not currently allowed'; END IF;
    UPDATE public.telegram_surf_ad_campaigns
    SET viewing_duration_seconds = p_value::integer, updated_at = now()
    WHERE task_id = p_task_id;
  ELSIF p_action IN ('delete', 'cancel_pending') THEN
    IF c.deleted_at IS NOT NULL THEN
      RAISE EXCEPTION 'Surf Ad deletion confirmation is no longer valid';
    END IF;
    IF p_action = 'cancel_pending' THEN
      IF t.status <> 'pending_approval'
         OR c.pricing_snapshot IS NOT NULL
         OR c.reserved_budget_usd <> 0
         OR c.spent_usd <> 0
         OR c.refunded_usd <> 0
         OR EXISTS (SELECT 1 FROM public.telegram_surf_ad_ledger l WHERE l.task_id = p_task_id) THEN
        RAISE EXCEPTION 'Pending Surf Ad submission cannot be cancelled safely';
      END IF;
      v_refund := 0;
      v_audit_action := 'surf_ad_cancel_pending_submission';
      v_audit_reason := 'advertiser_cancelled_pending_submission';
    ELSE
      IF t.status NOT IN ('active', 'paused', 'rejected', 'completed') THEN
        RAISE EXCEPTION 'Campaign cannot be deleted in its current state';
      END IF;
      IF NOT private.telegram_surf_ad_financially_valid(p_task_id) THEN
        RAISE EXCEPTION 'Surf Ad financial ledger does not reconcile with the reservation';
      END IF;
      v_refund := v_remaining;
      v_audit_action := 'surf_ad_delete';
      v_audit_reason := 'advertiser_deleted_campaign';
    END IF;

    IF v_refund > 0 THEN
      UPDATE public.advertisers
      SET wallet_balance = wallet_balance + v_refund, updated_at = now()
      WHERE id = a.id;
      IF NOT FOUND THEN RAISE EXCEPTION 'Advertiser account unavailable for refund'; END IF;
      UPDATE public.telegram_surf_ad_campaigns
      SET refunded_usd = refunded_usd + v_refund, deleted_at = now(), updated_at = now()
      WHERE task_id = p_task_id;
      INSERT INTO public.telegram_surf_ad_ledger(
        task_id, entry_type, amount_usd, idempotency_key, metadata
      ) VALUES (
        p_task_id, 'refund', v_refund, 'surf-delete-refund:' || p_task_id::text,
        jsonb_build_object('reason', v_audit_reason)
      );
    ELSE
      UPDATE public.telegram_surf_ad_campaigns
      SET deleted_at = now(), updated_at = now()
      WHERE task_id = p_task_id;
    END IF;
    UPDATE public.sponsored_tasks SET status = 'cancelled', updated_at = now() WHERE id = p_task_id;
    UPDATE public.campaigns SET status = 'completed', updated_at = now() WHERE id = c.campaign_id;
    UPDATE public.telegram_surf_ad_deletion_confirmations
    SET status = 'consumed', consumed_at = now()
    WHERE id = d.id;
    INSERT INTO public.audit_logs(
      actor_id, action, target_type, target_id, details
    ) VALUES (
      p_profile_id, v_audit_action, 'telegram_surf_ad_campaign', c.campaign_id,
      jsonb_build_object(
        'campaign_id', c.campaign_id,
        'task_id', t.id,
        'public_campaign_id', c.public_campaign_id,
        'previous_task_status', t.status,
        'previous_campaign_status', v_previous_campaign_status,
        'action', p_action,
        'reason', v_audit_reason,
        'confirmation_token', d.token,
        'refunded_usd', v_refund,
        'timestamp', now()
      )
    );
    RETURN jsonb_build_object(
      'success', true,
      'status', CASE WHEN p_action = 'cancel_pending'
        THEN 'cancelled_pending_submission' ELSE 'deleted' END,
      'refunded_usd', v_refund
    );
  ELSE
    RAISE EXCEPTION 'Unsupported Surf Ad action';
  END IF;
  RETURN jsonb_build_object('success', true, 'status', 'updated');
END;
$$;

REVOKE ALL ON FUNCTION public.manage_telegram_surf_ad(
  uuid, bigint, uuid, text, numeric, text, text, uuid, uuid
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.manage_telegram_surf_ad(
  uuid, bigint, uuid, text, numeric, text, text, uuid, uuid
) TO service_role;

COMMIT;
