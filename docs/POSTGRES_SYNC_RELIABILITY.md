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

**The sync is MANUAL.** There is no cron job, no Snowflake Task and no stream trigger — see
"Snowflake Objects" below, which now lists what actually exists.

---

## Architecture

The diagram below reflects what is actually deployed. Earlier revisions showed a
Snowflake-resident `SYNC_TOPOLOGY_TO_POSTGRES()` stored procedure fed by
`FLUX_OPS_CENTER_TOPOLOGY` and a `FLUX_OPS_CENTER_ASSETS` object; none of those exist. The
real mechanism is a local script an operator runs by hand.

```mermaid
flowchart TB
    subgraph SF["Snowflake — FLUX_DB.PRODUCTION"]
        XFMR["TRANSFORMER_METADATA<br/>101,791"]
        POLES["GRID_POLES_INFRASTRUCTURE<br/>68,959"]
        SUBS["SUBSTATIONS<br/>275"]
    end

    subgraph LOCAL["Operator laptop — MANUAL"]
        SCRIPT["backend/scripts/<br/>sync_snowflake_to_postgres.py<br/>connection_name = se_demo"]
        GUARD["_guard_nonempty()<br/>refuses TRUNCATE on empty source"]
        SCRIPT --> GUARD
    end

    subgraph PG["Snowflake Managed Postgres — FLUX_OPS_POSTGRES"]
        CACHE["topology_connections_cache<br/>170,750 edges<br/>feeds_to + mounts, no geom"]
    end

    XFMR --> SCRIPT
    POLES --> SCRIPT
    SUBS --> SCRIPT
    GUARD -->|"psycopg2 execute_batch<br/>ONE transaction"| CACHE
```

---

## Sync Strategy

A **full-refresh cache-aside** pattern: `TRUNCATE` then batch-insert, inside a single
transaction, invoked by hand.

### One transaction per writer

Each writer opens a transaction, truncates, inserts, and commits — or rolls back:

```python
pg_conn.autocommit = False
try:
    pg_cursor.execute("TRUNCATE TABLE topology_connections_cache;")
    execute_batch(pg_cursor, INSERT_SQL, rows, page_size=batch_size)
    pg_conn.commit()
except Exception:
    pg_conn.rollback()
    raise
```

This replaced an `autocommit = True` + `TRUNCATE` sequence. Under autocommit the truncate
commits immediately, so a failure partway through the insert left the table **empty** with
no way back. Earlier revisions of this document described that autocommit behaviour as a
reliability *benefit*; it was the opposite.

### Empty-source guard

`_guard_nonempty()` runs before every `TRUNCATE` and aborts when the Snowflake source
returned zero rows. This is not hypothetical — `APPLICATIONS.VEGETATION_RISK_ENHANCED` is
empty while `public.vegetation_risk` holds 49,265 rows, so an unguarded
`sync_vegetation()` would silently delete the only copy. Override deliberately with
`allow_empty=True`.

### Connection timeouts

Role-level settings, if the `application` role is in use:

```sql
ALTER ROLE application SET idle_in_transaction_session_timeout = '60s';
ALTER ROLE application SET statement_timeout = '300s';
```

---

## Snowflake Objects — verified 2026-07-29

### Stored procedures

**Nothing Postgres-related is deployed.** `SHOW PROCEDURES IN DATABASE FLUX_DB` returns 48
rows, of which 40 are Snowflake built-ins or rollback-clone copies. The 8 user-defined ones
are PDF/AMI helpers with no Postgres involvement:
`INGEST_PDF_STAGE_TO_CHUNKS`, `INGEST_PDF_STAGE_TO_CHUNKS_VALIDATE`, `LIST_PDF_DOCS_PROC`,
`LIST_PDF_DOCS_SP`, `PARSE_AND_EXTRACT`, `PARSE_AND_EXTRACT_VALIDATE` (APPLICATIONS) and
`GENERATE_AMI_CHUNK`, `VALIDATE_AMI_CHUNK` (PRODUCTION).

The four procedures earlier revisions of this document listed —
`SYNC_TOPOLOGY_TO_POSTGRES()`, `SYNC_VEGETATION_TO_POSTGRES()`,
`SYNC_TRANSFORMERS_TO_POSTGRES()`, `CONFIGURE_POSTGRES_TIMEOUT()` — **do not appear anywhere,
not even in the SQL sources.** They were never written.

What *does* exist as an undeployed definition is `scripts/sql/06_postgres_sync.sql`. It
declares 7 procedures and 1 task under different names:

| Object | Type | Deployed? |
|---|---|---|
| `LOG_SYNC_START`, `LOG_SYNC_COMPLETE` | procedure | ❌ |
| `SETUP_DYNAMIC_POSTGRES_TABLES` | procedure | ❌ |
| `SYNC_OUTAGES_TO_POSTGRES` | procedure | ❌ |
| `SYNC_WORK_ORDERS_TO_POSTGRES` | procedure | ❌ |
| `SYNC_CIRCUIT_STATUS_TO_POSTGRES` | procedure | ❌ |
| `SYNC_ALL_DYNAMIC_TO_POSTGRES` | procedure | ❌ |
| `TASK_DYNAMIC_POSTGRES_SYNC` | task | ❌ |

That file covers the *dynamic* layers (outages, work orders, circuit status) — a different
scope from the topology/vegetation/transformer sync in
`backend/scripts/sync_snowflake_to_postgres.py`, which is the maintained path and runs as a
**local script, not in Snowflake**.

### Tasks and streams

**None.** `SHOW TASKS IN DATABASE FLUX_DB` and `SHOW STREAMS IN DATABASE FLUX_DB` both
return **0**. `TASK_SYNC_TOPOLOGY_DAILY` and `TASK_SYNC_TOPOLOGY_ON_CHANGE` never existed
under those names, so there is no 4 AM refresh and no stream-triggered incremental sync.
Every refresh is a human running the script.

### Secrets and integrations

| Object | Type | Exists? |
|---|---|---|
| `FLUX_DB.APPLICATIONS.POSTGRES_CREDENTIALS` | Secret (PASSWORD) | ✅ yes — injected into the SPCS service as `VITE_POSTGRES_PASSWORD` via `secretKeyRef` |
| `FLUX_POSTGRES_INTEGRATION` | External Access Integration | ✅ yes |
| `POSTGRES_TEST_CREDENTIALS` | Secret | ❌ **no** — there is no test Postgres instance |
| `FLUX_POSTGRES_TEST_INTEGRATION` | External Access Integration | ❌ **no** — `SHOW EXTERNAL ACCESS INTEGRATIONS` returns 16, and the only Flux/Postgres ones are `FLUX_POSTGRES_INTEGRATION`, `FLUX_CARTO_INTEGRATION` and the unrelated `POSTGRES_TASTYBYTES_EAI` |

A clone copy of the secret also exists at
`FLUX_DB.APPLICATIONS_PREREGEN_20260729.POSTGRES_CREDENTIALS` from the regeneration
rollback clone.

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
