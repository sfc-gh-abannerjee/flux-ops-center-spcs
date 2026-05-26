-- 15_add_node_type_breakdown.sql
-- Adds NODE_TYPE_BREAKDOWN VARIANT column to PRECOMPUTED_CASCADES and populates
-- it by aggregating node_type counts from the CASCADE_ORDER array.
-- Fixes: GET /api/cascade/precomputed/{scenario_id} → 500 (column not found)

USE DATABASE FLUX_DB;
USE SCHEMA CASCADE_ANALYSIS;

ALTER TABLE PRECOMPUTED_CASCADES ADD COLUMN IF NOT EXISTS NODE_TYPE_BREAKDOWN VARIANT;

-- Populate from CASCADE_ORDER: group by node_type field already stored in each element
UPDATE PRECOMPUTED_CASCADES p
SET NODE_TYPE_BREAKDOWN = src.node_type_breakdown
FROM (
    SELECT
        SCENARIO_ID,
        OBJECT_AGG(node_type, cnt::VARIANT) AS node_type_breakdown
    FROM (
        SELECT
            pc.SCENARIO_ID,
            n.value:node_type::STRING AS node_type,
            COUNT(*) AS cnt
        FROM PRECOMPUTED_CASCADES pc,
             LATERAL FLATTEN(input => CASCADE_ORDER) n
        GROUP BY 1, 2
    )
    GROUP BY SCENARIO_ID
) src
WHERE p.SCENARIO_ID = src.SCENARIO_ID;

-- Verify
SELECT SCENARIO_ID, NODE_TYPE_BREAKDOWN FROM PRECOMPUTED_CASCADES;
