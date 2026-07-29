#!/usr/bin/env python3
"""
NOTIFY/LISTEN E2E test using asyncpg — TDD red phase.

Connects to FLUX_OPS_POSTGRES, adds a listener on `outages_chan`,
inserts a synthetic row, and asserts the callback fires within 5s.

Expected state NOW: FAIL (public.outages table does not exist).
Expected state AFTER P3: PASS.

Usage:
    python3 tests/test_listen_notify.py
"""

import asyncio
import os
import sys
import pathlib

try:
    import asyncpg
except ImportError:
    print("FAIL: asyncpg not installed — run: pip install asyncpg")
    sys.exit(1)


# ── Connection details (read .pgpass) ────────────────────────────────────────
PG_HOST = (
    "73ln3c2u3valnms7n6zpq376ji"
    ".sfsenorthamerica-abannerjee-aws1"
    ".us-east-1.aws.postgres.snowflake.app"
)
PG_PORT = 5432
PG_DB = "postgres"
PG_USER = "snowflake_admin"
PG_SSL = "require"
HOST_PREFIX = "73ln3c2u3valnms7n6zpq376ji"


def _read_pgpass_password() -> str:
    """Extract password for FLUX_OPS_POSTGRES from ~/.pgpass."""
    pgpass = pathlib.Path.home() / ".pgpass"
    if not pgpass.exists():
        return ""
    for line in pgpass.read_text().splitlines():
        if HOST_PREFIX in line:
            parts = line.strip().split(":")
            if len(parts) == 5:
                return parts[4]
    return ""


# ── Main test coroutine ──────────────────────────────────────────────────────

async def test_listen_notify() -> bool:
    """
    Returns True (PASS) if a NOTIFY is received within 5s after INSERT.
    Returns False (FAIL) otherwise.
    """
    password = _read_pgpass_password()
    if not password:
        print("FAIL: No .pgpass entry found for host prefix", HOST_PREFIX)
        return False

    # ── Shared event: set when notification arrives ──────────────────────────
    notification_received = asyncio.Event()
    received_payload: dict = {}

    def on_notify(connection, pid, channel, payload):
        received_payload["channel"] = channel
        received_payload["payload"] = payload
        received_payload["pid"] = pid
        notification_received.set()

    # ── Open DEDICATED connection for LISTEN (not pool — asyncpg requirement) ─
    try:
        listen_conn = await asyncpg.connect(
            host=PG_HOST,
            port=PG_PORT,
            database=PG_DB,
            user=PG_USER,
            password=password,
            ssl=PG_SSL,
            command_timeout=10,
        )
    except Exception as exc:
        print(f"FAIL: Could not connect to {PG_HOST}: {exc}")
        return False

    try:
        await listen_conn.add_listener("outages_chan", on_notify)

        # ── Open second connection for INSERT ────────────────────────────────
        try:
            insert_conn = await asyncpg.connect(
                host=PG_HOST,
                port=PG_PORT,
                database=PG_DB,
                user=PG_USER,
                password=password,
                ssl=PG_SSL,
                command_timeout=10,
            )
        except Exception as exc:
            print(f"FAIL: Could not open insert connection: {exc}")
            return False

        inserted_id = None
        try:
            # This INSERT will FAIL today because public.outages doesn't exist.
            # After P3.1 it will succeed and the trigger will fire NOTIFY.
            row = await insert_conn.fetchrow(
                """
                INSERT INTO public.outages
                    (status, cause, severity, customers_affected,
                     lat, lon, scenario)
                VALUES
                    ('ACTIVE', 'EQUIPMENT_FAILURE', 'MEDIUM', 99,
                     29.7604, -95.3698, 'test_listen_notify')
                RETURNING outage_id
                """,
            )
            inserted_id = row["outage_id"]
            print(f"  Inserted outage_id={inserted_id}, waiting for NOTIFY...")
        except Exception as exc:
            print(f"FAIL: INSERT into public.outages failed: {exc}")
            return False
        finally:
            await insert_conn.close()

        # ── Wait up to 5s for notification ───────────────────────────────────
        try:
            await asyncio.wait_for(notification_received.wait(), timeout=5.0)
        except asyncio.TimeoutError:
            print("FAIL: No NOTIFY received on 'outages_chan' within 5s")
            return False

        print(
            f"  Notification received: channel={received_payload.get('channel')} "
            f"payload={str(received_payload.get('payload', ''))[:120]}"
        )

        # ── Clean up test row ─────────────────────────────────────────────────
        if inserted_id is not None:
            try:
                clean_conn = await asyncpg.connect(
                    host=PG_HOST,
                    port=PG_PORT,
                    database=PG_DB,
                    user=PG_USER,
                    password=password,
                    ssl=PG_SSL,
                    command_timeout=10,
                )
                await clean_conn.execute(
                    "DELETE FROM public.outages WHERE scenario = 'test_listen_notify'"
                )
                await clean_conn.close()
            except Exception:
                pass  # cleanup failure is non-fatal

        return True

    finally:
        try:
            await listen_conn.remove_listener("outages_chan", on_notify)
        except Exception:
            pass
        await listen_conn.close()


def main() -> None:
    print("=" * 60)
    print("Test: asyncpg LISTEN/NOTIFY on outages_chan")
    print("=" * 60)

    passed = asyncio.run(test_listen_notify())

    print()
    if passed:
        print("PASS: NOTIFY received within 5s of INSERT")
        sys.exit(0)
    else:
        print("FAIL: See message above")
        sys.exit(1)


if __name__ == "__main__":
    main()
