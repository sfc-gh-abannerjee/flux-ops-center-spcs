#!/usr/bin/env bash
# ==============================================================================
# GNN Model Registration + Cascade UI Wiring — Acceptance Tests (TDD red phase)
# ==============================================================================
# Tests FAIL before P3 implementation. Run again after P3 to confirm all PASS.
#
# Test groupings:
#   A — ML model registration (P3.4 target)
#   B — Cascade Analysis wiring (P3.1 / P3.2 / P3.3 / P3.5 targets)
#   C — UI smoke / source hygiene
#
# Prerequisites for all tests:
#   - snow CLI configured for se_demo connection
#   - python3 + jq in PATH
#
# Additional prerequisites for live-API tests (Tests A3, B3-B7, C9):
#   - SERVICE_URL env var set (local: http://localhost:8000, SPCS: https://...)
#   - PAT in ~/.snowflake/pat.txt (first line, no trailing newline)
#
# Usage:
#   ./tests/test_gnn_and_cascade.sh
#   SERVICE_URL=http://localhost:8000 ./tests/test_gnn_and_cascade.sh
#
# Expected state BEFORE P3:  9 FAIL  (plus SKIP for live-API tests)
# Expected state AFTER  P3:  9 PASS  (plus PASS for live-API tests)
# ==============================================================================

set -uo pipefail
# NOTE: -e intentionally omitted — individual test failures must not abort suite

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
BACKEND_FILE="${REPO_ROOT}/backend/server_fastapi.py"
DASHBOARD_FILE="${REPO_ROOT}/src/components/CascadeAnalysisDashboard.tsx"

