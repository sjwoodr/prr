#!/usr/bin/env python3
"""forge-test.py -- checks scripts/forge.py's translations between GitHub's
shapes (what prr's scripts and SKILL.md read and write) and Forgejo/Gitea's:
review payloads out, review comments, threads, review states and checks in.
Also checks that the Slack PR matcher treats GitHub links as before and only
counts Forgejo links when PRR_FORGEJO_HOSTS lists their host.
No network. Run: tests/forge-test.py

Author: Steve Woodruff (@sjwoodr)
SPDX-License-Identifier: MIT
"""
import importlib.util
import os
import sys
import tempfile

here = os.path.dirname(os.path.abspath(__file__))


def load(name, file):
    spec = importlib.util.spec_from_file_location(name, os.path.join(here, "..", "scripts", file))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


fg = load("forge", "forge.py")
sr = load("slack_react", "slack_react.py")
fails = 0


def expect(name, want, got):
    global fails
    if want == got:
        print(f"ok   {name}")
    else:
        fails += 1
        print(f"FAIL {name}: want {want!r}, got {got!r}")


def raises(name, fn):
    global fails
    try:
        fn()
    except fg.ForgeError:
        print(f"ok   {name}")
        return
    fails += 1
    print(f"FAIL {name}: no ForgeError")


# --- review payload: GitHub's shape out to Forgejo's --------------------------------
p = fg.review_payload_to_forgejo({
    "commit_id": "abc123", "event": "APPROVE", "body": "Looks good.",
    "comments": [
        {"path": "a.py", "line": 12, "side": "RIGHT", "body": "one line"},
        {"path": "a.py", "start_line": 20, "line": 24, "side": "RIGHT", "start_side": "RIGHT", "body": "a range"},
        {"path": "b.py", "line": 7, "side": "LEFT", "body": "removed line"},
        {"path": "c.py", "line": 3, "body": "side defaults to RIGHT"},
    ]})
expect("APPROVE becomes APPROVED (Forgejo would take APPROVE as pending)", "APPROVED", p["event"])
expect("commit_id is kept", "abc123", p["commit_id"])
expect("single line on the new side", {"path": "a.py", "body": "one line", "new_position": 12}, p["comments"][0])
expect("a range starts at start_line and covers the lines after it",
       {"path": "a.py", "body": "a range", "new_position": 20, "extra_lines_count": 4}, p["comments"][1])
expect("a LEFT comment uses old_position", {"path": "b.py", "body": "removed line", "old_position": 7}, p["comments"][2])
expect("no side means RIGHT", 3, p["comments"][3].get("new_position"))
expect("REQUEST_CHANGES stays", "REQUEST_CHANGES",
       fg.review_payload_to_forgejo({"event": "REQUEST_CHANGES", "comments": []})["event"])
expect("COMMENT stays", "COMMENT", fg.review_payload_to_forgejo({"event": "COMMENT"})["event"])
raises("an unknown event is refused", lambda: fg.review_payload_to_forgejo({"event": "LGTM"}))
raises("a range across both sides is refused", lambda: fg.review_payload_to_forgejo({"event": "COMMENT", "comments": [
    {"path": "a.py", "start_line": 1, "start_side": "LEFT", "line": 3, "side": "RIGHT", "body": "x"}]}))

# --- review comments: Forgejo's shape in to GitHub's ------------------------------
def fc(id, path, position=0, original_position=0, extra=0, user="ann"):
    return {"id": id, "path": path, "position": position, "original_position": original_position,
            "extra_lines_count": extra, "user": {"login": user}, "body": f"c{id}",
            "commit_id": "abc123", "pull_request_review_id": 900 + id}


c = fg.comment_to_gh(fc(1, "a.py", position=12))
expect("new-side comment: line and side", (12, "RIGHT", None), (c["line"], c["side"], c["start_line"]))
expect("user.login and original_line are filled", ("ann", 12), (c["user"]["login"], c["original_line"]))
c = fg.comment_to_gh(fc(2, "a.py", position=20, extra=4))
expect("range: start_line is the commented line, line the last", (20, 24, "RIGHT"),
       (c["start_line"], c["line"], c["start_side"]))
c = fg.comment_to_gh(fc(3, "b.py", original_position=7))
expect("old-side comment: LEFT", (7, "LEFT"), (c["line"], c["side"]))

