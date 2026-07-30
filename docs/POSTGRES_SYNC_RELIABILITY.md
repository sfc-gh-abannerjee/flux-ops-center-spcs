# Snowflake to Postgres Sync Architecture

> **Document Version**: July 29, 2026 (corrected). Originally February 2026.
>
> **⚠ The February 2026 version of this document was wrong in two important ways, and both
> are corrected below.**
>
> 1. **It named two Postgres instances that no longer exist.** `FLUX_OPERATIONS_POSTGRES`
>    (host `mthi2s7canh3xpfhyzdhuuj7pu…`) was deleted along with the `cpe_demo_CLI` account
>    on 2026-05-23, and `FLUX_OPS_POSTGRES_TEST` (`bnubb2dxdreifnzikupmf2vpmq…`) is also
>    gone. `SHOW POSTGRES INSTANCES` on 2026-07-29 returns exactly three, only one of which
>    is ours.
> 2. **It reported the sync layers as "✅ Match" when the sync had never run.** Verified
>    2026-07-29: all three functions in `sync_snowflake_to_postgres.py` referenced columns
>    that existed on neither side, and two of them targeted Postgres tables that do not
>    exist. `verify_sync()` counted those phantom tables, so it could never have reported a
>    discrepancy. Row counts agreeing was a coincidence of a one-off CSV load, not evidence
>    of a working pipeline. Fixed in `95d6b9d`.
>
> Treat "✅ Match" in any older revision of this document as unverified.

## Overview

This document describes the architecture for syncing data from Snowflake to Snowflake
Managed Postgres for PostGIS spatial queries.

**Snowflake is not universally the source of truth here.** For vegetation it is the
opposite: `FLUX_DB.APPLICATIONS.VEGETATION_RISK_ENHANCED` holds **0 rows** while
`public.vegetation_risk` holds **49,265** loaded from CSV. Syncing that layer
Snowflake→Postgres would destroy the only copy. Each writer now refuses to `TRUNCATE`
when its source query returns zero rows.

---

## Postgres Instances (verified live 2026-07-29)

| Instance | Host | Purpose | Version | State |
|----------|------|---------|---------|-------|
| **`FLUX_OPS_POSTGRES`** | `73ln3c2u3valnms7n6zpq376ji…snowflake.app` | **The only Flux instance** — PostGIS 3.6.2, HIGHMEM_XL, 100 GB, HA false | PG 16.11 | READY |
| `GAMING_TXNS` | `a4ovyldmmneopp5bu2tdo6gyvq…snowflake.app` | Unrelated demo, not Flux | PG 18 | SUSPENDED |
| `PG_SKO_TASTYBYTES` | `gafj33twlre55dtkrlanup2lkq…snowflake.app` | Unrelated demo, not Flux | PG 18 | SUSPENDED |

There is **no test/staging Postgres instance.** Any procedure in this document that assumes
one needs rewriting before use.

---

## Sync layers — actual state 2026-07-29

| Layer | Snowflake source | Postgres target | Snowflake rows | Postgres rows | State |
|-------|------------------|-----------------|---------------|--------------|-------|
| Topology edges | `TRANSFORMER_METADATA` + `GRID_POLES_INFRASTRUCTURE` | `topology_connections_cache` | 170,750 edges | **170,750** | ✅ Refreshed 2026-07-29 |
| Substations | `SUBSTATIONS` | `substations` | 275 | 275 | ✅ Keys remapped to canonical |
| Transformers | `TRANSFORMER_METADATA` | `transformers` | **101,791** | **91,554** | ⚠ **STALE** — sync corrected but not yet run |
| Vegetation | `VEGETATION_RISK_ENHANCED` | `vegetation_risk` | **0** | **49,265** | ⛔ **Do not sync** — would wipe Postgres |
| Power lines | `GRID_POWER_LINES` | `grid_power_lines` | — | 13,104 | Loaded from CSV, not synced |
| Buildings | `HOUSTON_BUILDINGS_CLEAN` | `building_footprints` | — | 2,670,707 | Loaded from CSV, not synced |
| Water bodies | `HOUSTON_WATER_BODIES` | `osm_water` | — | 12,758 | Loaded from CSV, not synced |
| Meters | `METER_INFRASTRUCTURE` | `meter_locations_enhanced` | 100,000 | 100,000 | Loaded from CSV; no sync function exists |
| Customers | n/a | `customers_spatial` | — | 100,000 | Postgres-only |

**`topology_connections_cache` is edge-shaped and child→parent, with no `geom` column:**
`from_asset_id, to_asset_id, from_circuit_id, to_circuit_id, from_latitude, from_longitude,
to_latitude, to_longitude, connection_type, last_updated`. Two `connection_type` values:
`feeds_to` (transformer→substation, 101,791) and `mounts` (pole→transformer, 68,959).

