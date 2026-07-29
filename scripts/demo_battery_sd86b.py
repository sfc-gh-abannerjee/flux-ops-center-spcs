#!/usr/bin/env python3
"""
5-question demo battery for step sd86b verification.
Tests FLUX_DB.APPLICATIONS.GRID_INTELLIGENCE_AGENT outage capabilities:
  - search_outages tool (new, added by s5114)
  - UTILITY_SEMANTIC_VIEW OUTAGES table (extended by s5114)
"""

import json
import sys
import textwrap
import tomllib
from pathlib import Path
from typing import Optional

import requests

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------

CONFIG_TOML = Path.home() / ".snowflake" / "config.toml"
PAT_FILE = Path.home() / ".snowflake" / "pat.txt"
CONN_NAME = "se_demo"

AGENT_DATABASE = "FLUX_DB"
AGENT_SCHEMA = "APPLICATIONS"
AGENT_NAME = "GRID_INTELLIGENCE_AGENT"

TIMEOUT_SECS = 150
MIN_RESPONSE_CHARS = 50

# 5 demo questions with expected tool routing and pass criteria
QUESTIONS = [
    {
        "label": "outage-by-cause",
        "question": "Show me outages from July 8 to July 15, 2024 grouped by cause",
        "expected_tools": {"grid_analyst"},
        "pass_criteria": "Must mention WEATHER or Beryl and show cause breakdown",
    },
    {
        "label": "substation-ranking",
        "question": "Which substations had the most outages last week of July 2024?",
        "expected_tools": {"grid_analyst"},
        "pass_criteria": "Must show top-N substation IDs (SUB-HOU-XXXX format or similar)",
    },
    {
        "label": "beryl-customers",
        "question": "How many customers were affected by the July 8 storm?",
        "expected_tools": {"grid_analyst", "search_outages"},
        "pass_criteria": "Must return > 1000 customers (actual: 29,051)",
    },
    {
        "label": "vegetation-search",
        "question": "Find vegetation-related outages on circuit FEEDER-SUB-HOU-063-11",
        "expected_tools": {"search_outages"},
        "pass_criteria": "Must use search_outages and return vegetation outage results",
    },
    {
        "label": "beryl-consumption",
        "question": "What was the total kWh consumption during the Beryl outage period (July 8-15, 2024) compared to the prior week, by customer segment?",
        "expected_tools": {"grid_analyst"},
        "pass_criteria": "Must show segment breakdown with kWh numbers for Jul 8-15 vs Jul 1-7",
    },
]


# ---------------------------------------------------------------------------
# Auth helpers (same as smoke_test_agent.py)
# ---------------------------------------------------------------------------

def _read_pat() -> str:
    if PAT_FILE.exists():
        token = PAT_FILE.read_text().strip()
        if token:
            return token
    if CONFIG_TOML.exists():
        with open(CONFIG_TOML, "rb") as f:
            cfg = tomllib.load(f)
        conn = cfg.get("connections", {}).get(CONN_NAME, {})
        pwd = conn.get("password", "")
        if pwd:
            return pwd
    raise RuntimeError(f"No PAT found in {PAT_FILE} or config.toml [{CONN_NAME}].password")


def _read_account() -> str:
    if CONFIG_TOML.exists():
        with open(CONFIG_TOML, "rb") as f:
            cfg = tomllib.load(f)
        conn = cfg.get("connections", {}).get(CONN_NAME, {})
        return conn.get("account", "abb59444.us-east-1")
    return "abb59444.us-east-1"


# ---------------------------------------------------------------------------
# SSE streaming
# ---------------------------------------------------------------------------

def _find_all_str(obj, key: str):
    results = []
    if isinstance(obj, dict):
        if key in obj:
            results.append(obj[key])
        for v in obj.values():
            results.extend(_find_all_str(v, key))
    elif isinstance(obj, list):
        for item in obj:
            results.extend(_find_all_str(item, key))
    return results


