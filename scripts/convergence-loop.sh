#!/usr/bin/env bash
# =============================================================================
# Flux Operations Center - Convergence Loop Deployment
# =============================================================================
# An iterative test-fix-retry pattern that runs the deployment end-to-end,
# captures failures, diagnoses issues, applies fixes, and retries until
# success or max iterations.
#
# Usage:
#   ./scripts/convergence-loop.sh --connection <name> [options]
#
# Options:
#   --connection <name>       Snowflake CLI connection name (required)
#   --max-iterations <n>      Maximum retry attempts (default: 5)
#   --agentic                 Enable agentic testing loop (Explorer→Execution→Analysis→Optimization)
#   --agentic-iterations <n>  Max agentic loop iterations (default: 3)
#   --dry-run                 Show what would be done without executing
#   --resume                  Resume from last successful step
#   --verbose                 Enable verbose output
#   --help                    Show this help message
#
# Agentic Mode (arXiv:2601.02454 Pattern):
#   When --agentic is enabled, after deployment the script runs a multi-agent
#   testing loop that:
#   1. Explorer Agent   - Discovers gaps and what needs testing
#   2. Execution Agent  - Runs discovered tests
#   3. Analysis Agent   - Diagnoses failures and root causes
#   4. Optimization Agent - Applies fixes and validates
#   This continues until convergence or max iterations.
#
# Exit codes:
#   0 - Deployment converged successfully
#   1 - Failed after max iterations
#   2 - Unrecoverable error
#   3 - User abort
# =============================================================================

set -o pipefail

# =============================================================================
# CONFIGURATION
# =============================================================================
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
LOGS_DIR="${PROJECT_ROOT}/logs"
STATE_FILE="${LOGS_DIR}/.convergence_state"
TIMESTAMP=$(date +%Y%m%d_%H%M%S)

# Defaults
MAX_ITERATIONS=5
DRY_RUN=false
RESUME=false
VERBOSE=false
AGENTIC_MODE=false
AGENTIC_ITERATIONS=3
SNOWFLAKE_CONNECTION=""

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
MAGENTA='\033[0;35m'
BOLD='\033[1m'
DIM='\033[2m'
NC='\033[0m'

# =============================================================================
# ERROR PATTERNS AND AUTO-FIXES
# =============================================================================
# Each pattern has: regex, root_cause, auto_fix_function

declare -a ERROR_PATTERNS
declare -a ERROR_CAUSES
declare -a ERROR_FIXES

# Pattern 1: Invalid reference format (empty env vars)
ERROR_PATTERNS+=("invalid reference format")
ERROR_CAUSES+=("Empty environment variables in --all mode")
ERROR_FIXES+=("fix_empty_env_vars")

# Pattern 2: Authorization Failure on push
ERROR_PATTERNS+=("Authorization Failure|UNAUTHORIZED|denied: access forbidden")
ERROR_CAUSES+=("Missing WRITE privilege on image repository")
ERROR_FIXES+=("fix_registry_permissions")

# Pattern 3: Underscore in registry URL
ERROR_PATTERNS+=("invalid argument.*_.*for.*image")
ERROR_CAUSES+=("Account name contains underscore (normalization issue)")
ERROR_FIXES+=("fix_registry_url")

# Pattern 4: COPY dist/ not found
ERROR_PATTERNS+=("COPY.*dist.*not found|failed to compute cache key.*dist")
ERROR_CAUSES+=("Frontend not built before Docker build")
ERROR_FIXES+=("fix_missing_dist")

# Pattern 5: Compute pool not ACTIVE
ERROR_PATTERNS+=("Compute pool.*not.*ACTIVE|STARTING|IDLE")
ERROR_CAUSES+=("Compute pool is still starting up")
ERROR_FIXES+=("fix_compute_pool_wait")

# Pattern 6: Service status FAILED
ERROR_PATTERNS+=("Service.*status.*FAILED|SYSTEM\\\$GET_SERVICE_STATUS.*FAILED")
ERROR_CAUSES+=("SPCS service failed to start")
ERROR_FIXES+=("fix_service_failed")

# Pattern 7: Connection refused / health check failed
ERROR_PATTERNS+=("Connection refused|ECONNREFUSED|health.*check.*failed")
ERROR_CAUSES+=("Service not ready for connections")
ERROR_FIXES+=("fix_health_check_timeout")

# Pattern 8: Object does not exist
ERROR_PATTERNS+=("Object.*does not exist|SQL compilation error.*does not exist")
ERROR_CAUSES+=("Missing database objects (schema, table, etc)")
ERROR_FIXES+=("fix_missing_objects")

# Pattern 9: Postgres instance issues
ERROR_PATTERNS+=("Postgres.*SUSPENDED|Postgres.*not found|cannot connect to postgres")
ERROR_CAUSES+=("Postgres instance not running")
ERROR_FIXES+=("fix_postgres_instance")

# Pattern 10: Image not found in registry
ERROR_PATTERNS+=("manifest unknown|image.*not found|repository does not exist")
ERROR_CAUSES+=("Docker image not pushed to registry")
ERROR_FIXES+=("fix_missing_image")

# Pattern 11: Cannot access database
ERROR_PATTERNS+=("Cannot access database|Database.*does not exist|USE DATABASE.*failed")
ERROR_CAUSES+=("Database access issue - may need to create or grant access")
ERROR_FIXES+=("fix_database_access")

# =============================================================================
# HELPER FUNCTIONS
# =============================================================================

print_banner() {
    echo ""
    echo -e "${CYAN}╔═══════════════════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${CYAN}║${NC}${BOLD}              FLUX OPS CENTER - CONVERGENCE LOOP DEPLOYMENT              ${NC}${CYAN}║${NC}"
    echo -e "${CYAN}║${NC}${DIM}         Iterative test-fix-retry until deployment succeeds              ${NC}${CYAN}║${NC}"
    echo -e "${CYAN}╚═══════════════════════════════════════════════════════════════════════════╝${NC}"
    echo ""
}

log() {
    local level=$1
    shift
    local msg="$*"
    local timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    
    case $level in
        INFO)    echo -e "  ${BLUE}ℹ${NC}  $msg" ;;
        SUCCESS) echo -e "  ${GREEN}✓${NC} $msg" ;;
        WARN)    echo -e "  ${YELLOW}⚠${NC}  $msg" ;;
        ERROR)   echo -e "  ${RED}✗${NC} $msg" ;;
        STEP)    echo -e "  ${GREEN}➜${NC} $msg" ;;
        DEBUG)   [ "$VERBOSE" = true ] && echo -e "  ${DIM}$msg${NC}" ;;
    esac
    
    # Also write to log file
    echo "[$timestamp] [$level] $msg" >> "${LOGS_DIR}/convergence_${TIMESTAMP}.log"
}

print_header() {
    local title=$1
    echo ""
    echo -e "${BLUE}┌─────────────────────────────────────────────────────────────────────────────┐${NC}"
    echo -e "${BLUE}│${NC} ${BOLD}$title${NC}"
    echo -e "${BLUE}└─────────────────────────────────────────────────────────────────────────────┘${NC}"
}