threaded = fg.thread_comments([fg.comment_to_gh(x) for x in [
    fc(10, "a.py", position=12), fc(14, "a.py", position=12, user="bob"),
    fc(11, "a.py", position=13), fc(16, "a.py", position=12), fc(12, "b.py", original_position=12)]])
expect("same path, side and line: later ones reply to the first",
       {10: None, 11: None, 12: None, 14: 10, 16: 10}, {c["id"]: c["in_reply_to_id"] for c in threaded})
expect("threads come back in id order", [10, 11, 12, 14, 16], [c["id"] for c in threaded])

# --- review states -----------------------------------------------------------------
def fr(id, state, user, at, dismissed=False):
    return {"id": id, "state": state, "user": {"login": user}, "submitted_at": at, "body": "",
            "commit_id": "abc123", "dismissed": dismissed}


expect("REQUEST_CHANGES -> CHANGES_REQUESTED", "CHANGES_REQUESTED", fg.review_to_gh(fr(1, "REQUEST_CHANGES", "a", "t"))["state"])
expect("COMMENT -> COMMENTED", "COMMENTED", fg.review_to_gh(fr(1, "COMMENT", "a", "t"))["state"])
expect("a review request is not a review", None, fg.review_to_gh(fr(1, "REQUEST_REVIEW", "a", "t")))
expect("dismissed -> DISMISSED", "DISMISSED", fg.review_to_gh(fr(1, "APPROVED", "a", "t", dismissed=True))["state"])
expect("a dismissed review keeps its verdict", "CHANGES_REQUESTED",
       fg.review_to_gh(fr(1, "REQUEST_CHANGES", "a", "t", dismissed=True))["dismissed_state"])
expect("only a dismissed one carries it", False, "dismissed_state" in fg.review_to_gh(fr(1, "APPROVED", "a", "t")))

rv = lambda *rs: [fg.review_to_gh(r) for r in rs]
expect("decision: one approval of one required", "APPROVED",
       fg.review_decision(rv(fr(1, "APPROVED", "a", "2026-01-01T00:00:00Z")), 1))
expect("decision: latest review per reviewer counts", "APPROVED",
       fg.review_decision(rv(fr(1, "REQUEST_CHANGES", "a", "2026-01-01T00:00:00Z"),
                             fr(2, "APPROVED", "a", "2026-01-02T00:00:00Z")), 1))
expect("decision: any open change request wins", "CHANGES_REQUESTED",
       fg.review_decision(rv(fr(1, "APPROVED", "a", "2026-01-01T00:00:00Z"),
                             fr(2, "REQUEST_CHANGES", "b", "2026-01-02T00:00:00Z")), 1))
expect("decision: too few approvals", "REVIEW_REQUIRED",
       fg.review_decision(rv(fr(1, "APPROVED", "a", "2026-01-01T00:00:00Z")), 2))
expect("decision: a dismissed approval does not count", "REVIEW_REQUIRED",
       fg.review_decision(rv(fr(1, "APPROVED", "a", "2026-01-01T00:00:00Z", dismissed=True)), 1))
expect("decision: comments alone are not approval", "REVIEW_REQUIRED",
       fg.review_decision(rv(fr(1, "COMMENT", "a", "2026-01-01T00:00:00Z")), 1))

# --- PR fields and checks ----------------------------------------------------------
expect("draft is not reported as a conflict", "UNKNOWN", fg.mergeable({"draft": True, "mergeable": False}))
expect("not mergeable and not a draft is a conflict", "CONFLICTING", fg.mergeable({"draft": False, "mergeable": False}))
expect("merged PR state", "MERGED", fg.pr_state({"merged": True, "state": "closed"}))
expect("open PR state", "OPEN", fg.pr_state({"merged": False, "state": "open"}))
expect("failed status -> failed check", ("completed", "failure"),
       tuple(fg.status_to_check_run({"context": "ci", "status": "failure"})[k] for k in ("status", "conclusion")))
expect("error status -> failed check", "failure", fg.status_to_check_run({"context": "ci", "status": "error"})["conclusion"])
expect("pending status -> running check", ("in_progress", None),
       tuple(fg.status_to_check_run({"context": "ci", "status": "pending"})[k] for k in ("status", "conclusion")))

# --- what review-watch reads (prr-auto) ----------------------------------------
lr = fg.latest_per_reviewer(rv(fr(1, "COMMENT", "a", "2026-01-01T00:00:00Z"),
                               fr(2, "APPROVED", "a", "2026-01-02T00:00:00Z"),
                               fr(3, "REQUEST_CHANGES", "b", "2026-01-01T12:00:00Z")))
