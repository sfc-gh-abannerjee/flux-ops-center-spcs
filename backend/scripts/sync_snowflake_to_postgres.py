#!/usr/bin/env python3
"""
Sync Snowflake Data to Postgres Cache
======================================

This script syncs topology and spatial data from Snowflake (source of truth) to
Snowflake Managed Postgres for PostGIS spatial query acceleration.

WARNING -- "Snowflake is the source of truth" is NOT universally true here.
Verified 2026-07-29: FLUX_DB.APPLICATIONS.VEGETATION_RISK_ENHANCED holds 0 rows
while Postgres public.vegetation_risk holds 49,265. For vegetation, POSTGRES is
currently the only copy of the data -- it was loaded from CSV, not from Snowflake.
Running sync_vegetation() against the empty Snowflake table would TRUNCATE and
replace 49,265 real rows with nothing. Every writer below therefore refuses to
truncate when its source query returns zero rows (see _guard_nonempty).

ARCHITECTURE:
- Reads data from Snowflake using snowflake-connector-python
- Writes to Postgres using psycopg2 with batch inserts
- Each writer runs in ONE transaction, so a mid-load failure rolls back rather
  than leaving the target truncated and empty

PREREQUISITES:
1. Run setup_postgres_schema.py first to create tables
2. Configure Snowflake connection (snowflake.yml or environment variables)
3. Configure Postgres connection (environment variables)

ENVIRONMENT VARIABLES:
    # Snowflake (via snowflake-connector-python)
    SNOWFLAKE_ACCOUNT    - Snowflake account identifier
    SNOWFLAKE_USER       - Snowflake username
    SNOWFLAKE_PASSWORD   - Snowflake password (or use SSO)
    SNOWFLAKE_DATABASE   - Database name (default: FLUX_DB)
    SNOWFLAKE_SCHEMA     - Schema name (default: PRODUCTION)
    SNOWFLAKE_WAREHOUSE  - Warehouse name (default: FLUX_WH)
    
    # Postgres
    VITE_POSTGRES_HOST     - Postgres hostname
    VITE_POSTGRES_PORT     - Postgres port (default: 5432)
    VITE_POSTGRES_DATABASE - Database name (default: postgres)
    VITE_POSTGRES_USER     - Database user
    VITE_POSTGRES_PASSWORD - Database password

USAGE:
    # Sync all tables
    python sync_snowflake_to_postgres.py
    
    # Sync specific table
    python sync_snowflake_to_postgres.py --table topology

TABLES SYNCED:
    - topology: Grid topology from FLUX_OPS_CENTER_TOPOLOGY_NODES
    - vegetation: Vegetation risk from VEGETATION_RISK_ENHANCED
    - transformers: Transformer locations from TRANSFORMER_METADATA

For production deployments, use Snowflake stored procedures instead.
See docs/POSTGRES_SYNC_RELIABILITY.md for the scheduled sync architecture.
"""

import os
import sys
import argparse
import time
from typing import Optional, List, Dict, Any

import snowflake.connector
import psycopg2
from psycopg2.extras import execute_batch


def get_snowflake_connection():
    """Get Snowflake connection using environment variables or SSO."""
    return snowflake.connector.connect(
        account=os.environ.get("SNOWFLAKE_ACCOUNT"),
        user=os.environ.get("SNOWFLAKE_USER"),
        password=os.environ.get("SNOWFLAKE_PASSWORD"),
        authenticator=os.environ.get("SNOWFLAKE_AUTHENTICATOR", "snowflake"),
        database=os.environ.get("SNOWFLAKE_DATABASE", "FLUX_DB"),
        schema=os.environ.get("SNOWFLAKE_SCHEMA", "PRODUCTION"),
        warehouse=os.environ.get("SNOWFLAKE_WAREHOUSE", "FLUX_WH"),
    )


def get_postgres_connection():
    """Get Postgres connection using environment variables."""
    host = os.environ.get("VITE_POSTGRES_HOST")
    port = int(os.environ.get("VITE_POSTGRES_PORT", "5432"))
    database = os.environ.get("VITE_POSTGRES_DATABASE", "postgres")
    user = os.environ.get("VITE_POSTGRES_USER")
    password = os.environ.get("VITE_POSTGRES_PASSWORD")
    
    if not all([host, user, password]):
        print("ERROR: Missing Postgres environment variables.")
        print("Required: VITE_POSTGRES_HOST, VITE_POSTGRES_USER, VITE_POSTGRES_PASSWORD")
        sys.exit(1)
    
    return psycopg2.connect(
        host=host,
        port=port,
        database=database,
        user=user,
        password=password
    )


