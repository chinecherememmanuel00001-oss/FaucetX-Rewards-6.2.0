CREATE OR REPLACE FUNCTION private.finish_post_ad_campaign(p_task_id uuid)
RETURNS numeric
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, private
AS $$
DECLARE
  v_task public.sponsored_tasks%ROWTYPE;
  v_campaign public.campaigns%ROWTYPE;
  v_refund numeric(20,4);
BEGIN
  SELECT * INTO v_task FROM public.sponsored_tasks WHERE id = p_task_id FOR UPDATE;
  IF NOT FOUND OR v_task.campaign_id IS NULL
     OR v_task.task_config->'post_ad'->>'version' IS DISTINCT FROM '1' THEN
    RETURN 0;
  END IF;
  SELECT * INTO v_campaign FROM public.campaigns
  WHERE id = v_task.campaign_id FOR UPDATE;
  IF NOT FOUND OR v_campaign.status = 'completed' THEN
    RETURN 0;
  END IF;
  v_refund := GREATEST(
    0,
    v_campaign.budget - v_campaign.spent - COALESCE(v_campaign.post_ad_refunded_usd, 0)
  )::numeric(20,4);
  IF v_refund > 0 THEN
    UPDATE public.advertisers
    SET wallet_balance = wallet_balance + v_refund, updated_at = now()
    WHERE id = v_campaign.advertiser_id;
    UPDATE public.campaigns
    SET post_ad_refunded_usd = post_ad_refunded_usd + v_refund,
        status = CASE WHEN status = 'rejected' THEN 'rejected' ELSE 'completed' END,
        updated_at = now()
    WHERE id = v_campaign.id;
    INSERT INTO private.post_ad_financial_ledger (
      campaign_id, task_id, advertiser_id, entry_type, amount_usd, idempotency_key, metadata
    ) VALUES (
      v_campaign.id, v_task.id, v_campaign.advertiser_id, 'refund', v_refund,
      'post-ad-refund:' || v_campaign.id::text,
      jsonb_build_object('reason', 'campaign_finished')
    ) ON CONFLICT (idempotency_key) DO NOTHING;
  ELSE
    UPDATE public.campaigns SET status = 'completed', updated_at = now()
    WHERE id = v_campaign.id AND status <> 'rejected';
  END IF;
  UPDATE public.sponsored_tasks SET status = 'completed', updated_at = now()
  WHERE id = v_task.id AND status NOT IN ('rejected', 'cancelled');
  RETURN v_refund;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_available_post_ads()
RETURNS SETOF jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, private
AS $$
DECLARE
  v_expired record;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;
  FOR v_expired IN
    SELECT t.id
    FROM public.sponsored_tasks t
    JOIN public.campaigns c ON c.id = t.campaign_id
    WHERE t.task_config->'post_ad'->>'version' = '1'
      AND c.status IN ('active', 'paused')
      AND (c.ends_at <= now() OR t.completed_count >= c.post_ad_max_views
        OR c.budget - c.spent < c.post_ad_view_cost_usd)
    FOR UPDATE OF t, c SKIP LOCKED
  LOOP
    PERFORM private.finish_post_ad_campaign(v_expired.id);
  END LOOP;
  RETURN QUERY
  SELECT private.post_ad_campaign_payload(t, c)
  FROM public.sponsored_tasks t
  JOIN public.campaigns c ON c.id = t.campaign_id
  WHERE t.task_config->'post_ad'->>'version' = '1'
    AND t.status = 'active' AND c.status = 'active'
    AND (t.expires_at IS NULL OR t.expires_at > now())
    AND c.starts_at <= now() AND (c.ends_at IS NULL OR c.ends_at > now())
    AND t.completed_count < c.post_ad_max_views
    AND c.budget - c.spent >= c.post_ad_view_cost_usd
    AND private.post_ad_campaign_is_funded(c.id, c.budget)
  ORDER BY c.created_at ASC;
END;
$$;

