#!/usr/bin/env bash
# ==============================================================================
# Outage Streaming — E2E Acceptance Tests (TDD red phase)
# ==============================================================================
# Tests FAIL before P3 implementation. Run again after P3 to confirm all PASS.
#
# Prerequisites (for non-skipped tests):
#   - PostgreSQL .pgpass entry for 73ln3c2u3valnms7n6zpq376ji host
#   - psql available in PATH
#   - SERVICE_URL env var set for live-service tests (4-6)
#   - Simulator file present for test 7
#
# Usage:
#   ./tests/test_outage_streaming.sh
#   SERVICE_URL=http://localhost:8080 ./tests/test_outage_streaming.sh
# ==============================================================================

set -uo pipefail
# NOTE: -e intentionally omitted — individual test failures must not abort suite

# ── ANSI colours ────────────────────────────────────────────────────────────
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

# ── PostgreSQL connection details ────────────────────────────────────────────
PG_HOST="73ln3c2u3valnms7n6zpq376ji.sfsenorthamerica-abannerjee-aws1.us-east-1.aws.postgres.snowflake.app"
PG_PORT=5432
PG_DB=postgres
PG_USER=snowflake_admin
PG_PASS=$(grep "73ln3c2u3valnms7n6zpq376ji" ~/.pgpass 2>/dev/null | head -1 | cut -d: -f5 || echo "")
PSQL_DSN="host=${PG_HOST} port=${PG_PORT} dbname=${PG_DB} user=${PG_USER} sslmode=require"

psql_run() {
    PGPASSWORD="${PG_PASS}" psql "${PSQL_DSN}" -t -A -c "$1" 2>/dev/null
    return $?
}

# ── Preflight ────────────────────────────────────────────────────────────────
if ! command -v psql &>/dev/null; then
    echo "ERROR: psql not found in PATH — cannot run PG tests" >&2
    exit 1
fi

if [[ -z "${PG_PASS:-}" ]]; then
    echo "ERROR: No .pgpass entry for ${PG_HOST}" >&2
    exit 1
fi

# ── Test 1: PG schema — public.outages columns ──────────────────────────────
echo ""
echo "=== Test 1: PG schema — public.outages has required columns ==="

REQUIRED_COLS=(
    outage_id circuit_id substation_id start_time predicted_resolution_time
    actual_resolution_time status customers_affected cause severity
    lat lon created_at updated_at
)