expect("latestReviews: each reviewer's newest", {"a": "APPROVED", "b": "CHANGES_REQUESTED"},
       {r["user"]["login"]: r["state"] for r in lr})
expect("rollup item from a failed status", ("StatusContext", "ci", "FAILURE"),
       tuple(fg.status_to_rollup({"context": "ci", "status": "failure"})[k] for k in ("__typename", "context", "state")))
expect("rollup: warning reads as NEUTRAL", "NEUTRAL", fg.status_to_rollup({"status": "warning"})["state"])
expect("changed file: deleted -> removed", "removed", fg.file_to_gh({"filename": "x", "status": "deleted"})["status"])
expect("changed file: changed -> modified", "modified", fg.file_to_gh({"filename": "x", "status": "changed"})["status"])
expect("user: full_name -> name", {"login": "ann", "name": "Ann Lee"}, fg.gh_user({"login": "ann", "full_name": "Ann Lee"}))

# --- hosts -------------------------------------------------------------------------
expect("listed hosts are trimmed and lowercased", ["git.example.com", "other.example"],
       fg.listed_hosts({"PRR_FORGEJO_HOSTS": " Git.Example.com, other.example ,"}))
expect("no variable, no hosts", [], fg.listed_hosts({}))

# --- commit statuses: latest per context, skipped is done ---------------------------
# As the forge lists them: newest first, but a same-second pending after its success.
st = [{"id": 143, "status": "pending", "context": "gate"}, {"id": 145, "status": "success", "context": "gate"},
      {"id": 147, "status": "skipped", "context": "ota"}, {"id": 5, "status": "pending", "context": "ota"}]
expect("latest per context is the highest id, not the first listed", {"gate": "success", "ota": "skipped"},
       {s["context"]: s["status"] for s in fg.latest_statuses(st)})
r = fg.status_to_check_run({"status": "skipped"})
expect("skipped reads as a completed check run", ("completed", "skipped"), (r["status"], r["conclusion"]))

# --- tea's config: $XDG_CONFIG_HOME, then Application Support, then ~/.config -------
def tea_token_with(*dirs, xdg=False):
    """The token found with a tea config in each of dirs (relative to a fresh
    HOME), each holding its own dir as the token."""
    with tempfile.TemporaryDirectory() as home:
        for d in dirs:
            os.makedirs(os.path.join(home, d, "tea"))
            with open(os.path.join(home, d, "tea", "config.yml"), "w") as f:
                f.write(f"logins:\n  - name: x\n    url: https://git.example.com\n    token: {d.replace(' ', '_')}\n")
        saved = {k: os.environ.pop(k, None) for k in ("HOME", "XDG_CONFIG_HOME")}
        os.environ["HOME"] = home
        if xdg:
            os.environ["XDG_CONFIG_HOME"] = os.path.join(home, "xdg")
        try:
            return fg.tea_token("git.example.com")
        finally:
            for k in ("HOME", "XDG_CONFIG_HOME"):
                os.environ.pop(k, None)
            os.environ.update({k: v for k, v in saved.items() if v is not None})


apps = "Library/Application Support"
expect("the tea token is found under Application Support", apps.replace(" ", "_"), tea_token_with(apps))
expect("$XDG_CONFIG_HOME wins over the others", "xdg", tea_token_with("xdg", apps, ".config", xdg=True))
expect("~/.config is used when Application Support has none", ".config", tea_token_with(".config"))
expect("Application Support wins over ~/.config", apps.replace(" ", "_"), tea_token_with(apps, ".config"))

# --- Slack matching: GitHub unchanged, Forgejo only when listed ---------------------
text = "Two PRs: <https://github.com/acme/widgets/pull/12> and <https://git.example.com/acme/widgets/pulls/13>"
os.environ.pop("PRR_FORGEJO_HOSTS", None)
expect("unset: only the GitHub link counts", 1, sr._pr_count(text))
os.environ["PRR_FORGEJO_HOSTS"] = "git.example.com"
expect("listed: both links count", 2, sr._pr_count(text))
expect("a Forgejo /pulls/ link finds its post", True, bool(sr._pr_pattern("acme/widgets", 13).search(text)))
expect("a GitHub /pull/ link still finds its post", True, bool(sr._pr_pattern("acme/widgets", 12).search(text)))
os.environ.pop("PRR_FORGEJO_HOSTS", None)

print("all passed" if not fails else f"{fails} failed")
sys.exit(1 if fails else 0)