CREATE OR REPLACE FUNCTION public.start_post_ad_view_session(p_task_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, private
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_task public.sponsored_tasks%ROWTYPE;
  v_campaign public.campaigns%ROWTYPE;
  v_session public.task_sessions%ROWTYPE;
BEGIN
  IF v_user_id IS NULL THEN RETURN jsonb_build_object('success', false, 'error', 'Authentication required'); END IF;
  SELECT * INTO v_task FROM public.sponsored_tasks WHERE id = p_task_id FOR UPDATE;
  IF NOT FOUND OR v_task.task_config->'post_ad'->>'version' IS DISTINCT FROM '1' THEN
    RETURN jsonb_build_object('success', false, 'error', 'Post Ad is unavailable');
  END IF;
  SELECT * INTO v_campaign FROM public.campaigns WHERE id = v_task.campaign_id FOR UPDATE;
  IF NOT FOUND OR v_task.status <> 'active' OR v_campaign.status <> 'active'
     OR (v_campaign.ends_at IS NOT NULL AND v_campaign.ends_at <= now())
     OR v_task.completed_count >= v_campaign.post_ad_max_views
     OR v_campaign.budget - v_campaign.spent < v_campaign.post_ad_view_cost_usd
     OR NOT private.post_ad_campaign_is_funded(v_campaign.id, v_campaign.budget) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Post Ad is no longer available');
  END IF;
  IF EXISTS (SELECT 1 FROM public.task_completions WHERE task_id = p_task_id AND user_id = v_user_id) THEN
    RETURN jsonb_build_object('success', false, 'error', 'You have already claimed this Post Ad');
  END IF;
  SELECT * INTO v_session FROM public.task_sessions
  WHERE task_id = p_task_id AND user_id = v_user_id AND repeat_number = 1 FOR UPDATE;
  IF FOUND AND v_session.status NOT IN ('in_progress', 'verification_failed', 'expired') THEN
    RETURN jsonb_build_object('success', false, 'error', 'This Post Ad session is no longer available');
  END IF;
  IF NOT FOUND THEN
    INSERT INTO public.task_sessions (task_id, user_id, repeat_number, expires_at)
    VALUES (p_task_id, v_user_id, 1, LEAST(
      COALESCE(v_task.expires_at, now() + interval '24 hours'),
      now() + interval '24 hours'
    ))
    ON CONFLICT (user_id, task_id, repeat_number) DO NOTHING
    RETURNING * INTO v_session;
    IF NOT FOUND THEN
      SELECT * INTO v_session FROM public.task_sessions
      WHERE task_id = p_task_id AND user_id = v_user_id AND repeat_number = 1
      FOR UPDATE;
    END IF;
  END IF;
  IF v_session.status IN ('verification_failed', 'expired') THEN
    UPDATE public.task_sessions
    SET status = 'in_progress', action_opened_at = NULL, verification_data = '{}'::jsonb,
        expires_at = LEAST(COALESCE(v_task.expires_at, now() + interval '24 hours'), now() + interval '24 hours'),
        last_error = NULL, last_error_code = NULL, updated_at = now()
    WHERE id = v_session.id RETURNING * INTO v_session;
  END IF;
  RETURN private.post_ad_campaign_payload(v_task, v_campaign)
    || jsonb_build_object('success', true, 'session_id', v_session.id, 'status', v_session.status);
END;
$$;

CREATE OR REPLACE FUNCTION public.open_post_ad_view(p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, private
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_session public.task_sessions%ROWTYPE;
  v_task public.sponsored_tasks%ROWTYPE;
  v_campaign public.campaigns%ROWTYPE;
BEGIN
  IF v_user_id IS NULL THEN RETURN jsonb_build_object('success', false, 'error', 'Authentication required'); END IF;
  SELECT * INTO v_session FROM public.task_sessions
  WHERE id = p_session_id AND user_id = v_user_id FOR UPDATE;
  IF NOT FOUND OR v_session.status <> 'in_progress' THEN
    RETURN jsonb_build_object('success', false, 'error', 'View session is unavailable');
  END IF;
  SELECT * INTO v_task FROM public.sponsored_tasks WHERE id = v_session.task_id FOR UPDATE;
  SELECT * INTO v_campaign FROM public.campaigns WHERE id = v_task.campaign_id FOR UPDATE;
  IF NOT FOUND OR v_task.task_config->'post_ad'->>'version' IS DISTINCT FROM '1'
     OR v_task.status <> 'active' OR v_campaign.status <> 'active'
     OR (v_campaign.ends_at IS NOT NULL AND v_campaign.ends_at <= now())
     OR v_session.expires_at <= now()
     OR NOT private.post_ad_campaign_is_funded(v_campaign.id, v_campaign.budget) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Post Ad is no longer available');
  END IF;
  UPDATE public.task_sessions
  SET action_opened_at = now(),
      verification_data = COALESCE(verification_data, '{}'::jsonb)
        || jsonb_build_object('post_ad_campaign_id', v_campaign.id),
      updated_at = now()
  WHERE id = v_session.id RETURNING * INTO v_session;
  RETURN jsonb_build_object('success', true, 'original_post_url', v_campaign.target_url);
END;
$$;

CREATE OR REPLACE FUNCTION public.check_post_ad_view_eligibility(p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, private
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_session public.task_sessions%ROWTYPE;
  v_task public.sponsored_tasks%ROWTYPE;
  v_campaign public.campaigns%ROWTYPE;
  v_remaining numeric;
BEGIN
  IF v_user_id IS NULL THEN RETURN jsonb_build_object('eligible', false, 'remaining_seconds', 0); END IF;
  SELECT * INTO v_session FROM public.task_sessions
  WHERE id = p_session_id AND user_id = v_user_id;
  IF NOT FOUND OR v_session.status <> 'in_progress'
     OR v_session.action_opened_at IS NULL OR v_session.expires_at <= now() THEN
    RETURN jsonb_build_object('eligible', false, 'remaining_seconds', 0);
  END IF;
  SELECT * INTO v_task FROM public.sponsored_tasks WHERE id = v_session.task_id;
  SELECT * INTO v_campaign FROM public.campaigns WHERE id = v_task.campaign_id;
  IF NOT FOUND OR v_task.task_config->'post_ad'->>'version' IS DISTINCT FROM '1'
     OR v_task.status <> 'active' OR v_campaign.status <> 'active'
     OR (v_campaign.ends_at IS NOT NULL AND v_campaign.ends_at <= now())
     OR NOT private.post_ad_campaign_is_funded(v_campaign.id, v_campaign.budget) THEN
    RETURN jsonb_build_object('eligible', false, 'remaining_seconds', 0);
  END IF;
  v_remaining := GREATEST(
    0,
    v_campaign.post_ad_view_seconds - extract(epoch FROM (now() - v_session.action_opened_at))
  );
  RETURN jsonb_build_object('eligible', v_remaining <= 0, 'remaining_seconds', ceil(v_remaining));
END;
$$;

REVOKE ALL ON FUNCTION private.finish_post_ad_campaign(uuid)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_available_post_ads(),
  public.start_post_ad_view_session(uuid),
  public.open_post_ad_view(uuid),
  public.check_post_ad_view_eligibility(uuid)
  FROM PUBLIC, anon, service_role;

GRANT EXECUTE ON FUNCTION public.get_available_post_ads(),
  public.start_post_ad_view_session(uuid),
  public.open_post_ad_view(uuid),
  public.check_post_ad_view_eligibility(uuid)
  TO authenticated;

NOTIFY pgrst, 'reload schema';