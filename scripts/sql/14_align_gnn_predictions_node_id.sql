-- ============================================================
-- 14_align_gnn_predictions_node_id.sql
--
-- PURPOSE:
--   The GNN was trained on 100 simulation transformer nodes whose IDs
--   follow the XFMR_TRF_NNNNNN naming convention (GRID_NODES). The
--   production ML view V_TRANSFORMER_ML_INFERENCE uses TRF_NNNNNN IDs
--   for the same 100 nodes. The LEFT JOIN in
--   predict_transformer_failures_with_ml_model therefore always
--   returned NULL (formula fallback) because XFMR_TRF_000001 ≠
--   TRF_000001.
--
--   This script idempotently inserts mirror rows into GNN_PREDICTIONS
--   with TRF_NNNNNN NODE_IDs (replacing XFMR_TRF_ prefix), carrying
--   the same GNN_CASCADE_RISK scores. The original XFMR_TRF_* rows
--   are preserved. The direct JOIN ON v.TRANSFORMER_ID = g.NODE_ID
--   then resolves for all 100 demo transformers.
--
-- MAPPING:  XFMR_TRF_000001 → TRF_000001  (numeric suffix preserved)
--
-- REVERSIBILITY: DELETE WHERE NODE_ID LIKE 'TRF_%'
--   to revert. XFMR_TRF_* and SUB_SUB_* rows are untouched.
--
-- IDEMPOTENCY: Delete+Insert pattern; safe to re-run.
-- ============================================================

USE DATABASE FLUX_DB;
USE SCHEMA CASCADE_ANALYSIS;

-- Step 1: Remove any incorrect XFMR-HOU-* rows from a prior attempt
--         and any stale TRF_* rows (idempotency guard)
DELETE FROM FLUX_DB.CASCADE_ANALYSIS.GNN_PREDICTIONS
WHERE NODE_ID LIKE 'XFMR-HOU-%'
   OR NODE_ID LIKE 'TRF_%';

-- Step 2: Verify simulation rows are intact
SELECT COUNT(*) AS sim_rows_available
FROM FLUX_DB.CASCADE_ANALYSIS.GNN_PREDICTIONS
WHERE NODE_ID LIKE 'XFMR_TRF_%';
-- Expected: 100

-- Step 3: Insert TRF_* mirror rows — same GNN scores, corrected NODE_ID prefix
--         to match V_TRANSFORMER_ML_INFERENCE.TRANSFORMER_ID format
INSERT INTO FLUX_DB.CASCADE_ANALYSIS.GNN_PREDICTIONS
    (NODE_ID, NODE_TYPE, CRITICALITY_SCORE, GNN_CASCADE_RISK, PREDICTION_TIMESTAMP)
SELECT
    REPLACE(g.NODE_ID, 'XFMR_TRF_', 'TRF_') AS NODE_ID,
    g.NODE_TYPE,
    g.CRITICALITY_SCORE,
    g.GNN_CASCADE_RISK,
    CURRENT_TIMESTAMP()                       AS PREDICTION_TIMESTAMP
FROM FLUX_DB.CASCADE_ANALYSIS.GNN_PREDICTIONS g
WHERE g.NODE_ID LIKE 'XFMR_TRF_%';
-- Expected: 100 rows inserted

-- Step 4: Verify post-insert counts and score distribution
SELECT
    CASE WHEN NODE_ID LIKE 'XFMR_TRF_%' THEN 'XFMR_TRF (simulation — original)'
         WHEN NODE_ID LIKE 'SUB_SUB_%'  THEN 'SUB_SUB (substation)'
         WHEN NODE_ID LIKE 'TRF_%'      THEN 'TRF (production mirror — new)'
         ELSE 'OTHER'
    END AS id_type,
    COUNT(*)                        AS row_count,
    ROUND(MIN(GNN_CASCADE_RISK), 4) AS min_risk,
    ROUND(MAX(GNN_CASCADE_RISK), 4) AS max_risk
FROM FLUX_DB.CASCADE_ANALYSIS.GNN_PREDICTIONS
GROUP BY 1
ORDER BY 1;

-- Step 5: Confirm JOIN resolves correctly via V_TRANSFORMER_ML_INFERENCE
SELECT COUNT(*) AS matching_rows_in_ml_view
FROM FLUX_DB.ML_DEMO.V_TRANSFORMER_ML_INFERENCE v
JOIN FLUX_DB.CASCADE_ANALYSIS.GNN_PREDICTIONS g
  ON g.NODE_ID = v.TRANSFORMER_ID;
-- Expected: 100 (all demo transformers have GNN scores)

-- Step 6: Validate the full predict query returns GNN-sourced scores
SELECT
    CASE WHEN g.GNN_CASCADE_RISK IS NOT NULL THEN 'gnn' ELSE 'formula' END AS score_source,
    COUNT(*)                                  AS cnt,
    ROUND(MIN(COALESCE(g.GNN_CASCADE_RISK, v.ML_RISK_SCORE)), 4) AS min_prob,
    ROUND(MAX(COALESCE(g.GNN_CASCADE_RISK, v.ML_RISK_SCORE)), 4) AS max_prob
FROM FLUX_DB.ML_DEMO.V_TRANSFORMER_ML_INFERENCE v
JOIN FLUX_DB.PRODUCTION.TRANSFORMER_METADATA tm
  ON v.TRANSFORMER_ID = tm.TRANSFORMER_ID
LEFT JOIN FLUX_DB.CASCADE_ANALYSIS.GNN_PREDICTIONS g
  ON v.TRANSFORMER_ID = g.NODE_ID
WHERE v.LOAD_FACTOR_PCT >= 70.0
GROUP BY 1
ORDER BY 1;
-- Expected: score_source=gnn, all rows using GNN_CASCADE_RISK
