#!/usr/bin/env python3
"""
Smoke test for GRID_INTELLIGENCE_AGENT via bare REST / PAT.

Sends 3 questions, asserts per plan §A3:
  Q1 text-to-SQL  → tool_use == grid_analyst
  Q2 search       → tool_use in {search_customers, search_meters}
  Q3 docs         → tool_use == search_technical_docs

Verdict: 3/3 GREEN, 2/3 YELLOW, 0-1/3 RED.
Output written to smoke_test_results_2026_05_26.txt alongside this script.
"""

import json
import os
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

AGENT_DATABASE = "SNOWFLAKE_INTELLIGENCE"
AGENT_SCHEMA = "AGENTS"
AGENT_NAME = "GRID_INTELLIGENCE_AGENT"

QUESTIONS = [
    (
        "text-to-SQL",
        "How many transformers have current load above 80% of their rated capacity?",
        {"grid_analyst"},                         # expected tools (any of)
    ),
    (
        "search",
        "Find customers in zip code 77002 with high energy burden",
        {"search_customers", "search_meters"},
    ),
    (
        "docs",
        "What is the maintenance interval for distribution transformers per IEEE standards?",
        {"search_technical_docs"},
    ),
]

TIMEOUT_SECS = 120
MIN_RESPONSE_CHARS = 50


# ---------------------------------------------------------------------------
# Auth helpers
# ---------------------------------------------------------------------------

def _read_pat() -> str:
    """Read PAT token — prefer pat.txt (se_demo uses token_file_path), fall back to config.toml password."""
    if PAT_FILE.exists():
        token = PAT_FILE.read_text().strip()
        if token:
            return token

    # Fallback: password field in config.toml
    if CONFIG_TOML.exists():
        with open(CONFIG_TOML, "rb") as f:
            cfg = tomllib.load(f)
        conn = cfg.get("connections", {}).get(CONN_NAME, {})
        pwd = conn.get("password", "")
        if pwd:
            return pwd

    raise RuntimeError(
        f"No PAT found in {PAT_FILE} or config.toml [{CONN_NAME}].password"
    )


def _read_account() -> str:
    if CONFIG_TOML.exists():
        with open(CONFIG_TOML, "rb") as f:
            cfg = tomllib.load(f)
        conn = cfg.get("connections", {}).get(CONN_NAME, {})
        return conn.get("account", "abb59444.us-east-1")
    return "abb59444.us-east-1"


# ---------------------------------------------------------------------------
# SSE streaming + parsing
# ---------------------------------------------------------------------------

def _find_all_str(obj, key: str):
    """Recursively collect all values for a given key in a nested dict/list."""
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
    """
    POST to agent :run endpoint, stream SSE, return analysis dict:
      {
        "tools_used": set[str],
        "response_text": str,
        "has_error": bool,
        "error_msg": str | None,
        "raw_lines": list[str],   # truncated for logging
        "status_code": int,
      }
    """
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
                body = resp.text[:800] if resp.text else "(no body)"
                result["has_error"] = True
                result["error_msg"] = f"HTTP {resp.status_code}: {body}"
                return result

            text_chunks: list[str] = []

            for raw_line in resp.iter_lines(decode_unicode=True):
                if not raw_line:
                    continue

                result["raw_lines"].append(raw_line[:500])  # keep truncated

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

                # Error event embedded in data
                if isinstance(evt, dict) and "error" in evt:
                    result["has_error"] = True
                    result["error_msg"] = str(evt["error"])[:400]
                    continue

                # Collect tool names from any depth where type == "tool_use"
                types_found = _find_all_str(evt, "type")
                if "tool_use" in types_found:
                    # Grab tool names — they sit in tool_use.name or delta.content[].tool_use.name
                    for name_val in _find_all_str(evt, "name"):
                        if isinstance(name_val, str) and name_val:
                            # Filter out generic message/role fields
                            if not name_val.startswith("thread.") and name_val not in ("user", "assistant"):
                                result["tools_used"].add(name_val)

                # Collect text chunks from delta.content[].text.value
                for text_val in _find_all_str(evt, "value"):
                    if isinstance(text_val, str):
                        text_chunks.append(text_val)

                # Also check top-level content array pattern
                for choice_text in _find_all_str(evt, "text"):
                    if isinstance(choice_text, str) and len(choice_text) > 5:
                        text_chunks.append(choice_text)

            result["response_text"] = "".join(text_chunks)

    except requests.exceptions.Timeout:
        result["has_error"] = True
        result["error_msg"] = f"Timeout after {TIMEOUT_SECS}s"
    except requests.exceptions.ConnectionError as e:
        result["has_error"] = True
        result["error_msg"] = f"Connection error: {e}"
    except Exception as e:
        result["has_error"] = True
        result["error_msg"] = f"Unexpected error: {e}"

    return result


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