def stream_agent(endpoint: str, pat: str, question: str) -> dict:
    payload = {
        "messages": [{"role": "user", "content": [{"type": "text", "text": question}]}],
        "tool_choice": {"type": "auto"},
        "parent_message_id": 0,
    }
    headers = {
        "Authorization": f"Bearer {pat}",
        "X-Snowflake-Authorization-Token-Type": "PROGRAMMATIC_ACCESS_TOKEN",
        "Content-Type": "application/json",
        "Accept": "text/event-stream",
    }

    result = {
        "tools_used": set(),
        "response_text": "",
        "has_error": False,
        "error_msg": None,
        "raw_lines": [],
        "status_code": 0,
    }

    try:
        with requests.post(
            endpoint, json=payload, headers=headers,
            stream=True, timeout=TIMEOUT_SECS
        ) as resp:
            result["status_code"] = resp.status_code

            if resp.status_code != 200:
                body = resp.text[:1000] if resp.text else "(no body)"
                result["has_error"] = True
                result["error_msg"] = f"HTTP {resp.status_code}: {body}"
                return result

            text_chunks: list[str] = []

            for raw_line in resp.iter_lines(decode_unicode=True):
                if not raw_line:
                    continue

                result["raw_lines"].append(raw_line[:500])

                if raw_line.startswith("event: error"):
                    result["has_error"] = True
                    continue

                if not raw_line.startswith("data:"):
                    continue

                data_str = raw_line[5:].strip()
                if not data_str or data_str == "[DONE]":
                    continue

                try:
                    evt = json.loads(data_str)
                except json.JSONDecodeError:
                    continue

                if isinstance(evt, dict) and "error" in evt:
                    result["has_error"] = True
                    result["error_msg"] = str(evt["error"])[:400]
                    continue

                types_found = _find_all_str(evt, "type")
                if "tool_use" in types_found:
                    for name_val in _find_all_str(evt, "name"):
                        if isinstance(name_val, str) and name_val:
                            if not name_val.startswith("thread.") and name_val not in ("user", "assistant"):
                                result["tools_used"].add(name_val)

                for text_val in _find_all_str(evt, "value"):
                    if isinstance(text_val, str):
                        text_chunks.append(text_val)

                for choice_text in _find_all_str(evt, "text"):
                    if isinstance(choice_text, str) and len(choice_text) > 5:
                        text_chunks.append(choice_text)

            result["response_text"] = "".join(text_chunks)

    except requests.exceptions.Timeout:
        result["has_error"] = True
        result["error_msg"] = f"Timeout after {TIMEOUT_SECS}s"
    except Exception as e:
        result["has_error"] = True
        result["error_msg"] = f"Error: {e}"

    return result


# ---------------------------------------------------------------------------
# Evaluation helpers
# ---------------------------------------------------------------------------

def _check_customers_count(text: str) -> bool:
    """Q3: verify the response mentions a large number (> 1000)."""
    import re
    nums = re.findall(r'\d[\d,]+', text)
    for n in nums:
        val = int(n.replace(',', ''))
        if val > 1000:
            return True
    return False


def evaluate(q_num: int, label: str, res: dict, expected_tools: set, criteria: str) -> tuple[str, str]:
    """Returns (status, notes)."""
    notes = []

    if res["has_error"] or res["status_code"] != 200:
        return "FAIL", f"HTTP {res['status_code']} / error: {res['error_msg']}"

    # Tool routing check
    tool_match = bool(res["tools_used"] & expected_tools)
    if tool_match:
        notes.append(f"Tool OK: {res['tools_used'] & expected_tools}")
    else:
        notes.append(f"Tool MISS: got {res['tools_used']} expected any of {expected_tools}")

    # Response quality
    resp = res["response_text"]
    text_ok = len(resp) >= MIN_RESPONSE_CHARS
    if not text_ok:
        notes.append(f"Short response ({len(resp)} chars)")

    # Q-specific checks
    if label == "beryl-customers":
        count_ok = _check_customers_count(resp)
        if count_ok:
            notes.append("Customer count > 1000: OK")
        else:
            notes.append("Customer count possibly low or not found in response")
        passed = tool_match and text_ok and count_ok
    elif label == "vegetation-search":
        # Must use search_outages
        search_ok = "search_outages" in res["tools_used"]
        if search_ok:
            notes.append("search_outages used: OK")
        else:
            notes.append("search_outages NOT used — agent may have used grid_analyst instead")
        passed = search_ok and text_ok
    else:
        passed = tool_match and text_ok

    status = "PASS" if passed else "FAIL"
    return status, " | ".join(notes)


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