COLS_PRESENT=$(psql_run "
    SELECT column_name
    FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name   = 'outages'
    ORDER BY column_name;
" 2>/dev/null || echo "")

if [[ -z "${COLS_PRESENT}" ]]; then
    fail "Test 1: public.outages does not exist or has no columns"
else
    MISSING=()
    for col in "${REQUIRED_COLS[@]}"; do
        if ! echo "${COLS_PRESENT}" | grep -qx "${col}"; then
            MISSING+=("${col}")
        fi
    done
    if [[ ${#MISSING[@]} -eq 0 ]]; then
        pass "Test 1: public.outages exists with all required columns"
    else
        fail "Test 1: public.outages missing columns: ${MISSING[*]}"
    fi
fi

# ── Test 2: PG trigger on public.outages ────────────────────────────────────
echo ""
echo "=== Test 2: PG trigger — NOTIFY trigger exists on public.outages ==="

TRIGGER_COUNT=$(psql_run "
    SELECT COUNT(*)
    FROM pg_trigger
    WHERE tgrelid = 'public.outages'::regclass;
" 2>/dev/null || echo "0")

TRIGGER_COUNT="${TRIGGER_COUNT//[[:space:]]/}"

if [[ "${TRIGGER_COUNT}" =~ ^[0-9]+$ ]] && [[ "${TRIGGER_COUNT}" -ge 1 ]]; then
    TRIGGER_NAMES=$(psql_run "
        SELECT tgname
        FROM pg_trigger
        WHERE tgrelid = 'public.outages'::regclass;
    " 2>/dev/null || echo "")
    pass "Test 2: Found ${TRIGGER_COUNT} trigger(s) on public.outages: ${TRIGGER_NAMES}"
else
    fail "Test 2: No triggers found on public.outages (NOTIFY trigger not installed)"
fi

# ── Test 3: NOTIFY/LISTEN end-to-end ────────────────────────────────────────
echo ""
echo "=== Test 3: NOTIFY/LISTEN E2E — insert fires outages_chan notification ==="

# psql buffers async notifications until after the current query completes,
# so we use the Python asyncpg test script which handles notifications properly.
T3_SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/test_listen_notify.py"

if [[ ! -f "${T3_SCRIPT}" ]]; then
    # Fallback: minimal inline asyncpg test
    T3_OUT=$(python3 - <<'PYEOF' 2>&1
import asyncio, asyncpg, re, sys, pathlib

pgpass = pathlib.Path.home() / ".pgpass"
password = ""
for line in pgpass.read_text().splitlines():
    if "73ln3c2u3valnms7n6zpq376ji" in line:
        password = line.split(":")[4]
        break

async def run():
    host = "73ln3c2u3valnms7n6zpq376ji.sfsenorthamerica-abannerjee-aws1.us-east-1.aws.postgres.snowflake.app"
    conn = await asyncpg.connect(host=host, database="postgres", user="snowflake_admin",
                                  password=password, ssl="require")
    got = []
    await conn.add_listener("outages_chan", lambda *a: got.append(a))
    conn2 = await asyncpg.connect(host=host, database="postgres", user="snowflake_admin",
                                   password=password, ssl="require")
    await conn2.execute("INSERT INTO public.outages (status,cause,severity,customers_affected,lat,lon,scenario) VALUES ('ACTIVE','EQUIPMENT_FAILURE','MEDIUM',1,29.76,-95.37,'t3_inline')")
    await conn2.close()
    await asyncio.sleep(3)
    await conn.execute("DELETE FROM public.outages WHERE scenario='t3_inline'")
    await conn.close()
    print("NOTIFY_OK" if got else "NOTIFY_MISS")

asyncio.run(run())
PYEOF
)
    if echo "${T3_OUT}" | grep -q "NOTIFY_OK"; then
        pass "Test 3: NOTIFY received on outages_chan (inline asyncpg test)"
    else
        fail "Test 3: NOTIFY not received. Output: ${T3_OUT}"
    fi
else
    T3_OUT=$(python3 "${T3_SCRIPT}" 2>&1)
    T3_EXIT=$?
    if [[ ${T3_EXIT} -eq 0 ]] && echo "${T3_OUT}" | grep -q "PASS"; then
        pass "Test 3: NOTIFY received on outages_chan (test_listen_notify.py PASS)"
    else
        fail "Test 3: test_listen_notify.py failed. Output: ${T3_OUT}"
    fi
fi

# ── Test 4: Backend SSE endpoint ────────────────────────────────────────────
echo ""
echo "=== Test 4: Backend SSE — /api/outages/stream returns 200 ==="

if [[ -z "${SERVICE_URL:-}" ]]; then
    skip "Test 4" "SERVICE_URL not set"
else
    # Build auth header if PAT is available (SPCS requires PAT for external URLs)
    CURL_AUTH_ARGS=()
    _PAT="${PAT:-$(cat ~/.snowflake/pat.txt 2>/dev/null | head -1 | tr -d '\n')}"
    if [[ -n "${_PAT:-}" ]]; then
        CURL_AUTH_ARGS=(-H "Authorization: Snowflake Token=\"${_PAT}\"")
    fi

    HTTP_STATUS=$(curl -s -o /dev/null -w "%{http_code}" \
        --max-time 10 \
        -H "Accept: text/event-stream" \
        "${CURL_AUTH_ARGS[@]}" \
        "${SERVICE_URL}/api/outages/stream" 2>/dev/null || true)
    HTTP_STATUS="${HTTP_STATUS//[[:space:]]/}"  # strip whitespace/newlines
    [[ -z "${HTTP_STATUS}" ]] && HTTP_STATUS="000"

    if [[ "${HTTP_STATUS}" == "200" ]]; then
        FIRST_CHUNK=$(curl -s --max-time 20 \
            -H "Accept: text/event-stream" \
            "${CURL_AUTH_ARGS[@]}" \
            "${SERVICE_URL}/api/outages/stream" 2>/dev/null | head -c 200 || echo "")
        if [[ -n "${FIRST_CHUNK}" ]]; then
            pass "Test 4: /api/outages/stream → 200, stream chunk received (${FIRST_CHUNK:0:40})"
        else
            pass "Test 4: /api/outages/stream → 200 (stream open, keepalive mode)"
        fi
    else
        fail "Test 4: /api/outages/stream returned HTTP ${HTTP_STATUS} (expected 200)"
    fi
fi

# ── Test 5: Polling endpoint ─────────────────────────────────────────────────
echo ""
echo "=== Test 5: Polling — /api/outages/open returns JSON array ==="

if [[ -z "${SERVICE_URL:-}" ]]; then
    skip "Test 5" "SERVICE_URL not set"
else
    OPEN_BODY=$(curl -s --max-time 5 "${SERVICE_URL}/api/outages/open" 2>/dev/null || echo "")
    if [[ -z "${OPEN_BODY}" ]]; then
        fail "Test 5: /api/outages/open returned empty response"
    else
        ARRAY_LEN=$(python3 -c "
import json, sys
try:
    data = json.loads(sys.stdin.read())
    print(len(data))
except Exception as e:
    print('err:', e)
" <<< "${OPEN_BODY}" 2>/dev/null || echo "err")
        if [[ "${ARRAY_LEN}" =~ ^[0-9]+$ ]]; then
            pass "Test 5: /api/outages/open returned valid JSON array with ${ARRAY_LEN} item(s)"
        else
            fail "Test 5: /api/outages/open response is not a JSON array. Body: ${OPEN_BODY:0:100}"
        fi
    fi
fi

# ── Test 6: Frontend component bundled ──────────────────────────────────────
echo ""
echo "=== Test 6: Frontend — OutageLive component bundled in served HTML ==="

if [[ -z "${SERVICE_URL:-}" ]]; then
    skip "Test 6" "SERVICE_URL not set"
else
    # React SPA: the component name is in the minified JS bundle, not the HTML.
    # Fetch index.html, extract the main JS asset src, then search the bundle.
    _PAT="${PAT:-$(cat ~/.snowflake/pat.txt 2>/dev/null | head -1 | tr -d '\n')}"
    CURL_AUTH_T6=()
    [[ -n "${_PAT:-}" ]] && CURL_AUTH_T6=(-H "Authorization: Snowflake Token=\"${_PAT}\"")

    INDEX_HTML=$(curl -s --max-time 10 "${CURL_AUTH_T6[@]}" "${SERVICE_URL}/" 2>/dev/null)
    JS_PATH=$(echo "${INDEX_HTML}" | grep -o 'src="/assets/index[^"]*\.js"' | head -1 | sed 's/src="\(.*\)"/\1/')

    if [[ -z "${JS_PATH}" ]]; then
        fail "Test 6: Could not extract main JS bundle path from index.html"
    else
        BUNDLE_MATCH=$(curl -s --max-time 20 "${CURL_AUTH_T6[@]}" "${SERVICE_URL}${JS_PATH}" 2>/dev/null \
            | grep -c "liveOutages\|outage-markers\|OutageLive" 2>/dev/null || echo "0")
        BUNDLE_MATCH="${BUNDLE_MATCH//[[:space:]]/}"
        if [[ "${BUNDLE_MATCH}" =~ ^[0-9]+$ ]] && [[ "${BUNDLE_MATCH}" -ge 1 ]]; then
            pass "Test 6: Outage live layer strings found in JS bundle (${BUNDLE_MATCH} match(es))"
        else
            fail "Test 6: Outage live layer strings not found in JS bundle ${JS_PATH}"
        fi
    fi
fi

# ── Test 7: Simulator dry-run ────────────────────────────────────────────────
echo ""
echo "=== Test 7: Simulator — dry-run exits 0 and prints 'would insert' ==="

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SIMULATOR="${REPO_ROOT}/flux_ops_center_spcs/scripts/outage_simulator/outage_simulator.py"

if [[ ! -f "${SIMULATOR}" ]]; then
    skip "Test 7" "Simulator not yet written at ${SIMULATOR}"
else
    SIM_OUTPUT=$(python3 "${SIMULATOR}" --dry-run --scenario isolated --rate 1 --duration 1 2>&1 || echo "__EXIT_NONZERO__")
    if echo "${SIM_OUTPUT}" | grep -q "__EXIT_NONZERO__"; then
        fail "Test 7: Simulator exited non-zero. Output: ${SIM_OUTPUT:0:200}"
    elif echo "${SIM_OUTPUT}" | grep -qi "would insert"; then
        pass "Test 7: Simulator --dry-run exited 0 and printed 'would insert' lines"
    else
        fail "Test 7: Simulator exited 0 but did not print 'would insert'. Output: ${SIM_OUTPUT:0:200}"
    fi
fi

# ── Summary ──────────────────────────────────────────────────────────────────
echo ""
echo "============================================================"
echo "Results: ${PASS_COUNT} PASS  ${FAIL_COUNT} FAIL  ${SKIP_COUNT} SKIP"
echo "============================================================"

if [[ "${FAIL_COUNT}" -gt 0 ]]; then
    exit 1
fi
exit 0