print_iteration_header() {
    local iter=$1
    local max=$2
    echo ""
    echo -e "${MAGENTA}═══════════════════════════════════════════════════════════════════════════════${NC}"
    echo -e "${MAGENTA}  ITERATION $iter of $max${NC}"
    echo -e "${MAGENTA}═══════════════════════════════════════════════════════════════════════════════${NC}"
}

show_help() {
    head -35 "$0" | tail -30 | sed 's/^# //' | sed 's/^#//'
    exit 0
}

# =============================================================================
# STATE MANAGEMENT
# =============================================================================

save_state() {
    local step=$1
    local status=$2
    echo "${step}=${status}" >> "$STATE_FILE"
    log DEBUG "State saved: $step=$status"
}

load_state() {
    if [ -f "$STATE_FILE" ]; then
        source "$STATE_FILE"
        log INFO "Loaded state from previous run"
        return 0
    fi
    return 1
}

clear_state() {
    rm -f "$STATE_FILE"
    log DEBUG "Cleared state file"
}

get_step_status() {
    local step=$1
    if [ -f "$STATE_FILE" ]; then
        grep "^${step}=" "$STATE_FILE" 2>/dev/null | cut -d= -f2
    fi
}

# =============================================================================
# DIAGNOSTIC FUNCTIONS
# =============================================================================

diagnose_registry_error() {
    print_header "Diagnosing Registry Error"
    
    log STEP "Checking registry URL format..."
    local registry_url=$(snow spcs image-registry url -c "$SNOWFLAKE_CONNECTION" 2>/dev/null)
    log INFO "Registry URL: $registry_url"
    
    if [[ "$registry_url" == *"_"* ]]; then
        log WARN "Registry URL contains underscore - may need normalization"
    fi
    
    log STEP "Checking repository privileges..."
    local repo_grants=$(snow sql -c "$SNOWFLAKE_CONNECTION" -q \
        "SHOW GRANTS ON IMAGE REPOSITORY ${SNOWFLAKE_DATABASE:-FLUX_DB}.${SNOWFLAKE_SCHEMA:-APPLICATIONS}.FLUX_OPS_CENTER_REPO" 2>&1)
    
    if echo "$repo_grants" | grep -q "WRITE"; then
        log SUCCESS "WRITE privilege exists on repository"
    else
        log WARN "WRITE privilege may be missing"
        echo "$repo_grants" | head -10
    fi
}

diagnose_service_error() {
    print_header "Diagnosing Service Error"
    
    local db="${SNOWFLAKE_DATABASE:-FLUX_DB}"
    local schema="${SNOWFLAKE_SCHEMA:-APPLICATIONS}"
    local service="${SERVICE_NAME:-FLUX_OPS_CENTER_SERVICE}"
    
    log STEP "Getting service status..."
    local status=$(snow sql -c "$SNOWFLAKE_CONNECTION" -q \
        "SELECT SYSTEM\$GET_SERVICE_STATUS('${db}.${schema}.${service}')" 2>&1)
    log INFO "Service Status: $status"
    
    log STEP "Fetching service logs..."
    local logs=$(snow sql -c "$SNOWFLAKE_CONNECTION" -q \
        "CALL SYSTEM\$GET_SERVICE_LOGS('${db}.${schema}.${service}', 0, 'flux-ops-container', 100)" 2>&1 | tail -50)
    
    echo "$logs" > "${LOGS_DIR}/service_logs_${TIMESTAMP}.txt"
    log INFO "Service logs saved to: logs/service_logs_${TIMESTAMP}.txt"
    
    # Check for common issues in logs
    if echo "$logs" | grep -qi "ModuleNotFoundError"; then
        log WARN "Missing Python module detected"
    fi
    if echo "$logs" | grep -qi "Permission denied"; then
        log WARN "Permission issue detected"
    fi
    if echo "$logs" | grep -qi "Connection refused"; then
        log WARN "Connection issue detected"
    fi
}

diagnose_postgres_error() {
    print_header "Diagnosing Postgres Error"
    
    local instance="${POSTGRES_INSTANCE:-FLUX_OPS_POSTGRES}"
    
    log STEP "Checking Postgres instance status..."
    local pg_status=$(snow sql -c "$SNOWFLAKE_CONNECTION" -q \
        "SHOW POSTGRES INSTANCES LIKE '${instance}'" 2>&1)
    
    if echo "$pg_status" | grep -q "RUNNING"; then
        log SUCCESS "Postgres instance is RUNNING"
    elif echo "$pg_status" | grep -q "SUSPENDED"; then
        log WARN "Postgres instance is SUSPENDED"
    elif echo "$pg_status" | grep -q "STARTING"; then
        log INFO "Postgres instance is STARTING"
    else
        log ERROR "Postgres instance not found or in unknown state"
    fi
    
    echo "$pg_status"
}

diagnose_build_error() {
    print_header "Diagnosing Build Error"
    
    log STEP "Checking dist/ directory..."
    if [ -d "${PROJECT_ROOT}/dist" ]; then
        local file_count=$(find "${PROJECT_ROOT}/dist" -type f | wc -l)
        log INFO "dist/ exists with $file_count files"
        
        if [ -f "${PROJECT_ROOT}/dist/index.html" ]; then
            log SUCCESS "index.html exists"
        else
            log WARN "index.html missing"
        fi
    else
        log ERROR "dist/ directory does not exist"
    fi
    
    log STEP "Checking node_modules..."
    if [ -d "${PROJECT_ROOT}/node_modules" ]; then
        log SUCCESS "node_modules/ exists"
    else
        log WARN "node_modules/ missing - run npm ci"
    fi
    
    log STEP "Checking package.json..."
    if [ -f "${PROJECT_ROOT}/package.json" ]; then
        log SUCCESS "package.json exists"
    else
        log ERROR "package.json missing"
    fi
}

# =============================================================================
# AUTO-FIX FUNCTIONS
# =============================================================================

fix_empty_env_vars() {
    log STEP "Fixing empty environment variables..."
    
    # Get values from snow connection (account/user are under 'parameters')
    local account=$(snow connection list --format json 2>/dev/null | \
        python3 -c "import sys,json; conns=json.load(sys.stdin); c=next((x for x in conns if x['connection_name']=='$SNOWFLAKE_CONNECTION'), {}); print(c.get('parameters',{}).get('account',''))" 2>/dev/null)
    local user=$(snow connection list --format json 2>/dev/null | \
        python3 -c "import sys,json; conns=json.load(sys.stdin); c=next((x for x in conns if x['connection_name']=='$SNOWFLAKE_CONNECTION'), {}); print(c.get('parameters',{}).get('user',''))" 2>/dev/null)
    
    if [ -n "$account" ]; then
        export SNOWFLAKE_ACCOUNT="$account"
        log SUCCESS "Set SNOWFLAKE_ACCOUNT=$account"
    fi
    
    if [ -n "$user" ]; then
        export SNOWFLAKE_USER="$user"
        log SUCCESS "Set SNOWFLAKE_USER=$user"
    fi
    
    # Ensure compute pool is set - discover ANY active pool or default
    if [ -z "$COMPUTE_POOL" ]; then
        log INFO "COMPUTE_POOL not set, discovering existing pools..."
        local pool=$(snow sql -c "$SNOWFLAKE_CONNECTION" -q "SHOW COMPUTE POOLS" --format json 2>/dev/null | \
            python3 -c "import sys,json; pools=json.load(sys.stdin); active=[p['name'] for p in pools if p['state'] in ('ACTIVE','IDLE')]; print(active[0] if active else '')" 2>/dev/null)
        if [ -n "$pool" ]; then
            export COMPUTE_POOL="$pool"
            log SUCCESS "Discovered compute pool: $pool"
        else
            export COMPUTE_POOL="FLUX_OPS_COMPUTE_POOL"
            log INFO "No active pool found, will create: $COMPUTE_POOL"
        fi
    fi
    
    return 0
}

