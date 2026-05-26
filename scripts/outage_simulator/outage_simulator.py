#!/usr/bin/env python3
"""
FLUX SCADA Outage Simulator

Inserts realistic outage events into FLUX_OPS_POSTGRES.public.outages at
controlled intervals. Geo is sourced from live substations table.

Usage:
  python outage_simulator.py --scenario storm_sweep --rate 6
  python outage_simulator.py --scenario cascading --rate 2 --duration 10
  python outage_simulator.py --dry-run --scenario isolated --rate 1 --duration 0.1
"""
import argparse
import asyncio
import logging
import os
import random
import signal
import sys
from datetime import datetime, timedelta, timezone
from typing import Dict, List, Optional, Tuple

import asyncpg

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s %(levelname)s %(message)s",
    datefmt="%Y-%m-%dT%H:%M:%SZ",
)
logger = logging.getLogger("outage_simulator")

# ── Weighted cause distributions per scenario ──────────────────────────────
CAUSES: Dict[str, List[Tuple[str, int]]] = {
    "storm_sweep": [("STORM", 60), ("TREE_CONTACT", 25), ("EQUIPMENT_FAILURE", 15)],
    "random": [("EQUIPMENT_FAILURE", 40), ("ANIMAL_CONTACT", 30), ("UNKNOWN", 30)],
    "cascading": [("EQUIPMENT_FAILURE", 70), ("OVERLOAD", 20), ("UNKNOWN", 10)],
    "isolated": [("VEHICLE_ACCIDENT", 50), ("EQUIPMENT_FAILURE", 30), ("ANIMAL_CONTACT", 20)],
}

SEVERITIES = ["LOW", "MEDIUM", "HIGH", "CRITICAL"]
SEVERITY_WEIGHTS_DEFAULT = [40, 35, 20, 5]
SEVERITY_WEIGHTS_CASCADING = [10, 25, 40, 25]

# Resolution time distributions (minutes): (mean, stddev)
RESOLUTION_DIST: Dict[str, Tuple[float, float]] = {
    "CRITICAL": (90.0, 30.0),
    "HIGH": (60.0, 20.0),
    "MEDIUM": (35.0, 15.0),
    "LOW": (20.0, 8.0),
}


def weighted_choice(choices: List[Tuple[str, int]]) -> str:
    total = sum(w for _, w in choices)
    r = random.uniform(0, total)
    for val, w in choices:
        r -= w
        if r <= 0:
            return val
    return choices[-1][0]


def customers_for_severity(sev: str) -> int:
    ranges: Dict[str, Tuple[int, int]] = {
        "LOW": (10, 50),
        "MEDIUM": (51, 300),
        "HIGH": (301, 1000),
        "CRITICAL": (1001, 5000),
    }
    lo, hi = ranges[sev]
    return random.randint(lo, hi)


async def create_pg_pool(args: argparse.Namespace) -> asyncpg.Pool:
    return await asyncpg.create_pool(
        host=args.pg_host,
        port=args.pg_port,
        database=args.pg_database,
        user=args.pg_user,
        password=args.pg_password,
        ssl="require",
        min_size=1,
        max_size=3,
    )


async def load_substations(pool: asyncpg.Pool) -> List[dict]:
    async with pool.acquire() as conn:
        rows = await conn.fetch(
            "SELECT substation_id, substation_name, latitude, longitude "
            "FROM public.substations "
            "WHERE operational_status = 'ACTIVE' OR operational_status IS NULL"
        )
        return [dict(r) for r in rows]


