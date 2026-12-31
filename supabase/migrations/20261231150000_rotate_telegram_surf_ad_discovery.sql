BEGIN;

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
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'Service authentication required';
  END IF;
  IF p_token_hash !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'Surf Ad visit token is invalid';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.profiles p
    WHERE p.id = p_profile_id
      AND p.telegram_id = p_telegram_user_id
      AND NOT p.is_banned
  ) THEN
    RAISE EXCEPTION 'Surf Ad earning identity is invalid';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.telegram_surf_ad_visit_sessions
    WHERE token_hash = p_token_hash
  ) THEN
    RAISE EXCEPTION 'Visit token collision';
  END IF;

  INSERT INTO public.telegram_surf_ad_browse_sessions(profile_id, telegram_user_id)
  VALUES (p_profile_id, p_telegram_user_id)
  ON CONFLICT (profile_id) DO NOTHING;
  SELECT * INTO STRICT b
  FROM public.telegram_surf_ad_browse_sessions
  WHERE profile_id = p_profile_id
    AND telegram_user_id = p_telegram_user_id
  FOR UPDATE;
  IF b.current_visit_session_id IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.telegram_surf_ad_visit_sessions
    WHERE id = b.current_visit_session_id
      AND status IN ('issued', 'started')
      AND expires_at > now()
  ) THEN
    RAISE EXCEPTION 'Complete, skip, or wait for the current Surf Ad visit';
  END IF;
  IF NOT (SELECT surf_ad_enabled FROM public.platform_settings WHERE id = 1) THEN
    RETURN jsonb_build_object('success', false, 'reason', 'disabled');
  END IF;

  SELECT ts.* INTO t
  FROM (
    SELECT ts.id,
      row_number() OVER (
        ORDER BY ts.reward_amount DESC, ts.created_at, ts.id
      ) AS rotation_row,
      count(*) OVER () AS candidate_count
    FROM public.sponsored_tasks ts
    JOIN public.telegram_surf_ad_campaigns sc ON sc.task_id = ts.id
    JOIN public.campaigns base ON base.id = sc.campaign_id
      AND base.status = 'active'
      AND base.starts_at IS NOT NULL
      AND base.starts_at <= now()
    WHERE ts.status = 'active'
      AND ts.starts_at IS NOT NULL
      AND ts.starts_at <= now()
      AND (ts.expires_at IS NULL OR ts.expires_at > now())
      AND (ts.max_participants = 0 OR ts.completed_count < ts.max_participants)
      AND (
        ts.max_participants = 0
        OR ts.completed_count + (
          SELECT count(*)::integer
          FROM public.telegram_surf_ad_visit_sessions active_visit
          WHERE active_visit.task_id = ts.id
            AND active_visit.status IN ('issued', 'started')
            AND active_visit.expires_at > now()
        ) < ts.max_participants
      )
      AND (
        cardinality(COALESCE(ts.country_targeting, ARRAY[]::text[])) = 0
        OR (
          p_country_code IS NOT NULL
          AND upper(p_country_code) = ANY(ts.country_targeting)
        )
      )
      AND NOT (ts.id = ANY(b.skipped_task_ids))
      AND sc.deleted_at IS NULL
      AND sc.pricing_snapshot IS NOT NULL
      AND private.telegram_surf_ad_financially_valid(ts.id)
      AND sc.reserved_budget_usd - sc.spent_usd - sc.refunded_usd >=
        (
          (
            SELECT count(*)::numeric
            FROM public.telegram_surf_ad_visit_sessions active_visit
            WHERE active_visit.task_id = ts.id
              AND active_visit.status IN ('issued', 'started')
              AND active_visit.expires_at > now()
          ) + 1
        ) * (sc.advertiser_cpc_usd + sc.geography_surcharge_usd)
      AND NOT EXISTS (
        SELECT 1 FROM public.task_completions tc
        WHERE tc.task_id = ts.id
          AND tc.user_id = p_profile_id
      )
  ) candidates
  JOIN public.sponsored_tasks ts ON ts.id = candidates.id
  ORDER BY (
    (candidates.rotation_row - 1 +
      mod(abs(hashtextextended(p_profile_id::text, 0)::numeric), candidates.candidate_count)
    ) % candidates.candidate_count
  ),
  ts.reward_amount DESC,
  ts.created_at
  LIMIT 1
  FOR UPDATE OF ts SKIP LOCKED;

  IF NOT FOUND THEN
    IF p_country_code IS NULL AND EXISTS (
      SELECT 1
      FROM public.sponsored_tasks ts
      JOIN public.telegram_surf_ad_campaigns sc ON sc.task_id = ts.id
      JOIN public.campaigns base ON base.id = sc.campaign_id
      WHERE ts.status = 'active'
        AND ts.starts_at IS NOT NULL
        AND ts.starts_at <= now()
        AND (ts.expires_at IS NULL OR ts.expires_at > now())
        AND (ts.max_participants = 0 OR ts.completed_count < ts.max_participants)
        AND cardinality(COALESCE(ts.country_targeting, ARRAY[]::text[])) > 0
        AND NOT (ts.id = ANY(b.skipped_task_ids))
        AND sc.deleted_at IS NULL
        AND sc.pricing_snapshot IS NOT NULL
        AND private.telegram_surf_ad_financially_valid(ts.id)
        AND sc.reserved_budget_usd - sc.spent_usd - sc.refunded_usd >=
          sc.advertiser_cpc_usd + sc.geography_surcharge_usd
        AND NOT EXISTS (
          SELECT 1 FROM public.task_completions tc
          WHERE tc.task_id = ts.id
            AND tc.user_id = p_profile_id
        )
    ) THEN
      RETURN jsonb_build_object(
        'success', false,
        'reason', 'country_verification_required'
      );
    END IF;
    RETURN jsonb_build_object('success', false, 'reason', 'none_available');
  END IF;

  SELECT * INTO STRICT c
  FROM public.telegram_surf_ad_campaigns
  WHERE task_id = t.id
    AND deleted_at IS NULL
    AND pricing_snapshot IS NOT NULL
  FOR SHARE;
  v_reward_fcx := (c.pricing_snapshot->>'reward_fcx')::numeric;
  INSERT INTO public.telegram_surf_ad_visit_sessions(
    task_id, public_campaign_id, profile_id, telegram_user_id, token_hash, viewing_mode
  ) VALUES (
    t.id, c.public_campaign_id, p_profile_id, p_telegram_user_id, p_token_hash, c.viewing_mode
  )
  RETURNING id INTO v_session_id;
  UPDATE public.telegram_surf_ad_browse_sessions
  SET current_visit_session_id = v_session_id,
      expires_at = now() + interval '30 minutes',
      updated_at = now()
  WHERE profile_id = p_profile_id;
  RETURN jsonb_build_object(
    'success', true,
    'session_id', v_session_id,
    'task_id', t.id,
    'public_campaign_id', c.public_campaign_id,
    'title', t.title,
    'description', t.description,
    'reward_fcx', v_reward_fcx,
    'viewing_mode', c.viewing_mode,
    'viewing_duration_seconds', c.viewing_duration_seconds,
    'token_expires_at', now() + interval '15 minutes'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.telegram_surf_ad_next(uuid, bigint, text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.telegram_surf_ad_next(uuid, bigint, text, text)
  TO service_role;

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
    'viewing_mode', d.viewing_mode,
    'country_targeting', d.country_targeting,
    'country_code', p_country_code,
    'outstanding_visits', d.outstanding_visits,
    'reasons', d.reasons
  ) ORDER BY d.created_at DESC), '[]'::jsonb)
  INTO v_rows
  FROM (
    SELECT sc.public_campaign_id, t.title, t.status AS task_status,
      base.status AS campaign_status, t.starts_at, t.created_at,
      sc.viewing_mode, COALESCE(t.country_targeting, ARRAY[]::text[]) AS country_targeting,
      (
        SELECT count(*)::integer
        FROM public.telegram_surf_ad_visit_sessions v
        WHERE v.task_id = sc.task_id
          AND v.status IN ('issued', 'started')
          AND v.expires_at > now()
      ) AS outstanding_visits,
      array_remove(ARRAY[
        CASE WHEN t.status = 'pending_approval'
          OR (base.status = 'draft' AND sc.pricing_snapshot IS NULL)
          THEN 'awaiting_approval' END,
        CASE WHEN t.status <> 'active' AND t.status <> 'pending_approval'
          THEN 'task_not_active' END,
        CASE WHEN t.starts_at IS NULL THEN 'missing_start_time' END,
        CASE WHEN base.starts_at IS NULL THEN 'missing_base_campaign_start_time' END,
        CASE WHEN base.status <> 'active' THEN 'base_campaign_inactive' END,
        CASE WHEN t.expires_at IS NOT NULL AND t.expires_at <= now()
          THEN 'expired_campaign' END,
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
        CASE WHEN t.max_participants > 0
          AND t.completed_count + (
            SELECT count(*)::integer
            FROM public.telegram_surf_ad_visit_sessions v
            WHERE v.task_id = sc.task_id
              AND v.status IN ('issued', 'started')
              AND v.expires_at > now()
          ) >= t.max_participants
          THEN 'completion_capacity_reserved' END,
        CASE WHEN cardinality(COALESCE(t.country_targeting, ARRAY[]::text[])) > 0
          AND p_country_code IS NULL
          THEN 'earner_country_unknown' END,
        CASE WHEN p_country_code IS NOT NULL
          AND cardinality(COALESCE(t.country_targeting, ARRAY[]::text[])) > 0
          AND upper(p_country_code) <> ALL(t.country_targeting)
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

REVOKE ALL ON FUNCTION public.get_telegram_surf_ad_discovery_diagnostics(bigint, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_telegram_surf_ad_discovery_diagnostics(bigint, text)
  TO service_role;

COMMIT;