class EmptySourceError(RuntimeError):
    """Raised when a Snowflake source query returns no rows."""


def _guard_nonempty(rows, source, target, allow_empty=False):
    """
    Refuse to TRUNCATE a Postgres target when the Snowflake source came back empty.

    Without this, an empty or mis-scoped source silently destroys the target: the
    TRUNCATE succeeds, zero rows are inserted, the run reports success, and the
    data is gone. That is a live hazard here rather than a hypothetical --
    APPLICATIONS.VEGETATION_RISK_ENHANCED is empty while its Postgres counterpart
    holds 49,265 rows loaded from CSV.

    Pass allow_empty=True only when deliberately emptying a target.
    """
    if rows or allow_empty:
        return
    raise EmptySourceError(
        f"Refusing to sync: source {source} returned 0 rows, which would "
        f"TRUNCATE {target} and destroy whatever it currently holds. "
        f"If this is intended, re-run with allow_empty=True."
    )


def sync_topology(sf_conn, pg_conn, batch_size: int = 5000, allow_empty: bool = False):
    """
    Sync grid topology EDGES from Snowflake to Postgres.

    Source: FLUX_DB.PRODUCTION tables (transformer -> substation, pole -> transformer)
    Target: public.topology_connections_cache
    """
    print("Syncing topology...")
    start_time = time.time()

    # 2026-07-29 -- this function was broken on BOTH sides and never once ran.
    #
    #   The SELECT read ASSET_ID / ASSET_TYPE / LATITUDE / LONGITUDE from
    #   FLUX_OPS_CENTER_TOPOLOGY, which is edge-shaped and has none of those
    #   columns, so the query always errored.
    #
    #   The INSERT then targeted asset_id / asset_type / geom / status /
    #   voltage_kv, none of which exist on topology_connections_cache either.
    #
    # The real target table is EDGE-shaped and child -> parent:
    #   from_asset_id, to_asset_id, from_circuit_id, to_circuit_id,
    #   from_latitude, from_longitude, to_latitude, to_longitude,
    #   connection_type, last_updated
    # and carries exactly two connection_type values, 'feeds_to'
    # (transformer -> substation) and 'mounts' (pole -> transformer).
    # There is no geom column. Query the regenerated PRODUCTION tables directly
    # so the direction and the two edge types are explicit.
    sf_cursor = sf_conn.cursor()
    sf_cursor.execute("""
        SELECT t.TRANSFORMER_ID, t.SUBSTATION_ID, t.CIRCUIT_ID, NULL,
               t.LATITUDE, t.LONGITUDE, s.LATITUDE, s.LONGITUDE, 'feeds_to'
          FROM PRODUCTION.TRANSFORMER_METADATA t
          JOIN PRODUCTION.SUBSTATIONS s ON t.SUBSTATION_ID = s.SUBSTATION_ID
         WHERE t.LATITUDE IS NOT NULL AND s.LATITUDE IS NOT NULL
        UNION ALL
        SELECT p.POLE_ID, p.TRANSFORMER_ID, p.CIRCUIT_ID, t2.CIRCUIT_ID,
               p.LATITUDE, p.LONGITUDE, t2.LATITUDE, t2.LONGITUDE, 'mounts'
          FROM PRODUCTION.GRID_POLES_INFRASTRUCTURE p
          JOIN PRODUCTION.TRANSFORMER_METADATA t2 ON p.TRANSFORMER_ID = t2.TRANSFORMER_ID
         WHERE p.LATITUDE IS NOT NULL AND t2.LATITUDE IS NOT NULL
    """)

    rows = sf_cursor.fetchall()
    row_count = len(rows)
    print(f"  Read {row_count:,} edges from Snowflake")
    _guard_nonempty(rows, "PRODUCTION.TRANSFORMER_METADATA + GRID_POLES_INFRASTRUCTURE",
                    "public.topology_connections_cache", allow_empty)

    # Write to Postgres. Use one transaction so a failure leaves the previous
    # contents intact rather than an empty table.
    pg_conn.autocommit = False
    pg_cursor = pg_conn.cursor()
    try:
        pg_cursor.execute("TRUNCATE TABLE topology_connections_cache;")
        execute_batch(pg_cursor, """
            INSERT INTO topology_connections_cache
              (from_asset_id, to_asset_id, from_circuit_id, to_circuit_id,
               from_latitude, from_longitude, to_latitude, to_longitude,
               connection_type, last_updated)
            VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, NOW())
        """, rows, page_size=batch_size)
        pg_conn.commit()
    except Exception:
        pg_conn.rollback()
        raise
    finally:
        pg_cursor.close()

    elapsed = time.time() - start_time
    print(f"  Synced {row_count:,} edges in {elapsed:.1f}s")

    sf_cursor.close()

    return row_count



