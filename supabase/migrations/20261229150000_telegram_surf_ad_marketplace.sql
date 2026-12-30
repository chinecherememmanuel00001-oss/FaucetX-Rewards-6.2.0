BEGIN;

CREATE OR REPLACE FUNCTION private.generate_telegram_surf_ad_public_id()
RETURNS text
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = pg_catalog, public, private, extensions
AS $$
DECLARE
  v_bytes bytea;
  v_number bigint;
  v_id text;
BEGIN
  LOOP
    v_bytes := extensions.gen_random_bytes(4);
    v_number := 100000000 + (
      (
        get_byte(v_bytes, 0)::bigint * 16777216 +
        get_byte(v_bytes, 1)::bigint * 65536 +
        get_byte(v_bytes, 2)::bigint * 256 +
        get_byte(v_bytes, 3)::bigint
      ) % 900000000
    );
    v_id := v_number::text;
    EXIT WHEN NOT EXISTS (
      SELECT 1 FROM public.telegram_surf_ad_campaigns c
      WHERE c.public_campaign_id = v_id
    );
  END LOOP;
  RETURN v_id;
END;
$$;

REVOKE ALL ON FUNCTION private.generate_telegram_surf_ad_public_id()
  FROM PUBLIC, anon, authenticated;

ALTER TABLE public.telegram_surf_ad_campaigns
  ADD COLUMN public_campaign_id text;

UPDATE public.telegram_surf_ad_campaigns
SET public_campaign_id = private.generate_telegram_surf_ad_public_id()
WHERE public_campaign_id IS NULL;

ALTER TABLE public.telegram_surf_ad_campaigns
  ALTER COLUMN public_campaign_id SET DEFAULT private.generate_telegram_surf_ad_public_id(),
  ALTER COLUMN public_campaign_id SET NOT NULL,
  ADD CONSTRAINT telegram_surf_ad_campaigns_public_campaign_id_key UNIQUE (public_campaign_id),
  ADD CONSTRAINT telegram_surf_ad_campaigns_public_campaign_id_check
    CHECK (public_campaign_id ~ '^[0-9]{9}$');

CREATE OR REPLACE FUNCTION private.prevent_telegram_surf_ad_public_id_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, private
AS $$
BEGIN
  IF NEW.public_campaign_id IS DISTINCT FROM OLD.public_campaign_id THEN
    RAISE EXCEPTION 'Surf Ad public campaign ID is immutable';
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION private.prevent_telegram_surf_ad_public_id_change()
  FROM PUBLIC, anon, authenticated;
CREATE TRIGGER telegram_surf_ad_public_campaign_id_immutable
BEFORE UPDATE OF public_campaign_id ON public.telegram_surf_ad_campaigns
FOR EACH ROW EXECUTE FUNCTION private.prevent_telegram_surf_ad_public_id_change();

ALTER TABLE public.telegram_surf_ad_visit_sessions
  ADD COLUMN public_campaign_id text,
  ADD COLUMN last_heartbeat_at timestamptz;

UPDATE public.telegram_surf_ad_visit_sessions v
SET public_campaign_id = c.public_campaign_id
FROM public.telegram_surf_ad_campaigns c
WHERE c.task_id = v.task_id;

ALTER TABLE public.telegram_surf_ad_visit_sessions
  ALTER COLUMN public_campaign_id SET NOT NULL,
  ADD CONSTRAINT telegram_surf_ad_visit_public_campaign_id_check
    CHECK (public_campaign_id ~ '^[0-9]{9}$'),
  ADD CONSTRAINT telegram_surf_ad_visit_public_campaign_id_fkey
    FOREIGN KEY (public_campaign_id)
    REFERENCES public.telegram_surf_ad_campaigns(public_campaign_id)
    ON DELETE RESTRICT;

CREATE INDEX telegram_surf_ad_visit_campaign_idx
  ON public.telegram_surf_ad_visit_sessions(public_campaign_id, created_at DESC);

