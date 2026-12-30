BEGIN;

ALTER TABLE public.platform_settings
  ADD COLUMN IF NOT EXISTS surf_ad_enabled boolean NOT NULL DEFAULT true,
  ADD COLUMN IF NOT EXISTS surf_ad_minimum_cpc_usd numeric(12,5),
  ADD COLUMN IF NOT EXISTS surf_ad_platform_charge_usd numeric(12,5),
  ADD COLUMN IF NOT EXISTS surf_ad_geography_surcharge_usd numeric(12,5),
  ADD COLUMN IF NOT EXISTS surf_ad_minimum_budget_usd numeric(20,8),
  ADD COLUMN IF NOT EXISTS surf_ad_viewing_time_required boolean NOT NULL DEFAULT true,
  ADD COLUMN IF NOT EXISTS surf_ad_view_time_presets integer[] NOT NULL DEFAULT ARRAY[15, 30, 60, 120],
  ADD COLUMN IF NOT EXISTS surf_ad_max_view_seconds integer NOT NULL DEFAULT 3600,
  ADD COLUMN IF NOT EXISTS surf_ad_vpn_exclusion_surcharge_usd numeric(12,5) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS surf_ad_vpn_detection_provider text NOT NULL DEFAULT 'unconfigured';

UPDATE public.platform_settings
SET surf_ad_minimum_cpc_usd = COALESCE(
      surf_ad_minimum_cpc_usd, telegram_chat_minimum_cpc_usd
    ),
    surf_ad_platform_charge_usd = COALESCE(
      surf_ad_platform_charge_usd, telegram_chat_platform_charge_usd
    ),
    surf_ad_geography_surcharge_usd = COALESCE(
      surf_ad_geography_surcharge_usd, telegram_channel_geography_surcharge_usd
    ),
    surf_ad_minimum_budget_usd = COALESCE(
      surf_ad_minimum_budget_usd, minimum_campaign_budget_usd
    )
WHERE id = 1;

ALTER TABLE public.platform_settings
  ALTER COLUMN surf_ad_minimum_cpc_usd SET NOT NULL,
  ALTER COLUMN surf_ad_platform_charge_usd SET NOT NULL,
  ALTER COLUMN surf_ad_geography_surcharge_usd SET NOT NULL,
  ALTER COLUMN surf_ad_minimum_budget_usd SET NOT NULL;

ALTER TABLE public.platform_settings
  ADD CONSTRAINT platform_settings_surf_ad_settings_check CHECK (
    surf_ad_minimum_cpc_usd > 0
    AND surf_ad_platform_charge_usd >= 0
    AND surf_ad_platform_charge_usd < surf_ad_minimum_cpc_usd
    AND surf_ad_geography_surcharge_usd >= 0
    AND surf_ad_minimum_budget_usd > 0
    AND surf_ad_max_view_seconds BETWEEN 1 AND 86400
    AND cardinality(surf_ad_view_time_presets) > 0
    AND array_position(surf_ad_view_time_presets, NULL) IS NULL
    AND 0 < ALL(surf_ad_view_time_presets)
    AND surf_ad_max_view_seconds >= ALL(surf_ad_view_time_presets)
    AND surf_ad_vpn_exclusion_surcharge_usd >= 0
    AND surf_ad_vpn_detection_provider = 'unconfigured'
  );

CREATE TABLE public.telegram_surf_ad_campaigns (
  task_id uuid PRIMARY KEY REFERENCES public.sponsored_tasks(id) ON DELETE RESTRICT,
  campaign_id uuid NOT NULL UNIQUE REFERENCES public.campaigns(id) ON DELETE RESTRICT,
  advertiser_id uuid NOT NULL REFERENCES public.advertisers(id) ON DELETE RESTRICT,
  destination_url text NOT NULL,
  viewing_mode text NOT NULL CHECK (viewing_mode IN ('iframe', 'new_tab')),
  advertiser_cpc_usd numeric(12,5) NOT NULL CHECK (advertiser_cpc_usd > 0),
  platform_charge_usd numeric(12,5) NOT NULL CHECK (platform_charge_usd >= 0),
  geography_surcharge_usd numeric(12,5) NOT NULL DEFAULT 0 CHECK (geography_surcharge_usd >= 0),
  budget_usd numeric(20,8) NOT NULL CHECK (budget_usd > 0),
  reserved_budget_usd numeric(20,8) NOT NULL DEFAULT 0 CHECK (reserved_budget_usd >= 0),
  spent_usd numeric(20,8) NOT NULL DEFAULT 0 CHECK (spent_usd >= 0),
  refunded_usd numeric(20,8) NOT NULL DEFAULT 0 CHECK (refunded_usd >= 0),
  max_completions integer CHECK (max_completions IS NULL OR max_completions > 0),
  viewing_duration_seconds integer NOT NULL CHECK (viewing_duration_seconds >= 0),
  vpn_exclusion_requested boolean NOT NULL DEFAULT false CHECK (vpn_exclusion_requested = false),
  pricing_snapshot jsonb,
  rejection_reason text,
  deleted_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CHECK (spent_usd + refunded_usd <= reserved_budget_usd)
);