# N1 FIX: no dead `args` param — scenario_name is explicit
async def spawn_outage(
    pool: Optional[asyncpg.Pool],
    sub: dict,
    scenario_name: str,
    dry_run: bool = False,
) -> str:
    """INSERT one outage row; trigger fires NOTIFY automatically.

    Mi1+N1 fixed: uses explicit scenario_name string, no dead args param.
    In dry-run mode, prints 'would insert' lines without touching the DB.
    """
    cause_choices = CAUSES.get(scenario_name, CAUSES["random"])
    cause = weighted_choice(cause_choices)
    weights = (
        SEVERITY_WEIGHTS_CASCADING
        if scenario_name == "cascading"
        else SEVERITY_WEIGHTS_DEFAULT
    )
    severity_val = random.choices(SEVERITIES, weights=weights)[0]
    customers = customers_for_severity(severity_val)
    mean, std = RESOLUTION_DIST[severity_val]
    resolution_minutes = max(5, int(random.gauss(mean, std)))
    estimated_restoration = datetime.now(timezone.utc) + timedelta(minutes=resolution_minutes)

    # Jitter geo slightly from substation centroid (realistic: fault may be on feeder)
    lat = sub["latitude"] + random.gauss(0, 0.005)
    lon = sub["longitude"] + random.gauss(0, 0.007)

    if dry_run:
        fake_id = f"dry-{random.randint(100000, 999999)}"
        logger.info(
            "would insert outage_id=%s severity=%s cause=%s customers=%d "
            "substation=%s scenario=%s lat=%.4f lon=%.4f",
            fake_id,
            severity_val,
            cause,
            customers,
            sub["substation_id"],
            scenario_name,  # Mi1 FIX: always the actual scenario name
            lat,
            lon,
        )
        return fake_id

    async with pool.acquire() as conn:  # type: ignore[union-attr]
        row = await conn.fetchrow(
            """INSERT INTO public.outages
               (latitude, longitude, substation_id, cause, severity,
                customers_affected, estimated_restoration_time, scenario, status)
               VALUES ($1,$2,$3,$4,$5,$6,$7,$8,'ACTIVE')
               RETURNING outage_id""",
            lat,
            lon,
            sub["substation_id"],
            cause,
            severity_val,
            customers,
            estimated_restoration,
            scenario_name,  # Mi1 FIX: always the actual scenario name
        )
        outage_id = str(row["outage_id"])

    logger.info(
        "spawned outage_id=%s severity=%s cause=%s customers=%d "
        "substation=%s scenario=%s",
        outage_id[:8],
        severity_val,
        cause,
        customers,
        sub["substation_id"],
        scenario_name,  # Mi1 FIX: always the actual scenario name
    )
    return outage_id


async def resolve_outage(
    pool: Optional[asyncpg.Pool],
    outage_id: str,
    dry_run: bool = False,
) -> None:
    if dry_run:
        logger.info("would resolve outage_id=%s", outage_id[:8])
        return
    async with pool.acquire() as conn:  # type: ignore[union-attr]
        await conn.execute(
            "UPDATE public.outages "
            "SET status='RESOLVED', resolved_time=now(), updated_at=now() "
            "WHERE outage_id=$1",
            outage_id,
        )
    logger.info("resolved outage_id=%s", outage_id[:8])


# ── Scenario engines ────────────────────────────────────────────────────────

# N1 FIX: scenario_name is an explicit param in all runners; no dead `args`


async def run_random(
    pool: Optional[asyncpg.Pool],
    substations: List[dict],
    scenario_name: str,
    rate: float,
    stop: asyncio.Event,
    dry_run: bool = False,
) -> None:
    """Background outages randomly distributed at the given rate (outages/min)."""
    interval = 60.0 / rate
    pending: Dict[str, datetime] = {}
    while not stop.is_set():
        now = datetime.now(timezone.utc)
        due = [oid for oid, t in list(pending.items()) if t <= now]
        for oid in due:
            await resolve_outage(pool, oid, dry_run=dry_run)
            del pending[oid]
        sub = random.choice(substations)
        oid = await spawn_outage(pool, sub, scenario_name, dry_run=dry_run)
        mean, std = RESOLUTION_DIST["MEDIUM"]
        resolve_at = now + timedelta(minutes=max(5, int(random.gauss(mean, std))))
        pending[oid] = resolve_at
        try:
            await asyncio.wait_for(
                stop.wait(), timeout=interval * random.uniform(0.5, 1.5)
            )
        except asyncio.TimeoutError:
            pass


