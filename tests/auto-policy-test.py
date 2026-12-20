#!/usr/bin/env python3
"""auto-policy-test.py -- checks scripts/auto_policy.py, the rule for when a
review may be posted without the approval gate: which level is in force, the
facts setup records (small change, re-review, loops, handoff), which payloads
check-payload.py lets through at each level, and the rule post-review.sh
records. No network. Run: tests/auto-policy-test.py

Author: Steve Woodruff (@sjwoodr)
SPDX-License-Identifier: MIT
"""
import importlib.util
import json
import os
import subprocess
import sys
import tempfile

here = os.path.dirname(os.path.abspath(__file__))
scripts = os.path.join(here, "..", "scripts")


def load(name, file):
    spec = importlib.util.spec_from_file_location(name, os.path.join(scripts, file))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


ap = load("auto_policy", "auto_policy.py")
cp = load("check_payload", "check-payload.py")
fails = 0


def eq(got, want, what):
    global fails
    if got != want:
        fails += 1
        print(f"FAIL {what}: got {got!r}, want {want!r}")


def has(problems, needle, what):
    global fails
    if not any(needle in p for p in problems):
        fails += 1
        print(f"FAIL {what}: no problem mentions {needle!r}: {problems}")


# --- which level is in force -------------------------------------------------
eq(ap.resolve(None, {}), ("off", "default", ""), "nothing set is off")
eq(ap.resolve(None, {"PRR_AUTO_POLICY": "hybrid"})[:2], ("hybrid", "PRR_AUTO_POLICY"), "env")
eq(ap.resolve("full", {"PRR_AUTO_POLICY": "hybrid"})[:2], ("full", "argument"), "the argument wins")
eq(ap.resolve(None, {"PRR_AUTO_POLICY": " Merge-Only "})[0], "merge-only", "case and spaces")
eq(ap.resolve(None, {"PRR_REAPPROVE_CONFLICT_FIX": "1"})[:2], ("merge-only", "PRR_REAPPROVE_CONFLICT_FIX"),
   "the older setting means merge-only")
eq(ap.resolve(None, {"PRR_AUTO_POLICY": "off", "PRR_REAPPROVE_CONFLICT_FIX": "1"})[0], "off",
   "an explicit off beats the older setting")
lvl, _, warn = ap.resolve(None, {"PRR_AUTO_POLICY": "yolo"})
eq(lvl, "off", "an unknown level is off")
eq(bool(warn), True, "an unknown level warns")
out = subprocess.run([sys.executable, os.path.join(scripts, "auto_policy.py"), "level", "comment"],
                     capture_output=True, text=True, env={**os.environ, "PRR_AUTO_POLICY": "full"})
eq(out.stdout.split(), ["comment", "argument"], "the level command prints level and source")


def setup_output(level, n=999989):
    """What setup-review.sh shows for a level, and whether the facts were written."""
    for name in os.listdir("/tmp"):
        if name.startswith(f"pr-{n}-"):
            os.remove(os.path.join("/tmp", name))
    with open(f"/tmp/pr-{n}-mode", "w") as fh:
        fh.write("full-review\n")
    r = subprocess.run([sys.executable, os.path.join(scripts, "auto_policy.py"), "setup", str(n),
                        "--level", level, "--me", "me", "--head", "h"], capture_output=True, text=True)
    written = os.path.exists(f"/tmp/pr-{n}-auto.json")
    for name in (f"pr-{n}-mode", f"pr-{n}-auto.json"):
        if os.path.exists(os.path.join("/tmp", name)):
            os.remove(os.path.join("/tmp", name))
    return r.stdout, written


eq(setup_output("merge-only"), ("", True), "merge-only records its facts but prints no block (no auto.md)")
eq(setup_output("hybrid")[0].startswith("auto policy:"), True, "hybrid prints the block")

# --- small change ------------------------------------------------------------
f = lambda path, a=1, d=0: {"path": path, "additions": a, "deletions": d}
env = {}
eq(ap.small_facts([f("src/a.ts", 100, 50)], env)["ok"], True, "150 lines is small")
eq(ap.small_facts([f("src/a.ts", 100, 51)], env)["ok"], False, "151 lines is not")
eq(ap.small_facts([f("src/a.ts", 100, 51)], {"PRR_AUTO_SMALL_MAX_LINES": "200"})["ok"], True, "limit from env")
s = ap.small_facts([f("src/a.ts"), f("src/auth/login.ts")], env)
eq((s["ok"], s["sensitive"]), (False, ["src/auth/login.ts"]), "a sensitive path is not small")
eq(ap.small_facts([f(".github/workflows/ci.yml")], env)["ok"], False, "CI workflows are sensitive")
eq(ap.small_facts([f("infra/Dockerfile")], env)["ok"], False, "case-insensitive match")
eq(ap.small_facts([f("docs/readme.md")], {"PRR_AUTO_SENSITIVE_RE": "readme"})["ok"], False, "regex from env")
eq(ap.small_facts([f("a.py")], {"PRR_AUTO_SENSITIVE_RE": "("})["ok"], False, "a bad regex fails closed")
eq(ap.small_facts([f(f"f{i}.py", 0, 0) for i in range(100)], env)["ok"], False, "100 files is not small")
eq(ap.small_facts([], env)["ok"], False, "no file list is not small")

