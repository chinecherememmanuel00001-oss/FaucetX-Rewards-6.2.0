BEGIN;

ALTER TABLE private.post_ad_financial_ledger
  DROP CONSTRAINT IF EXISTS post_ad_financial_ledger_entry_type_check,
  ADD CONSTRAINT post_ad_financial_ledger_entry_type_check
    CHECK (entry_type IN ('reservation', 'funding', 'view_reward', 'platform_charge', 'refund'));

ALTER TABLE private.post_ad_advertiser_campaign_audit
  DROP CONSTRAINT IF EXISTS post_ad_advertiser_campaign_audit_action_check,
  ADD CONSTRAINT post_ad_advertiser_campaign_audit_action_check
    CHECK (action IN ('pause', 'resume', 'fund', 'edit', 'delete'));

CREATE TABLE private.post_ad_advertiser_action_requests (
  request_key text PRIMARY KEY,
  campaign_id uuid NOT NULL REFERENCES public.campaigns(id) ON DELETE RESTRICT,
  task_id uuid NOT NULL REFERENCES public.sponsored_tasks(id) ON DELETE RESTRICT,
  advertiser_id uuid NOT NULL REFERENCES public.advertisers(id) ON DELETE RESTRICT,
  profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  telegram_user_id bigint NOT NULL,
  action_type text NOT NULL CHECK (action_type IN ('funding', 'edit', 'delete')),
  field text CHECK (field IN ('title', 'description', 'original_post_url', 'post_image_url')),
  status text NOT NULL DEFAULT 'pending'
    CHECK (status IN ('pending', 'completed', 'cancelled', 'expired')),
  result jsonb NOT NULL DEFAULT '{}'::jsonb,
  expires_at timestamptz NOT NULL DEFAULT (now() + interval '30 minutes'),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX post_ad_advertiser_action_one_pending_idx
  ON private.post_ad_advertiser_action_requests(profile_id, telegram_user_id)
  WHERE status = 'pending';
CREATE INDEX post_ad_advertiser_action_task_idx
  ON private.post_ad_advertiser_action_requests(task_id, created_at DESC);
ALTER TABLE private.post_ad_advertiser_action_requests ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.post_ad_advertiser_action_requests FROM PUBLIC, anon, authenticated;
GRANT ALL ON private.post_ad_advertiser_action_requests TO service_role;

CREATE OR REPLACE FUNCTION public.get_telegram_post_ad_advertiser_dashboard(
  p_profile_id uuid,
  p_telegram_user_id bigint
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth
AS $$
DECLARE
  v_advertiser_id uuid;
  v_campaigns jsonb;
  v_utc_day_start timestamptz :=
    date_trunc('day', now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC';
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role'
     OR p_profile_id IS NULL
     OR p_telegram_user_id IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles
       WHERE id = p_profile_id AND telegram_id = p_telegram_user_id
     ) THEN
    RAISE EXCEPTION 'Authenticated advertiser Telegram identity required';
  END IF;

  SELECT id INTO v_advertiser_id
  FROM public.advertisers
  WHERE user_id = p_profile_id AND status = 'active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Active advertiser account not found'; END IF;

  SELECT COALESCE(jsonb_agg(
    jsonb_build_object(
      'campaign_id', c.id,
      'task_id', t.id,
      'title', c.name,
      'description', c.description,
      'original_post_url', c.target_url,
      'post_image_url', c.post_image_url,
      'campaign_status', c.status,
      'task_status', t.status,
      'is_deleted', EXISTS (
        SELECT 1 FROM private.post_ad_advertiser_campaign_audit a
        WHERE a.task_id = t.id AND a.action = 'delete'
      ),
      'budget_usd', c.budget,
      'reserved_usd', COALESCE(financial.reserved_usd, 0),
      'view_reward_spend_usd', COALESCE(financial.view_reward_spend_usd, 0),
      'platform_charge_spend_usd', COALESCE(financial.platform_charge_spend_usd, 0),
      'refunded_usd', GREATEST(
        COALESCE(financial.refunded_usd, 0),
        COALESCE(c.post_ad_refunded_usd, 0)
      ),
      'advertiser_cost_per_view_usd', COALESCE(
        c.post_ad_view_cost_usd,
        (t.task_config->'post_ad'->>'advertiser_cost_per_view_usd')::numeric
      ),
      'user_reward_per_view_usd', GREATEST(
        0,
        COALESCE(
          c.post_ad_view_cost_usd - COALESCE(
            c.post_ad_platform_charge_usd,
            (t.task_config->'post_ad'->>'platform_charge_usd')::numeric,
            0
          ),
          (t.task_config->'post_ad'->>'user_reward_usd')::numeric,
          0
        )
      ),
      'platform_charge_per_view_usd', COALESCE(
        c.post_ad_platform_charge_usd,
        (t.task_config->'post_ad'->>'platform_charge_usd')::numeric,
        0
      ),
      'user_reward_per_view_fcx', c.post_ad_reward_fcx,
      'max_views', c.post_ad_max_views,
      'completed_views', COALESCE(financial.verified_views, 0),
      'view_seconds', COALESCE(
        c.post_ad_view_seconds,
        (t.task_config->'post_ad'->>'view_seconds')::integer
      ),
      'expires_at', c.ends_at,
      'created_at', c.created_at,
      'today_view_reward_spend_usd', COALESCE(financial.today_view_reward_spend_usd, 0),
      'today_platform_charge_spend_usd', COALESCE(financial.today_platform_charge_spend_usd, 0),
      'today_verified_views', COALESCE(financial.today_verified_views, 0)
    )
    ORDER BY c.created_at DESC
  ), '[]'::jsonb)
  INTO v_campaigns
  FROM public.campaigns c
  JOIN public.sponsored_tasks t
    ON t.campaign_id = c.id
   AND t.advertiser_id = v_advertiser_id
   AND t.task_config->'post_ad'->>'version' = '1'
  LEFT JOIN LATERAL (
    SELECT
      COALESCE(sum(l.amount_usd) FILTER (
        WHERE l.entry_type IN ('reservation', 'funding')
      ), 0) AS reserved_usd,
      COALESCE(sum(l.amount_usd) FILTER (WHERE l.entry_type = 'view_reward'), 0)
        AS view_reward_spend_usd,
      COALESCE(sum(l.amount_usd) FILTER (WHERE l.entry_type = 'platform_charge'), 0)
        AS platform_charge_spend_usd,
      COALESCE(sum(l.amount_usd) FILTER (WHERE l.entry_type = 'refund'), 0)
        AS refunded_usd,
      count(*) FILTER (WHERE l.entry_type = 'view_reward')::integer AS verified_views,
      COALESCE(sum(l.amount_usd) FILTER (
        WHERE l.entry_type = 'view_reward' AND l.created_at >= v_utc_day_start
      ), 0) AS today_view_reward_spend_usd,
      COALESCE(sum(l.amount_usd) FILTER (
        WHERE l.entry_type = 'platform_charge' AND l.created_at >= v_utc_day_start
      ), 0) AS today_platform_charge_spend_usd,
      count(*) FILTER (
        WHERE l.entry_type = 'view_reward' AND l.created_at >= v_utc_day_start
      )::integer AS today_verified_views
    FROM private.post_ad_financial_ledger l
    WHERE l.campaign_id = c.id
      AND l.task_id = t.id
      AND l.advertiser_id = v_advertiser_id
  ) financial ON true
  WHERE c.advertiser_id = v_advertiser_id
    AND c.post_ad_reward_fcx IS NOT NULL;
  RETURN v_campaigns;
END;
$$;

CREATE OR REPLACE FUNCTION public.manage_telegram_post_ad_advertiser_campaign(
  p_profile_id uuid,
  p_telegram_user_id bigint,
  p_task_id uuid,
  p_action text,
  p_request_key text
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth
AS $$
DECLARE
  v_advertiser_id uuid;
  v_existing private.post_ad_advertiser_campaign_audit%ROWTYPE;
  v_task public.sponsored_tasks%ROWTYPE;
  v_campaign public.campaigns%ROWTYPE;
  v_reserved numeric(20,8);
  v_spent numeric(20,8);
  v_refunded numeric(20,8);
  v_verified_views bigint;
  v_cost_per_view numeric(20,8);
  v_old_status text;
  v_new_status text;
  v_result jsonb;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role'
     OR p_profile_id IS NULL OR p_telegram_user_id IS NULL OR p_task_id IS NULL
     OR p_action IS NULL OR p_action NOT IN ('pause', 'resume')
     OR p_request_key IS NULL OR length(p_request_key) NOT BETWEEN 20 AND 64
     OR p_request_key !~ '^[A-Za-z0-9_-]+$'
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles
       WHERE id = p_profile_id AND telegram_id = p_telegram_user_id
     ) THEN
    RAISE EXCEPTION 'Authenticated advertiser Telegram identity and action required';
  END IF;

  SELECT id INTO v_advertiser_id FROM public.advertisers
  WHERE user_id = p_profile_id AND status = 'active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Active advertiser account not found'; END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended(p_request_key, 0));
  SELECT * INTO v_existing FROM private.post_ad_advertiser_campaign_audit
  WHERE request_key = p_request_key FOR UPDATE;
  IF FOUND THEN
    IF v_existing.task_id <> p_task_id OR v_existing.advertiser_id <> v_advertiser_id
       OR v_existing.profile_id <> p_profile_id
       OR v_existing.telegram_user_id <> p_telegram_user_id
       OR v_existing.action <> p_action THEN
      RAISE EXCEPTION 'Campaign action request does not match the advertiser';
    END IF;
    RETURN v_existing.result || jsonb_build_object('duplicate', true);
  END IF;

  SELECT * INTO v_task FROM public.sponsored_tasks
  WHERE id = p_task_id AND advertiser_id = v_advertiser_id
    AND task_config->'post_ad'->>'version' = '1'
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Post Ad campaign not found for this advertiser'; END IF;
  SELECT * INTO v_campaign FROM public.campaigns
  WHERE id = v_task.campaign_id AND advertiser_id = v_advertiser_id
    AND post_ad_view_cost_usd IS NOT NULL
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Post Ad campaign not found for this advertiser'; END IF;

  v_old_status := v_task.status;
  IF p_action = 'pause' THEN
    IF v_task.status <> 'active' OR v_campaign.status <> 'active' THEN
      RAISE EXCEPTION 'Only active Post Ad campaigns can be paused';
    END IF;
    UPDATE public.sponsored_tasks SET status = 'paused', updated_at = now() WHERE id = v_task.id;
    UPDATE public.campaigns SET status = 'paused', updated_at = now() WHERE id = v_campaign.id;
    UPDATE public.task_sessions
    SET status = 'expired', last_error = 'Campaign paused',
        last_error_code = 'campaign_paused', updated_at = now()
    WHERE task_id = v_task.id AND status = 'in_progress';
    v_new_status := 'paused';
  ELSE
    v_cost_per_view := v_campaign.post_ad_view_cost_usd;
    IF v_task.status <> 'paused' OR v_campaign.status <> 'paused'
       OR v_campaign.ends_at IS NULL OR v_campaign.ends_at <= now()
       OR v_campaign.post_ad_max_views IS NULL OR v_cost_per_view IS NULL
       OR v_cost_per_view <= 0
       OR v_task.completed_count >= v_campaign.post_ad_max_views THEN
      RAISE EXCEPTION 'This Post Ad campaign cannot be resumed in its current state';
    END IF;

    SELECT
      COALESCE(sum(l.amount_usd) FILTER (
        WHERE l.entry_type IN ('reservation', 'funding')
      ), 0),
      COALESCE(sum(l.amount_usd) FILTER (
        WHERE l.entry_type IN ('view_reward', 'platform_charge')
      ), 0),
      COALESCE(sum(l.amount_usd) FILTER (WHERE l.entry_type = 'refund'), 0),
      count(*) FILTER (WHERE l.entry_type = 'view_reward')
    INTO v_reserved, v_spent, v_refunded, v_verified_views
    FROM private.post_ad_financial_ledger l
    WHERE l.campaign_id = v_campaign.id AND l.task_id = v_task.id
      AND l.advertiser_id = v_advertiser_id;
    IF v_verified_views >= v_campaign.post_ad_max_views
       OR GREATEST(
         0, v_reserved - v_spent -
           GREATEST(v_refunded, COALESCE(v_campaign.post_ad_refunded_usd, 0))
       ) < v_cost_per_view THEN
      RAISE EXCEPTION 'Post Ad campaign has insufficient remaining reserved funds to resume';
    END IF;
    UPDATE public.sponsored_tasks SET status = 'active', updated_at = now() WHERE id = v_task.id;
    UPDATE public.campaigns SET status = 'active', updated_at = now() WHERE id = v_campaign.id;
    v_new_status := 'active';
  END IF;

  v_result := jsonb_build_object('success', true, 'action', p_action, 'status', v_new_status);
  INSERT INTO private.post_ad_advertiser_campaign_audit(
    campaign_id, task_id, advertiser_id, profile_id, telegram_user_id,
    action, request_key, old_status, new_status, result
  ) VALUES (
    v_campaign.id, v_task.id, v_advertiser_id, p_profile_id, p_telegram_user_id,
    p_action, p_request_key, v_old_status, v_new_status, v_result
  );
  RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_telegram_post_ad_advertiser_pending_action(
  p_profile_id uuid,
  p_telegram_user_id bigint
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth
AS $$
DECLARE
  v_request private.post_ad_advertiser_action_requests%ROWTYPE;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role'
     OR p_profile_id IS NULL OR p_telegram_user_id IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles
       WHERE id = p_profile_id AND telegram_id = p_telegram_user_id
     ) THEN
    RAISE EXCEPTION 'Authenticated advertiser Telegram identity required';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.advertisers
    WHERE user_id = p_profile_id AND status = 'active'
  ) THEN
    RETURN jsonb_build_object('found', false);
  END IF;
  UPDATE private.post_ad_advertiser_action_requests
  SET status = 'expired', updated_at = now()
  WHERE profile_id = p_profile_id AND telegram_user_id = p_telegram_user_id
    AND status = 'pending' AND expires_at <= now();
  SELECT * INTO v_request
  FROM private.post_ad_advertiser_action_requests
  WHERE profile_id = p_profile_id AND telegram_user_id = p_telegram_user_id
    AND status = 'pending' AND expires_at > now()
  ORDER BY created_at DESC LIMIT 1;
  IF NOT FOUND THEN RETURN jsonb_build_object('found', false); END IF;
  RETURN jsonb_build_object(
    'found', true, 'task_id', v_request.task_id, 'request_key', v_request.request_key,
    'action_type', v_request.action_type, 'field', v_request.field
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.manage_telegram_post_ad_advertiser_action(
  p_profile_id uuid,
  p_telegram_user_id bigint,
  p_task_id uuid,
  p_action text,
  p_request_key text,
  p_amount_usd numeric DEFAULT NULL,
  p_changes jsonb DEFAULT '{}'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth, storage
AS $$
DECLARE
  v_advertiser_id uuid;
  v_advertiser public.advertisers%ROWTYPE;
  v_request private.post_ad_advertiser_action_requests%ROWTYPE;
  v_task public.sponsored_tasks%ROWTYPE;
  v_campaign public.campaigns%ROWTYPE;
  v_field text;
  v_value text;
  v_image_path text;
  v_image_metadata jsonb;
  v_image_size bigint;
  v_amount numeric(20,4);
  v_new_budget numeric(20,4);
  v_new_max_view_count numeric;
  v_new_max_views integer;
  v_refund numeric(20,4);
  v_ledger_reserved numeric(20,8);
  v_ledger_spent numeric(20,8);
  v_ledger_refunded numeric(20,8);
  v_old_status text;
  v_new_status text;
  v_result jsonb;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role'
     OR p_profile_id IS NULL OR p_telegram_user_id IS NULL
     OR p_action IS NULL
     OR p_action NOT IN ('fund_prompt', 'edit_menu', 'edit_prompt', 'delete_prompt',
       'complete_input', 'delete_confirm', 'cancel')
     OR p_request_key IS NULL OR length(p_request_key) NOT BETWEEN 20 AND 64
     OR p_request_key !~ '^[A-Za-z0-9_-]+$'
     OR p_changes IS NULL OR jsonb_typeof(p_changes) IS DISTINCT FROM 'object'
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles
       WHERE id = p_profile_id AND telegram_id = p_telegram_user_id
     ) THEN
    RAISE EXCEPTION 'Authenticated advertiser Telegram identity and action required';
  END IF;

  SELECT * INTO v_advertiser FROM public.advertisers
  WHERE user_id = p_profile_id AND status = 'active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Active advertiser account not found'; END IF;
  v_advertiser_id := v_advertiser.id;

  IF p_action IN ('fund_prompt', 'edit_menu', 'edit_prompt', 'delete_prompt') THEN
    IF p_task_id IS NULL THEN RAISE EXCEPTION 'Post Ad task is required'; END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended(p_profile_id::text, 0));
    UPDATE private.post_ad_advertiser_action_requests
    SET status = 'expired', updated_at = now()
    WHERE profile_id = p_profile_id AND telegram_user_id = p_telegram_user_id
      AND status = 'pending' AND expires_at <= now();

    SELECT * INTO v_request FROM private.post_ad_advertiser_action_requests
    WHERE request_key = p_request_key FOR UPDATE;
    IF FOUND THEN
      IF v_request.task_id <> p_task_id OR v_request.advertiser_id <> v_advertiser_id
         OR v_request.profile_id <> p_profile_id
         OR v_request.telegram_user_id <> p_telegram_user_id THEN
        RAISE EXCEPTION 'Post Ad action request does not match the advertiser';
      END IF;
      RETURN v_request.result || jsonb_build_object('duplicate', true);
    END IF;

    SELECT * INTO v_task FROM public.sponsored_tasks
    WHERE id = p_task_id AND advertiser_id = v_advertiser_id
      AND task_config->'post_ad'->>'version' = '1';
    IF NOT FOUND THEN RAISE EXCEPTION 'Post Ad campaign not found for this advertiser'; END IF;
    SELECT * INTO v_campaign FROM public.campaigns
    WHERE id = v_task.campaign_id AND advertiser_id = v_advertiser_id
      AND post_ad_view_cost_usd IS NOT NULL;
    IF NOT FOUND THEN RAISE EXCEPTION 'Post Ad campaign not found for this advertiser'; END IF;

    IF EXISTS (
      SELECT 1 FROM private.post_ad_advertiser_action_requests
      WHERE profile_id = p_profile_id AND telegram_user_id = p_telegram_user_id
        AND status = 'pending' AND expires_at > now()
    ) THEN
      RETURN jsonb_build_object('success', false, 'reason',
        'Finish or cancel your existing Post Ad action first');
    END IF;

    IF p_action = 'fund_prompt' THEN
      IF v_campaign.status NOT IN ('active', 'paused')
         OR v_task.status NOT IN ('active', 'paused')
         OR v_campaign.ends_at IS NULL OR v_campaign.ends_at <= now() THEN
        RETURN jsonb_build_object('success', false, 'reason',
          'Only active or paused, unexpired Post Ads can be funded');
      END IF;
      v_field := NULL;
      v_result := jsonb_build_object(
        'success', true, 'status', 'awaiting_amount',
        'campaign_balance_usd', v_campaign.budget - v_campaign.spent
          - v_campaign.post_ad_refunded_usd,
        'advertising_balance_usd', v_advertiser.wallet_balance
      );
    ELSIF p_action IN ('edit_menu', 'edit_prompt') THEN
      IF v_campaign.status NOT IN ('pending_approval', 'active', 'paused')
         OR v_task.status NOT IN ('pending_approval', 'active', 'paused')
         OR (v_campaign.ends_at IS NOT NULL AND v_campaign.ends_at <= now()) THEN
        RETURN jsonb_build_object('success', false, 'reason',
          'This Post Ad cannot be edited in its current state');
      END IF;
      IF p_action = 'edit_menu' THEN
        RETURN jsonb_build_object('success', true, 'status', 'edit_menu');
      END IF;
      v_field := p_changes->>'field';
      IF v_field IS NULL
         OR v_field NOT IN ('title', 'description', 'original_post_url', 'post_image_url') THEN
        RETURN jsonb_build_object('success', false, 'reason',
          'This Post Ad cannot be edited in its current state');
      END IF;
      v_result := jsonb_build_object(
        'success', true, 'status', 'awaiting_value', 'field', v_field
      );
    ELSE
      IF v_campaign.status NOT IN ('pending_approval', 'active', 'paused', 'rejected')
         OR v_task.status NOT IN ('pending_approval', 'active', 'paused', 'rejected') THEN
        RETURN jsonb_build_object('success', false, 'reason',
          'This Post Ad cannot be deleted in its current state');
      END IF;
      v_field := NULL;
      v_result := jsonb_build_object('success', true, 'status', 'awaiting_confirmation');
    END IF;

    INSERT INTO private.post_ad_advertiser_action_requests(
      request_key, campaign_id, task_id, advertiser_id, profile_id,
      telegram_user_id, action_type, field, result
    ) VALUES (
      p_request_key, v_campaign.id, v_task.id, v_advertiser_id, p_profile_id,
      p_telegram_user_id,
      CASE p_action WHEN 'fund_prompt' THEN 'funding'
        WHEN 'edit_prompt' THEN 'edit' ELSE 'delete' END,
      v_field, v_result
    ) ON CONFLICT DO NOTHING;
    IF NOT FOUND THEN
      RETURN jsonb_build_object('success', false, 'reason',
        'Finish or cancel your existing Post Ad action first');
    END IF;
    RETURN v_result;
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended(p_request_key, 0));
  SELECT * INTO v_request FROM private.post_ad_advertiser_action_requests
  WHERE request_key = p_request_key FOR UPDATE;
  IF NOT FOUND OR v_request.task_id IS DISTINCT FROM p_task_id
     OR v_request.advertiser_id <> v_advertiser_id
     OR v_request.profile_id <> p_profile_id
     OR v_request.telegram_user_id <> p_telegram_user_id THEN
    RAISE EXCEPTION 'Post Ad action request not found for this advertiser';
  END IF;
  IF v_request.status = 'completed' THEN
    RETURN v_request.result || jsonb_build_object('duplicate', true);
  END IF;
  IF v_request.status <> 'pending' OR v_request.expires_at <= now() THEN
    UPDATE private.post_ad_advertiser_action_requests
    SET status = 'expired', updated_at = now()
    WHERE request_key = p_request_key AND status = 'pending';
    RETURN jsonb_build_object('success', false, 'reason',
      'This Post Ad action expired. Open My Post Ads and try again');
  END IF;

  IF p_action = 'cancel' THEN
    UPDATE private.post_ad_advertiser_action_requests
    SET status = 'cancelled', result = jsonb_build_object('success', true, 'status', 'cancelled'),
        updated_at = now()
    WHERE request_key = p_request_key;
    RETURN jsonb_build_object('success', true, 'status', 'cancelled');
  END IF;

  SELECT * INTO v_task FROM public.sponsored_tasks
  WHERE id = v_request.task_id AND advertiser_id = v_advertiser_id
    AND task_config->'post_ad'->>'version' = '1'
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Post Ad campaign not found for this advertiser'; END IF;
  SELECT * INTO v_campaign FROM public.campaigns
  WHERE id = v_task.campaign_id AND advertiser_id = v_advertiser_id
    AND post_ad_view_cost_usd IS NOT NULL
  FOR UPDATE;
  IF NOT FOUND OR v_campaign.id <> v_request.campaign_id THEN
    RAISE EXCEPTION 'Post Ad campaign not found for this advertiser';
  END IF;
  v_old_status := v_task.status;

  IF p_action = 'delete_confirm' THEN
    IF v_request.action_type <> 'delete'
       OR v_campaign.status NOT IN ('pending_approval', 'active', 'paused', 'rejected')
       OR v_task.status NOT IN ('pending_approval', 'active', 'paused', 'rejected') THEN
      RETURN jsonb_build_object('success', false, 'reason',
        'This Post Ad cannot be deleted in its current state');
    END IF;
    SELECT
      COALESCE(sum(l.amount_usd) FILTER (
        WHERE l.entry_type IN ('reservation', 'funding')
      ), 0),
      COALESCE(sum(l.amount_usd) FILTER (
        WHERE l.entry_type IN ('view_reward', 'platform_charge')
      ), 0),
      COALESCE(sum(l.amount_usd) FILTER (WHERE l.entry_type = 'refund'), 0)
    INTO v_ledger_reserved, v_ledger_spent, v_ledger_refunded
    FROM private.post_ad_financial_ledger l
    WHERE l.campaign_id = v_campaign.id AND l.task_id = v_task.id
      AND l.advertiser_id = v_advertiser_id;
    IF v_ledger_reserved <> v_campaign.budget
       OR v_ledger_spent <> v_campaign.spent
       OR v_ledger_refunded <> v_campaign.post_ad_refunded_usd THEN
      RAISE EXCEPTION 'Post Ad ledger does not reconcile with campaign financial totals';
    END IF;
    v_refund := GREATEST(
      0, v_ledger_reserved - v_ledger_spent - v_ledger_refunded
    )::numeric(20,4);
    UPDATE public.sponsored_tasks
    SET status = 'cancelled', updated_at = now()
    WHERE id = v_task.id;
    UPDATE public.campaigns
    SET post_ad_refunded_usd = post_ad_refunded_usd + v_refund,
        status = CASE WHEN status = 'rejected' THEN 'rejected' ELSE 'completed' END,
        updated_at = now()
    WHERE id = v_campaign.id;
    IF v_refund > 0 THEN
      UPDATE public.advertisers
      SET wallet_balance = wallet_balance + v_refund, updated_at = now()
      WHERE id = v_advertiser_id;
      IF NOT FOUND THEN RAISE EXCEPTION 'Advertiser balance account not found'; END IF;
      INSERT INTO private.post_ad_financial_ledger(
        campaign_id, task_id, advertiser_id, entry_type, amount_usd,
        idempotency_key, metadata
      ) VALUES (
        v_campaign.id, v_task.id, v_advertiser_id, 'refund', v_refund,
        'post-ad-delete-refund:' || v_campaign.id::text,
        jsonb_build_object('reason', 'advertiser_deleted_campaign')
      );
    END IF;
    v_new_status := 'deleted';
    v_result := jsonb_build_object(
      'success', true, 'status', v_new_status, 'refunded_usd', v_refund
    );
    INSERT INTO private.post_ad_advertiser_campaign_audit(
      campaign_id, task_id, advertiser_id, profile_id, telegram_user_id,
      action, request_key, old_status, new_status, result
    ) VALUES (
      v_campaign.id, v_task.id, v_advertiser_id, p_profile_id, p_telegram_user_id,
      'delete', p_request_key, v_old_status, v_new_status, v_result
    );
  ELSIF p_action = 'complete_input' AND v_request.action_type = 'funding' THEN
    IF v_campaign.status NOT IN ('active', 'paused')
       OR v_task.status NOT IN ('active', 'paused')
       OR v_campaign.ends_at IS NULL OR v_campaign.ends_at <= now()
       OR p_amount_usd IS NULL OR p_amount_usd <= 0
       OR p_amount_usd <> round(p_amount_usd, 4)
       OR p_amount_usd > 1000000000 THEN
      RETURN jsonb_build_object('success', false, 'reason',
        'Enter a positive amount with up to four decimal places for an active campaign');
    END IF;
    v_amount := p_amount_usd::numeric(20,4);
    SELECT
      COALESCE(sum(l.amount_usd) FILTER (
        WHERE l.entry_type IN ('reservation', 'funding')
      ), 0),
      COALESCE(sum(l.amount_usd) FILTER (
        WHERE l.entry_type IN ('view_reward', 'platform_charge')
      ), 0),
      COALESCE(sum(l.amount_usd) FILTER (WHERE l.entry_type = 'refund'), 0)
    INTO v_ledger_reserved, v_ledger_spent, v_ledger_refunded
    FROM private.post_ad_financial_ledger l
    WHERE l.campaign_id = v_campaign.id AND l.task_id = v_task.id
      AND l.advertiser_id = v_advertiser_id;
    IF v_ledger_reserved <> v_campaign.budget
       OR v_ledger_spent <> v_campaign.spent
       OR v_ledger_refunded <> v_campaign.post_ad_refunded_usd THEN
      RAISE EXCEPTION 'Post Ad ledger does not reconcile with campaign financial totals';
    END IF;
    v_new_budget := v_campaign.budget + v_amount;
    v_new_max_view_count := floor(v_new_budget / v_campaign.post_ad_view_cost_usd);
    IF v_new_budget > 1000000000
       OR v_new_max_view_count <= v_task.completed_count
       OR v_new_max_view_count < v_campaign.post_ad_max_views
       OR v_new_max_view_count > 2147483647
       OR v_new_budget - v_campaign.spent - v_campaign.post_ad_refunded_usd
          < v_campaign.post_ad_view_cost_usd THEN
      RETURN jsonb_build_object('success', false, 'reason',
        'The funding amount must cover at least one additional verified view within supported limits');
    END IF;
    v_new_max_views := v_new_max_view_count::integer;
    SELECT * INTO v_advertiser FROM public.advertisers
    WHERE id = v_advertiser_id AND status = 'active' FOR UPDATE;
    IF NOT FOUND OR v_advertiser.wallet_balance < v_amount THEN
      RETURN jsonb_build_object('success', false, 'reason',
        'Advertising Balance is insufficient for this funding amount');
    END IF;
    UPDATE public.advertisers
    SET wallet_balance = wallet_balance - v_amount, updated_at = now()
    WHERE id = v_advertiser_id AND wallet_balance >= v_amount;
    IF NOT FOUND THEN
      RETURN jsonb_build_object('success', false, 'reason',
        'Advertising Balance changed before funding was completed');
    END IF;
    UPDATE public.campaigns
    SET budget = v_new_budget, post_ad_max_views = v_new_max_views, updated_at = now()
    WHERE id = v_campaign.id;
    UPDATE public.sponsored_tasks
    SET target_count = v_new_max_views,
        max_participants = v_new_max_views,
        budget = v_campaign.post_ad_reward_fcx * v_new_max_views,
        updated_at = now()
    WHERE id = v_task.id;
    INSERT INTO private.post_ad_financial_ledger(
      campaign_id, task_id, advertiser_id, entry_type, amount_usd,
      idempotency_key, metadata
    ) VALUES (
      v_campaign.id, v_task.id, v_advertiser_id, 'funding', v_amount,
      'post-ad-funding:' || p_request_key,
      jsonb_build_object('previous_budget_usd', v_campaign.budget,
        'new_budget_usd', v_new_budget, 'max_views', v_new_max_views)
    );
    v_new_status := v_task.status;
    v_result := jsonb_build_object(
      'success', true, 'status', 'funded', 'amount_usd', v_amount,
      'budget_usd', v_new_budget, 'max_views', v_new_max_views
    );
    INSERT INTO private.post_ad_advertiser_campaign_audit(
      campaign_id, task_id, advertiser_id, profile_id, telegram_user_id,
      action, request_key, old_status, new_status, result
    ) VALUES (
      v_campaign.id, v_task.id, v_advertiser_id, p_profile_id, p_telegram_user_id,
      'fund', p_request_key, v_old_status, v_new_status, v_result
    );
  ELSIF p_action = 'complete_input' AND v_request.action_type = 'edit' THEN
    v_field := v_request.field;
    v_value := btrim(COALESCE(p_changes->>'value', ''));
    IF v_campaign.status NOT IN ('pending_approval', 'active', 'paused')
       OR v_task.status NOT IN ('pending_approval', 'active', 'paused')
       OR (v_campaign.ends_at IS NOT NULL AND v_campaign.ends_at <= now()) THEN
      RETURN jsonb_build_object('success', false, 'reason',
        'This Post Ad cannot be edited in its current state');
    END IF;
    IF v_field = 'title' THEN
      IF length(v_value) NOT BETWEEN 3 AND 100 THEN
        RETURN jsonb_build_object('success', false, 'reason',
          'Title must contain between 3 and 100 characters');
      END IF;
      UPDATE public.campaigns SET name = v_value, updated_at = now() WHERE id = v_campaign.id;
      UPDATE public.sponsored_tasks SET title = v_value, updated_at = now() WHERE id = v_task.id;
    ELSIF v_field = 'description' THEN
      IF length(v_value) NOT BETWEEN 10 AND 2000 THEN
        RETURN jsonb_build_object('success', false, 'reason',
          'Description must contain between 10 and 2,000 characters');
      END IF;
      UPDATE public.campaigns SET description = v_value, updated_at = now() WHERE id = v_campaign.id;
      UPDATE public.sponsored_tasks SET description = v_value, updated_at = now() WHERE id = v_task.id;
    ELSIF v_field = 'original_post_url' THEN
      IF v_value !~ '^https://([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,}([/?#][^[:space:]]*)?$'
         OR v_value ~* '^https://(localhost|127\.|10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)' THEN
        RETURN jsonb_build_object('success', false, 'reason',
          'Enter a supported public HTTPS post URL');
      END IF;
      UPDATE public.campaigns SET target_url = v_value, updated_at = now() WHERE id = v_campaign.id;
      UPDATE public.sponsored_tasks
      SET url = v_value,
          task_config = jsonb_set(task_config, '{post_ad,original_post_url}', to_jsonb(v_value), true),
          updated_at = now()
      WHERE id = v_task.id;
    ELSIF v_field = 'post_image_url' THEN
      IF lower(v_value) IN ('none', 'remove') THEN
        v_value := NULL;
      ELSIF v_value !~ '^https://([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,}([/?#][^[:space:]]*)?$'
         OR v_value ~* '^https://(localhost|127\.|10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)'
         OR v_value !~* '\.(png|jpe?g|webp)([?#][^[:space:]]*)?$' THEN
        RETURN jsonb_build_object('success', false, 'reason',
          'Use a public HTTPS PNG, JPEG, or WebP uploaded through the Post Ad image uploader, or enter none');
      ELSE
        v_image_path := substring(
          v_value FROM '^https://[^/]+/storage/v1/object/public/task-banners/([^?#]+)'
        );
        IF v_image_path IS NULL
           OR (v_image_path !~ ('^' || p_profile_id::text || '/post-ads/[0-9a-f-]{36}\.(png|jpe?g|webp)$')
             AND v_image_path !~ ('^' || p_profile_id::text || '/post-ad/[0-9a-f-]{36}\.(png|jpe?g|webp)$')) THEN
          RETURN jsonb_build_object('success', false, 'reason',
            'Post image must belong to your Post Ad image uploads');
        END IF;
        SELECT metadata INTO v_image_metadata FROM storage.objects
        WHERE bucket_id = 'task-banners' AND name = v_image_path;
        v_image_size := CASE
          WHEN COALESCE(v_image_metadata->>'size', '') ~ '^[0-9]{1,7}$'
            THEN (v_image_metadata->>'size')::bigint
          ELSE NULL
        END;
        IF NOT FOUND OR v_image_metadata->>'mimetype' NOT IN ('image/png', 'image/jpeg', 'image/webp')
           OR v_image_size IS NULL OR v_image_size NOT BETWEEN 1 AND 5242880 THEN
          RETURN jsonb_build_object('success', false, 'reason',
            'Post image must be an uploaded PNG, JPEG, or WebP no larger than 5 MB');
        END IF;
      END IF;
      UPDATE public.campaigns SET post_image_url = v_value, updated_at = now() WHERE id = v_campaign.id;
      UPDATE public.sponsored_tasks
      SET banner_image = v_value,
          task_config = jsonb_set(
            task_config, '{post_ad,post_image_url}', COALESCE(to_jsonb(v_value), 'null'::jsonb), true
          ),
          updated_at = now()
      WHERE id = v_task.id;
    ELSE
      RETURN jsonb_build_object('success', false, 'reason', 'Unsupported Post Ad edit field');
    END IF;
    v_new_status := v_task.status;
    v_result := jsonb_build_object('success', true, 'status', 'updated', 'field', v_field);
    INSERT INTO private.post_ad_advertiser_campaign_audit(
      campaign_id, task_id, advertiser_id, profile_id, telegram_user_id,
      action, request_key, old_status, new_status, result
    ) VALUES (
      v_campaign.id, v_task.id, v_advertiser_id, p_profile_id, p_telegram_user_id,
      'edit', p_request_key, v_old_status, v_new_status, v_result
    );
  ELSE
    RETURN jsonb_build_object('success', false, 'reason', 'Unsupported Post Ad action');
  END IF;

  UPDATE private.post_ad_advertiser_action_requests
  SET status = 'completed', result = v_result, updated_at = now()
  WHERE request_key = p_request_key;
  RETURN v_result;
END;
$$;

REVOKE ALL ON FUNCTION public.get_telegram_post_ad_advertiser_dashboard(uuid, bigint)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_telegram_post_ad_advertiser_dashboard(uuid, bigint)
  TO service_role;
REVOKE ALL ON FUNCTION public.manage_telegram_post_ad_advertiser_campaign(
  uuid, bigint, uuid, text, text
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.manage_telegram_post_ad_advertiser_campaign(
  uuid, bigint, uuid, text, text
) TO service_role;
REVOKE ALL ON FUNCTION public.get_telegram_post_ad_advertiser_pending_action(uuid, bigint)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_telegram_post_ad_advertiser_pending_action(uuid, bigint)
  TO service_role;
REVOKE ALL ON FUNCTION public.manage_telegram_post_ad_advertiser_action(
  uuid, bigint, uuid, text, text, numeric, jsonb
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.manage_telegram_post_ad_advertiser_action(
  uuid, bigint, uuid, text, text, numeric, jsonb
) TO service_role;

NOTIFY pgrst, 'reload schema';
COMMIT;