CREATE TABLE public.telegram_surf_ad_ledger (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  task_id uuid NOT NULL REFERENCES public.telegram_surf_ad_campaigns(task_id) ON DELETE RESTRICT,
  visit_session_id uuid,
  entry_type text NOT NULL CHECK (entry_type IN (
    'reservation', 'funding', 'user_reward', 'platform_charge',
    'geography_surcharge', 'refund'
  )),
  amount_usd numeric(20,8) NOT NULL CHECK (amount_usd > 0),
  idempotency_key text UNIQUE,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX telegram_surf_ad_ledger_reservation_key
  ON public.telegram_surf_ad_ledger(task_id) WHERE entry_type = 'reservation';
CREATE UNIQUE INDEX telegram_surf_ad_ledger_visit_entry_key
  ON public.telegram_surf_ad_ledger(visit_session_id, entry_type)
  WHERE visit_session_id IS NOT NULL;
CREATE INDEX telegram_surf_ad_ledger_task_idx
  ON public.telegram_surf_ad_ledger(task_id, created_at DESC);

CREATE OR REPLACE FUNCTION private.telegram_surf_ad_financially_valid(p_task_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, private
AS $$
  SELECT c.reserved_budget_usd =
      COALESCE((SELECT sum(l.amount_usd) FROM public.telegram_surf_ad_ledger l
        WHERE l.task_id = c.task_id AND l.entry_type IN ('reservation', 'funding')), 0)
    AND c.spent_usd =
      COALESCE((SELECT sum(l.amount_usd) FROM public.telegram_surf_ad_ledger l
        WHERE l.task_id = c.task_id
          AND l.entry_type IN ('user_reward', 'platform_charge', 'geography_surcharge')), 0)
    AND c.refunded_usd =
      COALESCE((SELECT sum(l.amount_usd) FROM public.telegram_surf_ad_ledger l
        WHERE l.task_id = c.task_id AND l.entry_type = 'refund'), 0)
    AND (c.pricing_snapshot IS NULL OR (
      c.reserved_budget_usd > 0
      AND EXISTS (SELECT 1 FROM public.telegram_surf_ad_ledger l
        WHERE l.task_id = c.task_id AND l.entry_type = 'reservation')
    ))
  FROM public.telegram_surf_ad_campaigns c
  WHERE c.task_id = p_task_id
$$;
REVOKE ALL ON FUNCTION private.telegram_surf_ad_financially_valid(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION private.telegram_surf_ad_financially_valid(uuid) TO service_role;

CREATE TABLE public.telegram_surf_ad_wizards (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  telegram_user_id bigint NOT NULL,
  step text NOT NULL,
  draft jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(draft) = 'object'),
  status text NOT NULL DEFAULT 'collecting'
    CHECK (status IN ('collecting', 'submitted', 'cancelled')),
  task_id uuid REFERENCES public.sponsored_tasks(id) ON DELETE SET NULL,
  version integer NOT NULL DEFAULT 0 CHECK (version >= 0),
  expires_at timestamptz NOT NULL DEFAULT now() + interval '24 hours',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX telegram_surf_ad_wizard_one_active_per_profile
  ON public.telegram_surf_ad_wizards(profile_id) WHERE status = 'collecting';

CREATE TABLE public.telegram_surf_ad_browse_sessions (
  profile_id uuid PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,
  telegram_user_id bigint NOT NULL,
  current_visit_session_id uuid,
  skipped_task_ids uuid[] NOT NULL DEFAULT ARRAY[]::uuid[],
  expires_at timestamptz NOT NULL DEFAULT now() + interval '30 minutes',
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.telegram_surf_ad_visit_sessions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  task_id uuid NOT NULL REFERENCES public.telegram_surf_ad_campaigns(task_id) ON DELETE RESTRICT,
  profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  telegram_user_id bigint NOT NULL,
  token_hash text NOT NULL UNIQUE CHECK (token_hash ~ '^[0-9a-f]{64}$'),
  viewing_mode text NOT NULL CHECK (viewing_mode IN ('iframe', 'new_tab')),
  status text NOT NULL DEFAULT 'issued'
    CHECK (status IN ('issued', 'started', 'completed', 'skipped', 'expired')),
  expires_at timestamptz NOT NULL DEFAULT now() + interval '15 minutes',
  started_at timestamptz,
  completed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX telegram_surf_ad_visit_profile_idx
  ON public.telegram_surf_ad_visit_sessions(profile_id, created_at DESC);

CREATE TABLE public.telegram_surf_ad_action_prompts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  task_id uuid NOT NULL REFERENCES public.telegram_surf_ad_campaigns(task_id) ON DELETE RESTRICT,
  advertiser_id uuid NOT NULL REFERENCES public.advertisers(id) ON DELETE RESTRICT,
  profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  telegram_user_id bigint NOT NULL,
  action text NOT NULL CHECK (action IN (
    'fund', 'edit_title', 'edit_description', 'edit_url', 'edit_mode', 'edit_duration'
  )),
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'completed', 'cancelled')),
  expires_at timestamptz NOT NULL DEFAULT now() + interval '15 minutes',
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX telegram_surf_ad_action_prompt_profile_idx
  ON public.telegram_surf_ad_action_prompts(profile_id, expires_at DESC)
  WHERE status = 'pending';

CREATE TABLE public.telegram_surf_ad_admin_prompts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  telegram_user_id bigint NOT NULL,
  setting text NOT NULL CHECK (setting IN (
    'enabled', 'minimum_cpc_usd', 'platform_charge_usd',
    'geography_surcharge_usd', 'minimum_budget_usd',
    'viewing_time_required', 'view_time_presets',
    'max_view_seconds', 'vpn_exclusion_surcharge_usd'
  )),
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'completed', 'cancelled')),
  expires_at timestamptz NOT NULL DEFAULT now() + interval '15 minutes',
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX telegram_surf_ad_admin_prompt_profile_idx
  ON public.telegram_surf_ad_admin_prompts(profile_id, expires_at DESC)
  WHERE status = 'pending';

ALTER TABLE public.telegram_surf_ad_campaigns ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.telegram_surf_ad_ledger ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.telegram_surf_ad_wizards ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.telegram_surf_ad_browse_sessions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.telegram_surf_ad_visit_sessions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.telegram_surf_ad_action_prompts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.telegram_surf_ad_admin_prompts ENABLE ROW LEVEL SECURITY;

CREATE POLICY telegram_surf_ad_campaigns_owner_read
  ON public.telegram_surf_ad_campaigns FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1 FROM public.advertisers a
    WHERE a.id = advertiser_id AND a.user_id = auth.uid()
  ) OR EXISTS (SELECT 1 FROM public.admin_users au WHERE au.user_id = auth.uid()));
CREATE POLICY telegram_surf_ad_ledger_owner_read
  ON public.telegram_surf_ad_ledger FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1 FROM public.telegram_surf_ad_campaigns c
    JOIN public.advertisers a ON a.id = c.advertiser_id
    WHERE c.task_id = telegram_surf_ad_ledger.task_id AND a.user_id = auth.uid()
  ) OR EXISTS (SELECT 1 FROM public.admin_users au WHERE au.user_id = auth.uid()));

REVOKE ALL ON public.telegram_surf_ad_campaigns, public.telegram_surf_ad_ledger,
  public.telegram_surf_ad_wizards, public.telegram_surf_ad_browse_sessions,
  public.telegram_surf_ad_visit_sessions, public.telegram_surf_ad_action_prompts
  , public.telegram_surf_ad_admin_prompts
  FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.telegram_surf_ad_campaigns, public.telegram_surf_ad_ledger
  TO authenticated;