fix_registry_permissions() {
    log STEP "Fixing registry permissions..."
    
    local db="${SNOWFLAKE_DATABASE:-FLUX_DB}"
    local schema="${SNOWFLAKE_SCHEMA:-APPLICATIONS}"
    local repo="FLUX_OPS_CENTER_REPO"
    local role="${SNOWFLAKE_ROLE:-SYSADMIN}"
    
    # Grant WRITE privilege
    snow sql -c "$SNOWFLAKE_CONNECTION" -q \
        "GRANT WRITE ON IMAGE REPOSITORY ${db}.${schema}.${repo} TO ROLE ${role}" 2>&1
    
    if [ $? -eq 0 ]; then
        log SUCCESS "Granted WRITE on image repository"
        return 0
    else
        log ERROR "Failed to grant WRITE privilege"
        return 1
    fi
}

fix_registry_url() {
    log STEP "Fixing registry URL (normalizing account name)..."
    
    # Get the correct URL from snow CLI
    local registry_url=$(snow spcs image-registry url -c "$SNOWFLAKE_CONNECTION" 2>/dev/null)
    
    if [ -n "$registry_url" ]; then
        export REGISTRY_URL="$registry_url"
        log SUCCESS "Using normalized registry URL: $registry_url"
        return 0
    else
        log ERROR "Could not get registry URL"
        return 1
    fi
}

fix_missing_dist() {
    log STEP "Fixing missing dist/ directory..."
    
    cd "$PROJECT_ROOT"
    
    # Install dependencies if needed
    if [ ! -d "node_modules" ]; then
        log INFO "Installing npm dependencies..."
        npm ci 2>&1 | tail -5
    fi
    
    # Build frontend
    log INFO "Building frontend..."
    npm run build 2>&1 | tail -10
    
    if [ -d "dist" ] && [ -f "dist/index.html" ]; then
        log SUCCESS "Frontend built successfully"
        return 0
    else
        log ERROR "Frontend build failed"
        return 1
    fi
}

fix_compute_pool_wait() {
    log STEP "Waiting for compute pool to become ACTIVE..."
    
    local pool="${COMPUTE_POOL:-FLUX_COMPUTE_POOL}"
    local max_wait=300  # 5 minutes
    local elapsed=0
    local interval=15
    
    while [ $elapsed -lt $max_wait ]; do
        local status=$(snow sql -c "$SNOWFLAKE_CONNECTION" -q \
            "SHOW COMPUTE POOLS LIKE '${pool}'" 2>/dev/null | grep -oE "ACTIVE|IDLE|STARTING" | head -1)
        
        if [ "$status" = "ACTIVE" ] || [ "$status" = "IDLE" ]; then
            log SUCCESS "Compute pool is now $status"
            return 0
        fi
        
        log INFO "Compute pool status: $status (waited ${elapsed}s, max ${max_wait}s)"
        sleep $interval
        elapsed=$((elapsed + interval))
    done
    
    log ERROR "Compute pool did not become ACTIVE within ${max_wait}s"
    return 1
}

fix_service_failed() {
    log STEP "Attempting to fix failed service..."
    
    local db="${SNOWFLAKE_DATABASE:-FLUX_DB}"
    local schema="${SNOWFLAKE_SCHEMA:-APPLICATIONS}"
    local service="${SERVICE_NAME:-FLUX_OPS_CENTER_SERVICE}"
    
    # Get logs first
    diagnose_service_error
    
    # Try dropping and recreating
    log INFO "Dropping failed service..."
    snow sql -c "$SNOWFLAKE_CONNECTION" -q \
        "DROP SERVICE IF EXISTS ${db}.${schema}.${service}" 2>&1
    
    log INFO "Service dropped - will be recreated on next step execution"
    save_state "STEP_8" "pending"
    
    return 0
}

fix_health_check_timeout() {
    log STEP "Extending health check timeout..."
    
    # Just wait longer for service to be ready
    local max_wait=180
    local elapsed=0
    local interval=10
    
    while [ $elapsed -lt $max_wait ]; do
        # Try to hit the health endpoint
        local db="${SNOWFLAKE_DATABASE:-FLUX_DB}"
        local schema="${SNOWFLAKE_SCHEMA:-APPLICATIONS}"
        local service="${SERVICE_NAME:-FLUX_OPS_CENTER_SERVICE}"
        
        local endpoint=$(snow sql -c "$SNOWFLAKE_CONNECTION" -q \
            "SHOW ENDPOINTS IN SERVICE ${db}.${schema}.${service}" 2>/dev/null | \
            grep -o "https://[^[:space:]]*" | head -1)
        
        if [ -n "$endpoint" ]; then
            log INFO "Checking endpoint: $endpoint"
            if curl -sf "${endpoint}/api/health" -o /dev/null 2>/dev/null; then
                log SUCCESS "Health check passed"
                return 0
            fi
        fi
        
        log INFO "Waiting for service... (${elapsed}s/${max_wait}s)"
        sleep $interval
        elapsed=$((elapsed + interval))
    done
    
    log WARN "Health check still failing after extended wait"
    return 1
}

fix_missing_objects() {
    log STEP "Creating missing database objects..."
    
    local db="${SNOWFLAKE_DATABASE:-FLUX_DB}"
    
    # Re-run the database initialization
    snow sql -c "$SNOWFLAKE_CONNECTION" -q "CREATE DATABASE IF NOT EXISTS ${db}" 2>&1
    snow sql -c "$SNOWFLAKE_CONNECTION" -q "CREATE SCHEMA IF NOT EXISTS ${db}.APPLICATIONS" 2>&1
    snow sql -c "$SNOWFLAKE_CONNECTION" -q "CREATE SCHEMA IF NOT EXISTS ${db}.PRODUCTION" 2>&1
    
    log SUCCESS "Database objects created"
    save_state "STEP_2" "pending"
    
    return 0
}

fix_postgres_instance() {
    log STEP "Fixing Postgres instance..."
    
    local instance="${POSTGRES_INSTANCE:-FLUX_OPS_POSTGRES}"
    
    # Check if suspended and resume
    local status=$(snow sql -c "$SNOWFLAKE_CONNECTION" -q \
        "SHOW POSTGRES INSTANCES LIKE '${instance}'" 2>/dev/null | \
        grep -oE "RUNNING|SUSPENDED|STARTING" | head -1)
    
    if [ "$status" = "SUSPENDED" ]; then
        log INFO "Resuming suspended Postgres instance..."
        snow sql -c "$SNOWFLAKE_CONNECTION" -q \
            "ALTER POSTGRES INSTANCE ${instance} RESUME" 2>&1
        
        # Wait for it to start
        sleep 30
    fi
    
    return 0
}

