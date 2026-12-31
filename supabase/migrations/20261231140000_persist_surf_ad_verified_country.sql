BEGIN;

ALTER TABLE public.profiles
  ADD COLUMN IF NOT EXISTS verified_country_code text,
  ADD COLUMN IF NOT EXISTS verified_country_source text,
  ADD COLUMN IF NOT EXISTS verified_country_at timestamptz;

ALTER TABLE public.profiles DROP CONSTRAINT IF EXISTS profiles_verified_country_check;
ALTER TABLE public.profiles ADD CONSTRAINT profiles_verified_country_check CHECK (
  (verified_country_code IS NULL AND verified_country_source IS NULL AND verified_country_at IS NULL)
  OR (
    verified_country_code ~ '^[A-Z]{2}$'
    AND verified_country_source IN ('vercel_ip_country', 'server_task_session')
    AND verified_country_at IS NOT NULL
  )
);

CREATE OR REPLACE FUNCTION public.persist_server_verified_country(
  p_profile_id uuid,
  p_country_code text,
  p_source text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $$
DECLARE
  v_existing public.profiles%ROWTYPE;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'Service authentication required';
  END IF;
  IF p_country_code IS NULL
     OR p_country_code !~ '^[A-Z]{2}$'
     OR p_country_code NOT IN ('AD', 'AE', 'AF', 'AG', 'AI', 'AL', 'AM', 'AO', 'AQ', 'AR', 'AS', 'AT', 'AU', 'AW', 'AX', 'AZ', 'BA', 'BB', 'BD', 'BE', 'BF', 'BG', 'BH', 'BI', 'BJ', 'BL', 'BM', 'BN', 'BO', 'BQ', 'BR', 'BS', 'BT', 'BV', 'BW', 'BY', 'BZ', 'CA', 'CC', 'CD', 'CF', 'CG', 'CH', 'CI', 'CK', 'CL', 'CM', 'CN', 'CO', 'CR', 'CU', 'CV', 'CW', 'CX', 'CY', 'CZ', 'DE', 'DJ', 'DK', 'DM', 'DO', 'DZ', 'EC', 'EE', 'EG', 'EH', 'ER', 'ES', 'ET', 'FI', 'FJ', 'FK', 'FM', 'FO', 'FR', 'GA', 'GB', 'GD', 'GE', 'GF', 'GG', 'GH', 'GI', 'GL', 'GM', 'GN', 'GP', 'GQ', 'GR', 'GS', 'GT', 'GU', 'GW', 'GY', 'HK', 'HM', 'HN', 'HR', 'HT', 'HU', 'ID', 'IE', 'IL', 'IM', 'IN', 'IO', 'IQ', 'IR', 'IS', 'IT', 'JE', 'JM', 'JO', 'JP', 'KE', 'KG', 'KH', 'KI', 'KM', 'KN', 'KP', 'KR', 'KW', 'KY', 'KZ', 'LA', 'LB', 'LC', 'LI', 'LK', 'LR', 'LS', 'LT', 'LU', 'LV', 'LY', 'MA', 'MC', 'MD', 'ME', 'MF', 'MG', 'MH', 'MK', 'ML', 'MM', 'MN', 'MO', 'MP', 'MQ', 'MR', 'MS', 'MT', 'MU', 'MV', 'MW', 'MX', 'MY', 'MZ', 'NA', 'NC', 'NE', 'NF', 'NG', 'NI', 'NL', 'NO', 'NP', 'NR', 'NU', 'NZ', 'OM', 'PA', 'PE', 'PF', 'PG', 'PH', 'PK', 'PL', 'PM', 'PN', 'PR', 'PS', 'PT', 'PW', 'PY', 'QA', 'RE', 'RO', 'RS', 'RU', 'RW', 'SA', 'SB', 'SC', 'SD', 'SE', 'SG', 'SH', 'SI', 'SJ', 'SK', 'SL', 'SM', 'SN', 'SO', 'SR', 'SS', 'ST', 'SV', 'SX', 'SY', 'SZ', 'TC', 'TD', 'TF', 'TG', 'TH', 'TJ', 'TK', 'TL', 'TM', 'TN', 'TO', 'TR', 'TT', 'TV', 'TW', 'TZ', 'UA', 'UG', 'UM', 'US', 'UY', 'UZ', 'VA', 'VC', 'VE', 'VG', 'VI', 'VN', 'VU', 'WF', 'WS', 'YE', 'YT', 'ZA', 'ZM', 'ZW')
     OR p_source NOT IN ('vercel_ip_country', 'server_task_session') THEN
    RAISE EXCEPTION 'Verified country evidence is invalid';
  END IF;
  SELECT * INTO STRICT v_existing FROM public.profiles WHERE id = p_profile_id FOR UPDATE;
  IF v_existing.verified_country_code IS NOT NULL THEN
    RETURN jsonb_build_object(
      'success', true,
      'country_code', v_existing.verified_country_code,
      'source', v_existing.verified_country_source,
      'verified_at', v_existing.verified_country_at,
      'reused', true
    );
  END IF;
  UPDATE public.profiles
  SET verified_country_code = p_country_code,
      verified_country_source = p_source,
      verified_country_at = now(),
      updated_at = now()
  WHERE id = p_profile_id;
  RETURN jsonb_build_object(
    'success', true,
    'country_code', p_country_code,
    'source', p_source,
    'verified_at', now(),
    'reused', false
  );
END;
$$;

REVOKE ALL ON FUNCTION public.persist_server_verified_country(uuid, text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.persist_server_verified_country(uuid, text, text)
  TO service_role;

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
  ORDER BY ts.reward_amount DESC, ts.created_at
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

COMMIT;
