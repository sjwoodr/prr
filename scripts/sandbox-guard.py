#!/usr/bin/env python3
"""sandbox-guard.py -- Claude Code hook: a prr review runs no unsandboxed commands.

SKILL.md's frontmatter registers this for Bash, as PreToolUse and PostToolUse,
from the moment /prr is invoked. A review reads text the PR's author wrote (the
body, the diff, comments), so the model must not be able to step outside the
sandbox on its say-so: prr's own scripts that need to are already in
sandbox.excludedCommands (README, "running under the sandbox").

  pre   Deny a Bash call that sets dangerouslyDisableSandbox while a review is
        open. A call that runs setup-review.sh opens one.
  post  When post-review.sh prints its "cleanup verified" line, the review is
        over: an interactive session may step outside the sandbox again, with
        the usual permission prompt. A fan-out pane, or any other launcher's
        pane that sets PRR_FANOUT_PANE, never does: no one is there to answer.

Fails closed: if the input cannot be read, an unsandboxed call is denied. The
"review over" marker lives in this skill's .guard folder, which the sandbox
cannot write, so a sandboxed command cannot fake it.

Author: Steve Woodruff (@sjwoodr)
SPDX-License-Identifier: MIT
"""
import json
import os
import re
import sys
from pathlib import Path

GUARD_DIR = Path(__file__).resolve().parent.parent / ".guard"
SETUP = re.compile(r"(^|[\s/])setup-review\.sh(\s|$)")
POST = re.compile(r"\S*/prr/scripts/post-review\.sh(\s+[^\s;&|<>`$()]+){0,2}\s*")
REASON = ("prr: a review runs with no unsandboxed commands, so dangerouslyDisableSandbox is refused {until}. "
          "Run the prr scripts bare, as SKILL.md gives them (they are excluded from the sandbox), and use "
          "scripts/forge-gh for gh reads. If a step cannot work inside the sandbox, stop and tell the user "
          "instead.")


def marker(session_id):
    sid = re.sub(r"[^\w-]", "_", session_id or "")
    return GUARD_DIR / f"{sid}.over" if sid else None


def deny(env):
    until = ("for the rest of this session (a fan-out pane)" if env.get("PRR_FANOUT_PANE")
             else "until post-review.sh finishes")
    print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
                                             "permissionDecisionReason": REASON.format(until=until)}}))
    return 0


def pre(event, env):
    cmd = (event.get("tool_input") or {}).get("command") or ""
    over = marker(event.get("session_id"))
    if over and SETUP.search(cmd):
        over.unlink(missing_ok=True)
    if not (event.get("tool_input") or {}).get("dangerouslyDisableSandbox"):
        return 0
    if over and over.exists() and not env.get("PRR_FANOUT_PANE"):
        return 0
    return deny(env)


def post(event, env):
    if env.get("PRR_FANOUT_PANE"):
        return 0
    cmd = ((event.get("tool_input") or {}).get("command") or "").strip()
    response = event.get("tool_response") or {}
    out = response.get("stdout", "") if isinstance(response, dict) else str(response)
    over = marker(event.get("session_id"))
    if over and POST.fullmatch(cmd) and "\ncleanup verified:" in "\n" + out:
        GUARD_DIR.mkdir(exist_ok=True)
        over.touch()
    return 0


def main(argv, stdin=sys.stdin, env=os.environ):
    mode = argv[1] if len(argv) > 1 else "pre"
    raw = stdin.read()
    try:
        event = json.loads(raw)
        return post(event, env) if mode == "post" else pre(event, env)
    except Exception:  # noqa: BLE001 - any failure: refuse an escape, let the rest run
        if mode != "post" and re.search(r'"dangerouslyDisableSandbox"\s*:\s*true', raw):
            return deny(env)
        return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
