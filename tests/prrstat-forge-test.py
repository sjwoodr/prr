#!/usr/bin/env python3
"""prrstat-forge-test.py -- checks how scripts/prrstat reads a Forgejo/Gitea
host: your reviews come back as the same rows GitHub's give, a thread reply
(a bodiless review on a line someone already commented on) is not a review, a
migrated PR keeps its original author, --usage stops at PRs older than the
window and leaves out the ghost user, and --repo HOST/OWNER/REPO picks a host.
No network: a fake forge answers from fixed data. Run: tests/prrstat-forge-test.py

Author: Steve Woodruff (@sjwoodr)
SPDX-License-Identifier: MIT
"""
import importlib.machinery
import importlib.util
import os
import sys
import tempfile
from datetime import datetime, timezone

here = os.path.dirname(os.path.abspath(__file__))
loader = importlib.machinery.SourceFileLoader("prrstat", os.path.join(here, "..", "scripts", "prrstat"))
ps = importlib.util.module_from_spec(importlib.util.spec_from_loader("prrstat", loader))
loader.exec_module(ps)
fails = 0


def expect(name, want, got):
    global fails
    if want == got:
        print(f"ok   {name}")
    else:
        fails += 1
        print(f"FAIL {name}: want {want!r}, got {got!r}")


ME, ANN, BOB, GHOST = ({"login": "me", "id": 5}, {"login": "ann", "id": 6},
                       {"login": "bob", "id": 7}, {"login": "Ghost", "id": -1})
PRR = "<!-- prr -->\n<!-- prr-meta mode=full-review source_b=returned -->"


def review(id, user, state, at, body="", comments=0):
    return {"id": id, "user": user, "state": state, "submitted_at": at, "body": body,
            "comments_count": comments, "html_url": f"https://git.example.com/r/{id}"}


def comment(id, review_id, path, position):
    return {"id": id, "pull_request_review_id": review_id, "path": path, "position": position,
            "original_position": 0, "user": {"login": "x"}, "body": "c"}


def issue(n, user, updated, state="open", merged=False, original_author=""):
    return {"number": n, "title": f"PR {n}", "html_url": f"https://git.example.com/acme/widgets/pulls/{n}",
            "state": state, "user": user, "original_author": original_author, "updated_at": updated,
            "repository": {"full_name": "acme/widgets"}, "pull_request": {"merged": merged}}


R = "repos/acme/widgets/pulls"
DATA = {
    "repos/issues/search": [issue(7, ANN, "2026-01-10T12:00:00Z"),
                            issue(8, GHOST, "2026-01-10T13:00:00Z", "closed", True, original_author="olduser"),
                            issue(9, ME, "2026-01-10T14:00:00Z")],
    f"{R}/7/reviews": [
        review(100, ME, "APPROVED", "2026-01-01T10:00:00Z", "old look"),           # before the window
        review(102, BOB, "COMMENT", "2026-01-10T09:00:00Z", "a question", comments=1),
        review(101, ME, "APPROVED", "2026-01-10T10:00:00Z", PRR, comments=1),
        review(103, ME, "COMMENT", "2026-01-10T11:00:00Z", comments=1),            # a reply to bob's line
        review(104, ME, "COMMENT", "2026-01-10T12:00:00Z", comments=1),            # a new line: a review
        review(105, ME, "REQUEST_REVIEW", "2026-01-10T12:30:00Z"),                 # a request, not a review
    ],
    f"{R}/7/reviews/101/comments": [comment(1, 101, "a.py", 20)],
    f"{R}/7/reviews/102/comments": [comment(2, 102, "a.py", 12)],
    f"{R}/7/reviews/103/comments": [comment(3, 103, "a.py", 12)],
    f"{R}/7/reviews/104/comments": [comment(4, 104, "b.py", 3)],
    f"{R}/8/reviews": [review(201, ME, "APPROVED", "2026-01-10T13:00:00Z", "lgtm"),
                       review(202, GHOST, "APPROVED", "2026-01-10T13:05:00Z", "migrated")],
    f"{R}/9/reviews": [review(301, ME, "APPROVED", "2026-01-10T14:00:00Z", "own PR")],
    R: [issue(7, ANN, "2026-01-10T12:00:00Z"), issue(8, GHOST, "2026-01-09T00:00:00Z", original_author="olduser"),
        issue(6, ANN, "2025-12-01T00:00:00Z")],
}


class FakeForge:
    host = "git.example.com"

    def __init__(self):
        self.paths = []

    def get(self, path):
        self.paths.append(path)
        if "page=" in path and "page=1&" not in path:
            return []  # every list fits on page 1
        return DATA[path.split("?")[0]]

    get_all = get


since = datetime(2026, 1, 5, tzinfo=timezone.utc)

