BEGIN;

CREATE OR REPLACE FUNCTION private.guard_telegram_surf_ad_campaign_activation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, private
AS $$
DECLARE
  v_surf public.telegram_surf_ad_campaigns%ROWTYPE;
  v_status_changed boolean;
BEGIN
  IF TG_OP = 'INSERT' THEN
    v_status_changed := true;
  ELSE
    v_status_changed := NEW.status IS DISTINCT FROM OLD.status;
  END IF;
  IF NEW.status <> 'active' OR NOT v_status_changed THEN RETURN NEW; END IF;

  SELECT * INTO v_surf FROM public.telegram_surf_ad_campaigns
  WHERE campaign_id = NEW.id;
  IF NOT FOUND THEN RETURN NEW; END IF;

  IF NEW.starts_at IS NULL
     OR v_surf.pricing_snapshot IS NULL
     OR v_surf.reserved_budget_usd <= 0
     OR NOT private.telegram_surf_ad_financially_valid(v_surf.task_id)
     OR NOT EXISTS (
       SELECT 1 FROM public.telegram_surf_ad_ledger l
       WHERE l.task_id = v_surf.task_id AND l.entry_type = 'reservation'
     ) THEN
    RAISE EXCEPTION 'Surf Ad campaign activation requires an approved pricing snapshot and valid budget reservation';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.guard_telegram_surf_ad_campaign_activation()
  FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS telegram_surf_ad_campaign_activation_guard ON public.campaigns;
CREATE TRIGGER telegram_surf_ad_campaign_activation_guard
BEFORE INSERT OR UPDATE ON public.campaigns
FOR EACH ROW EXECUTE FUNCTION private.guard_telegram_surf_ad_campaign_activation();

CREATE OR REPLACE FUNCTION private.guard_telegram_surf_ad_task_activation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, private
AS $$
DECLARE
  v_surf public.telegram_surf_ad_campaigns%ROWTYPE;
  v_campaign public.campaigns%ROWTYPE;
  v_status_changed boolean;
BEGIN
  IF TG_OP = 'INSERT' THEN
    v_status_changed := true;
  ELSE
    v_status_changed := NEW.status IS DISTINCT FROM OLD.status;
  END IF;
  IF NEW.status <> 'active' OR NOT v_status_changed THEN RETURN NEW; END IF;

  SELECT * INTO v_surf FROM public.telegram_surf_ad_campaigns
  WHERE task_id = NEW.id;
  IF NOT FOUND THEN RETURN NEW; END IF;
  SELECT * INTO STRICT v_campaign FROM public.campaigns WHERE id = v_surf.campaign_id;

  IF NEW.starts_at IS NULL OR NEW.starts_at > now()
     OR v_campaign.status <> 'active' OR v_campaign.starts_at IS NULL OR v_campaign.starts_at > now()
     OR v_surf.pricing_snapshot IS NULL
     OR v_surf.reserved_budget_usd <= 0
     OR NOT private.telegram_surf_ad_financially_valid(v_surf.task_id)
     OR NOT EXISTS (
       SELECT 1 FROM public.telegram_surf_ad_ledger l
       WHERE l.task_id = v_surf.task_id AND l.entry_type = 'reservation'
     ) THEN
    RAISE EXCEPTION 'Surf Ad task activation requires an active started campaign and valid budget reservation';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.guard_telegram_surf_ad_task_activation()
  FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS telegram_surf_ad_task_activation_guard ON public.sponsored_tasks;
CREATE TRIGGER telegram_surf_ad_task_activation_guard
BEFORE INSERT OR UPDATE ON public.sponsored_tasks
FOR EACH ROW EXECUTE FUNCTION private.guard_telegram_surf_ad_task_activation();

