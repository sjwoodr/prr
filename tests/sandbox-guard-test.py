#!/usr/bin/env python3
"""sandbox-guard-test.py -- checks the two pieces that keep a review inside
Claude Code's sandbox: scripts/gh_readonly.py (forge-gh refuses anything but a
read) and scripts/sandbox-guard.py (the skill's hook refuses
dangerouslyDisableSandbox until post-review.sh has cleaned up, and for good in
a fan-out pane). No network. Run: tests/sandbox-guard-test.py

Author: Steve Woodruff (@sjwoodr)
SPDX-License-Identifier: MIT
"""
import importlib.util
import io
import json
import os
import sys
import tempfile
from pathlib import Path

here = os.path.dirname(os.path.abspath(__file__))


def load(name, file):
    spec = importlib.util.spec_from_file_location(name, os.path.join(here, "..", "scripts", file))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


ro = load("gh_readonly", "gh_readonly.py")
guard = load("sandbox_guard", "sandbox-guard.py")
fails = 0


def expect(name, want, got):
    global fails
    if want == got:
        print(f"ok   {name}")
    else:
        fails += 1
        print(f"FAIL {name}: want {want!r}, got {got!r}")


# ---- gh_readonly ---------------------------------------------------------------

reads = [
    "pr view 42 --repo o/r --json headRefOid --jq .headRefOid",
    "pr diff 42 --repo o/r",
    "pr list --repo o/r --head b --state open --json number",
    "pr checks 42",
    "issue view 7 --repo o/r --comments",
    "repo view --json nameWithOwner -q .nameWithOwner",
    "api repos/o/r/commits/abc/check-runs --jq [.check_runs[]]",
    "api --paginate repos/o/r/pulls/42/reviews",
    "api -X GET repos/o/r/pulls/42",
    "api --method=get repos/o/r/pulls/42",
    "api -H Accept:application/vnd.github.raw repos/o/r/contents/x",
]
for line in reads:
    expect(f"read passes: gh {line}", "", ro.check(line.split()))

writes = [
    "api repos/o/r/pulls/42/reviews --method POST --input -",
    "api -X POST repos/o/r/pulls/42/reviews",
    "api --method=PATCH repos/o/r/pulls/42",
    "api repos/o/r/issues/42/comments -f body=hi",
    "api repos/o/r/issues/42/comments --raw-field body=hi",
    "api repos/o/r/issues/42/comments -F body=hi",
    "api repos/o/r/pulls/42/reviews --input payload.json",
    "api graphql",
    "api -H X-HTTP-Method-Override:POST repos/o/r/pulls/42",
    "api",
    "api a b",
    "pr review 42 --approve",
    "pr merge 42",
    "pr comment 42 -b hi",
    "pr view 42 --web",
    "issue view 7 -w",
    "auth token",
    "auth git-credential get",
    "secret list",
    "",
]
for line in writes:
    expect(f"write refused: gh {line}", True, bool(ro.check(line.split())))


# ---- sandbox-guard ---------------------------------------------------------------

tmp = Path(tempfile.mkdtemp())
guard.GUARD_DIR = tmp / ".guard"


def run(mode, event, env=None):
    out = io.StringIO()
    old, sys.stdout = sys.stdout, out
    try:
        code = guard.main(["sandbox-guard.py", mode], stdin=io.StringIO(
            event if isinstance(event, str) else json.dumps(event)), env=env or {})
    finally:
        sys.stdout = old
    text = out.getvalue().strip()
    decision = json.loads(text)["hookSpecificOutput"]["permissionDecision"] if text else "pass"
    return code, decision


def bash(cmd, unsandboxed=False, sid="s1"):
    ti = {"command": cmd}
    if unsandboxed:
        ti["dangerouslyDisableSandbox"] = True
    return {"session_id": sid, "tool_name": "Bash", "tool_input": ti}


def done(cmd, stdout, sid="s1"):
    e = bash(cmd, sid=sid)
    e["tool_response"] = {"stdout": stdout, "stderr": ""}
    return e


POST = "/home/u/.claude/skills/prr/scripts/post-review.sh https://h/o/r/pulls/42 /tmp/pr-42-review.json"
CLEAN = "posted review\ncleanup verified: worktree gone, no /tmp/pr-42-* artifacts left\n"

expect("a sandboxed call passes", (0, "pass"), run("pre", bash("ls /tmp")))
expect("an unsandboxed call is denied", (0, "deny"), run("pre", bash("tmux ls", True)))
expect("a false flag passes", (0, "pass"), run("pre", {"session_id": "s1", "tool_input": {
    "command": "ls", "dangerouslyDisableSandbox": False}}))

run("post", done(POST, "posted review\ncheck-payload: refused\n"))
expect("a refused post-review keeps the guard on", (0, "deny"), run("pre", bash("tmux ls", True)))

run("post", done("echo 'cleanup verified: x'; " + POST, CLEAN))
expect("a compound command printing the line does not end the review", (0, "deny"),
       run("pre", bash("tmux ls", True)))

run("post", done(POST, CLEAN))
expect("after cleanup, an interactive session may step out", (0, "pass"), run("pre", bash("tmux ls", True)))
expect("only for its own session", (0, "deny"), run("pre", bash("tmux ls", True, sid="s2")))

run("pre", bash("/home/u/.claude/skills/prr/scripts/setup-review.sh 43"))
expect("a new setup-review.sh starts the guard again", (0, "deny"), run("pre", bash("tmux ls", True)))

pane = {"PRR_FANOUT_PANE": "1"}
run("post", done(POST, CLEAN, sid="p1"), env=pane)
expect("a pane never ends the guard", (0, "deny"), run("pre", bash("tmux ls", True, sid="p1"), env=pane))


def reason(env):
    out = io.StringIO()
    old, sys.stdout = sys.stdout, out
    try:
        guard.main(["sandbox-guard.py", "pre"], stdin=io.StringIO(json.dumps(bash("x", True, sid="r"))), env=env)
    finally:
        sys.stdout = old
    return json.loads(out.getvalue())["hookSpecificOutput"]["permissionDecisionReason"]


expect("an interactive refusal says until post-review.sh finishes", True,
       "until post-review.sh finishes" in reason({}))
expect("a pane's refusal says for the rest of the session", True,
       "for the rest of this session" in reason(pane))

expect("unreadable input with the flag set is denied", (0, "deny"),
       run("pre", '{"tool_input": {"dangerouslyDisableSandbox": true, broken'))
expect("unreadable input without it passes", (0, "pass"), run("pre", "not json"))
expect("no session id: denied", (0, "deny"), run("pre", {"tool_input": {
    "command": "x", "dangerouslyDisableSandbox": True}}))

print("all ok" if not fails else f"{fails} failed")
sys.exit(1 if fails else 0)