**The sync is MANUAL.** There is no cron job and no Snowflake Task, despite what the
scheduling sections below imply.

---

## Architecture

> **⚠ The diagram below describes a design that was never built.** There is **no**
> `SYNC_TOPOLOGY_TO_POSTGRES()` stored procedure — `INFORMATION_SCHEMA.PROCEDURES` in
> `FLUX_DB` returns zero procedures matching `%SYNC%` or `%POSTGRES%` (checked
> 2026-07-29). There is also no `FLUX_OPS_CENTER_ASSETS` object, and
> `FLUX_OPS_CENTER_TOPOLOGY` is a view, not a 153K-row table.
>
> What actually exists is a **manually invoked local script**,
> `backend/scripts/sync_snowflake_to_postgres.py`, run from a laptop against
> `connection_name="se_demo"`. Read the diagram as intended design, not as deployed
> architecture.

```mermaid
flowchart TB
    subgraph SF["Snowflake (Source of Truth)"]
        TOPOLOGY["FLUX_OPS_CENTER_TOPOLOGY<br/>(153K+ rows)"]
        ASSETS["FLUX_OPS_CENTER_ASSETS"]
        SYNC["SYNC_TOPOLOGY_TO_POSTGRES()<br/>Python Stored Procedure"]
        
        TOPOLOGY --> SYNC
        ASSETS --> SYNC
    end
    
    subgraph PG["Snowflake Managed Postgres"]
        CACHE["topology_connections_cache<br/>(PostGIS-enabled)"]
        SETTINGS["Connection Settings:<br/>• idle_timeout: 60s<br/>• statement_timeout: 300s"]
    end
    
    SYNC -->|"psycopg2<br/>AUTOCOMMIT"| CACHE
```

---

## Sync Strategy

The sync uses a **cache-aside pattern** with two reliability mechanisms:

### Autocommit Mode

The `SYNC_TOPOLOGY_TO_POSTGRES()` procedure uses autocommit for predictable behavior:

```python
conn = psycopg2.connect(...)
conn.autocommit = True  # Each statement commits immediately
```

**Benefits**:
- Predictable commit behavior
- Atomic swap pattern (temp table → truncate → insert) for data consistency
- Suitable for cache tables that can be fully refreshed

### Connection Timeouts

Role-level settings ensure connections are cleaned up:

```sql
ALTER ROLE application SET idle_in_transaction_session_timeout = '60s';
ALTER ROLE application SET statement_timeout = '300s';
```

**Benefits**:
- Automatic cleanup of idle connections
- Prevents long-running queries from blocking resources
- Applies consistently to all application connections

---

## Snowflake Objects

### Stored Procedures

| Procedure | Schema | Purpose |
|-----------|--------|---------|
| `SYNC_TOPOLOGY_TO_POSTGRES()` | APPLICATIONS | Main sync procedure |
| `SYNC_VEGETATION_TO_POSTGRES()` | APPLICATIONS | Vegetation data sync |
| `SYNC_TRANSFORMERS_TO_POSTGRES()` | APPLICATIONS | Transformer data sync |
| `CONFIGURE_POSTGRES_TIMEOUT()` | APPLICATIONS | Configure/verify PG settings |

### Tasks

| Task | Schedule | Purpose |
|------|----------|---------|
| `TASK_SYNC_TOPOLOGY_DAILY` | 4 AM | Daily full refresh |
| `TASK_SYNC_TOPOLOGY_ON_CHANGE` | Every minute (when stream has data) | Incremental sync |

### Secrets & Integrations

| Object | Type | Purpose |
|--------|------|---------|
| `POSTGRES_CREDENTIALS` | Secret (PASSWORD) | Production Postgres credentials |
| `POSTGRES_TEST_CREDENTIALS` | Secret (PASSWORD) | Test Postgres credentials |
| `FLUX_POSTGRES_INTEGRATION` | External Access Integration | Network access to production Postgres |
| `FLUX_POSTGRES_TEST_INTEGRATION` | External Access Integration | Network access to test Postgres |

---

## Connectivity Setup

### Network Policy Configuration

**Critical**: Network policies must be explicitly attached to Postgres instances:

