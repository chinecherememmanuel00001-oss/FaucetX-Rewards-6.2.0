BEGIN;

CREATE TABLE IF NOT EXISTS private.post_ad_advertiser_campaign_audit (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  campaign_id uuid NOT NULL REFERENCES public.campaigns(id) ON DELETE RESTRICT,
  task_id uuid NOT NULL REFERENCES public.sponsored_tasks(id) ON DELETE RESTRICT,
  advertiser_id uuid NOT NULL REFERENCES public.advertisers(id) ON DELETE RESTRICT,
  profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  telegram_user_id bigint NOT NULL,
  action text NOT NULL CHECK (action IN ('pause', 'resume')),
  request_key text NOT NULL UNIQUE,
  old_status text NOT NULL,
  new_status text NOT NULL,
  result jsonb NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS post_ad_advertiser_campaign_audit_task_idx
  ON private.post_ad_advertiser_campaign_audit(task_id, created_at DESC);
ALTER TABLE private.post_ad_advertiser_campaign_audit ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.post_ad_advertiser_campaign_audit FROM PUBLIC, anon, authenticated;
GRANT ALL ON private.post_ad_advertiser_campaign_audit TO service_role;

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
       SELECT 1
       FROM public.profiles
       WHERE id = p_profile_id AND telegram_id = p_telegram_user_id
     ) THEN
    RAISE EXCEPTION 'Authenticated advertiser Telegram identity required';
  END IF;

  SELECT id INTO v_advertiser_id
  FROM public.advertisers
  WHERE user_id = p_profile_id AND status = 'active';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Active advertiser account not found';
  END IF;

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
      COALESCE(sum(l.amount_usd) FILTER (WHERE l.entry_type = 'reservation'), 0)
        AS reserved_usd,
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
     OR p_profile_id IS NULL
     OR p_telegram_user_id IS NULL
     OR p_task_id IS NULL
     OR p_action IS NULL
     OR p_action NOT IN ('pause', 'resume')
     OR p_request_key IS NULL
     OR length(p_request_key) NOT BETWEEN 20 AND 64
     OR p_request_key !~ '^[A-Za-z0-9_-]+$'
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles
       WHERE id = p_profile_id AND telegram_id = p_telegram_user_id
     ) THEN
    RAISE EXCEPTION 'Authenticated advertiser Telegram identity and action required';
  END IF;

  SELECT id INTO v_advertiser_id
  FROM public.advertisers
  WHERE user_id = p_profile_id AND status = 'active';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Active advertiser account not found';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended(p_request_key, 0));
  SELECT * INTO v_existing
  FROM private.post_ad_advertiser_campaign_audit
  WHERE request_key = p_request_key
  FOR UPDATE;
  IF FOUND THEN
    IF v_existing.task_id <> p_task_id
       OR v_existing.advertiser_id <> v_advertiser_id
       OR v_existing.profile_id <> p_profile_id
       OR v_existing.telegram_user_id <> p_telegram_user_id
       OR v_existing.action <> p_action THEN
      RAISE EXCEPTION 'Campaign action request does not match the advertiser';
    END IF;
    RETURN v_existing.result || jsonb_build_object('duplicate', true);
  END IF;

  SELECT * INTO v_task
  FROM public.sponsored_tasks
  WHERE id = p_task_id AND advertiser_id = v_advertiser_id
    AND task_config->'post_ad'->>'version' = '1'
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Post Ad campaign not found for this advertiser';
  END IF;

  SELECT * INTO v_campaign
  FROM public.campaigns
  WHERE id = v_task.campaign_id
    AND advertiser_id = v_advertiser_id
    AND post_ad_view_cost_usd IS NOT NULL
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Post Ad campaign not found for this advertiser';
  END IF;

  v_old_status := v_task.status;
  IF p_action = 'pause' THEN
    IF v_task.status <> 'active' OR v_campaign.status <> 'active' THEN
      RAISE EXCEPTION 'Only active Post Ad campaigns can be paused';
    END IF;
    UPDATE public.sponsored_tasks
    SET status = 'paused', updated_at = now()
    WHERE id = v_task.id;
    UPDATE public.campaigns
    SET status = 'paused', updated_at = now()
    WHERE id = v_campaign.id;
    UPDATE public.task_sessions
    SET status = 'expired',
        last_error = 'Campaign paused',
        last_error_code = 'campaign_paused',
        updated_at = now()
    WHERE task_id = v_task.id AND status = 'in_progress';
    v_new_status := 'paused';
  ELSE
    v_cost_per_view := COALESCE(
      v_campaign.post_ad_view_cost_usd,
      (v_task.task_config->'post_ad'->>'advertiser_cost_per_view_usd')::numeric
    );
    IF v_task.status <> 'paused' OR v_campaign.status <> 'paused'
       OR v_campaign.ends_at IS NULL OR v_campaign.ends_at <= now()
       OR v_campaign.post_ad_max_views IS NULL
       OR v_cost_per_view IS NULL OR v_cost_per_view <= 0
       OR v_task.completed_count >= v_campaign.post_ad_max_views THEN
      RAISE EXCEPTION 'This Post Ad campaign cannot be resumed in its current state';
    END IF;

    SELECT
      COALESCE(sum(l.amount_usd) FILTER (WHERE l.entry_type = 'reservation'), 0),
      COALESCE(sum(l.amount_usd) FILTER (
        WHERE l.entry_type IN ('view_reward', 'platform_charge')
      ), 0),
      COALESCE(sum(l.amount_usd) FILTER (WHERE l.entry_type = 'refund'), 0),
      count(*) FILTER (WHERE l.entry_type = 'view_reward')
    INTO v_reserved, v_spent, v_refunded, v_verified_views
    FROM private.post_ad_financial_ledger l
    WHERE l.campaign_id = v_campaign.id
      AND l.task_id = v_task.id
      AND l.advertiser_id = v_advertiser_id;

    IF v_verified_views >= v_campaign.post_ad_max_views
       OR GREATEST(
         0,
         v_reserved - v_spent - GREATEST(v_refunded, COALESCE(v_campaign.post_ad_refunded_usd, 0))
       ) < v_cost_per_view THEN
      RAISE EXCEPTION 'Post Ad campaign has insufficient remaining reserved funds to resume';
    END IF;

    UPDATE public.sponsored_tasks
    SET status = 'active', updated_at = now()
    WHERE id = v_task.id;
    UPDATE public.campaigns
    SET status = 'active', updated_at = now()
    WHERE id = v_campaign.id;
    v_new_status := 'active';
  END IF;

  v_result := jsonb_build_object(
    'success', true,
    'action', p_action,
    'status', v_new_status
  );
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

REVOKE ALL ON FUNCTION public.get_telegram_post_ad_advertiser_dashboard(uuid, bigint)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_telegram_post_ad_advertiser_dashboard(uuid, bigint)
  TO service_role;
REVOKE ALL ON FUNCTION public.manage_telegram_post_ad_advertiser_campaign(uuid, bigint, uuid, text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.manage_telegram_post_ad_advertiser_campaign(uuid, bigint, uuid, text, text)
  TO service_role;

NOTIFY pgrst, 'reload schema';
COMMIT;