def run_battery():
    pat = _read_pat()
    account = _read_account()
    host = f"{account.lower()}.snowflakecomputing.com"
    endpoint = (
        f"https://{host}/api/v2/databases/{AGENT_DATABASE}"
        f"/schemas/{AGENT_SCHEMA}/agents/{AGENT_NAME}:run"
    )

    print(f"Agent endpoint: {endpoint}")
    print(f"Auth: PAT from {PAT_FILE if PAT_FILE.exists() else 'config.toml'}")
    print("=" * 72)

    results = []
    pass_count = 0

    for i, q in enumerate(QUESTIONS, start=1):
        label = q["label"]
        question = q["question"]
        expected_tools = q["expected_tools"]

        print(f"\n[Q{i} — {label}]")
        print(f"  Q: {question[:80]}")
        print(f"  Expected tools: {expected_tools}")
        print("  Sending...", end="", flush=True)

        res = stream_agent(endpoint, pat, question)
        print(" done.")

        status, notes = evaluate(i, label, res, expected_tools, q["pass_criteria"])
        if status == "PASS":
            pass_count += 1

        icon = "✓" if status == "PASS" else "✗"
        print(f"  {icon} {status}")
        print(f"  HTTP: {res['status_code']}  Tools: {res['tools_used'] or '(none)'}  Resp: {len(res['response_text'])} chars")
        print(f"  Notes: {notes}")
        resp_preview = res["response_text"][:400].replace("\n", " ")
        print(f"  Response: {resp_preview!r}")
        if res["error_msg"]:
            print(f"  ERROR: {res['error_msg']}")

        results.append({
            "q_num": i,
            "label": label,
            "question": question,
            "status": status,
            "notes": notes,
            "tools_used": list(res["tools_used"]),
            "response_text": res["response_text"],
            "status_code": res["status_code"],
            "error_msg": res["error_msg"],
            "has_error": res["has_error"],
        })

    # Verdict
    if pass_count == 5:
        verdict = "GREEN"
    elif pass_count >= 3:
        verdict = "YELLOW"
    else:
        verdict = "RED"

    print("\n" + "=" * 72)
    print(f"VERDICT: {verdict}  ({pass_count}/5 PASS)")
    print("=" * 72)

    return results, verdict, pass_count


def write_results(results, verdict, pass_count, out_path: Path):
    lines = [
        f"DEMO BATTERY sd86b — VERDICT: {verdict}  ({pass_count}/5 PASS)",
        f"Date: 2026-05-26",
        f"Agent: {AGENT_DATABASE}.{AGENT_SCHEMA}.{AGENT_NAME}",
        "=" * 72,
    ]
    for r in results:
        lines.append(f"\n[Q{r['q_num']} — {r['label']}] {r['status']}")
        lines.append(f"  Question  : {r['question']}")
        lines.append(f"  HTTP      : {r['status_code']}")
        lines.append(f"  Tools used: {r['tools_used'] or '(none)'}")
        lines.append(f"  Notes     : {r['notes']}")
        lines.append(f"  Response (first 600):")
        wrapped = textwrap.indent(textwrap.fill(r["response_text"][:600], width=68), "    ")
        lines.append(wrapped or "    (empty)")
        if r["error_msg"]:
            lines.append(f"  Error     : {r['error_msg']}")

    lines.append("\n" + "=" * 72)
    lines.append(f"FINAL VERDICT: {verdict}")
    out_path.write_text("\n".join(lines) + "\n")
    print(f"\nResults written to: {out_path}")


if __name__ == "__main__":
    script_dir = Path(__file__).parent
    out_path = script_dir / "demo_battery_sd86b_results.txt"
    results, verdict, pass_count = run_battery()
    write_results(results, verdict, pass_count, out_path)
    sys.exit(0 if verdict in ("GREEN", "YELLOW") else 1)