GRANT ALL ON public.telegram_surf_ad_campaigns, public.telegram_surf_ad_ledger,
  public.telegram_surf_ad_wizards, public.telegram_surf_ad_browse_sessions,
  public.telegram_surf_ad_visit_sessions, public.telegram_surf_ad_action_prompts
  , public.telegram_surf_ad_admin_prompts
  TO service_role;

CREATE OR REPLACE FUNCTION private.telegram_surf_ad_admin_profile(p_telegram_user_id bigint)
RETURNS uuid
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
  SELECT p.id
  FROM public.profiles p
  JOIN public.admin_users au ON au.user_id = p.id
  WHERE p.telegram_id = p_telegram_user_id
  LIMIT 1
$$;
REVOKE ALL ON FUNCTION private.telegram_surf_ad_admin_profile(bigint) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION private.telegram_surf_ad_admin_profile(bigint) TO service_role;

CREATE OR REPLACE FUNCTION public.start_telegram_surf_ad_wizard(
  p_profile_id uuid,
  p_telegram_user_id bigint
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth, extensions, pg_temp
AS $$
DECLARE
  v_id uuid;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role'
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles p
       JOIN public.advertisers a ON a.user_id = p.id AND a.status = 'active'
       WHERE p.id = p_profile_id AND p.telegram_id = p_telegram_user_id
     )
     OR (SELECT surf_ad_enabled FROM public.platform_settings WHERE id = 1) IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'Surf Ads are unavailable or advertiser identity is invalid';
  END IF;
  UPDATE public.telegram_surf_ad_wizards
  SET status = 'cancelled', updated_at = now()
  WHERE profile_id = p_profile_id AND status = 'collecting';
  INSERT INTO public.telegram_surf_ad_wizards(profile_id, telegram_user_id, step)
  VALUES (p_profile_id, p_telegram_user_id, 'title')
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('success', true, 'wizard_id', v_id, 'step', 'title', 'version', 0);
END;
$$;

