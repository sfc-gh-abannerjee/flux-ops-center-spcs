# FLUX SCADA Outage Simulator

Python async simulator that inserts realistic outage events into
`FLUX_OPS_POSTGRES.public.outages`. Each INSERT fires a PostgreSQL
`pg_notify('outages_chan', ...)` trigger, which the FastAPI backend
picks up over a dedicated `LISTEN` connection and fans out to SSE
clients in real time.

## Prerequisites

- Python 3.11+
- Access to `FLUX_OPS_POSTGRES` (Snowflake-managed PostgreSQL)
- `.pgpass` entry for the managed PG host, **or** `PG_PASSWORD` env var

## Setup

```bash
pip install -r requirements.txt
```

## Password extraction from `.pgpass`

```bash
export PG_PASSWORD=$(grep '73ln3c2u3valnms7n6zpq376ji' ~/.pgpass | head -1 | cut -d: -f5)
```

## Quick start

```bash
python outage_simulator.py --scenario storm_sweep --rate 6
```

## Scenarios

| Scenario | Description | Default behavior |
|---|---|---|
| `storm_sweep` | Sequential wave through substations (STORM/TREE_CONTACT causes) | ~6/min, resolves in HIGH time |
| `random` | Low-rate random outages distributed across all substations | ~6/min, random severity |
| `cascading` | Anchor substation fails, then neighbors cascade (faster at start) | ~6/min, CRITICAL/HIGH skewed |
| `isolated` | Single one-off equipment failure at a random circuit, then exits | One outage then stops |

## All flags

```
--scenario {storm_sweep,random,cascading,isolated}   default: random
--rate RATE         Target outages per minute         default: 6.0
--duration MINS     Run for N minutes, then stop      default: 30 (0 = unbounded)
--dry-run           Print actions without DB writes
--pg-host HOST      PostgreSQL host   (env: PG_HOST)
--pg-port PORT      PostgreSQL port   (env: PG_PORT,     default: 5432)
--pg-database DB    Database name     (env: PG_DATABASE, default: postgres)
--pg-user USER      Username          (env: PG_USER,     default: snowflake_admin)
--pg-password PASS  Password          (env: PG_PASSWORD)
```

## Examples

```bash
# Storm sweep at 6/min for 30 minutes
python outage_simulator.py --scenario storm_sweep --rate 6 --duration 30

# Unbounded cascading failure simulation
python outage_simulator.py --scenario cascading --rate 2 --duration 0

# One-off isolated fault (exits after resolution)
python outage_simulator.py --scenario isolated

# Dry-run sanity check (no DB writes, exits in ~6 seconds)
python outage_simulator.py --dry-run --scenario isolated --rate 1 --duration 0.1
```

## Stop / abort

- **`Ctrl+C` (SIGINT)**: graceful shutdown — stop loop, drain pending tasks, exit 0.
- **`--duration N`**: auto-stop after N minutes.
- `isolated` scenario stops automatically after the single outage resolves.

## Outage lifecycle

Each outage is inserted with `status='ACTIVE'`.  
The PostgreSQL trigger fires `pg_notify('outages_chan', <json>)` on INSERT and UPDATE.  
The simulator updates `status='RESOLVED'` + `resolved_time=now()` after the computed resolution delay.

## Troubleshooting

**`asyncpg.InvalidAuthorizationSpecificationError`**  
Check `PG_PASSWORD` or `.pgpass` entry. Run:
```bash
psql "host=73ln3c2u3valnms7n6zpq376ji.sfsenorthamerica-abannerjee-aws1.us-east-1.aws.postgres.snowflake.app port=5432 dbname=postgres user=snowflake_admin sslmode=require" -c "SELECT 1"
```

**`asyncpg.PostgresConnectionError: connection refused`**  
Verify that `FLUX_OPS_POSTGRES` is running in Snowflake console.

**`ERROR: no substations found`**  
The `public.substations` table is empty. Run Phase B0 data recovery first
(see `Flux_Utility_Solutions_05_23_26_Current_State_Analysis/AGENTS.md`).

**`relation "public.outages" does not exist`**  
Apply schema migration first:
```bash
psql <connection> -f ../sql/12_outage_streaming_schema.sql
```