# --- paginated reviews ---------------------------------------------------------
eq(ap.json_stream('[{"id":1}]\n[{"id":2}]'), [{"id": 1}, {"id": 2}], "gh --paginate pages are joined")


# --- setup facts -------------------------------------------------------------
def review(state, body, login="me", sha="aaa"):
    return {"user": {"login": login}, "state": state, "body": body, "commit_id": sha}


gateless = "x\n\n<!-- prr -->\n<!-- prr-meta mode=re-review gate=auto auto_rule=full auto_policy=full -->"
gated = "x\n\n<!-- prr -->\n<!-- prr-meta mode=full-review auto_policy=full -->"


def facts(level, mode, reviews, prior_sha="aaa", head="bbb", files=None, env=None):
    with tempfile.TemporaryDirectory() as tmp:
        def put(name, data):
            with open(os.path.join(tmp, f"pr-5-{name}"), "w") as fh:
                fh.write(data if isinstance(data, str) else json.dumps(data))
        put("view.json", {"files": files if files is not None else [f("src/a.ts", 10, 2)]})
        put("mode", mode + "\n")
        put("reviews.json", reviews)
        if mode == "re-review":
            put("prior-review.json", {"review": {"commit_id": prior_sha}})
        return ap.setup_facts("5", level, "PRR_AUTO_POLICY", "me", head, tmp, env or {})


fa = facts("hybrid", "full-review", [])
eq((fa["action"], fa["small"]["ok"], fa["rereview"]["ok"]), ("review", True, False), "hybrid first review")
fa = facts("hybrid", "re-review", [review("APPROVED", gated)])
eq((fa["action"], fa["rereview"]["ok"]), ("review", True), "hybrid re-review with a push")
fa = facts("hybrid", "re-review", [review("APPROVED", gated)], head="aaa")
eq((fa["action"], fa["rereview"]["ok"]), ("review", False), "hybrid: nothing pushed is not a re-review rule")
fa = facts("full", "re-review", [review("CHANGES_REQUESTED", gateless)], head="aaa")
eq(fa["action"], "stop", "full: nothing pushed stops")
two = [review("CHANGES_REQUESTED", gateless), review("CHANGES_REQUESTED", gateless)]
eq(facts("full", "re-review", two)["loops"]["used"], 1, "two gateless reviews are one loop")
eq(facts("full", "re-review", two)["action"], "review", "one loop of two is fine")
three = two + [review("CHANGES_REQUESTED", gateless)]
eq(facts("comment", "re-review", three)["action"], "handoff", "two loops used hands off")
eq(facts("comment", "re-review", three, env={"PRR_AUTO_MAX_LOOPS": "3"})["action"], "review", "cap from env")
eq(facts("full", "re-review", [review("APPROVED", gated)] * 5)["loops"]["used"], 0,
   "reviews posted through the gate are not loops")
legacy = [review("COMMENTED", "x\n<!-- prr-auto -->")] * 3
eq(facts("full", "re-review", legacy)["action"], "handoff", "the old unattended marker still counts")
eq(facts("full", "re-review", [review("COMMENTED", "x\n<!-- prr-auto -->", login="other")] * 3)["action"],
   "review", "someone else's reviews are not your loops")
ho = two + [review("COMMENTED", "stopping\n\n<!-- prr-handoff -->")]
eq(facts("full", "re-review", ho)["action"], "stop", "a handed-off PR stops")
eq(facts("hybrid", "re-review", three)["action"], "review", "hybrid has no loop cap: it keeps the gate")
eq(facts("full", "re-review", [review("COMMENTED", "")] * 9)["loops"]["used"], 0, "thread replies are not reviews")