CREATE OR REPLACE FUNCTION public.save_telegram_surf_ad_wizard(
  p_profile_id uuid,
  p_telegram_user_id bigint,
  p_wizard_id uuid,
  p_expected_version integer,
  p_step text,
  p_draft jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $$
DECLARE
  v_row public.telegram_surf_ad_wizards%ROWTYPE;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role'
     OR p_step NOT IN (
       'title', 'description', 'destination_url', 'viewing_mode', 'cpc_usd',
       'budget_usd', 'geography', 'countries', 'vpn_exclusion', 'completion_limit',
       'viewing_duration', 'end_date', 'review'
     )
     OR jsonb_typeof(p_draft) <> 'object' THEN
    RAISE EXCEPTION 'Service authentication or Surf Ad wizard data is invalid';
  END IF;
  UPDATE public.telegram_surf_ad_wizards
  SET step = p_step, draft = p_draft, version = version + 1,
      expires_at = now() + interval '24 hours', updated_at = now()
  WHERE id = p_wizard_id AND profile_id = p_profile_id
    AND telegram_user_id = p_telegram_user_id AND status = 'collecting'
    AND expires_at > now() AND version = p_expected_version
  RETURNING * INTO v_row;
  IF NOT FOUND THEN RAISE EXCEPTION 'Surf Ad wizard expired, stale, or belongs to another user'; END IF;
  RETURN jsonb_build_object(
    'success', true, 'wizard_id', v_row.id, 'step', v_row.step,
    'draft', v_row.draft, 'version', v_row.version
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.submit_telegram_surf_ad_wizard(
  p_profile_id uuid,
  p_telegram_user_id bigint,
  p_wizard_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth, extensions, pg_temp
AS $$
DECLARE
  w public.telegram_surf_ad_wizards%ROWTYPE;
  a public.advertisers%ROWTYPE;
  s public.platform_settings%ROWTYPE;
  v_campaign_id uuid;
  v_task_id uuid;
  v_budget numeric(20,8);
  v_cpc numeric(12,5);
  v_duration integer;
  v_countries text[];
  v_mode text;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'Service authentication required';
  END IF;
  SELECT * INTO w FROM public.telegram_surf_ad_wizards
  WHERE id = p_wizard_id AND profile_id = p_profile_id
    AND telegram_user_id = p_telegram_user_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Surf Ad wizard not found'; END IF;
  IF w.status = 'submitted' THEN
    RETURN jsonb_build_object('success', true, 'duplicate', true, 'task_id', w.task_id);
  END IF;
  IF w.status <> 'collecting' OR w.expires_at <= now() OR w.step <> 'review' THEN
    RAISE EXCEPTION 'Surf Ad wizard is not ready to submit';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.profiles p
    WHERE p.id = p_profile_id AND p.telegram_id = p_telegram_user_id
  ) THEN RAISE EXCEPTION 'Advertiser Telegram identity is no longer linked'; END IF;
  SELECT * INTO STRICT a FROM public.advertisers
  WHERE user_id = p_profile_id AND status = 'active' FOR UPDATE;
  SELECT * INTO STRICT s FROM public.platform_settings WHERE id = 1;
  IF NOT s.surf_ad_enabled THEN RAISE EXCEPTION 'Surf Ads are currently disabled'; END IF;

  v_budget := (w.draft->>'budget_usd')::numeric;
  v_cpc := (w.draft->>'cpc_usd')::numeric;
  v_duration := COALESCE(NULLIF(w.draft->>'viewing_duration_seconds', '')::integer, 0);
  v_mode := w.draft->>'viewing_mode';
  v_countries := ARRAY(
    SELECT upper(country)
    FROM jsonb_array_elements_text(COALESCE(w.draft->'countries', '[]'::jsonb)) AS countries(country)
  );
  IF length(btrim(w.draft->>'title')) NOT BETWEEN 3 AND 80
     OR length(btrim(COALESCE(w.draft->>'description', ''))) > 1000
     OR w.draft->>'destination_url' IS NULL
     OR v_mode NOT IN ('iframe', 'new_tab')
     OR v_budget < s.surf_ad_minimum_budget_usd
     OR v_cpc < s.surf_ad_minimum_cpc_usd
     OR v_cpc <> round(v_cpc, 5)
     OR s.surf_ad_platform_charge_usd >= v_cpc
     OR (cardinality(v_countries) > 0 AND EXISTS (
       SELECT 1 FROM unnest(v_countries) country WHERE country !~ '^[A-Z]{2}$'
     ))
     OR (s.surf_ad_viewing_time_required AND
       (v_duration <= 0 OR v_duration > s.surf_ad_max_view_seconds))
     OR (NOT s.surf_ad_viewing_time_required AND v_duration <> 0)
     OR (COALESCE((w.draft->>'vpn_exclusion_requested')::boolean, false)) THEN
    RAISE EXCEPTION 'Surf Ad campaign data is outside configured limits';
  END IF;
  IF NOT (s.surf_ad_view_time_presets @> ARRAY[v_duration] OR
          (NOT s.surf_ad_viewing_time_required AND v_duration = 0)) THEN
    RAISE EXCEPTION 'Surf Ad viewing time is not an allowed preset';
  END IF;
  IF a.wallet_balance < v_budget THEN
    RAISE EXCEPTION 'Advertising Balance is insufficient for this campaign budget';
  END IF;

  INSERT INTO public.campaigns(
    advertiser_id, name, description, budget, reward_per_action, action_type, status,
    starts_at, ends_at
  ) VALUES (
    a.id, btrim(w.draft->>'title'), NULLIF(btrim(w.draft->>'description'), ''),
    v_budget, v_cpc, 'complete', 'draft', NULL,
    NULLIF(w.draft->>'ends_at', '')::timestamptz
  ) RETURNING id INTO v_campaign_id;
  INSERT INTO public.sponsored_tasks(
    advertiser_id, campaign_id, title, description, task_type, target_count, completed_count,
    budget, spent, status, expires_at, starts_at, max_participants, country_targeting,
    device_targeting, task_config, instructions, category
  ) VALUES (
    a.id, v_campaign_id, btrim(w.draft->>'title'),
    NULLIF(btrim(w.draft->>'description'), ''), 'visit', 0, 0, 0, 0,
    'pending_approval', NULLIF(w.draft->>'ends_at', '')::timestamptz,
    NULL, 0, v_countries, ARRAY[]::text[],
    jsonb_build_object('surf_ad', jsonb_build_object('version', 1)),
    'Open the advertiser website and return to Telegram after viewing.',
    'website_visit'
  ) RETURNING id INTO v_task_id;
  INSERT INTO public.telegram_surf_ad_campaigns(
    task_id, campaign_id, advertiser_id, destination_url, viewing_mode,
    advertiser_cpc_usd, platform_charge_usd, geography_surcharge_usd,
    budget_usd, max_completions, viewing_duration_seconds
  ) VALUES (
    v_task_id, v_campaign_id, a.id, w.draft->>'destination_url', v_mode,
    v_cpc, s.surf_ad_platform_charge_usd,
    CASE WHEN cardinality(v_countries) > 0 THEN s.surf_ad_geography_surcharge_usd ELSE 0 END,
    v_budget, NULLIF(w.draft->>'max_completions', '')::integer, v_duration
  );
  UPDATE public.telegram_surf_ad_wizards
  SET status = 'submitted', task_id = v_task_id, updated_at = now()
  WHERE id = w.id;
  RETURN jsonb_build_object(
    'success', true, 'task_id', v_task_id, 'campaign_id', v_campaign_id,
    'status', 'pending_approval', 'budget_usd', v_budget
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.get_telegram_surf_ad_admin_settings(p_telegram_user_id bigint)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth, extensions, pg_temp
AS $$
DECLARE
  s public.platform_settings%ROWTYPE;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role'
     OR private.telegram_surf_ad_admin_profile(p_telegram_user_id) IS NULL THEN
    RAISE EXCEPTION 'Telegram Surf Ad administrator authorization required';
  END IF;
  SELECT * INTO STRICT s FROM public.platform_settings WHERE id = 1;
  RETURN jsonb_build_object(
    'enabled', s.surf_ad_enabled,
    'minimum_cpc_usd', s.surf_ad_minimum_cpc_usd,
    'platform_charge_usd', s.surf_ad_platform_charge_usd,
    'geography_surcharge_usd', s.surf_ad_geography_surcharge_usd,
    'minimum_budget_usd', s.surf_ad_minimum_budget_usd,
    'viewing_time_required', s.surf_ad_viewing_time_required,
    'view_time_presets', s.surf_ad_view_time_presets,
    'max_view_seconds', s.surf_ad_max_view_seconds,
    'vpn_exclusion_surcharge_usd', s.surf_ad_vpn_exclusion_surcharge_usd,
    'vpn_detection_provider', s.surf_ad_vpn_detection_provider,
    'vpn_exclusion_available', false
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.set_telegram_surf_ad_admin_setting(
  p_telegram_user_id bigint,
  p_setting text,
  p_value jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth, extensions, pg_temp
AS $$
DECLARE
  v_admin uuid;
  v_numeric numeric;
  v_integer integer;
  v_boolean boolean;
  v_presets integer[];
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'Service authentication required';
  END IF;
  v_admin := private.telegram_surf_ad_admin_profile(p_telegram_user_id);
  IF v_admin IS NULL THEN RAISE EXCEPTION 'Telegram Surf Ad administrator authorization required'; END IF;
  CASE p_setting
    WHEN 'enabled' THEN
      v_boolean := (p_value #>> '{}')::boolean;
      UPDATE public.platform_settings SET surf_ad_enabled = v_boolean WHERE id = 1;
    WHEN 'viewing_time_required' THEN
      v_boolean := (p_value #>> '{}')::boolean;
      UPDATE public.platform_settings SET surf_ad_viewing_time_required = v_boolean WHERE id = 1;
    WHEN 'minimum_cpc_usd', 'platform_charge_usd', 'geography_surcharge_usd',
         'minimum_budget_usd', 'vpn_exclusion_surcharge_usd' THEN
      v_numeric := (p_value #>> '{}')::numeric;
      IF v_numeric < 0 OR v_numeric <> round(v_numeric, 5) THEN
        RAISE EXCEPTION 'Surf Ad price setting must be nonnegative and use at most five decimal places';
      END IF;
      IF p_setting = 'minimum_cpc_usd' THEN
        UPDATE public.platform_settings SET surf_ad_minimum_cpc_usd = v_numeric WHERE id = 1;
      ELSIF p_setting = 'platform_charge_usd' THEN
        UPDATE public.platform_settings SET surf_ad_platform_charge_usd = v_numeric WHERE id = 1;
      ELSIF p_setting = 'geography_surcharge_usd' THEN
        UPDATE public.platform_settings SET surf_ad_geography_surcharge_usd = v_numeric WHERE id = 1;
      ELSIF p_setting = 'minimum_budget_usd' THEN
        UPDATE public.platform_settings SET surf_ad_minimum_budget_usd = v_numeric WHERE id = 1;
      ELSE
        UPDATE public.platform_settings SET surf_ad_vpn_exclusion_surcharge_usd = v_numeric WHERE id = 1;
      END IF;
    WHEN 'max_view_seconds' THEN
      v_integer := (p_value #>> '{}')::integer;
      UPDATE public.platform_settings SET surf_ad_max_view_seconds = v_integer WHERE id = 1;
    WHEN 'view_time_presets' THEN
      SELECT array_agg(value::integer) INTO v_presets
      FROM jsonb_array_elements_text(p_value) value;
      IF v_presets IS NULL OR cardinality(v_presets) = 0 THEN
        RAISE EXCEPTION 'At least one viewing-time preset is required';
      END IF;
      UPDATE public.platform_settings SET surf_ad_view_time_presets = v_presets WHERE id = 1;
    ELSE
      RAISE EXCEPTION 'Unsupported Surf Ad setting';
  END CASE;
  RETURN public.get_telegram_surf_ad_admin_settings(p_telegram_user_id);
END;
$$;

CREATE OR REPLACE FUNCTION public.get_telegram_surf_ad_review_queue(p_telegram_user_id bigint)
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
    'task_id', t.id, 'title', t.title, 'description', t.description,
    'destination_url', c.destination_url, 'viewing_mode', c.viewing_mode,
    'advertiser_cpc_usd', c.advertiser_cpc_usd, 'budget_usd', c.budget_usd,
    'viewing_duration_seconds', c.viewing_duration_seconds,
    'countries', COALESCE(t.country_targeting, ARRAY[]::text[]),
    'max_completions', c.max_completions, 'advertiser_id', c.advertiser_id
  ) ORDER BY t.created_at), '[]'::jsonb)
  INTO v_rows
  FROM public.telegram_surf_ad_campaigns c
  JOIN public.sponsored_tasks t ON t.id = c.task_id
  WHERE t.status = 'pending_approval' AND c.pricing_snapshot IS NULL
    AND c.deleted_at IS NULL;
  RETURN v_rows;
END;
$$;

CREATE OR REPLACE FUNCTION public.review_telegram_surf_ad(
  p_telegram_user_id bigint,
  p_task_id uuid,
  p_decision text,
  p_rejection_reason text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth, extensions, pg_temp
AS $$
DECLARE
  v_admin uuid;
  c public.telegram_surf_ad_campaigns%ROWTYPE;
  t public.sponsored_tasks%ROWTYPE;
  a public.advertisers%ROWTYPE;
  s public.platform_settings%ROWTYPE;
  v_total_cost numeric(20,8);
  v_reward_usd numeric(20,8);
  v_reward_fcx numeric(20,4);
  v_limit integer;
  v_snapshot jsonb;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'Service authentication required';
  END IF;
  v_admin := private.telegram_surf_ad_admin_profile(p_telegram_user_id);
  IF v_admin IS NULL OR p_decision NOT IN ('approve', 'reject') THEN
    RAISE EXCEPTION 'Telegram Surf Ad administrator authorization or decision is invalid';
  END IF;
  SELECT * INTO STRICT t FROM public.sponsored_tasks WHERE id = p_task_id FOR UPDATE;
  SELECT * INTO STRICT c FROM public.telegram_surf_ad_campaigns WHERE task_id = p_task_id FOR UPDATE;
  IF p_decision = 'reject' THEN
    IF t.status = 'rejected' THEN
      RETURN jsonb_build_object('success', true, 'status', 'rejected', 'duplicate', true);
    END IF;
    IF t.status <> 'pending_approval' OR c.pricing_snapshot IS NOT NULL THEN
      RAISE EXCEPTION 'Surf Ad is not awaiting review';
    END IF;
    IF length(btrim(COALESCE(p_rejection_reason, ''))) NOT BETWEEN 3 AND 500 THEN
      RAISE EXCEPTION 'A rejection reason between 3 and 500 characters is required';
    END IF;
    UPDATE public.sponsored_tasks SET status = 'rejected' WHERE id = p_task_id;
    UPDATE public.campaigns SET status = 'rejected', updated_at = now() WHERE id = c.campaign_id;
    UPDATE public.telegram_surf_ad_campaigns
    SET rejection_reason = btrim(p_rejection_reason), updated_at = now()
    WHERE task_id = p_task_id;
    RETURN jsonb_build_object('success', true, 'status', 'rejected');
  END IF;
  IF t.status = 'active' AND c.pricing_snapshot IS NOT NULL THEN
    RETURN jsonb_build_object('success', true, 'status', 'active', 'duplicate', true);
  END IF;
  IF t.status <> 'pending_approval' OR c.pricing_snapshot IS NOT NULL
     OR c.deleted_at IS NOT NULL THEN
    RAISE EXCEPTION 'Surf Ad is not awaiting approval';
  END IF;
  SELECT * INTO STRICT s FROM public.platform_settings WHERE id = 1;
  SELECT * INTO STRICT a FROM public.advertisers WHERE id = c.advertiser_id FOR UPDATE;
  IF NOT s.surf_ad_enabled OR a.status <> 'active'
     OR s.exchange_rate_fcx_usd <= 0
     OR c.budget_usd < s.surf_ad_minimum_budget_usd
     OR c.advertiser_cpc_usd < s.surf_ad_minimum_cpc_usd
     OR c.platform_charge_usd >= c.advertiser_cpc_usd
     OR a.wallet_balance < c.budget_usd THEN
    RAISE EXCEPTION 'Surf Ad is outside current pricing limits or lacks Advertising Balance';
  END IF;
  v_total_cost := c.advertiser_cpc_usd + c.geography_surcharge_usd;
  v_limit := floor(c.budget_usd / v_total_cost)::integer;
  IF c.max_completions IS NOT NULL THEN v_limit := LEAST(v_limit, c.max_completions); END IF;
  IF v_limit < 1 THEN RAISE EXCEPTION 'Campaign budget cannot fund one completion'; END IF;
  v_reward_usd := c.advertiser_cpc_usd - c.platform_charge_usd;
  v_reward_fcx := round(v_reward_usd / s.exchange_rate_fcx_usd, 4);
  IF v_reward_fcx <= 0 THEN RAISE EXCEPTION 'Surf Ad reward converts to zero FCX'; END IF;
  UPDATE public.advertisers
  SET wallet_balance = wallet_balance - c.budget_usd, updated_at = now()
  WHERE id = a.id AND wallet_balance >= c.budget_usd;
  IF NOT FOUND THEN RAISE EXCEPTION 'Advertising Balance changed before reservation'; END IF;
  v_snapshot := jsonb_build_object(
    'advertiser_cpc_usd', c.advertiser_cpc_usd,
    'user_reward_usd', v_reward_usd,
    'platform_charge_usd', c.platform_charge_usd,
    'geography_surcharge_usd', c.geography_surcharge_usd,
    'total_cost_usd', v_total_cost,
    'exchange_rate_fcx_usd', s.exchange_rate_fcx_usd,
    'reward_fcx', v_reward_fcx,
    'reserved_budget_usd', c.budget_usd,
    'max_completions', v_limit,
    'approved_at', now()
  );
  UPDATE public.telegram_surf_ad_campaigns
  SET reserved_budget_usd = budget_usd, pricing_snapshot = v_snapshot, updated_at = now()
  WHERE task_id = p_task_id;
  INSERT INTO public.telegram_surf_ad_ledger(task_id, entry_type, amount_usd, metadata)
  VALUES (p_task_id, 'reservation', c.budget_usd, v_snapshot);
  UPDATE public.campaigns SET budget = c.budget_usd, reward_per_action = v_reward_usd,
    status = 'active', starts_at = now(), updated_at = now()
  WHERE id = c.campaign_id;
  UPDATE public.sponsored_tasks
  SET reward_amount = v_reward_fcx, target_count = v_limit, max_participants = v_limit,
      budget = 1000000000000, spent = 0, status = 'active', starts_at = now(),
      task_config = jsonb_set(task_config, '{surf_ad,pricing_snapshot}', v_snapshot, true)
  WHERE id = p_task_id;
  RETURN jsonb_build_object('success', true, 'status', 'active', 'pricing_snapshot', v_snapshot);
END;
$$;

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
    'task_id', t.id, 'title', t.title, 'description', t.description,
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
  v_result jsonb;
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
    UPDATE public.sponsored_tasks SET status = 'active' WHERE id = t.id;
    UPDATE public.campaigns SET status = 'active', updated_at = now() WHERE id = c.campaign_id;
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

CREATE OR REPLACE FUNCTION public.create_telegram_surf_ad_action_prompt(
  p_profile_id uuid,
  p_telegram_user_id bigint,
  p_task_id uuid,
  p_action text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $$
DECLARE
  c public.telegram_surf_ad_campaigns%ROWTYPE;
  v_id uuid;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'Service authentication required'; END IF;
  SELECT * INTO STRICT c FROM public.telegram_surf_ad_campaigns
  WHERE task_id = p_task_id AND advertiser_id IN (
    SELECT a.id FROM public.advertisers a
    JOIN public.profiles p ON p.id = a.user_id
    WHERE p.id = p_profile_id AND p.telegram_id = p_telegram_user_id AND a.status = 'active'
  );
  IF p_action NOT IN ('fund', 'edit_title', 'edit_description', 'edit_url', 'edit_mode', 'edit_duration')
     OR (p_action <> 'fund' AND NOT EXISTS (
       SELECT 1 FROM public.sponsored_tasks t
       WHERE t.id = p_task_id AND t.status IN ('active', 'paused') AND c.deleted_at IS NULL
     )) THEN RAISE EXCEPTION 'Surf Ad action is unavailable'; END IF;
  UPDATE public.telegram_surf_ad_action_prompts SET status = 'cancelled'
  WHERE profile_id = p_profile_id AND status = 'pending';
  INSERT INTO public.telegram_surf_ad_action_prompts(
    task_id, advertiser_id, profile_id, telegram_user_id, action
  ) VALUES (p_task_id, c.advertiser_id, p_profile_id, p_telegram_user_id, p_action)
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('success', true, 'request_id', v_id, 'action', p_action);
END;
$$;

CREATE OR REPLACE FUNCTION public.complete_telegram_surf_ad_action_prompt(
  p_profile_id uuid,
  p_telegram_user_id bigint,
  p_request_id uuid,
  p_value text,
  p_message_id bigint
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $$
DECLARE
  r public.telegram_surf_ad_action_prompts%ROWTYPE;
  v_result jsonb;
  v_action text;
  v_idempotency text;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'Service authentication required'; END IF;
  SELECT * INTO STRICT r FROM public.telegram_surf_ad_action_prompts
  WHERE id = p_request_id AND profile_id = p_profile_id
    AND telegram_user_id = p_telegram_user_id FOR UPDATE;
  IF r.status <> 'pending' OR r.expires_at <= now() THEN
    RAISE EXCEPTION 'Surf Ad action prompt expired';
  END IF;
  v_action := r.action;
  IF v_action = 'fund' THEN
    v_idempotency := format('surf-fund:%s:%s:%s', r.task_id, p_telegram_user_id, p_message_id);
    v_result := public.manage_telegram_surf_ad(
      p_profile_id, p_telegram_user_id, r.task_id, 'fund',
      p_value::numeric, NULL, v_idempotency
    );
  ELSE
    IF v_action = 'edit_mode' AND p_value NOT IN ('iframe', 'new_tab') THEN
      RAISE EXCEPTION 'Choose Iframe or New Tab';
    END IF;
    v_result := public.manage_telegram_surf_ad(
      p_profile_id, p_telegram_user_id, r.task_id, v_action,
      NULL, p_value, NULL
    );
  END IF;
  UPDATE public.telegram_surf_ad_action_prompts SET status = 'completed' WHERE id = r.id;
  RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION public.create_telegram_surf_ad_admin_prompt(
  p_telegram_user_id bigint,
  p_setting text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth, extensions, pg_temp
AS $$
DECLARE
  v_profile uuid;
  v_prompt uuid;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'Service authentication required'; END IF;
  v_profile := private.telegram_surf_ad_admin_profile(p_telegram_user_id);
  IF v_profile IS NULL OR p_setting NOT IN (
    'enabled', 'minimum_cpc_usd', 'platform_charge_usd',
    'geography_surcharge_usd', 'minimum_budget_usd',
    'viewing_time_required', 'view_time_presets',
    'max_view_seconds', 'vpn_exclusion_surcharge_usd'
  ) THEN RAISE EXCEPTION 'Telegram Surf Ad administrator setting is invalid'; END IF;
  UPDATE public.telegram_surf_ad_admin_prompts
  SET status = 'cancelled'
  WHERE profile_id = v_profile AND status = 'pending';
  INSERT INTO public.telegram_surf_ad_admin_prompts(profile_id, telegram_user_id, setting)
  VALUES (v_profile, p_telegram_user_id, p_setting)
  RETURNING id INTO v_prompt;
  RETURN jsonb_build_object('success', true, 'request_id', v_prompt, 'setting', p_setting);
END;
$$;

CREATE OR REPLACE FUNCTION public.complete_telegram_surf_ad_admin_prompt(
  p_telegram_user_id bigint,
  p_request_id uuid,
  p_value text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth, extensions, pg_temp
AS $$
DECLARE
  v_profile uuid;
  v_prompt public.telegram_surf_ad_admin_prompts%ROWTYPE;
  v_json jsonb;
  v_presets integer[];
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'Service authentication required'; END IF;
  v_profile := private.telegram_surf_ad_admin_profile(p_telegram_user_id);
  IF v_profile IS NULL THEN RAISE EXCEPTION 'Telegram Surf Ad administrator authorization required'; END IF;
  SELECT * INTO STRICT v_prompt FROM public.telegram_surf_ad_admin_prompts
  WHERE id = p_request_id AND profile_id = v_profile
    AND telegram_user_id = p_telegram_user_id FOR UPDATE;
  IF v_prompt.status <> 'pending' OR v_prompt.expires_at <= now() THEN
    RAISE EXCEPTION 'Surf Ad setting prompt expired';
  END IF;
  IF v_prompt.setting = 'view_time_presets' THEN
    IF p_value !~ '^[0-9 ,]+$' THEN RAISE EXCEPTION 'Enter comma-separated whole seconds'; END IF;
    SELECT array_agg(DISTINCT value::integer ORDER BY value::integer)
    INTO v_presets
    FROM regexp_split_to_table(p_value, ',') AS pieces(value)
    WHERE btrim(value) <> '';
    IF v_presets IS NULL OR cardinality(v_presets) = 0 THEN
      RAISE EXCEPTION 'At least one viewing-time preset is required';
    END IF;
    SELECT to_jsonb(v_presets) INTO v_json;
  ELSIF v_prompt.setting IN ('enabled', 'viewing_time_required') THEN
    IF lower(btrim(p_value)) NOT IN ('true', 'false', 'on', 'off') THEN
      RAISE EXCEPTION 'Enter on or off';
    END IF;
    v_json := to_jsonb(lower(btrim(p_value)) IN ('true', 'on'));
  ELSIF v_prompt.setting = 'max_view_seconds' THEN
    IF btrim(p_value) !~ '^[0-9]{1,5}$' THEN RAISE EXCEPTION 'Enter a whole number of seconds'; END IF;
    v_json := to_jsonb(btrim(p_value)::integer);
  ELSE
    IF btrim(p_value) !~ '^[0-9]{1,8}(\.[0-9]{1,5})?$' THEN
      RAISE EXCEPTION 'Enter a nonnegative USD amount with up to five decimal places';
    END IF;
    v_json := to_jsonb(btrim(p_value)::numeric);
  END IF;
  PERFORM public.set_telegram_surf_ad_admin_setting(
    p_telegram_user_id, v_prompt.setting, v_json
  );
  UPDATE public.telegram_surf_ad_admin_prompts SET status = 'completed' WHERE id = v_prompt.id;
  RETURN public.get_telegram_surf_ad_admin_settings(p_telegram_user_id);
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
    task_id, profile_id, telegram_user_id, token_hash, viewing_mode
  ) VALUES (t.id, p_profile_id, p_telegram_user_id, p_token_hash, c.viewing_mode)
  RETURNING id INTO v_session_id;
  UPDATE public.telegram_surf_ad_browse_sessions
  SET current_visit_session_id = v_session_id, expires_at = now() + interval '30 minutes',
      updated_at = now()
  WHERE profile_id = p_profile_id;
  RETURN jsonb_build_object(
    'success', true, 'session_id', v_session_id, 'task_id', t.id,
    'title', t.title, 'description', t.description, 'reward_fcx', v_reward_fcx,
    'viewing_mode', c.viewing_mode, 'viewing_duration_seconds', c.viewing_duration_seconds,
    'token_expires_at', now() + interval '15 minutes'
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.restart_telegram_surf_ad_browse(
  p_profile_id uuid,
  p_telegram_user_id bigint
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $$
DECLARE
  v_current uuid;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role'
     OR NOT EXISTS (SELECT 1 FROM public.profiles p
       WHERE p.id = p_profile_id AND p.telegram_id = p_telegram_user_id) THEN
    RAISE EXCEPTION 'Surf Ad earning identity is invalid';
  END IF;
  INSERT INTO public.telegram_surf_ad_browse_sessions(profile_id, telegram_user_id)
  VALUES (p_profile_id, p_telegram_user_id)
  ON CONFLICT (profile_id) DO NOTHING;
  SELECT current_visit_session_id INTO v_current
  FROM public.telegram_surf_ad_browse_sessions
  WHERE profile_id = p_profile_id AND telegram_user_id = p_telegram_user_id
  FOR UPDATE;
  IF v_current IS NOT NULL THEN
    UPDATE public.telegram_surf_ad_visit_sessions
    SET status = 'skipped'
    WHERE id = v_current AND profile_id = p_profile_id
      AND status IN ('issued', 'started');
  END IF;
  UPDATE public.telegram_surf_ad_browse_sessions
  SET current_visit_session_id = NULL, skipped_task_ids = ARRAY[]::uuid[],
      expires_at = now() + interval '30 minutes', updated_at = now()
  WHERE profile_id = p_profile_id AND telegram_user_id = p_telegram_user_id;
  RETURN jsonb_build_object('success', true);
END;
$$;

CREATE OR REPLACE FUNCTION public.start_telegram_surf_ad_visit(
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
  c public.telegram_surf_ad_campaigns%ROWTYPE;
  t public.sponsored_tasks%ROWTYPE;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role'
     OR p_token_hash !~ '^[0-9a-f]{64}$'
     OR p_expected_mode NOT IN ('iframe', 'new_tab') THEN
    RAISE EXCEPTION 'Surf Ad visit authorization is invalid';
  END IF;
  SELECT * INTO STRICT v_visit FROM public.telegram_surf_ad_visit_sessions
  WHERE token_hash = p_token_hash FOR UPDATE;
  IF v_visit.status <> 'issued' OR v_visit.expires_at <= now()
     OR v_visit.viewing_mode <> p_expected_mode THEN
    RAISE EXCEPTION 'Surf Ad visit token is expired, used, or bound to another viewing mode';
  END IF;
  SELECT * INTO STRICT t FROM public.sponsored_tasks
  WHERE id = v_visit.task_id AND status = 'active' FOR SHARE;
  SELECT * INTO STRICT c FROM public.telegram_surf_ad_campaigns
  WHERE task_id = v_visit.task_id AND deleted_at IS NULL
    AND pricing_snapshot IS NOT NULL FOR SHARE;
  IF (t.expires_at IS NOT NULL AND t.expires_at <= now())
     OR t.completed_count >= t.max_participants
     OR c.reserved_budget_usd - c.spent_usd - c.refunded_usd <
       c.advertiser_cpc_usd + c.geography_surcharge_usd
     OR NOT private.telegram_surf_ad_financially_valid(v_visit.task_id) THEN
    UPDATE public.telegram_surf_ad_visit_sessions SET status = 'expired' WHERE id = v_visit.id;
    RAISE EXCEPTION 'Surf Ad is no longer available';
  END IF;
  UPDATE public.telegram_surf_ad_visit_sessions
  SET status = 'started', started_at = now()
  WHERE id = v_visit.id;
  RETURN jsonb_build_object(
    'success', true, 'session_id', v_visit.id, 'destination_url', c.destination_url,
    'viewing_mode', c.viewing_mode, 'started_at', now(),
    'viewing_duration_seconds', c.viewing_duration_seconds
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.skip_telegram_surf_ad_visit(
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
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'Service authentication required'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.profiles p
    WHERE p.id = p_profile_id AND p.telegram_id = p_telegram_user_id AND NOT p.is_banned) THEN
    RAISE EXCEPTION 'Surf Ad earning identity is invalid';
  END IF;
  SELECT * INTO STRICT v_visit FROM public.telegram_surf_ad_visit_sessions
  WHERE id = p_session_id AND profile_id = p_profile_id
    AND telegram_user_id = p_telegram_user_id FOR UPDATE;
  IF v_visit.status NOT IN ('issued', 'started') THEN
    RETURN jsonb_build_object('success', true, 'status', v_visit.status, 'duplicate', true);
  END IF;
  UPDATE public.telegram_surf_ad_visit_sessions SET status = 'skipped' WHERE id = v_visit.id;
  UPDATE public.telegram_surf_ad_browse_sessions
  SET skipped_task_ids = array_append(
        array_remove(skipped_task_ids, v_visit.task_id), v_visit.task_id
      ),
      current_visit_session_id = NULL, updated_at = now(),
      expires_at = now() + interval '30 minutes'
  WHERE profile_id = p_profile_id AND telegram_user_id = p_telegram_user_id;
  RETURN jsonb_build_object('success', true, 'status', 'skipped');
END;
$$;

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
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'Service authentication required'; END IF;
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
  ) ON CONFLICT (user_id, task_id) DO NOTHING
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

CREATE OR REPLACE FUNCTION public.cancel_telegram_surf_ad_wizard(
  p_profile_id uuid,
  p_telegram_user_id bigint,
  p_wizard_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $$
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RAISE EXCEPTION 'Service authentication required'; END IF;
  UPDATE public.telegram_surf_ad_wizards
  SET status = 'cancelled', updated_at = now(), version = version + 1
  WHERE id = p_wizard_id AND profile_id = p_profile_id
    AND telegram_user_id = p_telegram_user_id AND status = 'collecting';
  RETURN jsonb_build_object('success', true, 'cancelled', FOUND);
END;
$$;

REVOKE ALL ON FUNCTION public.start_telegram_surf_ad_wizard(uuid, bigint) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.save_telegram_surf_ad_wizard(uuid, bigint, uuid, integer, text, jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.submit_telegram_surf_ad_wizard(uuid, bigint, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.get_telegram_surf_ad_admin_settings(bigint) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.set_telegram_surf_ad_admin_setting(bigint, text, jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.get_telegram_surf_ad_review_queue(bigint) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.review_telegram_surf_ad(bigint, uuid, text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.list_telegram_surf_ads(uuid, bigint) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.manage_telegram_surf_ad(uuid, bigint, uuid, text, numeric, text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.create_telegram_surf_ad_action_prompt(uuid, bigint, uuid, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.complete_telegram_surf_ad_action_prompt(uuid, bigint, uuid, text, bigint) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.create_telegram_surf_ad_admin_prompt(bigint, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.complete_telegram_surf_ad_admin_prompt(bigint, uuid, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.telegram_surf_ad_next(uuid, bigint, text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.restart_telegram_surf_ad_browse(uuid, bigint) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.start_telegram_surf_ad_visit(text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.skip_telegram_surf_ad_visit(uuid, bigint, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.complete_telegram_surf_ad_visit(uuid, bigint, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.cancel_telegram_surf_ad_wizard(uuid, bigint, uuid) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.start_telegram_surf_ad_wizard(uuid, bigint) TO service_role;
GRANT EXECUTE ON FUNCTION public.save_telegram_surf_ad_wizard(uuid, bigint, uuid, integer, text, jsonb) TO service_role;
GRANT EXECUTE ON FUNCTION public.submit_telegram_surf_ad_wizard(uuid, bigint, uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_telegram_surf_ad_admin_settings(bigint) TO service_role;
GRANT EXECUTE ON FUNCTION public.set_telegram_surf_ad_admin_setting(bigint, text, jsonb) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_telegram_surf_ad_review_queue(bigint) TO service_role;
GRANT EXECUTE ON FUNCTION public.review_telegram_surf_ad(bigint, uuid, text, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.list_telegram_surf_ads(uuid, bigint) TO service_role;
GRANT EXECUTE ON FUNCTION public.manage_telegram_surf_ad(uuid, bigint, uuid, text, numeric, text, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.create_telegram_surf_ad_action_prompt(uuid, bigint, uuid, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.complete_telegram_surf_ad_action_prompt(uuid, bigint, uuid, text, bigint) TO service_role;
GRANT EXECUTE ON FUNCTION public.create_telegram_surf_ad_admin_prompt(bigint, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.complete_telegram_surf_ad_admin_prompt(bigint, uuid, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.telegram_surf_ad_next(uuid, bigint, text, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.restart_telegram_surf_ad_browse(uuid, bigint) TO service_role;
GRANT EXECUTE ON FUNCTION public.start_telegram_surf_ad_visit(text, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.skip_telegram_surf_ad_visit(uuid, bigint, uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.complete_telegram_surf_ad_visit(uuid, bigint, uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.cancel_telegram_surf_ad_wizard(uuid, bigint, uuid) TO service_role;

COMMIT;
