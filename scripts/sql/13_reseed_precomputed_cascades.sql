-- 13_reseed_precomputed_cascades.sql
-- Reseed PRECOMPUTED_CASCADES.CASCADE_ORDER with full-length arrays matching TOTAL_AFFECTED_NODES.
-- Each element matches the shape the frontend expects:
--   {node_id, node_name, node_type, lat, lon, capacity_kw, order, wave_depth}
-- Nodes sourced from FLUX_DB.ML_DEMO.GRID_NODES (TRANSFORMER + SUBSTATION types).
-- SUBSTATION nodes rank first (patient zero scenarios always initiate at a substation).
-- Deterministic ordering per scenario via HASH(scenario_id || node_id).

USE DATABASE FLUX_DB;
USE SCHEMA CASCADE_ANALYSIS;

MERGE INTO PRECOMPUTED_CASCADES p
USING (
    WITH ranked AS (
        SELECT
            pc.SCENARIO_ID,
            pc.TOTAL_AFFECTED_NODES,
            n.NODE_ID,
            n.NODE_NAME,
            n.NODE_TYPE,
            COALESCE(n.LAT, 29.76)        AS LAT,
            COALESCE(n.LON, -95.37)       AS LON,
            COALESCE(n.CAPACITY_KW, 1000) AS CAPACITY_KW,
            ROW_NUMBER() OVER (
                PARTITION BY pc.SCENARIO_ID
                ORDER BY
                    -- Substations first so patient-zero (always a substation) anchors position 0
                    CASE WHEN n.NODE_TYPE = 'SUBSTATION' THEN 0 ELSE 1 END,
                    HASH(pc.SCENARIO_ID || n.NODE_ID)
            ) - 1 AS step_idx
        FROM FLUX_DB.CASCADE_ANALYSIS.PRECOMPUTED_CASCADES pc
        CROSS JOIN FLUX_DB.ML_DEMO.GRID_NODES n
        WHERE n.NODE_TYPE IN ('TRANSFORMER', 'SUBSTATION')
        QUALIFY step_idx < pc.TOTAL_AFFECTED_NODES
    )
    SELECT
        SCENARIO_ID,
        ARRAY_AGG(
            OBJECT_CONSTRUCT(
                'node_id',     NODE_ID,
                'node_name',   NODE_NAME,
                'node_type',   NODE_TYPE,
                'lat',         LAT,
                'lon',         LON,
                'capacity_kw', CAPACITY_KW,
                'order',       step_idx,
                'wave_depth',  FLOOR(step_idx / 3)::INT
            )
        ) WITHIN GROUP (ORDER BY step_idx) AS new_cascade_order
    FROM ranked
    GROUP BY SCENARIO_ID
) src ON p.SCENARIO_ID = src.SCENARIO_ID
WHEN MATCHED THEN UPDATE SET
    CASCADE_ORDER = src.new_cascade_order;

-- Verify: new_len should equal TOTAL_AFFECTED_NODES for every row
SELECT
    SCENARIO_ID,
    SCENARIO_NAME,
    TOTAL_AFFECTED_NODES,
    ARRAY_SIZE(PARSE_JSON(CASCADE_ORDER)) AS new_len,
    (ARRAY_SIZE(PARSE_JSON(CASCADE_ORDER)) = TOTAL_AFFECTED_NODES) AS exact_match
FROM PRECOMPUTED_CASCADES
ORDER BY SCENARIO_ID;
