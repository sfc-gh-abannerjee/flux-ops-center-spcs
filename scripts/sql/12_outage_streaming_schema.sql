-- flux_ops_center_spcs/scripts/sql/12_outage_streaming_schema.sql
-- Real-time outage streaming schema for FLUX_OPS_POSTGRES
-- Apply against FLUX_OPS_POSTGRES (postgres 16.11, Snowflake managed)
-- Part of plan-task-7297ac91 P3.1: PG schema, NOTIFY trigger, restoration view
--
-- Column naming follows the canonical OutageEvent shape (N2 sample + test contract):
--   lat / lon  (not latitude/longitude)
--   predicted_resolution_time / actual_resolution_time  (not estimated_/resolved_time)

-- ============================================================================
-- 1. public.outages — source table for SCADA simulator inserts + NOTIFY events
-- ============================================================================

-- Drop view first (depends on outages); DROP TABLE CASCADE also handles this
DROP VIEW IF EXISTS public.outage_restoration_tracker;
DROP TABLE IF EXISTS public.outages;

CREATE TABLE public.outages (
    outage_id                 UUID         PRIMARY KEY DEFAULT gen_random_uuid(),
    status                    VARCHAR(20)  NOT NULL DEFAULT 'ACTIVE'
                                  CHECK (status IN (
                                      'ACTIVE', 'INVESTIGATING', 'RESOLVED',
                                      'OPEN',   'DISPATCHED',   'RESTORED'   -- simulator vocab
                                  )),
    cause                     VARCHAR(100) NOT NULL DEFAULT 'UNKNOWN',
    severity                  VARCHAR(20)  NOT NULL DEFAULT 'MEDIUM'
                                  CHECK (severity IN ('CRITICAL', 'HIGH', 'MEDIUM', 'LOW')),
    lat                       DOUBLE PRECISION NOT NULL,
    lon                       DOUBLE PRECISION NOT NULL,
    substation_id             VARCHAR(50)  REFERENCES public.substations(substation_id)
                                  ON DELETE SET NULL,
    circuit_id                VARCHAR(50),
    customers_affected        INTEGER      NOT NULL DEFAULT 0,
    start_time                TIMESTAMPTZ  NOT NULL DEFAULT now(),
    predicted_resolution_time TIMESTAMPTZ,
    actual_resolution_time    TIMESTAMPTZ,
    scenario                  VARCHAR(50),                 -- which simulator scenario triggered this
    created_at                TIMESTAMPTZ  NOT NULL DEFAULT now(),
    updated_at                TIMESTAMPTZ  NOT NULL DEFAULT now()
);

-- Indexes for common query patterns
CREATE INDEX IF NOT EXISTS idx_outages_status      ON public.outages (status);
CREATE INDEX IF NOT EXISTS idx_outages_start_time  ON public.outages (start_time DESC);
CREATE INDEX IF NOT EXISTS idx_outages_substation  ON public.outages (substation_id);

-- PostGIS geo index omitted: GENERATED ALWAYS AS with PostGIS functions is not supported
-- in PG 16 (only scalar-expression generated columns). lat/lon columns used directly.

-- ============================================================================
-- 2. NOTIFY trigger function + trigger
-- Fires AFTER INSERT OR UPDATE on public.outages; publishes full row JSON to
-- 'outages_chan' channel. Backend asyncpg LISTEN connection fans out to SSE clients.
-- ============================================================================

CREATE OR REPLACE FUNCTION public.notify_outage_change()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pg_notify('outages_chan', json_build_object(
        'outage_id',           NEW.outage_id,
        'status',              NEW.status,
        'cause',               NEW.cause,
        'severity',            NEW.severity,
        'lat',                 NEW.lat,
        'lon',                 NEW.lon,
        'substation_id',       NEW.substation_id,
        'circuit_id',          NEW.circuit_id,
        'customers_affected',  NEW.customers_affected,
        'start_time',          NEW.start_time,
        'actual_resolution_time', NEW.actual_resolution_time,
        'scenario',            NEW.scenario
    )::text);
    RETURN NEW;
END;
$$;

-- Drop + recreate avoids duplicate trigger if script is re-run
DROP TRIGGER IF EXISTS outage_change_notify ON public.outages;

CREATE TRIGGER outage_change_notify
AFTER INSERT OR UPDATE ON public.outages
FOR EACH ROW EXECUTE FUNCTION public.notify_outage_change();

-- ============================================================================
-- 3. public.outage_restoration_tracker — compatibility view for existing API
--
-- The existing /api/outages/active endpoint (server_fastapi.py:2176) queries this
-- view with WHERE restoration_status = 'IN_PROGRESS'. The outages table uses
-- simulator vocab ('ACTIVE'/'INVESTIGATING'/'RESOLVED'/'OPEN'/'DISPATCHED'/'RESTORED'),
-- so this view CASE-maps to the endpoint's expected vocabulary.
--
-- C1 fix: status CASE-maps to 'IN_PROGRESS' / 'COMPLETED' / 'UNKNOWN'
-- M2 fix: severity_level is a CASE expression (VARCHAR → integer), not bare cast
-- ============================================================================

CREATE OR REPLACE VIEW public.outage_restoration_tracker AS
SELECT
    outage_id,
    circuit_id,
    substation_id,
    start_time,
    actual_resolution_time                 AS restoration_time,
    -- C1: map simulator status vocabulary → endpoint expectation
    CASE
        WHEN status IN ('OPEN', 'DISPATCHED', 'ACTIVE', 'INVESTIGATING') THEN 'IN_PROGRESS'
        WHEN status IN ('RESTORED', 'RESOLVED')                          THEN 'COMPLETED'
        ELSE 'UNKNOWN'
    END                                    AS restoration_status,
    customers_affected                     AS affected_customers_count,
    cause                                  AS outage_cause,
    severity,
    lat                                    AS outage_center_lat,
    lon                                    AS outage_center_lon,
    -- M2: CASE expression, not severity::integer (VARCHAR → integer cast is invalid)
    CASE severity
        WHEN 'CRITICAL' THEN 900
        WHEN 'HIGH'     THEN 600
        WHEN 'MEDIUM'   THEN 300
        WHEN 'LOW'      THEN 100
        ELSE 0
    END                                    AS severity_level,
    start_time                             AS outage_start_timestamp,
    predicted_resolution_time,
    NULL::integer                          AS affected_poles,
    NULL::integer                          AS affected_transformers,
    NULL::float                            AS estimated_duration_hours,
    1                                      AS assigned_crew_count,
    false                                  AS reportable_to_puc,
    0.8                                    AS confidence_score,
    1.0                                    AS weather_impact_factor,
    0.0                                    AS saidi_minutes_accumulated,
    customers_affected                     AS customer_priority_score,
    'NONE'                                 AS equipment_damage_severity,
    updated_at                             AS last_updated_timestamp
FROM public.outages;
