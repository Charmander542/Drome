#!/usr/bin/env python3
"""Turn Drome download incidents into a Cursor agent run.

The drome-fulfiller writes JSON incidents to data/drome-fulfiller/download-incidents/
when a wishlist download fails terminally or repeatedly (see
private/fulfiller/download_escalation.go). This watcher polls that directory and launches
a *local* Cursor SDK agent (it needs this host's docker + /music access) to
investigate and fix the root cause.

Setup (host, one time):
    pip install cursor-sdk
    export CURSOR_API_KEY="cursor_..."   # Cursor Dashboard -> Integrations

Usage:
    python3 scripts/download_incident_agent.py --once          # handle new incidents, exit
    python3 scripts/download_incident_agent.py --once --dry-run # print prompts, launch nothing
    python3 scripts/download_incident_agent.py                  # poll forever (30s)

Exit codes follow the SDK guidance: 1 = agent never started (auth/config,
retryable flag honored in the message), 2 = agent ran and failed,
0 = finished (or nothing to do).
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time
from pathlib import Path


def load_incidents(incident_dir: Path) -> list[Path]:
    if not incident_dir.is_dir():
        return []
    return sorted(incident_dir.glob("incident-*.json"))


def result_path(incident_path: Path) -> Path:
    return incident_path.with_suffix(".agent-result.json")


def already_handled(incident_path: Path, error_hash: str) -> bool:
    rp = result_path(incident_path)
    if not rp.is_file():
        return False
    try:
        prev = json.loads(rp.read_text())
    except (OSError, json.JSONDecodeError):
        return False
    return prev.get("errorHash") == error_hash and prev.get("status") == "finished"


def write_result(incident_path: Path, payload: dict) -> None:
    rp = result_path(incident_path)
    rp.write_text(json.dumps(payload, indent=2))
    print(f"wrote {rp}")


def handle_incident(incident_path: Path, repo: Path, model: str, dry_run: bool) -> int:
    try:
        inc = json.loads(incident_path.read_text())
    except (OSError, json.JSONDecodeError) as exc:
        print(f"skip {incident_path}: {exc}", file=sys.stderr)
        return 0
    error_hash = inc.get("errorHash", "")
    if already_handled(incident_path, error_hash):
        print(f"already handled {incident_path.name} ({error_hash})")
        return 0

    prompt = inc.get("prompt") or (
        f"Drome download failed for entry {inc.get('entryId')}: "
        f"{inc.get('artist')} — {inc.get('title')}: {inc.get('error')}"
    )

    if dry_run:
        print(f"--- DRY RUN incident {incident_path.name} ---\n{prompt}\n")
        return 0

    api_key = os.environ.get("CURSOR_API_KEY", "").strip()
    if not api_key:
        print(
            "CURSOR_API_KEY is not set — incident left unhandled for a manual agent. "
            "Set it (Cursor Dashboard -> Integrations) and re-run.",
            file=sys.stderr,
        )
        return 1

    try:
        from cursor_sdk import Agent, AgentOptions, CursorAgentError, LocalAgentOptions
    except ImportError:
        print("cursor-sdk is not installed — run: pip install cursor-sdk", file=sys.stderr)
        return 1

    print(f"launching Cursor agent for {incident_path.name} (entry {inc.get('entryId')}) …")
    try:
        result = Agent.prompt(
            prompt,
            AgentOptions(
                api_key=api_key,
                model=model,
                local=LocalAgentOptions(cwd=str(repo)),
            ),
        )
    except CursorAgentError as err:  # run never started: auth/config/network
        retryable = getattr(err, "is_retryable", None)
        retry_after = getattr(err, "retry_after", None)
        print(
            f"agent startup failed: {err} retryable={retryable} retry_after={retry_after}",
            file=sys.stderr,
        )
        return 1

    if result.status == "error":  # run executed and failed
        write_result(
            incident_path,
            {
                "status": "error",
                "errorHash": error_hash,
                "entryId": inc.get("entryId"),
                "handledAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                "result": (getattr(result, "result", "") or "")[:4000],
            },
        )
        print(f"agent run failed for {incident_path.name}", file=sys.stderr)
        return 2

    write_result(
        incident_path,
        {
            "status": "finished",
            "errorHash": error_hash,
            "entryId": inc.get("entryId"),
            "handledAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            "result": (getattr(result, "result", "") or "")[:4000],
        },
    )
    print(f"agent finished {incident_path.name}")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    repo_default = Path(__file__).resolve().parents[2]
    ap.add_argument("--repo", type=Path, default=repo_default, help="Drome checkout (agent cwd)")
    ap.add_argument(
        "--incident-dir",
        type=Path,
        default=None,
        help="Incident directory (default: <repo>/data/drome-fulfiller/download-incidents)",
    )
    ap.add_argument("--model", default=os.environ.get("CURSOR_AGENT_MODEL", "composer-2.5"))
    ap.add_argument("--once", action="store_true", help="Handle current incidents and exit")
    ap.add_argument("--dry-run", action="store_true", help="Print prompts without launching agents")
    ap.add_argument("--interval", type=float, default=30.0, help="Poll seconds when not --once")
    args = ap.parse_args()

    incident_dir = args.incident_dir or (args.repo / "data" / "drome-fulfiller" / "download-incidents")

    while True:
        worst = 0
        for path in load_incidents(incident_dir):
            rc = handle_incident(path, args.repo, args.model, args.dry_run)
            # In poll mode, a missing API key should not spin; report once per pass.
            worst = max(worst, rc)
            if rc == 1 and not args.once:
                return 1
        if args.once:
            return worst
        time.sleep(args.interval)


if __name__ == "__main__":
    sys.exit(main())