```sql
-- Create network rule for Snowflake egress
CREATE OR REPLACE NETWORK RULE FLUX_DB.PUBLIC.FLUX_POSTGRES_TEST_NETWORK_RULE
  TYPE = HOST_PORT
  MODE = EGRESS
  VALUE_LIST = ('bnubb2dxdreifnzikupmf2vpmq...snowflake.app:5432');

-- Create external access integration for stored procedures
CREATE OR REPLACE EXTERNAL ACCESS INTEGRATION FLUX_POSTGRES_TEST_INTEGRATION
  ALLOWED_NETWORK_RULES = (FLUX_DB.PUBLIC.FLUX_POSTGRES_TEST_NETWORK_RULE)
  ALLOWED_AUTHENTICATION_SECRETS = (FLUX_DB.APPLICATIONS.POSTGRES_TEST_CREDENTIALS)
  ENABLED = TRUE;

-- Create network rule for ingress (local machine access)
CREATE OR REPLACE NETWORK RULE FLUX_DB.PUBLIC.FLUX_OPS_POSTGRES_TEST_INGRESS_RULE
  TYPE = IPV4
  MODE = INGRESS
  VALUE_LIST = ('0.0.0.0/0');  -- Use specific IPs in production

-- Create network policy
CREATE OR REPLACE NETWORK POLICY FLUX_OPS_POSTGRES_TEST_NETWORK_POLICY
  ALLOWED_NETWORK_RULE_LIST = (FLUX_DB.PUBLIC.FLUX_OPS_POSTGRES_TEST_INGRESS_RULE);

-- CRITICAL: Attach policy to instance (often forgotten!)
ALTER POSTGRES INSTANCE FLUX_OPS_POSTGRES_TEST 
  SET NETWORK_POLICY = FLUX_OPS_POSTGRES_TEST_NETWORK_POLICY;
```

### Local Machine Connection

Add to `~/.pg_service.conf`:

```ini
[flux_ops_postgres_prod]
host=<your-postgres-instance-id>.us-west-2.aws.postgres.snowflake.app
port=5432
dbname=postgres
user=snowflake_admin
sslmode=require

[flux_ops_postgres_test]
host=<your-postgres-instance-id>.us-west-2.aws.postgres.snowflake.app
port=5432
dbname=postgres
user=snowflake_admin
sslmode=require
```

Test connection:
```bash
PGPASSWORD='<your_password>' PGSERVICE=flux_ops_postgres_prod psql -c "SELECT 1"
```

### Stored Procedure Secret Access

For PASSWORD type secrets, use `_snowflake.get_username_password()`:

```python
import _snowflake

def my_sync_procedure(session):
    creds = _snowflake.get_username_password('pg_creds')
    conn = psycopg2.connect(
        host='...',
        user=creds.username,
        password=creds.password,
        ...
    )
```

**Common mistake**: Using `get_generic_secret_string()` for PASSWORD secrets - this will fail!

---

## Operations

### Verify Sync Status

```sql
-- Check Postgres settings and row counts
CALL <database>.APPLICATIONS.CONFIGURE_POSTGRES_TIMEOUT();

-- Expected output:
-- {
--   "status": "success",
--   "results": [
--     "idle_in_transaction_session_timeout = 60s",
--     "statement_timeout = 300s",
--     "topology_connections_cache row count: 153592"
--   ]
-- }
```

### Manual Sync

```sql
-- Run a full sync manually
CALL <database>.APPLICATIONS.SYNC_TOPOLOGY_TO_POSTGRES();

-- Expected output:
-- {
--   "status": "success",
--   "rows_synced": 153592,
--   "final_count": 153592
-- }
```

### Check Task History

```sql
SELECT *
FROM TABLE(INFORMATION_SCHEMA.TASK_HISTORY(
    TASK_NAME => 'TASK_SYNC_TOPOLOGY_DAILY',
    SCHEDULED_TIME_RANGE_START => DATEADD('day', -7, CURRENT_TIMESTAMP())
))
ORDER BY SCHEDULED_TIME DESC;
```

---

## Design Notes

### Why Snowflake → Postgres?

PostGIS provides specialized spatial operations (ST_DWithin, spatial indexes) that complement Snowflake's analytics capabilities. This architecture uses each database for its strengths:

- **Snowflake**: Source of truth, analytics, ML/AI
- **Postgres**: Fast spatial queries for map visualization

### OpenFlow Consideration

OpenFlow CDC currently supports Postgres → Snowflake direction. For Snowflake → Postgres sync, we use scheduled stored procedures with the patterns described above.

---

## Related Documentation

- [LOCAL_DEVELOPMENT_GUIDE.md](./LOCAL_DEVELOPMENT_GUIDE.md) - Local dev setup
- [CASCADE_ANALYSIS.md](./CASCADE_ANALYSIS.md) - Cascade analysis tools
- [Snowflake External Network Access](https://docs.snowflake.com/en/developer-guide/external-network-access/external-network-access-best-practices)