fix_missing_image() {
    log STEP "Docker image missing - marking build steps for re-run..."
    
    save_state "STEP_5" "pending"
    save_state "STEP_6" "pending"
    save_state "STEP_7" "pending"
    
    log INFO "Build and push steps will be re-executed"
    return 0
}

fix_database_access() {
    log STEP "Fixing database access issue..."
    
    local db="${SNOWFLAKE_DATABASE:-FLUX_DB}"
    local role="${SNOWFLAKE_ROLE:-SYSADMIN}"
    
    # Try to create the database if it doesn't exist
    log INFO "Attempting to create database ${db}..."
    snow sql -c "$SNOWFLAKE_CONNECTION" -q "CREATE DATABASE IF NOT EXISTS ${db}" 2>&1
    
    # Grant usage to current role
    log INFO "Granting usage on database to role ${role}..."
    snow sql -c "$SNOWFLAKE_CONNECTION" -q "GRANT USAGE ON DATABASE ${db} TO ROLE ${role}" 2>&1
    snow sql -c "$SNOWFLAKE_CONNECTION" -q "GRANT ALL ON DATABASE ${db} TO ROLE ${role}" 2>&1
    
    # Use the database to verify access
    if snow sql -c "$SNOWFLAKE_CONNECTION" -q "USE DATABASE ${db}" &>/dev/null; then
        log SUCCESS "Database access verified"
        return 0
    else
        log WARN "Could not fix database access - may need elevated privileges"
        return 1
    fi
}

# =============================================================================
# CORTEX AGENT INTEGRATION
# =============================================================================

