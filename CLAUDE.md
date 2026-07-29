# Flux Ops Center SPCS - Project Intelligence

## Overview

Flux Operations Center is a Snowpark Container Services (SPCS) application for electric utility grid monitoring. It provides real-time dashboards, map visualizations (CARTO/DeckGL), cascade failure analysis, and a Cortex AI-powered Grid Intelligence Agent.

## Snowflake Connection

- **Connection name:** `se_demo`
- **Account:** `abb59444.us-east-1`
- **User:** `ABANNERJEE`
- **Role:** `ACCOUNTADMIN`
- **Host:** `abb59444.us-east-1.snowflakecomputing.com`

All `snow sql` commands should use `-c se_demo`.

## Target Snowflake Objects

| Object | Name | Notes |
|--------|------|-------|
| Database | `FLUX_DB` | Created by `00_standalone_quickstart.sql` |
| Warehouse | `FLUX_WH` | MEDIUM, auto-suspend 300s |
| Schemas | `PRODUCTION`, `APPLICATIONS`, `ML_DEMO`, `CASCADE_ANALYSIS`, `RAW` | |
| Compute Pool | `FLUX_OPS_CENTER_POOL` | CPU_X64_S, 1-2 nodes |
| Image Repo | `FLUX_OPS_CENTER_IMAGES` | In APPLICATIONS schema |
| Service | `FLUX_OPS_CENTER_SERVICE` | In PUBLIC schema, port 8080 |
| Postgres | `FLUX_OPS_POSTGRES` | HIGHMEM_XL, 100GB, v17, PostGIS |
| EAIs | `FLUX_POSTGRES_INTEGRATION`, `FLUX_CARTO_INTEGRATION`, `GOOGLE_FONTS_EAI` | Network egress |
| Cortex Agent | `GRID_INTELLIGENCE_AGENT` | In `SNOWFLAKE_INTELLIGENCE.AGENTS` |

## Deployment Path (Standalone)

Use the CLI scripts path for granular control. Execution order:

```
00_standalone_quickstart.sql  -> Database, schemas, tables, views, sample data
01_image_repository.sql       -> Image repository (CREATE OR REPLACE)
02_compute_pool.sql           -> Compute pool
(docker push)                 -> Push pre-built image to Snowflake registry
05b_map_external_access.sql   -> CARTO + Google Fonts EAIs (before service!)
05a_external_access.sql       -> Postgres EAI
03_create_service.sql         -> SPCS service deployment
(load_postgis_data.py)        -> PostGIS spatial data
04_validation.sql             -> Validate everything
07_create_cortex_search.sql   -> Cortex Search services
08_create_cortex_agent.sql    -> Grid Intelligence Agent
```

### Jinja2 Variables for Snow CLI

All SQL scripts use `<% variable %>` syntax. Pass values with `-D "variable=value"`:

```bash
snow sql -c se_demo -f scripts/sql/01_image_repository.sql \
    -D "database=FLUX_DB" \
    -D "schema=APPLICATIONS" \
    -D "image_repo=FLUX_OPS_CENTER_IMAGES"
```

### Standard Variable Values

| Variable | Value |
|----------|-------|
| `database` | `FLUX_DB` |
| `schema` | `APPLICATIONS` (for SPCS objects) or `PUBLIC` |
| `warehouse` | `FLUX_WH` |
| `image_repo` | `FLUX_OPS_CENTER_IMAGES` |
| `compute_pool` | `FLUX_OPS_CENTER_POOL` |
| `service_name` | `FLUX_OPS_CENTER_SERVICE` |
| `instance_family` | `CPU_X64_S` |
| `min_nodes` | `1` |
| `max_nodes` | `2` |
| `image_tag` | `latest` |
| `postgres_instance` | `FLUX_OPS_POSTGRES` |
| `postgres_compute` | `HIGHMEM_XL` |
| `postgres_storage_gb` | `100` |
| `postgres_version` | `17` | Any supported version; 17 is tested/recommended |

## Docker Image

Pre-built multi-arch image available:
```bash
docker pull --platform linux/amd64 ghcr.io/sfc-gh-abannerjee/flux-ops-center-spcs:main
```

For SPCS, always use `--platform linux/amd64`.

## Convergence Loop

The repo includes `scripts/convergence-loop.sh` which implements an agentic testing loop (arXiv:2601.02454 pattern):

```bash
./scripts/convergence-loop.sh --connection se_demo --agentic --max-iterations 5 --verbose
```

This runs Explorer -> Execution -> Analysis -> Optimization agents in a loop until deployment converges. It has 11 built-in error patterns with auto-fix functions and falls back to Cortex AI for unknown errors.

## Eval Criteria (Pass/Fail)

A deployment is considered successful when ALL of these pass:

1. **Database objects:** All tables, views, and schemas in FLUX_DB exist
2. **Compute pool:** State is ACTIVE or IDLE
3. **Service status:** FLUX_OPS_CENTER_SERVICE is READY
4. **Health endpoint:** HTTP 200 from service `/health` endpoint
5. **Map tiles:** CARTO CDN reachable (EAIs configured)
6. **API endpoints:** `/api/kpis` and `/api/topology` return data
7. **Postgres:** PostGIS data loaded, spatial queries return results
8. **Cortex Agent:** Grid Intelligence Agent responds to queries

## Agent Definitions

Custom agent definitions are in `.cortex/agents/`. Each agent has a specific deployment responsibility and writes progress to `validation_progress.md`.

## Key Scripts

| Script | Purpose |
|--------|---------|
| `scripts/test-deployment.sh` | Pre-flight validation (local prereqs, file checks) |
| `scripts/convergence-loop.sh` | Convergence loop with agentic testing |
| `scripts/quickstart.sh` | Interactive deployment (13 steps) |
| `scripts/sql/*.sql` | Individual SQL deployment scripts |
| `backend/scripts/load_postgis_data.py` | Load PostGIS spatial data |

## Create-or-Replace Policy

All deployment operations use CREATE OR REPLACE / CREATE IF NOT EXISTS semantics. Existing Flux objects in the target account will be recreated cleanly. No manual cleanup is required before running.