CREATE TABLE public.telegram_surf_ad_reports (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  task_id uuid NOT NULL REFERENCES public.telegram_surf_ad_campaigns(task_id) ON DELETE RESTRICT,
  public_campaign_id text NOT NULL
    REFERENCES public.telegram_surf_ad_campaigns(public_campaign_id) ON DELETE RESTRICT,
  profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  telegram_user_id bigint NOT NULL,
  reason text NOT NULL CHECK (reason IN (
    'broken_website', 'misleading_content', 'suspicious_or_malicious',
    'inappropriate_content', 'other'
  )),
  description text CHECK (description IS NULL OR length(description) <= 1000),
  status text NOT NULL DEFAULT 'open'
    CHECK (status IN ('open', 'reviewing', 'resolved', 'dismissed')),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX telegram_surf_ad_reports_one_active_per_user_campaign
  ON public.telegram_surf_ad_reports(profile_id, task_id)
  WHERE status IN ('open', 'reviewing');
CREATE INDEX telegram_surf_ad_reports_review_queue_idx
  ON public.telegram_surf_ad_reports(status, created_at DESC);
ALTER TABLE public.telegram_surf_ad_reports ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.telegram_surf_ad_reports FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.telegram_surf_ad_reports TO service_role;

CREATE TABLE public.telegram_surf_ad_completion_notifications (
  visit_session_id uuid PRIMARY KEY
    REFERENCES public.telegram_surf_ad_visit_sessions(id) ON DELETE CASCADE,
  profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  telegram_user_id bigint NOT NULL,
  reward_fcx numeric(20,4) NOT NULL CHECK (reward_fcx > 0),
  success_claimed_at timestamptz,
  next_task_claimed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.telegram_surf_ad_completion_notifications ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.telegram_surf_ad_completion_notifications FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.telegram_surf_ad_completion_notifications TO service_role;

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
  WHERE ts.status = 'active'
    AND ts.starts_at <= now()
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

CREATE OR REPLACE FUNCTION public.resume_telegram_surf_ad_browse(
  p_profile_id uuid,
  p_telegram_user_id bigint,
  p_token_hash text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $$
DECLARE
  b public.telegram_surf_ad_browse_sessions%ROWTYPE;
  v public.telegram_surf_ad_visit_sessions%ROWTYPE;
  c public.telegram_surf_ad_campaigns%ROWTYPE;
  t public.sponsored_tasks%ROWTYPE;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role'
     OR p_token_hash !~ '^[0-9a-f]{64}$'
     OR NOT EXISTS (SELECT 1 FROM public.profiles p
       WHERE p.id = p_profile_id AND p.telegram_id = p_telegram_user_id AND NOT p.is_banned) THEN
    RAISE EXCEPTION 'Surf Ad earning identity is invalid';
  END IF;
  INSERT INTO public.telegram_surf_ad_browse_sessions(profile_id, telegram_user_id)
  VALUES (p_profile_id, p_telegram_user_id)
  ON CONFLICT (profile_id) DO NOTHING;
  SELECT * INTO STRICT b FROM public.telegram_surf_ad_browse_sessions
  WHERE profile_id = p_profile_id AND telegram_user_id = p_telegram_user_id FOR UPDATE;
  IF b.current_visit_session_id IS NULL THEN
    RETURN jsonb_build_object('success', true, 'has_current', false);
  END IF;
  SELECT * INTO v FROM public.telegram_surf_ad_visit_sessions
  WHERE id = b.current_visit_session_id FOR UPDATE;
  IF NOT FOUND OR v.expires_at <= now() OR v.status NOT IN ('issued', 'started') THEN
    UPDATE public.telegram_surf_ad_visit_sessions SET status = 'expired'
    WHERE id = b.current_visit_session_id AND status IN ('issued', 'started');
    UPDATE public.telegram_surf_ad_browse_sessions
    SET current_visit_session_id = NULL, updated_at = now()
    WHERE profile_id = p_profile_id;
    RETURN jsonb_build_object('success', true, 'has_current', false);
  END IF;
  IF v.status = 'started' THEN
    RETURN jsonb_build_object('success', true, 'has_current', true, 'active', true);
  END IF;
  IF EXISTS (SELECT 1 FROM public.telegram_surf_ad_visit_sessions WHERE token_hash = p_token_hash) THEN
    RAISE EXCEPTION 'Visit token collision';
  END IF;
  UPDATE public.telegram_surf_ad_visit_sessions
  SET token_hash = p_token_hash, expires_at = now() + interval '15 minutes'
  WHERE id = v.id;
  UPDATE public.telegram_surf_ad_browse_sessions
  SET expires_at = now() + interval '30 minutes', updated_at = now()
  WHERE profile_id = p_profile_id;
  SELECT * INTO STRICT c FROM public.telegram_surf_ad_campaigns
  WHERE task_id = v.task_id AND public_campaign_id = v.public_campaign_id;
  SELECT * INTO STRICT t FROM public.sponsored_tasks WHERE id = v.task_id;
  RETURN jsonb_build_object(
    'success', true, 'has_current', true, 'active', false,
    'session_id', v.id, 'public_campaign_id', c.public_campaign_id,
    'title', t.title, 'description', t.description,
    'reward_fcx', (c.pricing_snapshot->>'reward_fcx')::numeric,
    'viewing_mode', v.viewing_mode,
    'viewing_duration_seconds', c.viewing_duration_seconds,
    'token_expires_at', now() + interval '15 minutes'
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.start_telegram_surf_ad_visit_by_public_id(
  p_public_campaign_id text,
  p_token_hash text,
  p_expected_mode text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $$
DECLARE
  v_visit public.telegram_surf_ad_visit_sessions%ROWTYPE;
  v_result jsonb;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role'
     OR p_public_campaign_id !~ '^[0-9]{9}$'
     OR p_token_hash !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'Surf Ad public visit authorization is invalid';
  END IF;
  SELECT * INTO STRICT v_visit FROM public.telegram_surf_ad_visit_sessions
  WHERE public_campaign_id = p_public_campaign_id AND token_hash = p_token_hash;
  v_result := public.start_telegram_surf_ad_visit(p_token_hash, p_expected_mode);
  RETURN v_result || jsonb_build_object('public_campaign_id', p_public_campaign_id);
END;
$$;

CREATE OR REPLACE FUNCTION public.heartbeat_telegram_surf_ad_visit(
  p_public_campaign_id text,
  p_token_hash text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $$
DECLARE
  v_visit public.telegram_surf_ad_visit_sessions%ROWTYPE;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role'
     OR p_public_campaign_id !~ '^[0-9]{9}$'
     OR p_token_hash !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'Surf Ad heartbeat authorization is invalid';
  END IF;
  UPDATE public.telegram_surf_ad_visit_sessions
  SET last_heartbeat_at = now()
  WHERE public_campaign_id = p_public_campaign_id AND token_hash = p_token_hash
    AND status = 'started' AND expires_at > now()
  RETURNING * INTO v_visit;
  IF NOT FOUND THEN RAISE EXCEPTION 'Surf Ad visit is expired or inactive'; END IF;
  RETURN jsonb_build_object('success', true, 'server_time', now());
END;
$$;

CREATE OR REPLACE FUNCTION public.complete_telegram_surf_ad_visit_by_public_id(
  p_public_campaign_id text,
  p_token_hash text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $$
DECLARE
  v_visit public.telegram_surf_ad_visit_sessions%ROWTYPE;
  v_result jsonb;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role'
     OR p_public_campaign_id !~ '^[0-9]{9}$'
     OR p_token_hash !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'Surf Ad completion authorization is invalid';
  END IF;
  SELECT * INTO STRICT v_visit FROM public.telegram_surf_ad_visit_sessions
  WHERE public_campaign_id = p_public_campaign_id AND token_hash = p_token_hash FOR UPDATE;
  IF v_visit.status = 'completed' THEN
    RETURN jsonb_build_object('success', true, 'status', 'completed', 'duplicate', true);
  END IF;
  IF v_visit.status <> 'started' OR v_visit.started_at IS NULL OR v_visit.expires_at <= now() THEN
    RAISE EXCEPTION 'Surf Ad visit is expired or inactive';
  END IF;
  IF v_visit.last_heartbeat_at IS NULL OR
     v_visit.last_heartbeat_at < v_visit.started_at + interval '1 second' * GREATEST(
       0, (SELECT viewing_duration_seconds FROM public.telegram_surf_ad_campaigns
           WHERE task_id = v_visit.task_id) - 10
     ) THEN
    RAISE EXCEPTION 'Surf Ad viewing activity has not reached the required duration';
  END IF;
  v_result := public.complete_telegram_surf_ad_visit(
    v_visit.profile_id, v_visit.telegram_user_id, v_visit.id
  );
  IF v_result->>'success' = 'true' AND COALESCE((v_result->>'duplicate')::boolean, false) = false THEN
    INSERT INTO public.telegram_surf_ad_completion_notifications(
      visit_session_id, profile_id, telegram_user_id, reward_fcx
    ) VALUES (
      v_visit.id, v_visit.profile_id, v_visit.telegram_user_id,
      (v_result->>'reward_fcx')::numeric
    ) ON CONFLICT (visit_session_id) DO NOTHING;
    RETURN v_result || jsonb_build_object(
      'public_campaign_id', p_public_campaign_id,
      'visit_session_id', v_visit.id,
      'profile_id', v_visit.profile_id,
      'telegram_user_id', v_visit.telegram_user_id
    );
  END IF;
  RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION public.claim_telegram_surf_ad_completion_notification(
  p_visit_session_id uuid,
  p_kind text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE
  v_row public.telegram_surf_ad_completion_notifications%ROWTYPE;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' OR p_kind NOT IN ('success', 'next_task') THEN
    RAISE EXCEPTION 'Surf Ad notification claim is invalid';
  END IF;
  IF p_kind = 'success' THEN
    UPDATE public.telegram_surf_ad_completion_notifications
    SET success_claimed_at = now()
    WHERE visit_session_id = p_visit_session_id AND success_claimed_at IS NULL
    RETURNING * INTO v_row;
  ELSE
    UPDATE public.telegram_surf_ad_completion_notifications
    SET next_task_claimed_at = now()
    WHERE visit_session_id = p_visit_session_id AND next_task_claimed_at IS NULL
    RETURNING * INTO v_row;
  END IF;
  IF NOT FOUND THEN RETURN jsonb_build_object('success', true, 'claimed', false); END IF;
  RETURN jsonb_build_object(
    'success', true, 'claimed', true, 'profile_id', v_row.profile_id,
    'telegram_user_id', v_row.telegram_user_id, 'reward_fcx', v_row.reward_fcx
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.report_telegram_surf_ad_visit(
  p_profile_id uuid,
  p_telegram_user_id bigint,
  p_session_id uuid,
  p_reason text,
  p_description text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $$
DECLARE
  v_visit public.telegram_surf_ad_visit_sessions%ROWTYPE;
  v_report public.telegram_surf_ad_reports%ROWTYPE;
  v_duplicate boolean := false;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role'
     OR p_reason NOT IN ('broken_website', 'misleading_content', 'suspicious_or_malicious', 'inappropriate_content', 'other')
     OR length(COALESCE(p_description, '')) > 1000 THEN
    RAISE EXCEPTION 'Surf Ad report data is invalid';
  END IF;
  SELECT * INTO STRICT v_visit FROM public.telegram_surf_ad_visit_sessions
  WHERE id = p_session_id AND profile_id = p_profile_id
    AND telegram_user_id = p_telegram_user_id FOR UPDATE;
  IF v_visit.status NOT IN ('issued', 'started') OR v_visit.expires_at <= now() THEN
    RAISE EXCEPTION 'Surf Ad visit cannot be reported';
  END IF;
  SELECT * INTO v_report FROM public.telegram_surf_ad_reports
  WHERE profile_id = p_profile_id AND task_id = v_visit.task_id
    AND status IN ('open', 'reviewing') FOR UPDATE;
  IF FOUND THEN
    v_duplicate := true;
  ELSE
    INSERT INTO public.telegram_surf_ad_reports(
      task_id, public_campaign_id, profile_id, telegram_user_id, reason, description
    ) VALUES (
      v_visit.task_id, v_visit.public_campaign_id, p_profile_id, p_telegram_user_id,
      p_reason, NULLIF(btrim(p_description), '')
    ) RETURNING * INTO v_report;
  END IF;
  UPDATE public.telegram_surf_ad_visit_sessions
  SET status = 'skipped' WHERE id = v_visit.id AND status IN ('issued', 'started');
  UPDATE public.telegram_surf_ad_browse_sessions
  SET skipped_task_ids = array_append(
        array_remove(skipped_task_ids, v_visit.task_id), v_visit.task_id
      ), current_visit_session_id = NULL, updated_at = now(),
      expires_at = now() + interval '30 minutes'
  WHERE profile_id = p_profile_id AND telegram_user_id = p_telegram_user_id;
  RETURN jsonb_build_object(
    'success', true, 'report_id', v_report.id, 'duplicate', v_duplicate,
    'public_campaign_id', v_visit.public_campaign_id
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.update_telegram_surf_ad_report_status(
  p_telegram_user_id bigint,
  p_report_id uuid,
  p_status text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth, extensions, pg_temp
AS $$
DECLARE
  v_report public.telegram_surf_ad_reports%ROWTYPE;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role'
     OR p_status NOT IN ('open', 'reviewing', 'resolved', 'dismissed')
     OR private.telegram_surf_ad_admin_profile(p_telegram_user_id) IS NULL THEN
    RAISE EXCEPTION 'Telegram Surf Ad report authorization or status is invalid';
  END IF;
  UPDATE public.telegram_surf_ad_reports
  SET status = p_status, updated_at = now()
  WHERE id = p_report_id
  RETURNING * INTO v_report;
  IF NOT FOUND THEN RAISE EXCEPTION 'Surf Ad report not found'; END IF;
  RETURN jsonb_build_object(
    'success', true, 'report_id', v_report.id,
    'public_campaign_id', v_report.public_campaign_id,
    'status', v_report.status
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.get_telegram_surf_ad_reports(p_telegram_user_id bigint)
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
    'report_id', r.id,
    'task_id', r.task_id,
    'public_campaign_id', r.public_campaign_id,
    'reason', r.reason,
    'description', r.description,
    'status', r.status,
    'created_at', r.created_at,
    'updated_at', r.updated_at
  ) ORDER BY r.created_at DESC), '[]'::jsonb)
  INTO v_rows
  FROM public.telegram_surf_ad_reports r
  WHERE r.status IN ('open', 'reviewing');
  RETURN v_rows;
END;
$$;

REVOKE ALL ON FUNCTION public.resume_telegram_surf_ad_browse(uuid, bigint, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.start_telegram_surf_ad_visit_by_public_id(text, text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.heartbeat_telegram_surf_ad_visit(text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.complete_telegram_surf_ad_visit_by_public_id(text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.claim_telegram_surf_ad_completion_notification(uuid, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.report_telegram_surf_ad_visit(uuid, bigint, uuid, text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.update_telegram_surf_ad_report_status(bigint, uuid, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.get_telegram_surf_ad_reports(bigint) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.resume_telegram_surf_ad_browse(uuid, bigint, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.start_telegram_surf_ad_visit_by_public_id(text, text, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.heartbeat_telegram_surf_ad_visit(text, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.complete_telegram_surf_ad_visit_by_public_id(text, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.claim_telegram_surf_ad_completion_notification(uuid, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.report_telegram_surf_ad_visit(uuid, bigint, uuid, text, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.update_telegram_surf_ad_report_status(bigint, uuid, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_telegram_surf_ad_reports(bigint) TO service_role;

COMMIT;