invoke_cortex_agent() {
    local error_output="$1"
    local log_file="$2"
    
    log STEP "Invoking Cortex agent to analyze and fix unknown error..."
    
    # Prepare the prompt for Cortex
    local prompt="You are analyzing a Snowflake SPCS deployment failure. Here is the error output:

\`\`\`
$(echo "$error_output" | tail -50)
\`\`\`

The deployment is for flux_ops_center_spcs using connection: ${SNOWFLAKE_CONNECTION}
Database: ${SNOWFLAKE_DATABASE:-FLUX_DB}
Compute Pool: ${COMPUTE_POOL}

Please:
1. Identify the root cause of this error
2. Provide a single SQL or shell command that can fix it
3. Reply with ONLY the fix command, nothing else. If it's SQL, prefix with 'SQL:'. If it's shell, prefix with 'SHELL:'

Example responses:
SQL: GRANT USAGE ON DATABASE FLUX_DB TO ROLE SYSADMIN
SHELL: snow sql -c se_demo -q \"ALTER WAREHOUSE FLUX_WH RESUME\""

    # Call Cortex agent in print mode
    local agent_response=$(cortex -p "$prompt" -c "$SNOWFLAKE_CONNECTION" 2>/dev/null | head -10)
    
    if [ -z "$agent_response" ]; then
        log WARN "Cortex agent did not provide a fix"
        return 1
    fi
    
    log INFO "Cortex agent suggested: $agent_response"
    
    # Parse and execute the fix
    if [[ "$agent_response" == SQL:* ]]; then
        local sql_cmd="${agent_response#SQL: }"
        log STEP "Executing SQL fix: $sql_cmd"
        if snow sql -c "$SNOWFLAKE_CONNECTION" -q "$sql_cmd" 2>&1; then
            log SUCCESS "SQL fix applied successfully"
            return 0
        fi
    elif [[ "$agent_response" == SHELL:* ]]; then
        local shell_cmd="${agent_response#SHELL: }"
        log STEP "Executing shell fix: $shell_cmd"
        if eval "$shell_cmd" 2>&1; then
            log SUCCESS "Shell fix applied successfully"
            return 0
        fi
    else
        log WARN "Could not parse agent response format"
    fi
    
    return 1
}

# =============================================================================
# AGENTIC TESTING LOOP (Based on arXiv:2601.02454 Pattern)
# =============================================================================
# Multi-agent architecture for self-healing deployments:
# 1. Explorer Agent   - Discovers what to test, finds gaps
# 2. Execution Agent  - Runs tests and captures failures
# 3. Analysis Agent   - Diagnoses root causes
# 4. Optimization Agent - Applies fixes and validates

# Global state for agentic loop (using regular arrays for compatibility)
declare -a DISCOVERED_GAPS
declare -a TEST_RESULTS
declare -a PENDING_FIXES

invoke_explorer_agent() {
    local deployment_state="$1"
    local iteration="$2"
    
    log STEP "Explorer Agent: Discovering what to test and finding gaps..." >&2
    
    # In dry-run mode, return mock tests
    if [ "$DRY_RUN" = true ]; then
        log INFO "[DRY RUN] Explorer Agent would discover tests" >&2
        echo '[{"test_id": "mock_test", "category": "database", "description": "Mock test", "command": "SQL: SELECT 1"}]'
        return 0
    fi
    
    local prompt="You are an Explorer Agent for a Snowflake SPCS deployment. Your job is to discover GAPS and things that need testing.

Current deployment state:
- Connection: ${SNOWFLAKE_CONNECTION}
- Database: ${SNOWFLAKE_DATABASE:-FLUX_DB}
- Schema: ${SNOWFLAKE_SCHEMA:-APPLICATIONS}
- Compute Pool: ${COMPUTE_POOL}
- Iteration: ${iteration}
- Last output: $(echo "$deployment_state" | tail -30)

Analyze the deployment state and identify:
1. Components that haven't been tested yet
2. Potential failure points that could break
3. Configuration gaps or missing setup
4. Dependencies that might not be satisfied

Reply with a JSON array of tests to run, each with format:
[{\"test_id\": \"unique_id\", \"category\": \"category\", \"description\": \"what to test\", \"command\": \"shell or SQL command\"}]

Categories: database, registry, compute_pool, service, network, permissions, health

Example:
[{\"test_id\": \"db_exists\", \"category\": \"database\", \"description\": \"Check database exists\", \"command\": \"SQL: SELECT 1 FROM INFORMATION_SCHEMA.DATABASES WHERE DATABASE_NAME='FLUX_DB'\"}]

Reply ONLY with the JSON array, no other text."

    local agent_response=$(cortex -p "$prompt" -c "$SNOWFLAKE_CONNECTION" 2>/dev/null | grep -E '^\[.*\]$' | head -1)
    
    if [ -z "$agent_response" ]; then
        # Fallback to default test suite - ordered by dependency
        # NOTE: Only test prerequisites first. Service-specific tests are only run
        # after confirming the service exists (per arXiv:2601.02454 best practices)
        log INFO "Explorer Agent using default test suite (dependency-ordered)..."
        agent_response='[
            {"test_id": "db_access", "category": "database", "description": "Verify database access", "command": "SQL: USE DATABASE ${SNOWFLAKE_DATABASE:-FLUX_DB}"},
            {"test_id": "schema_exists", "category": "database", "description": "Check schema exists", "command": "SQL: USE SCHEMA ${SNOWFLAKE_DATABASE:-FLUX_DB}.${SNOWFLAKE_SCHEMA:-APPLICATIONS}"},
            {"test_id": "compute_pool_status", "category": "compute_pool", "description": "Check compute pool is active", "command": "SQL: SHOW COMPUTE POOLS LIKE '\''${COMPUTE_POOL}'\''"},
            {"test_id": "image_repo_exists", "category": "registry", "description": "Check image repository exists", "command": "SQL: SHOW IMAGE REPOSITORIES IN SCHEMA ${SNOWFLAKE_DATABASE:-FLUX_DB}.${SNOWFLAKE_SCHEMA:-APPLICATIONS}"},
            {"test_id": "docker_login", "category": "registry", "description": "Verify Docker registry authentication", "command": "SHELL: docker info 2>&1 | grep -q Username && echo OK || echo WARN: Not logged into registry"},
            {"test_id": "service_exists", "category": "service", "description": "Check if service exists (may not exist yet)", "command": "SQL: SELECT COUNT(*) FROM INFORMATION_SCHEMA.SERVICES WHERE SERVICE_NAME = '\''FLUX_OPS_CENTER_SERVICE'\'' AND SERVICE_SCHEMA = '\''${SNOWFLAKE_SCHEMA:-APPLICATIONS}'\''"},
            {"test_id": "warehouse_access", "category": "permissions", "description": "Check warehouse is usable", "command": "SQL: SELECT CURRENT_WAREHOUSE()"}
        ]'
    fi
    
    log SUCCESS "Explorer Agent discovered $(echo "$agent_response" | python3 -c "import sys,json; print(len(json.load(sys.stdin)))" 2>/dev/null || echo "?") tests" >&2
    echo "$agent_response"
}

invoke_execution_agent() {
    local tests_json="$1"
    local results_file="${LOGS_DIR}/test_results_${TIMESTAMP}.json"
    
    log STEP "Execution Agent: Running discovered tests..." >&2
    
    # In dry-run mode, return mock results
    if [ "$DRY_RUN" = true ]; then
        log INFO "[DRY RUN] Execution Agent would run tests" >&2
        echo '[{"test_id": "mock_test", "category": "database", "description": "Mock test", "status": "pass", "exit_code": 0, "output": "OK"}]'
        return 0
    fi
    
    local results="[]"
    local pass_count=0
    local fail_count=0
    
    # Parse and execute each test
    local test_count=$(echo "$tests_json" | python3 -c "import sys,json; print(len(json.load(sys.stdin)))" 2>/dev/null || echo "0")
    
    for i in $(seq 0 $((test_count - 1))); do
        local test_id=$(echo "$tests_json" | python3 -c "import sys,json; print(json.load(sys.stdin)[$i].get('test_id','test_$i'))" 2>/dev/null)
        local category=$(echo "$tests_json" | python3 -c "import sys,json; print(json.load(sys.stdin)[$i].get('category','unknown'))" 2>/dev/null)
        local description=$(echo "$tests_json" | python3 -c "import sys,json; print(json.load(sys.stdin)[$i].get('description',''))" 2>/dev/null)
        local command=$(echo "$tests_json" | python3 -c "import sys,json; print(json.load(sys.stdin)[$i].get('command',''))" 2>/dev/null)
        
        log INFO "  Testing: $description"
        
        local output=""
        local status="pass"
        local exit_code=0
        local test_timeout=60  # 60 second timeout per test
        
        # Use gtimeout on macOS, timeout on Linux
        local timeout_cmd="timeout"
        if command -v gtimeout &>/dev/null; then
            timeout_cmd="gtimeout"
        fi
        
        # Execute based on command type (with timeout to prevent hanging)
        if [[ "$command" == SQL:* ]]; then
            local sql_cmd="${command#SQL: }"
            # Substitute variables
            sql_cmd=$(eval echo "$sql_cmd")
            output=$($timeout_cmd $test_timeout snow sql -c "$SNOWFLAKE_CONNECTION" -q "$sql_cmd" 2>&1)
            exit_code=$?
            # Check if timed out (exit code 124)
            if [ $exit_code -eq 124 ]; then
                output="TEST TIMEOUT: Command exceeded ${test_timeout}s limit"
            fi
        elif [[ "$command" == SHELL:* ]]; then
            local shell_cmd="${command#SHELL: }"
            output=$($timeout_cmd $test_timeout bash -c "$shell_cmd" 2>&1)
            exit_code=$?
            if [ $exit_code -eq 124 ]; then
                output="TEST TIMEOUT: Command exceeded ${test_timeout}s limit"
            fi
        else
            # Assume it's a SQL command
            output=$($timeout_cmd $test_timeout snow sql -c "$SNOWFLAKE_CONNECTION" -q "$command" 2>&1)
            exit_code=$?
            if [ $exit_code -eq 124 ]; then
                output="TEST TIMEOUT: Command exceeded ${test_timeout}s limit"
            fi
        fi
        
        if [ $exit_code -ne 0 ] || echo "$output" | grep -qiE "error|failed|does not exist|invalid"; then
            status="fail"
            ((fail_count++))
            log WARN "    FAILED: $(echo "$output" | head -1)" >&2
        else
            ((pass_count++))
            log SUCCESS "    PASSED" >&2
        fi
        
        # Append result - use environment variables to safely pass data to Python
        local escaped_output=$(echo "$output" | head -5 | python3 -c "import sys,json; print(json.dumps(sys.stdin.read()))" 2>/dev/null || echo '""')
        results=$(echo "$results" | \
            TEST_ID="$test_id" \
            CATEGORY="$category" \
            DESCRIPTION="$description" \
            STATUS="$status" \
            EXIT_CODE="$exit_code" \
            OUTPUT="$escaped_output" \
            python3 -c "
import sys, json, os
results = json.load(sys.stdin)
results.append({
    'test_id': os.environ['TEST_ID'],
    'category': os.environ['CATEGORY'],
    'description': os.environ['DESCRIPTION'],
    'status': os.environ['STATUS'],
    'exit_code': int(os.environ['EXIT_CODE']),
    'output': json.loads(os.environ['OUTPUT'])
})
print(json.dumps(results))
" 2>/dev/null || echo "$results")
    done
    
    echo "$results" > "$results_file"
    log INFO "Execution Agent: $pass_count passed, $fail_count failed" >&2
    
    echo "$results"
}

invoke_analysis_agent() {
    local test_results="$1"
    local iteration="$2"
    
    log STEP "Analysis Agent: Diagnosing failures and identifying root causes..." >&2
    
    # Filter only failures
    local failures=$(echo "$test_results" | python3 -c "
import sys, json
results = json.load(sys.stdin)
failures = [r for r in results if r.get('status') == 'fail']
print(json.dumps(failures))
" 2>/dev/null || echo "[]")
    
    local fail_count=$(echo "$failures" | python3 -c "import sys,json; print(len(json.load(sys.stdin)))" 2>/dev/null || echo "0")
    
    if [ "$fail_count" -eq 0 ]; then
        log SUCCESS "Analysis Agent: No failures to diagnose - all tests passed!" >&2
        echo '[]'
        return 0
    fi
    
    log INFO "Analysis Agent: Analyzing $fail_count failures..." >&2
    
    local prompt="You are an Analysis Agent for Snowflake SPCS deployment. Analyze these test failures and diagnose root causes.

Failed Tests:
\`\`\`json
$failures
\`\`\`

Environment:
- Connection: ${SNOWFLAKE_CONNECTION}
- Database: ${SNOWFLAKE_DATABASE:-FLUX_DB}
- Schema: ${SNOWFLAKE_SCHEMA:-APPLICATIONS}
- Compute Pool: ${COMPUTE_POOL}

For each failure, identify:
1. The root cause
2. A specific fix command (SQL or SHELL)
3. Priority (critical, high, medium, low)

Reply with a JSON array of diagnoses:
[{\"test_id\": \"id\", \"root_cause\": \"explanation\", \"fix_type\": \"SQL|SHELL\", \"fix_command\": \"command\", \"priority\": \"critical|high|medium|low\"}]

Reply ONLY with the JSON array."

    local agent_response=$(cortex -p "$prompt" -c "$SNOWFLAKE_CONNECTION" 2>/dev/null | grep -E '^\[.*\]$' | head -1)
    
    if [ -z "$agent_response" ]; then
        log WARN "Analysis Agent could not generate diagnoses, using pattern matching..." >&2
        # Fall back to pattern-based diagnosis
        agent_response=$(echo "$failures" | python3 -c "
import sys, json
failures = json.load(sys.stdin)
diagnoses = []
for f in failures:
    output = f.get('output', '').lower()
    test_id = f.get('test_id', '')
    category = f.get('category', '')
    
    fix = {'test_id': test_id, 'priority': 'high'}
    
    if 'does not exist' in output:
        if 'database' in output or category == 'database':
            fix['root_cause'] = 'Database or schema does not exist'
            fix['fix_type'] = 'SQL'
            fix['fix_command'] = 'CREATE DATABASE IF NOT EXISTS FLUX_DB; CREATE SCHEMA IF NOT EXISTS FLUX_DB.APPLICATIONS;'
        elif 'service' in output or category == 'service':
            fix['root_cause'] = 'Service not deployed'
            fix['fix_type'] = 'SHELL'
            fix['fix_command'] = './scripts/quickstart.sh --all'
        else:
            fix['root_cause'] = 'Object does not exist'
            fix['fix_type'] = 'SQL'
            fix['fix_command'] = 'SELECT 1; -- Manual review needed'
    elif 'permission' in output or 'grant' in output or 'access' in output:
        fix['root_cause'] = 'Missing permissions'
        fix['fix_type'] = 'SQL'
        fix['fix_command'] = f'GRANT ALL ON DATABASE FLUX_DB TO ROLE SYSADMIN;'
    elif 'starting' in output or 'idle' in output:
        fix['root_cause'] = 'Resource not ready'
        fix['fix_type'] = 'SHELL'
        fix['fix_command'] = 'sleep 30'
        fix['priority'] = 'medium'
    else:
        fix['root_cause'] = 'Unknown failure - needs investigation'
        fix['fix_type'] = 'SHELL'
        fix['fix_command'] = 'echo \"Manual review needed for: ' + test_id + '\"'
        fix['priority'] = 'low'
    
    diagnoses.append(fix)
print(json.dumps(diagnoses))
" 2>/dev/null || echo "[]")
    fi
    
    log SUCCESS "Analysis Agent generated $(echo "$agent_response" | python3 -c "import sys,json; print(len(json.load(sys.stdin)))" 2>/dev/null || echo "?") diagnoses" >&2
    echo "$agent_response"
}

invoke_optimization_agent() {
    local diagnoses="$1"
    local iteration="$2"
    
    log STEP "Optimization Agent: Applying fixes and validating..." >&2
    
    local fix_count=$(echo "$diagnoses" | python3 -c "import sys,json; print(len(json.load(sys.stdin)))" 2>/dev/null || echo "0")
    
    if [ "$fix_count" -eq 0 ]; then
        log SUCCESS "Optimization Agent: No fixes needed - deployment converged!" >&2
        return 0
    fi
    
    # Sort by priority: critical > high > medium > low
    local sorted_fixes=$(echo "$diagnoses" | python3 -c "
import sys, json
diagnoses = json.load(sys.stdin)
priority_order = {'critical': 0, 'high': 1, 'medium': 2, 'low': 3}
sorted_d = sorted(diagnoses, key=lambda x: priority_order.get(x.get('priority', 'low'), 4))
print(json.dumps(sorted_d))
" 2>/dev/null || echo "$diagnoses")
    
    local applied=0
    local failed=0
    
    for i in $(seq 0 $((fix_count - 1))); do
        local test_id=$(echo "$sorted_fixes" | python3 -c "import sys,json; print(json.load(sys.stdin)[$i].get('test_id',''))" 2>/dev/null)
        local root_cause=$(echo "$sorted_fixes" | python3 -c "import sys,json; print(json.load(sys.stdin)[$i].get('root_cause',''))" 2>/dev/null)
        local fix_type=$(echo "$sorted_fixes" | python3 -c "import sys,json; print(json.load(sys.stdin)[$i].get('fix_type',''))" 2>/dev/null)
        local fix_command=$(echo "$sorted_fixes" | python3 -c "import sys,json; print(json.load(sys.stdin)[$i].get('fix_command',''))" 2>/dev/null)
        local priority=$(echo "$sorted_fixes" | python3 -c "import sys,json; print(json.load(sys.stdin)[$i].get('priority','medium'))" 2>/dev/null)
        
        log INFO "  [$priority] Fixing $test_id: $root_cause" >&2
        log DEBUG "    Command: $fix_command" >&2
        
        local output=""
        local exit_code=0
        
        if [ "$fix_type" = "SQL" ]; then
            output=$(snow sql -c "$SNOWFLAKE_CONNECTION" -q "$fix_command" 2>&1)
            exit_code=$?
        elif [ "$fix_type" = "SHELL" ]; then
            output=$(eval "$fix_command" 2>&1)
            exit_code=$?
        fi
        
        if [ $exit_code -eq 0 ]; then
            ((applied++))
            log SUCCESS "    Fix applied successfully" >&2
        else
            ((failed++))
            log WARN "    Fix failed: $(echo "$output" | head -1)" >&2
        fi
    done
    
    log INFO "Optimization Agent: $applied fixes applied, $failed failed" >&2
    
    if [ $applied -gt 0 ]; then
        return 0  # Signal to retry
    else
        return 1  # No fixes applied
    fi
}

run_agentic_loop() {
    local max_iterations="${1:-5}"
    local deployment_output="$2"
    
    print_header "AGENTIC TESTING LOOP (arXiv:2601.02454 Pattern)"
    log INFO "Max iterations: $max_iterations"
    log INFO "Pattern: Explorer → Execution → Analysis → Optimization → (repeat until convergence)"
    echo ""
    
    local iteration=1
    local converged=false
    
    while [ $iteration -le $max_iterations ] && [ "$converged" = false ]; do
        echo ""
        echo -e "${CYAN}╔═══════════════════════════════════════════════════════════════════════════╗${NC}"
        echo -e "${CYAN}║${NC}${BOLD}  AGENTIC LOOP - ITERATION $iteration of $max_iterations                                      ${NC}${CYAN}║${NC}"
        echo -e "${CYAN}╚═══════════════════════════════════════════════════════════════════════════╝${NC}"
        echo ""
        
        # Phase 1: Explorer Agent - discover what to test
        local tests_json=$(invoke_explorer_agent "$deployment_output" "$iteration")
        
        # Phase 2: Execution Agent - run the tests
        local test_results=$(invoke_execution_agent "$tests_json")
        
        # Check if all tests passed
        local fail_count=$(echo "$test_results" | python3 -c "import sys,json; print(len([r for r in json.load(sys.stdin) if r.get('status')=='fail']))" 2>/dev/null || echo "999")
        
        if [ "$fail_count" -eq 0 ]; then
            log SUCCESS "All tests passed - deployment converged!"
            converged=true
            break
        fi
        
        # Phase 3: Analysis Agent - diagnose failures
        local diagnoses=$(invoke_analysis_agent "$test_results" "$iteration")
        
        # Phase 4: Optimization Agent - apply fixes
        if invoke_optimization_agent "$diagnoses" "$iteration"; then
            log INFO "Fixes applied - will retry in next iteration..."
            sleep 5  # Brief pause before retry
        else
            log WARN "No fixes could be applied - may need manual intervention"
        fi
        
        ((iteration++))
    done
    
    echo ""
    if [ "$converged" = true ]; then
        echo -e "${GREEN}╔═══════════════════════════════════════════════════════════════════════════╗${NC}"
        echo -e "${GREEN}║${NC}${BOLD}  CONVERGENCE ACHIEVED in $((iteration)) iteration(s)!                              ${NC}${GREEN}║${NC}"
        echo -e "${GREEN}╚═══════════════════════════════════════════════════════════════════════════╝${NC}"
        return 0
    else
        echo -e "${RED}╔═══════════════════════════════════════════════════════════════════════════╗${NC}"
        echo -e "${RED}║${NC}${BOLD}  CONVERGENCE NOT ACHIEVED after $max_iterations iterations                         ${NC}${RED}║${NC}"
        echo -e "${RED}╚═══════════════════════════════════════════════════════════════════════════╝${NC}"
        return 1
    fi
}

# =============================================================================
# ERROR CLASSIFICATION AND MATCHING
# =============================================================================

classify_error() {
    local error_output="$1"
    
    for i in "${!ERROR_PATTERNS[@]}"; do
        if echo "$error_output" | grep -qiE "${ERROR_PATTERNS[$i]}"; then
            echo "$i"
            return 0
        fi
    done
    
    echo "-1"  # Unknown error
    return 1
}

apply_auto_fix() {
    local error_index=$1
    
    if [ "$error_index" -ge 0 ] && [ "$error_index" -lt "${#ERROR_FIXES[@]}" ]; then
        local fix_func="${ERROR_FIXES[$error_index]}"
        local cause="${ERROR_CAUSES[$error_index]}"
        
        log INFO "Detected: $cause"
        log STEP "Applying auto-fix: $fix_func"
        
        if $fix_func; then
            log SUCCESS "Auto-fix applied successfully"
            return 0
        else
            log ERROR "Auto-fix failed"
            return 1
        fi
    else
        log WARN "No auto-fix available for this error"
        return 1
    fi
}

# =============================================================================
# STEP EXECUTION
# =============================================================================

run_quickstart_step() {
    local step_selection=$1
    local log_file="${LOGS_DIR}/step_${step_selection}_iter${CURRENT_ITERATION}_${TIMESTAMP}.log"
    
    log STEP "Running quickstart.sh with selection: $step_selection"
    
    if [ "$DRY_RUN" = true ]; then
        log INFO "[DRY RUN] Would execute: ./scripts/quickstart.sh --all"
        return 0
    fi
    
    # Set environment for quickstart
    export SNOWFLAKE_CONNECTION
    export SNOWFLAKE_DATABASE="${SNOWFLAKE_DATABASE:-FLUX_DB}"
    export SNOWFLAKE_SCHEMA="${SNOWFLAKE_SCHEMA:-APPLICATIONS}"
    export SNOWFLAKE_WAREHOUSE="${SNOWFLAKE_WAREHOUSE:-FLUX_WH}"
    
    # Run quickstart and capture output
    cd "$PROJECT_ROOT"
    
    # Use --all mode with all env vars set
    local output
    output=$(./scripts/quickstart.sh --all 2>&1 | tee "$log_file")
    local exit_code=$?
    
    if [ $exit_code -eq 0 ]; then
        log SUCCESS "Step completed successfully"
        return 0
    else
        log ERROR "Step failed (exit code: $exit_code)"
        echo "$output" | tail -30
        return $exit_code
    fi
}

run_deployment() {
    local log_file="${LOGS_DIR}/iteration_${CURRENT_ITERATION}_${TIMESTAMP}.log"
    
    print_header "Running Full Deployment"
    
    if [ "$DRY_RUN" = true ]; then
        log INFO "[DRY RUN] Would run full deployment"
        return 0
    fi
    
    # Set all required environment variables
    export SNOWFLAKE_CONNECTION
    export SNOWFLAKE_DATABASE="${SNOWFLAKE_DATABASE:-FLUX_DB}"
    export SNOWFLAKE_SCHEMA="${SNOWFLAKE_SCHEMA:-APPLICATIONS}"
    export SNOWFLAKE_WAREHOUSE="${SNOWFLAKE_WAREHOUSE:-FLUX_WH}"
    
    cd "$PROJECT_ROOT"
    
    # Check if we need to fill in missing env vars from connection
    if [ -z "$SNOWFLAKE_ACCOUNT" ] || [ -z "$SNOWFLAKE_USER" ]; then
        fix_empty_env_vars
    fi
    
    # Check if compute pool is set
    if [ -z "$COMPUTE_POOL" ]; then
        log WARN "COMPUTE_POOL not set, attempting to discover..."
        local pool=$(snow sql -c "$SNOWFLAKE_CONNECTION" -q "SHOW COMPUTE POOLS" --format json 2>/dev/null | \
            python3 -c "import sys,json; pools=json.load(sys.stdin); active=[p['name'] for p in pools if p['state'] in ('ACTIVE','IDLE')]; print(active[0] if active else '')" 2>/dev/null)
        if [ -n "$pool" ]; then
            export COMPUTE_POOL="$pool"
            log SUCCESS "Found compute pool: $pool"
        else
            log ERROR "No compute pool found. Please set COMPUTE_POOL environment variable."
            return 1
        fi
    fi
    
    # Run the deployment
    log INFO "Starting deployment (logging to: $log_file)"
    
    local output
    output=$(./scripts/quickstart.sh --all 2>&1 | tee "$log_file")
    local exit_code=$?
    
    return $exit_code
}

# =============================================================================
# CONVERGENCE LOOP
# =============================================================================

convergence_loop() {
    CURRENT_ITERATION=1
    local converged=false
    local deployment_output=""
    
    while [ $CURRENT_ITERATION -le $MAX_ITERATIONS ]; do
        print_iteration_header $CURRENT_ITERATION $MAX_ITERATIONS
        
        # Run deployment
        local output_file="${LOGS_DIR}/iteration_${CURRENT_ITERATION}_${TIMESTAMP}.log"
        local exit_code=0
        
        run_deployment
        exit_code=$?
        deployment_output=$(cat "$output_file" 2>/dev/null | tail -100)
        
        if [ $exit_code -eq 0 ]; then
            # Deployment succeeded - now run agentic testing if enabled
            if [ "$AGENTIC_MODE" = true ]; then
                print_header "Running Agentic Testing Loop"
                log INFO "Deployment succeeded, now running end-to-end gap detection..."
                
                if run_agentic_loop "$AGENTIC_ITERATIONS" "$deployment_output"; then
                    converged=true
                    break
                else
                    log WARN "Agentic loop found issues that couldn't be fixed"
                    # Continue to next iteration to re-deploy with fixes
                fi
            else
                converged=true
                break
            fi
        else
            # Deployment failed - analyze failure
            print_header "Analyzing Failure"
            
            local error_output=$(cat "$output_file" 2>/dev/null | tail -100)
            local error_index=$(classify_error "$error_output")
            
            if [ "$error_index" != "-1" ]; then
                log INFO "Error pattern #$error_index matched"
                log INFO "Cause: ${ERROR_CAUSES[$error_index]}"
                
                # Try auto-fix
                if apply_auto_fix "$error_index"; then
                    log SUCCESS "Auto-fix applied, will retry..."
                else
                    log WARN "Auto-fix did not succeed"
                fi
            else
                log WARN "Unknown error - invoking Cortex agent for diagnosis..."
                log INFO "Check logs at: $output_file"
                
                # Show last 20 lines of output
                echo ""
                echo -e "${DIM}Last 20 lines of output:${NC}"
                echo "$error_output" | tail -20
                
                # Try Cortex agent to analyze and fix
                if invoke_cortex_agent "$error_output" "$output_file"; then
                    log SUCCESS "Cortex agent fix applied, will retry..."
                else
                    # If in agentic mode, use the full agentic loop to diagnose
                    if [ "$AGENTIC_MODE" = true ]; then
                        log INFO "Invoking agentic loop for deeper diagnosis..."
                        run_agentic_loop "$AGENTIC_ITERATIONS" "$error_output"
                    else
                        log WARN "Cortex agent could not provide a fix - manual intervention may be required"
                    fi
                fi
            fi
        fi
        
        CURRENT_ITERATION=$((CURRENT_ITERATION + 1))
        
        if [ $CURRENT_ITERATION -le $MAX_ITERATIONS ]; then
            log INFO "Retrying in 5 seconds..."
            sleep 5
        fi
    done
    
    return $([ "$converged" = true ] && echo 0 || echo 1)
}

# =============================================================================
# GENERATE SUMMARY REPORT
# =============================================================================

generate_report() {
    local success=$1
    local report_file="${LOGS_DIR}/deployment_report_${TIMESTAMP}.md"
    
    print_header "Deployment Report"
    
    cat > "$report_file" << EOF
# Flux Ops Center Deployment Report

**Timestamp:** $(date)
**Connection:** $SNOWFLAKE_CONNECTION
**Iterations:** $CURRENT_ITERATION / $MAX_ITERATIONS
**Status:** $([ "$success" = true ] && echo "SUCCESS" || echo "FAILED")

## Configuration

| Setting | Value |
|---------|-------|
| Database | ${SNOWFLAKE_DATABASE:-FLUX_DB} |
| Schema | ${SNOWFLAKE_SCHEMA:-APPLICATIONS} |
| Compute Pool | ${COMPUTE_POOL:-not set} |
| Postgres Instance | ${POSTGRES_INSTANCE:-FLUX_OPS_POSTGRES} |

## Iteration Log

EOF

    for i in $(seq 1 $CURRENT_ITERATION); do
        local iter_log="${LOGS_DIR}/iteration_${i}_${TIMESTAMP}.log"
        if [ -f "$iter_log" ]; then
            echo "### Iteration $i" >> "$report_file"
            echo '```' >> "$report_file"
            tail -20 "$iter_log" >> "$report_file"
            echo '```' >> "$report_file"
            echo "" >> "$report_file"
        fi
    done

    cat >> "$report_file" << EOF

## Log Files

$(ls -la ${LOGS_DIR}/*${TIMESTAMP}* 2>/dev/null | awk '{print "- " $NF}')

---
*Generated by convergence-loop.sh*
EOF

    log INFO "Report saved to: $report_file"
    
    if [ "$success" = true ]; then
        echo ""
        echo -e "${GREEN}╔═══════════════════════════════════════════════════════════════════════════╗${NC}"
        echo -e "${GREEN}║${NC}${BOLD}                    DEPLOYMENT CONVERGED SUCCESSFULLY                     ${NC}${GREEN}║${NC}"
        echo -e "${GREEN}╚═══════════════════════════════════════════════════════════════════════════╝${NC}"
    else
        echo ""
        echo -e "${RED}╔═══════════════════════════════════════════════════════════════════════════╗${NC}"
        echo -e "${RED}║${NC}${BOLD}                    DEPLOYMENT FAILED AFTER $MAX_ITERATIONS ITERATIONS                    ${NC}${RED}║${NC}"
        echo -e "${RED}╚═══════════════════════════════════════════════════════════════════════════╝${NC}"
        log INFO "Review the report and logs for details"
    fi
}

# =============================================================================
# MAIN
# =============================================================================

parse_args() {
    while [[ $# -gt 0 ]]; do
        case $1 in
            --connection)
                SNOWFLAKE_CONNECTION="$2"
                shift 2
                ;;
            --max-iterations)
                MAX_ITERATIONS="$2"
                shift 2
                ;;
            --dry-run)
                DRY_RUN=true
                shift
                ;;
            --resume)
                RESUME=true
                shift
                ;;
            --verbose)
                VERBOSE=true
                shift
                ;;
            --agentic)
                AGENTIC_MODE=true
                shift
                ;;
            --agentic-iterations)
                AGENTIC_ITERATIONS="$2"
                shift 2
                ;;
            --help|-h)
                show_help
                ;;
            *)
                log ERROR "Unknown option: $1"
                show_help
                ;;
        esac
    done
}

main() {
    parse_args "$@"
    
    # Ensure logs directory exists
    mkdir -p "$LOGS_DIR"
    
    print_banner
    
    # Validate required args
    if [ -z "$SNOWFLAKE_CONNECTION" ]; then
        log ERROR "Missing required argument: --connection <name>"
        echo ""
        log INFO "Available connections:"
        snow connection list 2>/dev/null | grep -E "^\w" | awk '{print "  - " $1}'
        echo ""
        exit 2
    fi
    
    # Test connection (use SQL query instead of connection test which can hang)
    log STEP "Testing Snowflake connection: $SNOWFLAKE_CONNECTION"
    if ! snow sql -c "$SNOWFLAKE_CONNECTION" -q "SELECT 1" &>/dev/null; then
        log ERROR "Connection test failed for: $SNOWFLAKE_CONNECTION"
        exit 2
    fi
    log SUCCESS "Connection verified"
    
    # Show config
    print_header "Configuration"
    log INFO "Connection: $SNOWFLAKE_CONNECTION"
    log INFO "Max Iterations: $MAX_ITERATIONS"
    log INFO "Dry Run: $DRY_RUN"
    log INFO "Resume: $RESUME"
    log INFO "Logs Dir: $LOGS_DIR"
    
    # Load state if resuming
    if [ "$RESUME" = true ]; then
        if load_state; then
            log SUCCESS "Resuming from previous state"
        else
            log WARN "No previous state found, starting fresh"
        fi
    else
        clear_state
    fi
    
    # Run convergence loop
    if convergence_loop; then
        generate_report true
        exit 0
    else
        generate_report false
        exit 1
    fi
}

main "$@"