# --- what a review without the gate rests on ----------------------------------
# A push (a merge of main) dismisses your approval; the re-review that approves
# again without the gate re-signs your decision, so it is recorded as basis=user.
hybrid_auto = "x\n\n<!-- prr -->\n<!-- prr-meta mode=re-review gate=auto auto_rule=rereview auto_policy=hybrid -->"
dismissed = lambda body, was="APPROVED": {**review("DISMISSED", body), "dismissed_state": was}
eq(ap.basis([]), "none", "no earlier review: the policy decided")
eq(ap.basis([review("APPROVED", gated)]), "user", "your approval at the gate")
eq(ap.basis([dismissed(gated)]), "user", "your approval, dismissed by a push")
eq(ap.basis([review("DISMISSED", gated)]), "user", "GitHub drops a dismissed verdict: taken as an approval")
eq(ap.basis([dismissed(gated, "CHANGES_REQUESTED")]), "none", "a dismissed request for changes is no approval")
eq(ap.basis([review("CHANGES_REQUESTED", gated)]), "none", "changes asked at the gate, then approved: the policy")
eq(ap.basis([review("APPROVED", "LGTM")]), "user", "an approval without prr is a person's")
eq(ap.basis([dismissed(hybrid_auto)]), "auto", "only an approval the policy gave")
eq(ap.basis([review("APPROVED", "x\n<!-- prr-auto -->")]), "auto", "the old unattended marker")
eq(ap.basis([dismissed(gated), dismissed(hybrid_auto)]), "user", "a chain back to your approval")
eq(facts("hybrid", "re-review", [dismissed(gated)])["basis"], "user", "setup records the basis")
eq(facts("hybrid", "full-review", [])["basis"], "none", "a first look rests on nothing")

# --- what may skip the gate --------------------------------------------------
base_facts = lambda level, **kw: {"level": level, "head": "bbb", "action": "review",
                                  "small": {"ok": True, "why": "10 changed lines"},
                                  "rereview": {"ok": True, "why": "pushed"}, **kw}
ok = {"event": "APPROVE", "commit_id": "bbb", "gate": "auto", "source_b": "returned", "comments": []}
eq(ap.check({**ok, "gate": None}, None, "full-review"), [], "a gated payload needs no policy")
has(ap.check(ok, None, "full-review"), "auto policy is off", "no facts means off")
has(ap.check(ok, base_facts("off"), "full-review"), "auto policy is off", "off refuses")
has(ap.check({**ok, "gate": "yes"}, base_facts("full"), "full-review"), 'gate is "yes"', "unknown gate value")

# merge-only: only R0's re-approval.
has(ap.check(ok, base_facts("merge-only"), "re-review"), "only for a merge", "merge-only refuses a re-review")
eq(ap.check({**ok, "reapproved": "conflict-fix", "gate": None}, base_facts("merge-only"), "re-review"), [],
   "merge-only lets R0 through (the evidence check is check-payload's)")
has(ap.check({**ok, "reapproved": "conflict-fix", "event": "COMMENT"}, base_facts("merge-only"), "re-review"),
    "only an APPROVE", "R0 must approve")

# hybrid
eq(ap.check(ok, base_facts("hybrid"), "full-review"), [], "hybrid: a small change")
eq(ap.check({**ok, "comments": [{"path": "a", "line": 1, "body": "nit"}]}, base_facts("hybrid"), "full-review"),
   [], "hybrid: nits ride along")
has(ap.check(ok, base_facts("hybrid", small={"ok": False, "why": "212 changed lines, over 150"}), "full-review"),
    "not a small change", "hybrid: a big change goes through the gate")
has(ap.check({**ok, "source_b": "timeout"}, base_facts("hybrid"), "full-review"), "security pass",
    "hybrid: Source B must have completed")
has(ap.check({**ok, "event": "REQUEST_CHANGES"}, base_facts("hybrid"), "full-review"), "only an APPROVE",
    "hybrid never posts REQUEST_CHANGES without the gate")
has(ap.check({**ok, "event": "COMMENT"}, base_facts("hybrid"), "re-review"), "only an APPROVE",
    "hybrid never posts COMMENT without the gate")
eq(ap.check({**ok, "source_b": None}, base_facts("hybrid"), "re-review"), [], "hybrid: a re-review")
has(ap.check(ok, base_facts("hybrid", rereview={"ok": False, "why": "nothing pushed"}), "re-review"),
    "nothing pushed", "hybrid: a re-review with nothing pushed")
has(ap.check({**ok, "replies": [{"in_reply_to": 1, "body": "x"}]}, base_facts("hybrid"), "re-review"),
    "no thread replies", "no replies without the gate")
has(ap.check({**ok, "commit_id": "ccc"}, base_facts("hybrid"), "full-review"), "head the auto policy",
    "facts must be for the posted head")
has(ap.check(ok, base_facts("hybrid"), "self-review"), "posts nothing", "never a self-review")

# full and comment
for ev in ("APPROVE", "REQUEST_CHANGES", "COMMENT"):
    eq(ap.check({**ok, "event": ev}, base_facts("full"), "full-review"), [], f"full posts {ev}")
eq(ap.check({**ok, "source_b": None}, base_facts("full"), "re-review"), [], "full approves a re-review")
has(ap.check({**ok, "source_b": "failed"}, base_facts("full"), "full-review"), "security pass",
    "full: no APPROVE without Source B")