# --- your reviews -------------------------------------------------------------------
f = FakeForge()
rows = ps.rows_for(ps.forge_search(f, "me", since, None), since, "me")
got = [(r["number"], r["tool"], r["event"], f"{r['round']}/{r['rounds']}", r["author"]) for r in rows]
expect("the window, thread replies, requests and own PRs are handled like GitHub's",
       [(7, "prr", "APPROVED", "2/3", "ann"), (7, "no-tool", "COMMENTED", "3/3", "ann"),
        (8, "no-tool", "APPROVED", "1/1", "olduser")], got)
expect("the repo carries the host", {"git.example.com/acme/widgets"}, {r["repo"] for r in rows})
expect("a merged PR reads MERGED", "MERGED", rows[-1]["pr_state"])
expect("the prr markers are read", ("full", "returned"), (rows[0]["mode"], rows[0]["source_b"]))
expect("comments are fetched only for a PR with a bodiless review of yours",
       [], [p for p in f.paths if p.startswith(f"{R}/8/reviews/")])
expect("--repo filters by OWNER/REPO", [], ps.forge_search(FakeForge(), "me", since, "acme/other"))

# --- --usage ------------------------------------------------------------------------
f = FakeForge()
page, ps.forge.PAGE = ps.forge.PAGE, 3  # a full first page, so only the window stops the paging
rows = ps.usage_rows(ps.forge_usage_search(f, "acme/widgets", since), since)
ps.forge.PAGE = page
expect("usage: paging stops at the first PR older than the window", [], [p for p in f.paths if "page=2" in p])
expect("usage: people's reviews in the window; no ghost, no thread reply",
       [("bob", 7, "09:00"), ("me", 7, "10:00"), ("me", 7, "12:00"), ("me", 8, "13:00")],
       sorted((r["login"], r["number"], f"{r['at']:%H:%M}") for r in rows))
expect("usage: a PR updated before the window is not read", [], [p for p in f.paths if "/pulls/6/" in p])

# --- what a review without the gate rests on -------------------------------------------
# A merge of main dismisses your approval and the re-review approves again without
# the gate: your decision re-signed, not one the policy made.
GATED = "<!-- prr -->\n<!-- prr-meta mode=full-review source_b=returned -->"
AUTO = "<!-- prr -->\n<!-- prr-meta mode=re-review gate=auto auto_rule=rereview auto_policy=hybrid{} -->"


def node(state, at, body, was=None):
    return {"state": state, "submittedAt": at, "body": body, "url": "u", "dismissedState": was,
            "author": {"__typename": "User", "login": "me"}, "comments": {"totalCount": 0, "nodes": []}}


def pr(n, *nodes):
    return {"author": {"login": "ann"}, "repository": {"nameWithOwner": "acme/widgets"}, "number": n,
            "title": "t", "state": "OPEN", "reviews": {"nodes": list(nodes)}}


prs = [pr(10, node("DISMISSED", "2026-01-06T10:00:00Z", GATED, "APPROVED"),
          node("APPROVED", "2026-01-07T10:00:00Z", AUTO.format(""))),            # before basis=: inferred
       pr(11, node("CHANGES_REQUESTED", "2026-01-06T10:00:00Z", GATED),
          node("APPROVED", "2026-01-07T10:00:00Z", AUTO.format(""))),
       pr(12, node("APPROVED", "2026-01-07T10:00:00Z", AUTO.format(" basis=user")))]  # the marker wins
rows = ps.rows_for(prs, since, "me")
expect("basis: inferred for older reviews, read from the marker otherwise",
       [(10, None), (10, "user"), (11, None), (11, "none"), (12, "user")],
       sorted(((r["number"], r["basis"]) for r in rows), key=lambda x: (x[0], x[1] or "")))
expect("re-approvals of your approval are told apart",
       "3 without the gate: 2 re-approved an approval given at the gate after a push, 1 decided by the policy",
       ps.auto_text(rows))
people = ps.usage_people(ps.usage_rows(prs, since), None, {})
expect("usage: the same split per reviewer", (3, 2), (people[0]["auto"], people[0]["auto_reapproved"]))

# --- host selection and tea logins ----------------------------------------------------
hosts = ["git.example.com"]
expect("--repo HOST/OWNER/REPO picks the host", ("git.example.com", "acme/widgets"),
       ps.split_host("Git.Example.com/acme/widgets", hosts))
expect("--repo OWNER/REPO picks none", (None, "acme/widgets"), ps.split_host("acme/widgets", hosts))
expect("an unlisted host is not a host", (None, "other.host/a/b"), ps.split_host("other.host/a/b", hosts))
with tempfile.NamedTemporaryFile("w", suffix=".yml", delete=False) as t:
    t.write("logins:\n- name: work\n  url: https://git.example.com\n  token: abc\n"
            "- name: home\n  url: 'https://codeberg.org'\n  token: def\n")
expect("tea hosts come from the url keys", ["codeberg.org", "git.example.com"], ps.tea_hosts(t.name))
os.unlink(t.name)
expect("no tea file, no hosts", [], ps.tea_hosts("/nonexistent/tea.yml"))

print("all passed" if not fails else f"{fails} failed")
sys.exit(1 if fails else 0)
