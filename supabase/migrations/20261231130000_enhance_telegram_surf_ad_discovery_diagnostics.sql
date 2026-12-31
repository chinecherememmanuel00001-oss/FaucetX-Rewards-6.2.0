BEGIN;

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