async def run_storm_sweep(
    pool: Optional[asyncpg.Pool],
    substations: List[dict],
    scenario_name: str,
    rate: float,
    stop: asyncio.Event,
    dry_run: bool = False,
) -> None:
    """Sequential wave through substations simulating storm sweep."""
    interval = 60.0 / rate
    pending: Dict[str, datetime] = {}
    idx = 0
    while not stop.is_set():
        now = datetime.now(timezone.utc)
        due = [oid for oid, t in list(pending.items()) if t <= now]
        for oid in due:
            await resolve_outage(pool, oid, dry_run=dry_run)
            del pending[oid]
        sub = substations[idx % len(substations)]
        idx += 1
        oid = await spawn_outage(pool, sub, scenario_name, dry_run=dry_run)
        mean, std = RESOLUTION_DIST["HIGH"]
        pending[oid] = now + timedelta(minutes=max(10, int(random.gauss(mean, std))))
        try:
            await asyncio.wait_for(stop.wait(), timeout=interval)
        except asyncio.TimeoutError:
            pass


async def run_cascading(
    pool: Optional[asyncpg.Pool],
    substations: List[dict],
    scenario_name: str,
    rate: float,
    stop: asyncio.Event,
    dry_run: bool = False,
) -> None:
    """Cascading failure: anchor substation fails, then neighbors cascade."""
    interval = 60.0 / rate
    pending: Dict[str, datetime] = {}
    anchor = random.choice(substations)
    cascade_queue = [anchor] + random.sample(substations, min(8, len(substations) - 1))
    step = 0
    while not stop.is_set():
        now = datetime.now(timezone.utc)
        due = [oid for oid, t in list(pending.items()) if t <= now]
        for oid in due:
            await resolve_outage(pool, oid, dry_run=dry_run)
            del pending[oid]
        sub = cascade_queue[step % len(cascade_queue)]
        step += 1
        oid = await spawn_outage(pool, sub, scenario_name, dry_run=dry_run)
        mean, std = RESOLUTION_DIST["CRITICAL"]
        pending[oid] = now + timedelta(minutes=max(20, int(random.gauss(mean, std))))
        # Faster at start of cascade, slower as it propagates
        timeout = interval * (0.8 if step < 3 else 1.2)
        try:
            await asyncio.wait_for(stop.wait(), timeout=timeout)
        except asyncio.TimeoutError:
            pass


async def run_isolated(
    pool: Optional[asyncpg.Pool],
    substations: List[dict],
    scenario_name: str,
    rate: float,
    stop: asyncio.Event,
    dry_run: bool = False,
) -> None:
    """Single one-off equipment failure at a random circuit.

    Mi1 FIX: scenario_name='isolated' is passed explicitly — never the
    loop variable from run_random which would have defaulted to 'random'.
    """
    sub = random.choice(substations)
    # Mi1 FIX: scenario_name is 'isolated' (passed by caller), not a loop default
    oid = await spawn_outage(pool, sub, scenario_name, dry_run=dry_run)

    mean, std = RESOLUTION_DIST["HIGH"]
    resolution_minutes = max(5, int(random.gauss(mean, std)))
    resolve_time = datetime.now(timezone.utc) + timedelta(minutes=resolution_minutes)

    logger.info(
        "isolated outage %s scheduled to resolve in %.0f min; waiting...",
        oid[:8],
        resolution_minutes,
    )

    # Wait for resolution time or stop signal
    while not stop.is_set():
        now = datetime.now(timezone.utc)
        remaining = (resolve_time - now).total_seconds()
        if remaining <= 0:
            await resolve_outage(pool, oid, dry_run=dry_run)
            break
        try:
            await asyncio.wait_for(stop.wait(), timeout=min(10.0, remaining))
        except asyncio.TimeoutError:
            pass

    # Isolated scenario is complete; signal main to exit
    stop.set()