CREATE OR REPLACE FUNCTION public.manage_telegram_surf_ad(
  p_profile_id uuid,
  p_telegram_user_id bigint,
  p_task_id uuid,
  p_action text,
  p_amount_usd numeric DEFAULT NULL,
  p_value text DEFAULT NULL,
  p_idempotency_key text DEFAULT NULL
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
  v_remaining numeric(20,8);
  v_refund numeric(20,8);
  v_total_cost numeric(20,8);
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role'
     OR NOT EXISTS (SELECT 1 FROM public.profiles p
       WHERE p.id = p_profile_id AND p.telegram_id = p_telegram_user_id) THEN
    RAISE EXCEPTION 'Service authentication or advertiser identity is invalid';
  END IF;
  SELECT * INTO STRICT c FROM public.telegram_surf_ad_campaigns
  WHERE task_id = p_task_id AND advertiser_id IN (
    SELECT id FROM public.advertisers WHERE user_id = p_profile_id AND status = 'active'
  ) FOR UPDATE;
  SELECT * INTO STRICT t FROM public.sponsored_tasks WHERE id = p_task_id FOR UPDATE;
  SELECT * INTO STRICT a FROM public.advertisers WHERE id = c.advertiser_id FOR UPDATE;
  v_remaining := GREATEST(0, c.reserved_budget_usd - c.spent_usd - c.refunded_usd);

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
  ELSIF p_action = 'delete' THEN
    IF c.deleted_at IS NOT NULL THEN
      RETURN jsonb_build_object('success', true, 'status', 'deleted', 'duplicate', true,
        'refunded_usd', c.refunded_usd);
    END IF;
    IF t.status NOT IN ('pending_approval', 'active', 'paused', 'rejected', 'completed') THEN
      RAISE EXCEPTION 'Campaign cannot be deleted in its current state';
    END IF;
    IF NOT private.telegram_surf_ad_financially_valid(p_task_id) THEN
      RAISE EXCEPTION 'Surf Ad financial ledger does not reconcile with the reservation';
    END IF;
    v_refund := v_remaining;
    IF v_refund > 0 THEN
      UPDATE public.advertisers SET wallet_balance = wallet_balance + v_refund,
        updated_at = now() WHERE id = a.id;
      IF NOT FOUND THEN RAISE EXCEPTION 'Advertiser account unavailable for refund'; END IF;
      UPDATE public.telegram_surf_ad_campaigns
      SET refunded_usd = refunded_usd + v_refund, deleted_at = now(), updated_at = now()
      WHERE task_id = p_task_id;
      INSERT INTO public.telegram_surf_ad_ledger(
        task_id, entry_type, amount_usd, idempotency_key, metadata
      ) VALUES (
        p_task_id, 'refund', v_refund, 'surf-delete-refund:' || p_task_id::text,
        jsonb_build_object('reason', 'advertiser_deleted_campaign')
      );
    ELSE
      UPDATE public.telegram_surf_ad_campaigns
      SET deleted_at = now(), updated_at = now() WHERE task_id = p_task_id;
    END IF;
    UPDATE public.sponsored_tasks SET status = 'cancelled' WHERE id = p_task_id;
    UPDATE public.campaigns SET status = 'completed', updated_at = now() WHERE id = c.campaign_id;
    RETURN jsonb_build_object('success', true, 'status', 'deleted', 'refunded_usd', v_refund);
  ELSE
    RAISE EXCEPTION 'Unsupported Surf Ad action';
  END IF;
  RETURN jsonb_build_object('success', true, 'status', 'updated');
END;
$$;

CREATE OR REPLACE FUNCTION public.telegram_surf_ad_next(
  p_profile_id uuid,
  p_telegram_user_id bigint,
  p_country_code text,
  p_token_hash text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $$
DECLARE
  b public.telegram_surf_ad_browse_sessions%ROWTYPE;
  t public.sponsored_tasks%ROWTYPE;
  c public.telegram_surf_ad_campaigns%ROWTYPE;
  v_session_id uuid;
  v_reward_fcx numeric(20,4);
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role'
     OR p_token_hash !~ '^[0-9a-f]{64}$'
     OR NOT EXISTS (SELECT 1 FROM public.profiles p
       WHERE p.id = p_profile_id AND p.telegram_id = p_telegram_user_id AND NOT p.is_banned) THEN
    RAISE EXCEPTION 'Surf Ad earning identity is invalid';
  END IF;
  IF EXISTS (SELECT 1 FROM public.telegram_surf_ad_visit_sessions
    WHERE token_hash = p_token_hash) THEN RAISE EXCEPTION 'Visit token collision'; END IF;
  INSERT INTO public.telegram_surf_ad_browse_sessions(profile_id, telegram_user_id)
  VALUES (p_profile_id, p_telegram_user_id)
  ON CONFLICT (profile_id) DO NOTHING;
  SELECT * INTO STRICT b FROM public.telegram_surf_ad_browse_sessions
  WHERE profile_id = p_profile_id AND telegram_user_id = p_telegram_user_id FOR UPDATE;
  IF b.current_visit_session_id IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.telegram_surf_ad_visit_sessions
    WHERE id = b.current_visit_session_id AND status IN ('issued', 'started') AND expires_at > now()
  ) THEN
    RAISE EXCEPTION 'Complete, skip, or wait for the current Surf Ad visit';
  END IF;
  IF NOT (SELECT surf_ad_enabled FROM public.platform_settings WHERE id = 1) THEN
    RETURN jsonb_build_object('success', false, 'reason', 'disabled');
  END IF;
  SELECT ts.* INTO t
  FROM public.sponsored_tasks ts
  JOIN public.telegram_surf_ad_campaigns sc ON sc.task_id = ts.id
  JOIN public.campaigns base ON base.id = sc.campaign_id
    AND base.status = 'active' AND base.starts_at IS NOT NULL AND base.starts_at <= now()
  WHERE ts.status = 'active'
    AND ts.starts_at IS NOT NULL AND ts.starts_at <= now()
    AND (ts.expires_at IS NULL OR ts.expires_at > now())
    AND (ts.max_participants = 0 OR ts.completed_count < ts.max_participants)
    AND (
      ts.max_participants = 0 OR
      ts.completed_count + (
        SELECT count(*)::integer FROM public.telegram_surf_ad_visit_sessions active_visit
        WHERE active_visit.task_id = ts.id
          AND active_visit.status IN ('issued', 'started')
          AND active_visit.expires_at > now()
      ) < ts.max_participants
    )
    AND (cardinality(COALESCE(ts.country_targeting, ARRAY[]::text[])) = 0
      OR (p_country_code IS NOT NULL AND upper(p_country_code) = ANY(ts.country_targeting)))
    AND NOT (ts.id = ANY(b.skipped_task_ids))
    AND sc.deleted_at IS NULL AND sc.pricing_snapshot IS NOT NULL
    AND private.telegram_surf_ad_financially_valid(ts.id)
    AND sc.reserved_budget_usd - sc.spent_usd - sc.refunded_usd >=
      (
        (
          SELECT count(*)::numeric FROM public.telegram_surf_ad_visit_sessions active_visit
          WHERE active_visit.task_id = ts.id
            AND active_visit.status IN ('issued', 'started')
            AND active_visit.expires_at > now()
        ) + 1
      ) * (sc.advertiser_cpc_usd + sc.geography_surcharge_usd)
    AND NOT EXISTS (SELECT 1 FROM public.task_completions tc
      WHERE tc.task_id = ts.id AND tc.user_id = p_profile_id)
  ORDER BY ts.reward_amount DESC, ts.created_at
  LIMIT 1
  FOR UPDATE OF ts SKIP LOCKED;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'reason', 'none_available');
  END IF;
  SELECT * INTO STRICT c FROM public.telegram_surf_ad_campaigns
  WHERE task_id = t.id AND deleted_at IS NULL AND pricing_snapshot IS NOT NULL FOR SHARE;
  v_reward_fcx := (c.pricing_snapshot->>'reward_fcx')::numeric;
  INSERT INTO public.telegram_surf_ad_visit_sessions(
    task_id, public_campaign_id, profile_id, telegram_user_id, token_hash, viewing_mode
  ) VALUES (
    t.id, c.public_campaign_id, p_profile_id, p_telegram_user_id, p_token_hash, c.viewing_mode
  )
  RETURNING id INTO v_session_id;
  UPDATE public.telegram_surf_ad_browse_sessions
  SET current_visit_session_id = v_session_id, expires_at = now() + interval '30 minutes',
      updated_at = now()
  WHERE profile_id = p_profile_id;
  RETURN jsonb_build_object(
    'success', true, 'session_id', v_session_id,
    'public_campaign_id', c.public_campaign_id,
    'title', t.title, 'description', t.description, 'reward_fcx', v_reward_fcx,
    'viewing_mode', c.viewing_mode, 'viewing_duration_seconds', c.viewing_duration_seconds,
    'token_expires_at', now() + interval '15 minutes'
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.get_telegram_surf_ad_discovery_diagnostics(
  p_telegram_user_id bigint,
  p_country_code text DEFAULT NULL
)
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
    'public_campaign_id', d.public_campaign_id,
    'title', d.title,
    'task_status', d.task_status,
    'campaign_status', d.campaign_status,
    'starts_at', d.starts_at,
    'reasons', d.reasons
  ) ORDER BY d.created_at DESC), '[]'::jsonb)
  INTO v_rows
  FROM (
    SELECT sc.public_campaign_id, t.title, t.status AS task_status,
      base.status AS campaign_status, t.starts_at, t.created_at,
      array_remove(ARRAY[
        CASE WHEN t.status = 'pending_approval'
          OR (base.status = 'draft' AND sc.pricing_snapshot IS NULL)
          THEN 'awaiting_approval' END,
        CASE WHEN t.status NOT IN ('active', 'pending_approval') THEN 'task_not_active' END,
        CASE WHEN t.starts_at IS NULL THEN 'missing_start_time' END,
        CASE WHEN t.expires_at IS NOT NULL AND t.expires_at <= now() THEN 'expired_campaign' END,
        CASE WHEN base.status <> 'active' THEN 'base_campaign_inactive' END,
        CASE WHEN sc.pricing_snapshot IS NULL THEN 'missing_pricing_snapshot' END,
        CASE WHEN sc.reserved_budget_usd <= 0 OR NOT EXISTS (
          SELECT 1 FROM public.telegram_surf_ad_ledger l
          WHERE l.task_id = sc.task_id AND l.entry_type = 'reservation'
        ) THEN 'missing_budget_reservation' END,
        CASE WHEN NOT private.telegram_surf_ad_financially_valid(sc.task_id)
          THEN 'financial_integrity_failure' END,
        CASE WHEN sc.reserved_budget_usd - sc.spent_usd - sc.refunded_usd <
          sc.advertiser_cpc_usd + sc.geography_surcharge_usd
          THEN 'insufficient_remaining_budget' END,
        CASE WHEN t.max_participants > 0 AND t.completed_count >= t.max_participants
          THEN 'completion_limit_reached' END,
        CASE WHEN p_country_code IS NOT NULL AND
          cardinality(COALESCE(t.country_targeting, ARRAY[]::text[])) > 0 AND
          upper(p_country_code) <> ALL(t.country_targeting)
          THEN 'geographic_mismatch' END
      ]::text[], NULL) AS reasons
    FROM public.telegram_surf_ad_campaigns sc
    JOIN public.sponsored_tasks t ON t.id = sc.task_id
    JOIN public.campaigns base ON base.id = sc.campaign_id
  ) d
  WHERE cardinality(d.reasons) > 0;
  RETURN v_rows;
END;
$$;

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

  IF v_task.status <> 'active' OR v_task.starts_at IS NOT NULL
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

REVOKE ALL ON FUNCTION public.get_telegram_surf_ad_discovery_diagnostics(bigint, text)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.restore_telegram_surf_ad_pending_approval(bigint, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_telegram_surf_ad_discovery_diagnostics(bigint, text)
  TO service_role;
GRANT EXECUTE ON FUNCTION public.restore_telegram_surf_ad_pending_approval(bigint, text)
  TO service_role;

COMMIT;
