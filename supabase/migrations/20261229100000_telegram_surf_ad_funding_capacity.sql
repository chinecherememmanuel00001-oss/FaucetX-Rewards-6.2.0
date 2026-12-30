BEGIN;

CREATE OR REPLACE FUNCTION private.refresh_telegram_surf_ad_capacity()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth, extensions, pg_temp
AS $$
DECLARE
  v_cost numeric;
  v_capacity integer;
BEGIN
  IF NEW.pricing_snapshot IS NULL OR NEW.reserved_budget_usd <= 0 THEN
    RETURN NEW;
  END IF;

  v_cost := NEW.advertiser_cpc_usd + NEW.geography_surcharge_usd;
  IF v_cost <= 0 THEN
    RAISE EXCEPTION 'Surf Ad completion cost must be positive';
  END IF;

  v_capacity := LEAST(
    floor(NEW.reserved_budget_usd / v_cost),
    2147483647
  )::integer;
  IF NEW.max_completions IS NOT NULL THEN
    v_capacity := LEAST(v_capacity, NEW.max_completions);
  END IF;

  UPDATE public.sponsored_tasks
  SET target_count = v_capacity,
      max_participants = v_capacity
  WHERE id = NEW.task_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Surf Ad task is missing while updating funded capacity';
  END IF;

  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION private.refresh_telegram_surf_ad_capacity()
  FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.complete_telegram_surf_ad_visit(
  p_profile_id uuid,
  p_telegram_user_id bigint,
  p_session_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $$
DECLARE
  v_visit public.telegram_surf_ad_visit_sessions%ROWTYPE;
  c public.telegram_surf_ad_campaigns%ROWTYPE;
  t public.sponsored_tasks%ROWTYPE;
  p public.profiles%ROWTYPE;
  v_cost numeric(20,8);
  v_reward_usd numeric(20,8);
  v_platform numeric(20,8);
  v_geo numeric(20,8);
  v_reward_fcx numeric(20,4);
  v_balance numeric(20,4);
  v_completion uuid;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'Service authentication required';
  END IF;
  SELECT * INTO STRICT v_visit FROM public.telegram_surf_ad_visit_sessions
  WHERE id = p_session_id AND profile_id = p_profile_id
    AND telegram_user_id = p_telegram_user_id FOR UPDATE;
  IF v_visit.status = 'completed' THEN
    RETURN jsonb_build_object('success', true, 'status', 'completed', 'duplicate', true);
  END IF;
  IF v_visit.status <> 'started' OR v_visit.started_at IS NULL
     OR v_visit.expires_at <= now() THEN
    RAISE EXCEPTION 'Surf Ad visit is not active or has expired';
  END IF;
  SELECT * INTO STRICT t FROM public.sponsored_tasks WHERE id = v_visit.task_id FOR UPDATE;
  SELECT * INTO STRICT c FROM public.telegram_surf_ad_campaigns
  WHERE task_id = v_visit.task_id FOR UPDATE;
  SELECT * INTO STRICT p FROM public.profiles WHERE id = p_profile_id
    AND telegram_id = p_telegram_user_id AND NOT is_banned FOR UPDATE;
  IF t.status <> 'active' OR c.deleted_at IS NOT NULL
     OR (t.expires_at IS NOT NULL AND t.expires_at <= now())
     OR t.completed_count >= t.max_participants
     OR now() < v_visit.started_at + make_interval(secs => c.viewing_duration_seconds) THEN
    RAISE EXCEPTION 'Surf Ad is no longer eligible or the server-side viewing time has not elapsed';
  END IF;
  v_cost := c.advertiser_cpc_usd + c.geography_surcharge_usd;
  IF c.pricing_snapshot IS NULL
     OR NOT private.telegram_surf_ad_financially_valid(t.id)
     OR c.reserved_budget_usd - c.spent_usd - c.refunded_usd < v_cost THEN
    RAISE EXCEPTION 'Surf Ad has no valid funded reservation';
  END IF;
  v_reward_fcx := (c.pricing_snapshot->>'reward_fcx')::numeric;
  v_reward_usd := (c.pricing_snapshot->>'user_reward_usd')::numeric;
  v_platform := c.platform_charge_usd;
  v_geo := c.geography_surcharge_usd;
  INSERT INTO public.task_completions(
    user_id, task_id, reward_amount, verified, verification_data
  ) VALUES (
    p_profile_id, t.id, v_reward_fcx, true,
    jsonb_build_object('source', 'telegram_surf_ad', 'visit_session_id', v_visit.id,
      'viewing_mode', v_visit.viewing_mode, 'started_at', v_visit.started_at, 'verified_at', now())
  ) ON CONFLICT DO NOTHING
  RETURNING id INTO v_completion;
  IF v_completion IS NULL THEN RAISE EXCEPTION 'Surf Ad task was already completed by this user'; END IF;
  UPDATE public.telegram_surf_ad_campaigns
  SET spent_usd = spent_usd + v_cost, updated_at = now()
  WHERE task_id = t.id
    AND reserved_budget_usd - spent_usd - refunded_usd >= v_cost;
  IF NOT FOUND THEN RAISE EXCEPTION 'Surf Ad reservation changed before settlement'; END IF;
  UPDATE public.sponsored_tasks
  SET completed_count = completed_count + 1,
      spent = spent + v_reward_fcx,
      status = CASE WHEN completed_count + 1 >= max_participants THEN 'completed' ELSE status END
  WHERE id = t.id;
  UPDATE public.campaigns
  SET spent = spent + v_cost,
      completions = completions + 1,
      status = CASE WHEN t.completed_count + 1 >= t.max_participants
        THEN 'completed' ELSE status END,
      updated_at = now()
  WHERE id = c.campaign_id;
  UPDATE public.profiles
  SET wallet_balance = wallet_balance + v_reward_fcx,
      earned_balance = earned_balance + v_reward_fcx,
      total_earned = total_earned + v_reward_fcx,
      total_tasks_done = total_tasks_done + 1,
      updated_at = now()
  WHERE id = p.id RETURNING wallet_balance INTO v_balance;
  INSERT INTO public.transactions(
    user_id, type, amount, balance_after, description, reference_id, metadata
  ) VALUES (
    p_profile_id, 'task', v_reward_fcx, v_balance, 'Surf Ad reward: ' || t.title,
    v_completion, jsonb_build_object('task_id', t.id, 'surf_ad_visit_session_id', v_visit.id)
  );
  INSERT INTO public.telegram_surf_ad_ledger(
    task_id, visit_session_id, entry_type, amount_usd, metadata
  ) VALUES
    (t.id, v_visit.id, 'user_reward', v_reward_usd,
      jsonb_build_object('reward_fcx', v_reward_fcx, 'completion_id', v_completion)),
    (t.id, v_visit.id, 'platform_charge', v_platform, '{}'::jsonb);
  IF v_geo > 0 THEN
    INSERT INTO public.telegram_surf_ad_ledger(
      task_id, visit_session_id, entry_type, amount_usd
    ) VALUES (t.id, v_visit.id, 'geography_surcharge', v_geo);
  END IF;
  UPDATE public.telegram_surf_ad_visit_sessions
  SET status = 'completed', completed_at = now() WHERE id = v_visit.id;
  UPDATE public.telegram_surf_ad_browse_sessions
  SET current_visit_session_id = NULL, updated_at = now()
  WHERE profile_id = p_profile_id AND current_visit_session_id = v_visit.id;
  RETURN jsonb_build_object(
    'success', true, 'status', 'completed', 'reward_fcx', v_reward_fcx,
    'earned_balance', p.earned_balance + v_reward_fcx
  );
END;
$$;

CREATE TRIGGER telegram_surf_ad_funding_capacity
AFTER UPDATE OF reserved_budget_usd ON public.telegram_surf_ad_campaigns
FOR EACH ROW
WHEN (NEW.reserved_budget_usd > OLD.reserved_budget_usd)
EXECUTE FUNCTION private.refresh_telegram_surf_ad_capacity();

COMMIT;