eq(ap.check({**ok, "event": "COMMENT", "source_b": "failed"}, base_facts("full"), "full-review"), [],
   "full: COMMENT without Source B is fine")
has(ap.check(ok, base_facts("comment"), "full-review"), "never approves", "comment never approves")
eq(ap.check({**ok, "event": "REQUEST_CHANGES"}, base_facts("comment"), "full-review"), [], "comment blocks")
has(ap.check({**ok, "event": "COMMENT"}, base_facts("full", action="handoff", reason="2 of 2"), "re-review"),
    "handoff", "nothing posts once the loops are used")

# --- the recorded rule -------------------------------------------------------
eq(ap.rule({**ok, "gate": None}, base_facts("hybrid"), "full-review"), "", "through the gate")
eq(ap.rule(ok, base_facts("hybrid"), "full-review"), "small", "small")
eq(ap.rule(ok, base_facts("hybrid"), "re-review"), "rereview", "rereview")
eq(ap.rule({**ok, "reapproved": "conflict-fix"}, base_facts("hybrid"), "re-review"), "merge-only", "merge-only")
eq(ap.rule({**ok, "event": "COMMENT"}, base_facts("comment"), "full-review"), "comment", "comment")
eq(ap.rule(ok, base_facts("full"), "re-review"), "full", "full")

# --- why a review went through the gate --------------------------------------
gr = lambda payload, facts, mode: ap.gate_reason({**ok, "gate": None, **payload}, facts, mode)
eq(ap.gate_reason(ok, base_facts("hybrid"), "re-review"), "", "skipped the gate: no reason")
eq(gr({}, base_facts("off"), "re-review"), "", "off: every review is gated, nothing to say")
eq(gr({}, base_facts("full"), "full-review"), "", "full has no gate")
eq(gr({}, base_facts("hybrid"), "self-review"), "", "a self-review posts nothing")
eq(gr({"event": "REQUEST_CHANGES"}, base_facts("hybrid"), "re-review"), "changes requested", "blocked")
eq(gr({"event": "COMMENT"}, base_facts("hybrid"), "full-review"), "a comment, not an approval", "commented")
eq(gr({}, base_facts("hybrid", small={"ok": False, "why": "212 changed lines, over 150"}), "full-review"),
   "not a small change: 212 changed lines, over 150", "too big")
eq(gr({"source_b": "timeout"}, base_facts("hybrid"), "full-review"),
   "the security pass did not complete (timeout)", "Source B timed out")
eq(gr({}, base_facts("hybrid", rereview={"ok": False, "why": "nothing pushed since your last review"}),
      "re-review"), "nothing pushed since your last review", "nothing pushed")
eq(gr({"gate_reason": "a thread\nneeds an answer "}, base_facts("hybrid"), "re-review"),
   "a thread needs an answer", "the review's own reason, on one line")
eq(gr({"gate_reason": "x" * 300}, base_facts("hybrid"), "re-review")[-1], "\u2026", "a long reason is cut")
eq(gr({"gate_reason": "ignored", "event": "COMMENT"}, base_facts("hybrid"), "re-review"),
   "a comment, not an approval", "the facts win over the review's words")
eq(gr({}, base_facts("hybrid"), "re-review"), "not recorded", "qualified but gated, no reason given")
eq(gr({}, base_facts("merge-only"), "re-review"), "not a merge or conflict-fix re-approval", "merge-only")
eq(gr({"gate_reason": "conflict fix: not (a new test)"}, base_facts("merge-only"), "re-review"),
   "conflict fix: not (a new test)", "merge-only: R0's own reason")

# --- through check-payload.py, as post-review.sh runs it ---------------------
with tempfile.TemporaryDirectory() as tmp:
    def put(name, data):
        with open(os.path.join(tmp, name), "w") as fh:
            fh.write(data if isinstance(data, str) else json.dumps(data))
    put("pr-9-view.json", {"title": "t", "body": "b", "files": [{"path": "src/a.ts"}]})
    put("pr-9-mode", "full-review\n")
    put("pr-9-b-done", "1\n")
    payload = {**ok, "body": "Looks right.", "ac": "no-criteria", "slack_summary": "Approved."}
    put("p.json", payload)
    has(cp.check("9", os.path.join(tmp, "p.json"), tmp), "auto policy is off", "check-payload: no facts")
    put("pr-9-auto.json", base_facts("hybrid"))
    eq(cp.check("9", os.path.join(tmp, "p.json"), tmp), [], "check-payload: a small change passes")
    put("pr-9-auto.json", base_facts("merge-only"))
    has(cp.check("9", os.path.join(tmp, "p.json"), tmp), "only for a merge", "check-payload: merge-only refuses")

print("auto-policy-test: " + ("ok" if not fails else f"{fails} failure(s)"))
sys.exit(1 if fails else 0)