def sync_vegetation(sf_conn, pg_conn, batch_size: int = 5000, allow_empty: bool = False):
    """
    Sync vegetation risk data from Snowflake to Postgres.

    Source: FLUX_DB.APPLICATIONS.VEGETATION_RISK_ENHANCED
    Target: public.vegetation_risk

    DO NOT RUN THIS AS-IS. Verified 2026-07-29: the Snowflake source holds 0 rows
    and the Postgres target holds 49,265 that were loaded from CSV, so Postgres is
    the only copy. _guard_nonempty will refuse the sync rather than wipe it. Populate
    VEGETATION_RISK_ENHANCED first, or reverse the direction and treat Postgres as
    the source.
    """
    print("Syncing vegetation...")
    start_time = time.time()

    # 2026-07-29 -- as with sync_topology, both sides were wrong. The SELECT asked
    # for HEALTH_SCORE / COMPOSITE_RISK / FALL_ZONE_M / NEAREST_POWERLINE_ID /
    # NEAREST_POWERLINE_DISTANCE_M / ENCROACHMENT_CATEGORY, none of which exist on
    # VEGETATION_RISK_ENHANCED, and the INSERT targeted a table named
    # vegetation_risk_cache, which does not exist in Postgres -- the real table is
    # public.vegetation_risk. Columns below are verified against both catalogs.
    sf_cursor = sf_conn.cursor()
    sf_cursor.execute("""
        SELECT 
            TREE_ID,
            LATITUDE,
            LONGITUDE,
            HEIGHT_M,
            CANOPY_RADIUS_M,
            TREE_CLASS,
            SPECIES,
            RISK_SCORE,
            RISK_LEVEL,
            DISTANCE_TO_LINE_M,
            NEAREST_LINE_ID,
            NEAREST_LINE_VOLTAGE_KV,
            CLEARANCE_DEFICIT_M,
            YEARS_TO_ENCROACHMENT,
            DATA_SOURCE
        FROM APPLICATIONS.VEGETATION_RISK_ENHANCED
        WHERE LATITUDE IS NOT NULL AND LONGITUDE IS NOT NULL
    """)

    rows = sf_cursor.fetchall()
    row_count = len(rows)
    print(f"  Read {row_count:,} rows from Snowflake")
    _guard_nonempty(rows, "APPLICATIONS.VEGETATION_RISK_ENHANCED",
                    "public.vegetation_risk", allow_empty)

    pg_conn.autocommit = False
    pg_cursor = pg_conn.cursor()
    try:
        pg_cursor.execute("TRUNCATE TABLE vegetation_risk;")
        execute_batch(pg_cursor, """
            INSERT INTO vegetation_risk
              (tree_id, latitude, longitude, height_m, canopy_radius_m,
               class, subtype, risk_score, risk_level, distance_to_line_m,
               nearest_line_id, nearest_line_voltage_kv, clearance_deficit_m,
               years_to_encroachment, data_source, geom)
            VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s,
                    ST_SetSRID(ST_MakePoint(%s, %s), 4326))
        """, [r + (r[2], r[1]) for r in rows], page_size=batch_size)
        pg_conn.commit()
    except Exception:
        pg_conn.rollback()
        raise
    finally:
        pg_cursor.close()

    elapsed = time.time() - start_time
    print(f"  Synced {row_count:,} rows in {elapsed:.1f}s")

    sf_cursor.close()

    return row_count


