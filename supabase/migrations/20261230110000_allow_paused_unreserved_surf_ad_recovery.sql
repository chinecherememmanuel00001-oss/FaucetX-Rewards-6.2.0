BEGIN;

CREATE OR REPLACE FUNCTION public.restore_telegram_surf_ad_pending_approval(
  p_telegram_user_id bigint,
  p_public_campaign_id text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth, extensions, pg_temp
AS $$
DECLARE
  v_admin uuid;
  v_surf public.telegram_surf_ad_campaigns%ROWTYPE;
  v_task public.sponsored_tasks%ROWTYPE;
  v_campaign public.campaigns%ROWTYPE;
  v_advertiser public.advertisers%ROWTYPE;
  v_recovery_id uuid;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role'
     OR p_public_campaign_id !~ '^[0-9]{9}$' THEN
    RAISE EXCEPTION 'Surf Ad recovery authorization or public campaign ID is invalid';
  END IF;
  v_admin := private.telegram_surf_ad_admin_profile(p_telegram_user_id);
  IF v_admin IS NULL THEN RAISE EXCEPTION 'Telegram Surf Ad administrator authorization required'; END IF;

  SELECT * INTO STRICT v_surf FROM public.telegram_surf_ad_campaigns
  WHERE public_campaign_id = p_public_campaign_id FOR UPDATE;
  SELECT * INTO STRICT v_task FROM public.sponsored_tasks WHERE id = v_surf.task_id FOR UPDATE;
  SELECT * INTO STRICT v_campaign FROM public.campaigns WHERE id = v_surf.campaign_id FOR UPDATE;
  SELECT * INTO STRICT v_advertiser FROM public.advertisers
  WHERE id = v_surf.advertiser_id AND id = v_campaign.advertiser_id FOR UPDATE;

  IF v_task.status = 'pending_approval' AND v_campaign.status = 'draft'
     AND v_surf.pricing_snapshot IS NULL AND v_surf.reserved_budget_usd = 0
     AND v_surf.spent_usd = 0 AND v_surf.refunded_usd = 0
     AND NOT EXISTS (SELECT 1 FROM public.telegram_surf_ad_ledger l WHERE l.task_id = v_surf.task_id) THEN
    RETURN jsonb_build_object('success', true, 'status', 'pending_approval', 'duplicate', true,
      'public_campaign_id', v_surf.public_campaign_id,
      'balance_sufficient', v_advertiser.wallet_balance >= v_surf.budget_usd);
  END IF;

  IF v_task.status NOT IN ('active', 'paused') OR v_task.starts_at IS NOT NULL
     OR v_campaign.status <> 'draft' OR v_campaign.starts_at IS NOT NULL
     OR v_surf.pricing_snapshot IS NOT NULL
     OR v_surf.reserved_budget_usd <> 0 OR v_surf.spent_usd <> 0 OR v_surf.refunded_usd <> 0
     OR v_advertiser.status <> 'active'
     OR EXISTS (SELECT 1 FROM public.telegram_surf_ad_ledger l WHERE l.task_id = v_surf.task_id)
     OR EXISTS (SELECT 1 FROM public.telegram_surf_ad_visit_sessions v WHERE v.task_id = v_surf.task_id)
     OR EXISTS (SELECT 1 FROM public.task_completions tc WHERE tc.task_id = v_surf.task_id)
     OR EXISTS (SELECT 1 FROM public.telegram_surf_ad_reports r WHERE r.task_id = v_surf.task_id)
     OR EXISTS (
       SELECT 1 FROM public.audit_logs al
       WHERE al.target_id IN (v_surf.task_id, v_surf.campaign_id)
         AND al.action ILIKE '%approv%'
     ) THEN
    RAISE EXCEPTION 'Surf Ad recovery refused: approval, visit, completion, or financial history is present';
  END IF;

  UPDATE public.sponsored_tasks
  SET status = 'pending_approval', starts_at = NULL, max_participants = 0,
      target_count = 0, updated_at = now()
  WHERE id = v_task.id;
  INSERT INTO public.audit_logs(actor_id, action, target_type, target_id, details)
  VALUES (
    v_admin, 'surf_ad_restore_to_pending_approval', 'telegram_surf_ad_campaign',
    v_surf.campaign_id,
    jsonb_build_object(
      'public_campaign_id', v_surf.public_campaign_id,
      'task_id', v_surf.task_id,
      'prior_task_status', v_task.status,
      'prior_campaign_status', v_campaign.status,
      'financial_state_changed', false
    )
  ) RETURNING id INTO v_recovery_id;
  RETURN jsonb_build_object(
    'success', true, 'status', 'pending_approval', 'recovery_id', v_recovery_id,
    'public_campaign_id', v_surf.public_campaign_id,
    'balance_sufficient', v_advertiser.wallet_balance >= v_surf.budget_usd
  );
END;
$$;

COMMIT;