def run_smoke_test() -> tuple[list[dict], str]:
    """Run all 3 questions, return (results_list, verdict_str)."""
    pat = _read_pat()
    account = _read_account()
    host = f"{account.lower()}.snowflakecomputing.com"
    endpoint = (
        f"https://{host}/api/v2/databases/{AGENT_DATABASE}"
        f"/schemas/{AGENT_SCHEMA}/agents/{AGENT_NAME}:run"
    )

    print(f"Endpoint: {endpoint}")
    print(f"Auth:     PAT from {PAT_FILE if PAT_FILE.exists() else 'config.toml'}")
    print("=" * 70)

    all_results = []
    pass_count = 0

    for i, (label, question, expected_tools) in enumerate(QUESTIONS, start=1):
        print(f"\n[Q{i} — {label}]")
        print(f"  Question: {question}")
        print("  Sending... ", end="", flush=True)

        res = stream_agent(endpoint, pat, question)
        print("done.")

        # --- assertions ---
        tool_match = bool(res["tools_used"] & expected_tools)
        text_ok = len(res["response_text"]) >= MIN_RESPONSE_CHARS
        no_error = not res["has_error"]

        passed = tool_match and text_ok and no_error
        if passed:
            pass_count += 1

        status_label = "PASS" if passed else "FAIL"
        color_prefix = "✓" if passed else "✗"

        print(f"  {color_prefix} {status_label}")
        print(f"    HTTP status  : {res['status_code']}")
        print(f"    Tools used   : {res['tools_used'] or '(none)'}")
        print(f"    Tool match   : {'YES' if tool_match else 'NO'} (expected any of {expected_tools})")
        print(f"    Response len : {len(res['response_text'])} chars")
        print(f"    Response text: {res['response_text'][:200]!r}")
        if res["error_msg"]:
            print(f"    Error        : {res['error_msg']}")
        print(f"    SSE lines    : {len(res['raw_lines'])}")

        all_results.append({
            "q_num": i,
            "label": label,
            "question": question,
            "expected_tools": expected_tools,
            "status": status_label,
            "passed": passed,
            **{k: v for k, v in res.items() if k != "raw_lines"},
            "raw_lines_sample": res["raw_lines"][:20],
        })

    # --- verdict ---
    if pass_count == 3:
        verdict = "GREEN"
    elif pass_count == 2:
        verdict = "YELLOW"
    else:
        verdict = "RED"

    print("\n" + "=" * 70)
    print(f"VERDICT: {verdict}  ({pass_count}/3 questions PASS)")
    print("=" * 70)

    return all_results, verdict


def write_results_file(results: list[dict], verdict: str, output_path: Path) -> None:
    lines = []
    lines.append(f"VERDICT: {verdict}  ({sum(1 for r in results if r['passed'])}/3 PASS)")
    lines.append(f"Generated: 2026-05-26")
    lines.append(f"Agent: {AGENT_DATABASE}.{AGENT_SCHEMA}.{AGENT_NAME}")
    lines.append("=" * 70)

    for r in results:
        lines.append(f"\n[Q{r['q_num']} — {r['label']}] {r['status']}")
        lines.append(f"  Question    : {r['question']}")
        lines.append(f"  HTTP status : {r['status_code']}")
        lines.append(f"  Tools used  : {r['tools_used'] or '(none)'}")
        lines.append(f"  Tool match  : {'YES' if r['tools_used'] & r['expected_tools'] else 'NO'}")
        lines.append(f"  Resp length : {len(r['response_text'])} chars")
        lines.append(f"  Resp (first 400):")
        wrapped = textwrap.indent(textwrap.fill(r["response_text"][:400], width=66), "    ")
        lines.append(wrapped or "    (empty)")
        if r["error_msg"]:
            lines.append(f"  Error       : {r['error_msg']}")
        lines.append(f"  SSE trace (first 20 lines):")
        for ln in r.get("raw_lines_sample", []):
            lines.append(f"    {ln[:200]}")

    lines.append("\n" + "=" * 70)
    lines.append(f"FINAL VERDICT: {verdict}")
    if verdict == "GREEN":
        lines.append("All 3 questions passed. Agent integration is working end-to-end.")
    elif verdict == "YELLOW":
        lines.append("2/3 questions passed. Check failing question above for tool data drift.")
    else:
        lines.append("0-1/3 questions passed. Likely auth or endpoint issue — see error messages above.")

    output_path.write_text("\n".join(lines) + "\n")
    print(f"\nResults written to: {output_path}")


if __name__ == "__main__":
    script_dir = Path(__file__).parent
    output_path = script_dir / "smoke_test_results_2026_05_26.txt"

    try:
        results, verdict = run_smoke_test()
        write_results_file(results, verdict, output_path)
        sys.exit(0 if verdict in ("GREEN", "YELLOW") else 1)
    except Exception as e:
        msg = f"FATAL: {e}"
        print(msg, file=sys.stderr)
        output_path.write_text(f"VERDICT: RED\n{msg}\n")
        sys.exit(1)