async def main() -> None:
    parser = argparse.ArgumentParser(description="FLUX SCADA Outage Simulator")
    parser.add_argument(
        "--scenario",
        choices=["storm_sweep", "random", "cascading", "isolated"],
        default="random",
        help="Simulation scenario (default: random)",
    )
    parser.add_argument(
        "--rate",
        type=float,
        default=6.0,
        help="Target outages per minute (default: 6)",
    )
    parser.add_argument(
        "--duration",
        type=float,
        default=30.0,
        help="Run for N minutes then stop (0 = run until Ctrl+C; default: 30)",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Print 'would insert/resolve' lines without writing to DB",
    )
    parser.add_argument(
        "--pg-host",
        default=os.environ.get(
            "PG_HOST",
            "73ln3c2u3valnms7n6zpq376ji.sfsenorthamerica-abannerjee-aws1"
            ".us-east-1.aws.postgres.snowflake.app",
        ),
        help="PostgreSQL host (env: PG_HOST)",
    )
    parser.add_argument(
        "--pg-port",
        type=int,
        default=int(os.environ.get("PG_PORT", "5432")),
        help="PostgreSQL port (env: PG_PORT, default: 5432)",
    )
    parser.add_argument(
        "--pg-database",
        default=os.environ.get("PG_DATABASE", "postgres"),
        help="PostgreSQL database (env: PG_DATABASE, default: postgres)",
    )
    parser.add_argument(
        "--pg-user",
        default=os.environ.get("PG_USER", "snowflake_admin"),
        help="PostgreSQL user (env: PG_USER, default: snowflake_admin)",
    )
    parser.add_argument(
        "--pg-password",
        default=os.environ.get("PG_PASSWORD", ""),
        help="PostgreSQL password (env: PG_PASSWORD)",
    )
    args = parser.parse_args()

    # ── Pool setup ────────────────────────────────────────────────────────
    pool: Optional[asyncpg.Pool] = None
    if args.dry_run:
        logger.info("DRY RUN — no database writes")
        substations: List[dict] = [
            {
                "substation_id": f"SUB-DRY-{i:03d}",
                "substation_name": f"Dry Substation {i}",
                "latitude": 29.76 + i * 0.015,
                "longitude": -95.37 + i * 0.012,
            }
            for i in range(10)
        ]
    else:
        pool = await create_pg_pool(args)
        substations = await load_substations(pool)

    if not substations:
        logger.error("no substations found in public.substations — cannot simulate")
        sys.exit(1)

    logger.info(
        "loaded %d substations  scenario=%s  rate=%.1f/min  "
        "duration=%s  dry_run=%s",
        len(substations),
        args.scenario,
        args.rate,
        f"{args.duration:.1f}min" if args.duration > 0 else "unbounded",
        args.dry_run,
    )

    # ── Signal handling ───────────────────────────────────────────────────
    stop = asyncio.Event()

    def handle_signal(sig: int, _frame: object) -> None:
        logger.info("stopping (signal %d)...", sig)
        stop.set()

    signal.signal(signal.SIGINT, handle_signal)
    signal.signal(signal.SIGTERM, handle_signal)

    # ── Dispatch scenario runner ──────────────────────────────────────────
    runners = {
        "storm_sweep": run_storm_sweep,
        "random": run_random,
        "cascading": run_cascading,
        "isolated": run_isolated,
    }

    # N1 FIX: scenario_name passed explicitly; runner signature has no dead `args`
    runner_task = asyncio.create_task(
        runners[args.scenario](
            pool,
            substations,
            args.scenario,  # N1 FIX: explicit scenario_name, not `args` object
            args.rate,
            stop,
            dry_run=args.dry_run,
        )
    )

    if args.duration > 0:
        await asyncio.sleep(args.duration * 60.0)  # minutes → seconds
        stop.set()

    await runner_task

    if pool is not None:
        await pool.close()

    logger.info("simulator stopped.")


if __name__ == "__main__":
    asyncio.run(main())