def sync_transformers(sf_conn, pg_conn, batch_size: int = 5000, allow_empty: bool = False):
    """
    Sync transformer metadata from Snowflake to Postgres.

    Source: FLUX_DB.PRODUCTION.TRANSFORMER_METADATA
    Target: public.transformers
    """
    print("Syncing transformers...")
    start_time = time.time()

    # 2026-07-29 -- same defect class. RATED_KVA, TRANSFORMER_AGE_YEARS,
    # INSTALLATION_DATE and STATUS do not exist on TRANSFORMER_METADATA (they are
    # CAPACITY_KVA and INSTALL_YEAR), and the Postgres target is public.transformers,
    # not transformers_spatial. public.transformers has no geom column. There is no
    # source for location_area, so it is left NULL rather than invented; feeder_id
    # is CIRCUIT_ID, which is the feeder key in this model.
    sf_cursor = sf_conn.cursor()
    sf_cursor.execute("""
        SELECT 
            TRANSFORMER_ID,
            LATITUDE,
            LONGITUDE,
            SUBSTATION_ID,
            CAPACITY_KVA,
            INSTALL_YEAR,
            HEALTH_SCORE,
            YEAR(CURRENT_DATE) - INSTALL_YEAR AS AGE_YEARS,
            CIRCUIT_ID
        FROM PRODUCTION.TRANSFORMER_METADATA
        WHERE LATITUDE IS NOT NULL AND LONGITUDE IS NOT NULL
    """)

    rows = sf_cursor.fetchall()
    row_count = len(rows)
    print(f"  Read {row_count:,} rows from Snowflake")
    _guard_nonempty(rows, "PRODUCTION.TRANSFORMER_METADATA",
                    "public.transformers", allow_empty)

    pg_conn.autocommit = False
    pg_cursor = pg_conn.cursor()
    try:
        pg_cursor.execute("TRUNCATE TABLE transformers;")
        execute_batch(pg_cursor, """
            INSERT INTO transformers
              (transformer_id, latitude, longitude, substation_id, rated_kva,
               install_year, health_score, age_years, location_area, feeder_id)
            VALUES (%s, %s, %s, %s, %s, %s, %s, %s, NULL, %s)
        """, rows, page_size=batch_size)
        pg_conn.commit()
    except Exception:
        pg_conn.rollback()
        raise
    finally:
        pg_cursor.close()

    elapsed = time.time() - start_time
    print(f"  Synced {row_count:,} rows in {elapsed:.1f}s")

    sf_cursor.close()

    return row_count



def verify_sync(pg_conn):
    """Verify sync results."""
    print("\nVerifying sync...")
    
    tables = [
        "topology_connections_cache",
        "vegetation_risk",
        "transformers"
    ]
    
    pg_cursor = pg_conn.cursor()
    
    for table in tables:
        pg_cursor.execute(f"SELECT COUNT(*) FROM {table}")
        count = pg_cursor.fetchone()[0]
        print(f"  {table}: {count:,} rows")
    
    pg_cursor.close()


def main():
    parser = argparse.ArgumentParser(description="Sync Snowflake data to Postgres")
    parser.add_argument("--table", choices=["topology", "vegetation", "transformers", "all"],
                        default="all", help="Table to sync")
    parser.add_argument("--batch-size", type=int, default=5000,
                        help="Batch size for inserts")
    args = parser.parse_args()
    
    print("=" * 60)
    print("Flux Operations Center - Snowflake to Postgres Sync")
    print("=" * 60)
    print()
    
    # Connect to both databases
    print("Connecting to Snowflake...")
    try:
        sf_conn = get_snowflake_connection()
        print("  Connected to Snowflake")
    except Exception as e:
        print(f"ERROR: Failed to connect to Snowflake: {e}")
        sys.exit(1)
    
    print("Connecting to Postgres...")
    try:
        pg_conn = get_postgres_connection()
        print("  Connected to Postgres")
    except Exception as e:
        print(f"ERROR: Failed to connect to Postgres: {e}")
        sf_conn.close()
        sys.exit(1)
    
    print()
    
    try:
        # Sync requested tables
        if args.table in ["topology", "all"]:
            sync_topology(sf_conn, pg_conn, args.batch_size)
        
        if args.table in ["vegetation", "all"]:
            sync_vegetation(sf_conn, pg_conn, args.batch_size)
        
        if args.table in ["transformers", "all"]:
            sync_transformers(sf_conn, pg_conn, args.batch_size)
        
        # Verify
        verify_sync(pg_conn)
        
        print("\nSync complete!")
        print("\nNOTE: For production, use Snowflake stored procedures for scheduled sync.")
        print("See docs/POSTGRES_SYNC_RELIABILITY.md")
        
    finally:
        sf_conn.close()
        pg_conn.close()


if __name__ == "__main__":
    main()