# ── ANSI colours ─────────────────────────────────────────────────────────────
GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[0;33m'
NC='\033[0m'

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0

pass() { echo -e "${GREEN}PASS${NC} $1"; PASS_COUNT=$((PASS_COUNT+1)); }
fail() { echo -e "${RED}FAIL${NC} $1"; FAIL_COUNT=$((FAIL_COUNT+1)); }
skip() { echo -e "${YELLOW}SKIP${NC} $1 (reason: $2)"; SKIP_COUNT=$((SKIP_COUNT+1)); }

# ── PAT / auth helper ─────────────────────────────────────────────────────────
_PAT="${PAT:-$(cat ~/.snowflake/pat.txt 2>/dev/null | head -1 | tr -d '\n' || echo "")}"
auth_args() {
    if [[ -n "${_PAT:-}" ]]; then
        echo -H "Authorization: Snowflake Token=\"${_PAT}\""
    fi
}

# ── Snowflake SQL helper ──────────────────────────────────────────────────────
# Runs a single-column COUNT-style query, returns the bare integer value.
# Parses snow CLI's box-drawing output: lines like "| 125       |"
snow_sql_scalar() {
    local result
    result=$(snow sql -q "$1" --connection se_demo 2>/dev/null \
        | python3 -c "
import sys, re
for line in sys.stdin:
    m = re.search(r'^\|\s*(-?[0-9]+(?:\.[0-9]+)?(?:e[+\-][0-9]+)?)\s*\|', line)
    if m:
        print(m.group(1))
        break
else:
    print('__SNOW_ERR__')
" 2>/dev/null)
    echo "${result:-__SNOW_ERR__}"
}

# ── Preflight ─────────────────────────────────────────────────────────────────
if ! command -v snow &>/dev/null; then
    echo "ERROR: snow CLI not found in PATH — Snowflake tests will fail" >&2
fi
if ! command -v python3 &>/dev/null; then
    echo "ERROR: python3 not found in PATH" >&2
    exit 1
fi

# ==============================================================================
# Section A — ML model registration
# ==============================================================================

# ── Test A1: Snowflake model registry has CASCADE_GCN_MODEL or TRANSFORMER_FAILURE_PREDICTOR ──
echo ""
echo "=== Test A1: Model registry — CASCADE_GCN_MODEL registered in FLUX_DB ==="
# FAIL today: SHOW MODELS IN DATABASE FLUX_DB returns 0 rows.
# PASS after P3.4: ≥1 row with CASCADE_GCN_MODEL or TRANSFORMER_FAILURE_PREDICTOR.

MODEL_COUNT=$(snow sql -q "SHOW MODELS IN DATABASE FLUX_DB;" --connection se_demo 2>/dev/null \
    | grep -Eic "CASCADE_GCN_MODEL|TRANSFORMER_FAILURE_PREDICTOR" || echo "0")
MODEL_COUNT="${MODEL_COUNT//[[:space:]]/}"
MODEL_COUNT="${MODEL_COUNT:-0}"

if [[ "${MODEL_COUNT}" =~ ^[0-9]+$ ]] && [[ "${MODEL_COUNT}" -ge 1 ]]; then
    pass "Test A1: Found ${MODEL_COUNT} model(s) matching CASCADE_GCN_MODEL or TRANSFORMER_FAILURE_PREDICTOR"
else
    fail "Test A1: No trained models found in FLUX_DB (SHOW MODELS returned 0 matching rows) — P3.4 not yet run"
fi

# ── Test A2: GNN_PREDICTIONS CRITICALITY_SCORE is not overflow garbage ────────
echo ""
echo "=== Test A2: GNN_PREDICTIONS — CRITICALITY_SCORE has no overflow values (|score| > 1e6) ==="
# FAIL today: values range from -4.4e+18 to +4.5e+18 (type overflow bug in seed data).
# PASS after P3.4: notebook training replaces data; all scores fall in a sane range.

OVERFLOW_COUNT=$(snow_sql_scalar \
    "SELECT COUNT(*) FROM FLUX_DB.CASCADE_ANALYSIS.GNN_PREDICTIONS WHERE ABS(CRITICALITY_SCORE) > 1000000;")

if [[ "${OVERFLOW_COUNT}" == "__SNOW_ERR__" ]]; then
    fail "Test A2: Could not query GNN_PREDICTIONS — check se_demo connection"
elif [[ "${OVERFLOW_COUNT}" =~ ^[0-9]+$ ]] && [[ "${OVERFLOW_COUNT}" -eq 0 ]]; then
    pass "Test A2: All GNN_PREDICTIONS.CRITICALITY_SCORE values are within sane range (no overflow)"
else
    fail "Test A2: ${OVERFLOW_COUNT} rows have |CRITICALITY_SCORE| > 1e6 (overflow/synthetic seed, not real ML) — run P3.4 GNN notebook"
fi

# ── Test A3: ML inference endpoint returns non-uniform failure_probability (live) ──
echo ""
echo "=== Test A3: ML endpoint — /api/ml/transformer-failure-predict returns ≥5 unique failure_probability values ==="
# SKIP if no SERVICE_URL — cannot test without live service.
# FAIL if endpoint returns all-identical values (formula heuristic, not real model).
# PASS after P3.4: real model produces varied probability outputs.

if [[ -z "${SERVICE_URL:-}" ]]; then
    skip "Test A3" "SERVICE_URL not set"
else
    _AUTH="${_PAT:+-H}"
    A3_BODY=$(curl -sf --max-time 15 \
        ${_PAT:+-H "Authorization: Snowflake Token=\"${_PAT}\""} \
        "${SERVICE_URL}/api/ml/transformer-failure-predict?limit=10" 2>/dev/null || echo "")

    if [[ -z "${A3_BODY}" ]]; then
        fail "Test A3: /api/ml/transformer-failure-predict returned empty response (endpoint may not exist)"
    else
        A3_STATUS=$(curl -so /dev/null -w "%{http_code}" --max-time 10 \
            ${_PAT:+-H "Authorization: Snowflake Token=\"${_PAT}\""} \
            "${SERVICE_URL}/api/ml/transformer-failure-predict?limit=10" 2>/dev/null || echo "000")
        if [[ "${A3_STATUS}" == "404" ]]; then
            skip "Test A3" "endpoint /api/ml/transformer-failure-predict does not exist yet (404)"
        else
            UNIQUE_PROBS=$(python3 -c "
import json, sys
try:
    data = json.loads(sys.stdin.read())
    preds = data.get('predictions', data if isinstance(data, list) else [])
    vals = [round(float(p.get('failure_probability', p.get('probability', -1))), 3) for p in preds]
    print(len(set(v for v in vals if v >= 0)))
except Exception as e:
    print('err:', e)
" <<< "${A3_BODY}" 2>/dev/null || echo "0")

            if [[ "${UNIQUE_PROBS}" =~ ^[0-9]+$ ]] && [[ "${UNIQUE_PROBS}" -ge 5 ]]; then
                pass "Test A3: ML endpoint returned ${UNIQUE_PROBS} unique failure_probability values (real model output)"
            else
                fail "Test A3: ML endpoint returned only ${UNIQUE_PROBS} unique failure_probability values (expected ≥5 — suggests heuristic formula, not trained model)"
            fi
        fi
    fi
fi

# ==============================================================================
# Section B — Cascade Analysis wiring
# ==============================================================================

# ── Test B3: /api/cascade/precomputed-scenarios returns ≥1 scenario (live) ───
echo ""
echo "=== Test B3: /api/cascade/precomputed-scenarios — returns ≥1 scenario ==="
# SKIP if no SERVICE_URL.
# FAIL if endpoint 404s or returns empty (backend wiring broken).
# PASS after P3: endpoint returns all 4 precomputed scenarios.

if [[ -z "${SERVICE_URL:-}" ]]; then
    skip "Test B3" "SERVICE_URL not set"
else
    B3_BODY=$(curl -sf --max-time 10 \
        ${_PAT:+-H "Authorization: Snowflake Token=\"${_PAT}\""} \
        "${SERVICE_URL}/api/cascade/precomputed" 2>/dev/null || echo "")
    B3_LEN=$(python3 -c "
import json, sys
try:
    data = json.loads(sys.stdin.read())
    # API returns {scenarios: [...]} or a bare list
    items = data.get('scenarios', data) if isinstance(data, dict) else data
    print(len(items) if isinstance(items, list) else 0)
except:
    print(0)
" <<< "${B3_BODY}" 2>/dev/null || echo "0")

    if [[ "${B3_LEN}" =~ ^[0-9]+$ ]] && [[ "${B3_LEN}" -ge 1 ]]; then
        pass "Test B3: /api/cascade/precomputed returned ${B3_LEN} scenario(s)"
    else
        fail "Test B3: /api/cascade/precomputed returned ${B3_LEN} scenarios (expected ≥1)"
    fi
fi

# ── Test B4: PRECOMPUTED_CASCADES CASCADE_ORDER has full node arrays ──────────
echo ""
echo "=== Test B4: PRECOMPUTED_CASCADES — CASCADE_ORDER length matches TOTAL_AFFECTED_NODES ==="
# FAIL today: scenario_2 (Winter Storm, claims 22 affected) has CASCADE_ORDER length = 2.
# PASS after P3.3: reseed script populates full arrays matching claimed node counts.

B4_SQL_OUT=$(snow sql -q "
SELECT
    SCENARIO_ID,
    TOTAL_AFFECTED_NODES,
    ARRAY_SIZE(PARSE_JSON(CASCADE_ORDER::STRING)) AS actual_order_len
FROM FLUX_DB.CASCADE_ANALYSIS.PRECOMPUTED_CASCADES
WHERE SCENARIO_ID IN ('scenario_1','scenario_2','scenario_3')
ORDER BY SCENARIO_ID;
" --connection se_demo 2>/dev/null || echo "__SNOW_ERR__")

if echo "${B4_SQL_OUT}" | grep -q "__SNOW_ERR__"; then
    fail "Test B4: Could not query PRECOMPUTED_CASCADES — check se_demo connection"
else
    # Parse: fail if any scenario has actual_order_len < (claimed - 1)
    # (Allow ±1 tolerance for off-by-one in seed logic)
    B4_RESULT=$(python3 - <<'PYEOF'
import sys, re

lines = sys.stdin.read().splitlines()
# Extract rows from snow SQL tabular output: lines containing scenario_N
rows = [l for l in lines if re.search(r'scenario_[0-9]', l, re.IGNORECASE)]

failures = []
for row in rows:
    # Snow output uses | separators — strip and split
    parts = [p.strip() for p in row.split('|') if p.strip()]
    if len(parts) >= 3:
        try:
            scen_id = parts[0]
            claimed  = int(parts[1])
            actual   = int(parts[2])
            if actual < max(5, claimed - 1):
                failures.append(f"{scen_id}: claims {claimed} nodes but CASCADE_ORDER has {actual} entries")
        except (ValueError, IndexError):
            continue

if failures:
    for f in failures:
        print("FAIL", f)
else:
    print("PASS")
PYEOF
)
    B4_RESULT=$(echo "${B4_SQL_OUT}" | python3 -c "
import sys, re

lines = sys.stdin.read().splitlines()
rows = [l for l in lines if re.search(r'scenario_[0-9]', l, re.IGNORECASE)]
failures = []
for row in rows:
    parts = [p.strip() for p in row.split('|') if p.strip()]
    if len(parts) >= 3:
        try:
            scen_id = parts[0]
            claimed  = int(parts[1])
            actual   = int(parts[2])
            if actual < max(5, claimed - 1):
                failures.append(f'{scen_id}: claims {claimed} nodes but CASCADE_ORDER has {actual} entries')
        except (ValueError, IndexError):
            continue
if failures:
    for f in failures:
        print('FAIL ' + f)
else:
    print('PASS')
" 2>/dev/null || echo "FAIL could not parse SQL output")

    if echo "${B4_RESULT}" | grep -q "^PASS"; then
        pass "Test B4: All PRECOMPUTED_CASCADES CASCADE_ORDER arrays match TOTAL_AFFECTED_NODES"
    else
        # Emit one FAIL line per broken scenario
        while IFS= read -r line; do
            [[ "${line}" == FAIL* ]] && fail "Test B4: ${line#FAIL }"
        done <<< "${B4_RESULT}"
    fi
fi

# ── Test B4b: precomputed/{id} returns cascade_order ≥5 entries (live) ───────
echo ""
echo "=== Test B4b: /api/cascade/precomputed/scenario_2 — cascade_order length ≥ 5 ==="
# SKIP if no SERVICE_URL.
# FAIL today: endpoint returns cascade_order with 2 entries for scenario_2 (claims 22).
# PASS after P3.3: full array reseeded, playback covers all waves.

if [[ -z "${SERVICE_URL:-}" ]]; then
    skip "Test B4b" "SERVICE_URL not set"
else
    B4B_BODY=$(curl -sf --max-time 10 \
        ${_PAT:+-H "Authorization: Snowflake Token=\"${_PAT}\""} \
        "${SERVICE_URL}/api/cascade/precomputed/scenario_2" 2>/dev/null || echo "")
    B4B_LEN=$(python3 -c "
import json, sys
try:
    data = json.loads(sys.stdin.read())
    scenario = data.get('scenario', data)
    order = scenario.get('cascade_order', [])
    print(len(order))
except:
    print(0)
" <<< "${B4B_BODY}" 2>/dev/null || echo "0")

    if [[ "${B4B_LEN}" =~ ^[0-9]+$ ]] && [[ "${B4B_LEN}" -ge 5 ]]; then
        pass "Test B4b: scenario_2 cascade_order has ${B4B_LEN} entries (≥5 required for animation)"
    else
        fail "Test B4b: scenario_2 cascade_order has ${B4B_LEN} entries (expected ≥5) — CASCADE_ORDER not reseeded"
    fi
fi

# ── Test B5: server_fastapi.py uses NODE_CENTRALITY_FEATURES_EXTENDED not V2 ──
echo ""
echo "=== Test B5: server_fastapi.py — no SQL FROM/JOIN references to NODE_CENTRALITY_FEATURES_V2 ==="
# FAIL today: 3 active query sites use V2 (lines 6527, 6798, 6956) + additional refs.
# PASS after P3.2: all V2 references replaced with NODE_CENTRALITY_FEATURES_EXTENDED.

if [[ ! -f "${BACKEND_FILE}" ]]; then
    fail "Test B5: ${BACKEND_FILE} not found"
else
    # Count SQL context references (FROM/JOIN clauses, not comments/strings)
    V2_SQL_REFS=$(grep -c "FROM.*NODE_CENTRALITY_FEATURES_V2\|JOIN.*NODE_CENTRALITY_FEATURES_V2" \
        "${BACKEND_FILE}" 2>/dev/null || echo "0")
    V2_SQL_REFS="${V2_SQL_REFS//[[:space:]]/}"

    if [[ "${V2_SQL_REFS}" =~ ^[0-9]+$ ]] && [[ "${V2_SQL_REFS}" -eq 0 ]]; then
        pass "Test B5: No FROM/JOIN SQL references to NODE_CENTRALITY_FEATURES_V2 in server_fastapi.py"
    else
        fail "Test B5: Found ${V2_SQL_REFS} FROM/JOIN reference(s) to NODE_CENTRALITY_FEATURES_V2 in server_fastapi.py (expected 0) — run P3.2 to replace with EXTENDED"
    fi
fi

# ── Test B5b: /api/cascade/realtime-risk returns >1000 nodes (live) ──────────
echo ""
echo "=== Test B5b: /api/cascade/realtime-risk — returns >1000 nodes (from EXTENDED, not V2) ==="
# SKIP if no SERVICE_URL.
# FAIL today: endpoint uses V2 (125 rows), so response has ≤125 nodes.
# PASS after P3.2: switched to EXTENDED (6,875 rows).

if [[ -z "${SERVICE_URL:-}" ]]; then
    skip "Test B5b" "SERVICE_URL not set"
else
    B5B_BODY=$(curl -sf --max-time 15 \
        ${_PAT:+-H "Authorization: Snowflake Token=\"${_PAT}\""} \
        "${SERVICE_URL}/api/cascade/realtime-risk" 2>/dev/null || echo "")
    B5B_COUNT=$(python3 -c "
import json, sys
try:
    data = json.loads(sys.stdin.read())
    nodes = data.get('nodes', data if isinstance(data, list) else [])
    print(len(nodes))
except:
    print(0)
" <<< "${B5B_BODY}" 2>/dev/null || echo "0")

    if [[ "${B5B_COUNT}" =~ ^[0-9]+$ ]] && [[ "${B5B_COUNT}" -gt 1000 ]]; then
        pass "Test B5b: /api/cascade/realtime-risk returned ${B5B_COUNT} nodes (EXTENDED table, not V2)"
    else
        fail "Test B5b: /api/cascade/realtime-risk returned ${B5B_COUNT} nodes (expected >1000) — still using NODE_CENTRALITY_FEATURES_V2"
    fi
fi

# ── Test B6: /api/cascade/high-risk-nodes returns ≥10 rows (live) ─────────────
echo ""
echo "=== Test B6: /api/cascade/high-risk-nodes — HTTP 200 with ≥10 rows ==="
# SKIP if no SERVICE_URL.
# PASS today already? (uses EXTENDED), but verify endpoint health.

if [[ -z "${SERVICE_URL:-}" ]]; then
    skip "Test B6" "SERVICE_URL not set"
else
    B6_STATUS=$(curl -so /dev/null -w "%{http_code}" --max-time 10 \
        ${_PAT:+-H "Authorization: Snowflake Token=\"${_PAT}\""} \
        "${SERVICE_URL}/api/cascade/high-risk-nodes" 2>/dev/null || echo "000")
    B6_BODY=$(curl -sf --max-time 10 \
        ${_PAT:+-H "Authorization: Snowflake Token=\"${_PAT}\""} \
        "${SERVICE_URL}/api/cascade/high-risk-nodes" 2>/dev/null || echo "")
    B6_COUNT=$(python3 -c "
import json, sys
try:
    data = json.loads(sys.stdin.read())
    nodes = data.get('nodes', data.get('high_risk_nodes', data if isinstance(data, list) else []))
    print(len(nodes))
except:
    print(0)
" <<< "${B6_BODY}" 2>/dev/null || echo "0")
    B6_STATUS="${B6_STATUS//[[:space:]]/}"

    if [[ "${B6_STATUS}" == "200" ]] && [[ "${B6_COUNT}" =~ ^[0-9]+$ ]] && [[ "${B6_COUNT}" -ge 10 ]]; then
        pass "Test B6: /api/cascade/high-risk-nodes → HTTP 200 with ${B6_COUNT} rows"
    else
        fail "Test B6: /api/cascade/high-risk-nodes → HTTP ${B6_STATUS}, ${B6_COUNT} rows (expected 200 + ≥10)"
    fi
fi

# ── Test B7: /api/cascade/patient-zero-candidates returns non-empty data (live) ─
echo ""
echo "=== Test B7: /api/cascade/patient-zero-candidates — HTTP 200 with non-empty data ==="
# SKIP if no SERVICE_URL.
# FAIL if endpoint errors or returns no candidates.
# PASS after P3.5: use_gnn_predictions=true default wired, GNN model populates candidates.

if [[ -z "${SERVICE_URL:-}" ]]; then
    skip "Test B7" "SERVICE_URL not set"
else
    B7_BODY=$(curl -sf --max-time 10 \
        ${_PAT:+-H "Authorization: Snowflake Token=\"${_PAT}\""} \
        "${SERVICE_URL}/api/cascade/patient-zero-candidates?limit=30&only_centrality_computed=true" \
        2>/dev/null || echo "")
    B7_COUNT=$(python3 -c "
import json, sys
try:
    data = json.loads(sys.stdin.read())
    items = data.get('high_risk_nodes', data.get('candidates', data if isinstance(data, list) else []))
    print(len(items))
except:
    print(0)
" <<< "${B7_BODY}" 2>/dev/null || echo "0")

    if [[ "${B7_COUNT}" =~ ^[0-9]+$ ]] && [[ "${B7_COUNT}" -ge 1 ]]; then
        pass "Test B7: /api/cascade/patient-zero-candidates returned ${B7_COUNT} candidate(s)"
    else
        fail "Test B7: /api/cascade/patient-zero-candidates returned ${B7_COUNT} candidates (expected ≥1)"
    fi
fi

# ==============================================================================
# Section C — UI source hygiene + smoke
# ==============================================================================

# ── Test C8: CascadeAnalysisDashboard uses correct patient_zero interface ─────
echo ""
echo "=== Test C8: CascadeAnalysisDashboard.tsx — no broken patient_zero_name flat-string interface ==="
# FAIL today: CascadeAnalysisDashboard.tsx props interface uses patient_zero_name (flat string)
#             which does not match the hook's shape { patient_zero: { node_id, node_name } }.
#             This causes blank cards in Quick Demo.
# PASS after P3.1: interface updated to patient_zero object + usages updated.

if [[ ! -f "${DASHBOARD_FILE}" ]]; then
    fail "Test C8: ${DASHBOARD_FILE} not found"
else
    BAD_PROP_COUNT=$(grep -c "patient_zero_name" "${DASHBOARD_FILE}" 2>/dev/null || echo "0")
    BAD_PROP_COUNT="${BAD_PROP_COUNT//[[:space:]]/}"

    if [[ "${BAD_PROP_COUNT}" =~ ^[0-9]+$ ]] && [[ "${BAD_PROP_COUNT}" -eq 0 ]]; then
        pass "Test C8: CascadeAnalysisDashboard.tsx has 0 occurrences of patient_zero_name (interface fixed)"
    else
        fail "Test C8: CascadeAnalysisDashboard.tsx still has ${BAD_PROP_COUNT} occurrence(s) of patient_zero_name (flat-string interface mismatch) — fix props shape per P3.1"
    fi

    # Secondary: also verify the correct shape key IS present after fix
    CORRECT_PROP_COUNT=$(grep -c "patient_zero[^_]" "${DASHBOARD_FILE}" 2>/dev/null || echo "0")
    CORRECT_PROP_COUNT="${CORRECT_PROP_COUNT//[[:space:]]/}"
    if [[ "${CORRECT_PROP_COUNT:-0}" -ge 1 ]]; then
        pass "Test C8b: CascadeAnalysisDashboard.tsx references patient_zero (object shape, ${CORRECT_PROP_COUNT} occurrence(s))"
    else
        fail "Test C8b: CascadeAnalysisDashboard.tsx has no reference to patient_zero object shape — props interface not yet fixed"
    fi
fi

# ── Test C9: Service root contains Cascade Analysis tab (live smoke) ──────────
echo ""
echo "=== Test C9: Service root — HTML/JS bundle references Cascade Analysis tab ==="
# SKIP if no SERVICE_URL.
# PASS once service is rebuilt with P3.1 changes (component renders tab label).

if [[ -z "${SERVICE_URL:-}" ]]; then
    skip "Test C9" "SERVICE_URL not set"
else
    INDEX_HTML=$(curl -sf --max-time 10 \
        ${_PAT:+-H "Authorization: Snowflake Token=\"${_PAT}\""} \
        "${SERVICE_URL}/" 2>/dev/null || echo "")
    JS_PATH=$(echo "${INDEX_HTML}" | grep -o 'src="/assets/index[^"]*\.js"' | head -1 | sed 's/src="\(.*\)"/\1/')

    if [[ -z "${JS_PATH}" ]]; then
        fail "Test C9: Could not extract main JS bundle path from index.html"
    else
        BUNDLE_MATCH=$(curl -sf --max-time 30 \
            ${_PAT:+-H "Authorization: Snowflake Token=\"${_PAT}\""} \
            "${SERVICE_URL}${JS_PATH}" 2>/dev/null \
            | grep -c '"Cascade Analysis"\|cascadeAnalysis' 2>/dev/null || echo "0")
        BUNDLE_MATCH="${BUNDLE_MATCH//[[:space:]]/}"

        if [[ "${BUNDLE_MATCH}" =~ ^[0-9]+$ ]] && [[ "${BUNDLE_MATCH}" -ge 1 ]]; then
            pass "Test C9: 'Cascade Analysis' tab string found in JS bundle (${BUNDLE_MATCH} match(es))"
        else
            fail "Test C9: 'Cascade Analysis' tab string not found in JS bundle ${JS_PATH}"
        fi
    fi
fi

# ==============================================================================
# Summary
# ==============================================================================
echo ""
echo "============================================================"
echo "Results: ${PASS_COUNT} PASS  ${FAIL_COUNT} FAIL  ${SKIP_COUNT} SKIP"
echo "============================================================"
echo ""
echo "Expected BEFORE P3: FAIL on A1, A2, B4, B5, C8 — C8b already PASS (obj shape present)"
echo "Expected AFTER  P3: all tests PASS (SKIP → PASS if SERVICE_URL set)"
echo ""

if [[ "${FAIL_COUNT}" -gt 0 ]]; then
    exit 1
fi
exit 0
