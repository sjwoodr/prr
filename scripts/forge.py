#!/usr/bin/env python3
"""Forgejo / Gitea backend for prr: answers the gh calls prr makes, in gh's shapes.

Opt-in. prr only routes here for a PR on a host listed in PRR_FORGEJO_HOSTS
(comma-separated, e.g. "git.example.com"); with that unset, every gh call goes
to the real gh exactly as before. The scripts set PRR_FORGE_HOST to the PR's
host and call this file wherever they would call gh:

  forge.py repo view --json nameWithOwner [-q EXPR]
  forge.py api user [--jq EXPR]
  forge.py api [--paginate] [--slurp] [--method M] [--input FILE|-] [--jq EXPR] PATH
  forge.py pr view N [--repo OWNER/REPO] --json FIELDS [-q EXPR]
  forge.py pr diff N [--repo OWNER/REPO]
  forge.py pr list [--repo OWNER/REPO] [--head BRANCH] [--state open] [--limit N] [--json FIELDS] [-q EXPR]
  forge.py auth git-credential get        (a git credential helper)

Only what prr uses is implemented. Where the Forgejo API differs from
GitHub's, the answer is translated:

- A PR's inline comments (GitHub: pulls/N/comments) are gathered from its
  reviews. Forgejo has no thread replies, so a comment on the same path, side
  and line as an earlier one is reported as a reply to it (in_reply_to_id).
- Posting a review maps event APPROVE to APPROVED, and each comment's
  line/side/start_line to new_position or old_position plus
  extra_lines_count. Forgejo would take "APPROVE" as a pending review.
- A thread reply (pulls/N/comments/ID/replies) is posted as a one-comment
  review on the same path, side and line, which Forgejo shows in that thread.
- Review states map to GitHub's (COMMENT -> COMMENTED, REQUEST_CHANGES ->
  CHANGES_REQUESTED); review requests are not reviews and are left out.
- check-runs come from commit statuses.

Auth: PRR_FORGEJO_TOKEN, or the token of the tea login (tea's config.yml, see tea_config)
whose URL has this host. The token goes in a request header, never argv.

Author: Steve Woodruff (@sjwoodr)
SPDX-License-Identifier: MIT
"""
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request

PAGE = 50


class ForgeError(Exception):
    pass


# --- configuration -------------------------------------------------------------

def listed_hosts(env=os.environ):
    return [h.strip().lower() for h in env.get("PRR_FORGEJO_HOSTS", "").split(",") if h.strip()]


def tea_config():
    """tea's config file: $XDG_CONFIG_HOME, then macOS's Application Support
    (where tea's xdg library puts it), then ~/.config."""
    home = os.path.expanduser("~")
    paths = [os.path.join(d, "tea", "config.yml") for d in (
        os.environ.get("XDG_CONFIG_HOME") or "",
        os.path.join(home, "Library", "Application Support"),
        os.path.join(home, ".config"),
    ) if d]
    return next((p for p in paths if os.path.isfile(p)), paths[-1])


def tea_token(host, path=None):
    """Token of the tea login for this host. A small reader for tea's own file:
    a `logins:` list of `- name: ...` blocks with `url:` and `token:` keys."""
    try:
        text = open(path or tea_config()).read()
    except OSError:
        return None
    for block in re.split(r"\n\s*-\s+(?=name:)", text):
        url = re.search(r"^\s*url:\s*(\S+)", block, re.M)
        tok = re.search(r"^\s*token:\s*(\S+)", block, re.M)
        if url and tok and urllib.parse.urlparse(url.group(1)).hostname == host:
            return tok.group(1).strip("'\"")
    return None


class Forge:
    def __init__(self, host, token=None):
        self.host = host
        self.base = f"https://{host}/api/v1"
        self.token = token or os.environ.get("PRR_FORGEJO_TOKEN") or tea_token(host)
        if not self.token:
            raise ForgeError(f"no token for {host}: set PRR_FORGEJO_TOKEN or `tea login add` for it")

    def request(self, method, path, body=None, raw=False):
        url = path if path.startswith("http") else f"{self.base}/{path.lstrip('/')}"
        data = None if body is None else json.dumps(body).encode()
        req = urllib.request.Request(url, data=data, method=method)
        req.add_header("Authorization", f"token {self.token}")
        req.add_header("Accept", "text/plain" if raw else "application/json")
        if data is not None:
            req.add_header("Content-Type", "application/json")
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                payload = r.read()
        except urllib.error.HTTPError as e:
            detail = e.read().decode(errors="replace")[:300]
            raise ForgeError(f"{method} {url}: HTTP {e.code}: {detail}") from None
        if raw:
            return payload.decode(errors="replace")
        return json.loads(payload) if payload.strip() else None

    def get(self, path):
        return self.request("GET", path)

    def get_all(self, path):
        """Every page of a list endpoint, as one list."""
        out, page = [], 1
        sep = "&" if "?" in path else "?"
        while True:
            batch = self.get(f"{path}{sep}page={page}&limit={PAGE}") or []
            out += batch
            if len(batch) < PAGE:
                return out
            page += 1


# --- translations (pure: tested offline in tests/forge-test.py) -----------------

REVIEW_STATE = {"APPROVED": "APPROVED", "REQUEST_CHANGES": "CHANGES_REQUESTED",
                "COMMENT": "COMMENTED", "PENDING": "PENDING"}
EVENT = {"APPROVE": "APPROVED", "REQUEST_CHANGES": "REQUEST_CHANGES", "COMMENT": "COMMENT"}


def gh_user(u):
    u = u or {}
    return {"login": u.get("login", ""), "name": u.get("full_name") or ""}


def latest_per_reviewer(reviews):
    """gh's latestReviews: each reviewer's newest review."""
    latest = {}
    for r in sorted(reviews, key=lambda r: r.get("submitted_at") or ""):
        latest[r["user"]["login"]] = r
    return list(latest.values())


def latest_statuses(statuses):
    """Each context's latest status. By id, not list order: the forge lists
    newest first by time, and statuses posted in the same second come in any
    order (a job's pending after its success)."""
    latest = {}
    for s in statuses:
        c = s.get("context")
        if c not in latest or s.get("id", 0) > latest[c].get("id", 0):
            latest[c] = s
    return list(latest.values())


def status_to_rollup(s):
    """A commit status as an item of gh's statusCheckRollup (a StatusContext)."""
    state = {"success": "SUCCESS", "failure": "FAILURE", "error": "ERROR",
             "pending": "PENDING", "warning": "NEUTRAL", "skipped": "SKIPPED"}.get(s.get("status"), "PENDING")
    return {"__typename": "StatusContext", "context": s.get("context"), "state": state,
            "targetUrl": s.get("target_url")}


FILE_STATUS = {"added": "added", "deleted": "removed", "removed": "removed",
               "changed": "modified", "modified": "modified", "renamed": "renamed", "copied": "copied"}


def file_to_gh(f):
    """A changed file (pulls/N/files) with GitHub's status names."""
    return dict(f, status=FILE_STATUS.get(f.get("status"), f.get("status")))


def review_to_gh(r):
    """A Forgejo review as GitHub's REST review, or None for a review request."""
    state = r.get("state")
    if state == "REQUEST_REVIEW":
        return None
    out = {"id": r["id"], "user": gh_user(r.get("user")), "body": r.get("body") or "",
           "state": REVIEW_STATE.get(state, state), "commit_id": r.get("commit_id"),
           "submitted_at": r.get("submitted_at"), "html_url": r.get("html_url")}
    if r.get("dismissed"):
        # GitHub keeps no verdict for a dismissed review; the forge does, and
        # auto_policy.basis() reads it to tell a dismissed approval from a
        # dismissed request for changes.
        out["state"], out["dismissed_state"] = "DISMISSED", out["state"]
    return out


def comment_to_gh(c):
    """A Forgejo review comment as GitHub's REST review comment.

    position is the new-file line, original_position the old-file line. A
    range covers extra_lines_count lines after the commented one, so GitHub's
    start_line is the commented line and line is the last line."""
    if c.get("position"):
        side, first = "RIGHT", c["position"]
    else:
        side, first = "LEFT", c.get("original_position") or None
    extra = c.get("extra_lines_count") or 0
    last = first + extra if (first and extra) else first
    start = first if (first and extra) else None
    return {"id": c["id"], "pull_request_review_id": c.get("pull_request_review_id"),
            "path": c.get("path"), "side": side, "line": last, "original_line": last,
            "start_line": start, "original_start_line": start,
            "start_side": side if start else None,
            "body": c.get("body") or "", "user": gh_user(c.get("user")),
            "commit_id": c.get("commit_id"), "original_commit_id": c.get("original_commit_id") or c.get("commit_id"),
            "diff_hunk": c.get("diff_hunk"), "created_at": c.get("created_at"),
            "updated_at": c.get("updated_at"), "html_url": c.get("html_url"),
            "in_reply_to_id": None}


def thread_comments(comments):
    """Mark later comments on the same path, side and line as replies to the
    first one: Forgejo shows them as one conversation, GitHub as a thread."""
    roots = {}
    for c in sorted(comments, key=lambda c: c["id"]):
        key = (c["path"], c["side"], c["line"])
        if key in roots:
            c["in_reply_to_id"] = roots[key]
        else:
            roots[key] = c["id"]
    return sorted(comments, key=lambda c: c["id"])


def review_payload_to_forgejo(p):
    """GitHub's review payload (event, body, commit_id, comments[] with
    path/line/side and optional start_line/start_side) in Forgejo's shape."""
    event = p.get("event", "COMMENT")
    if event not in EVENT:
        raise ForgeError(f"unknown review event {event!r}")
    out = {"event": EVENT[event], "body": p.get("body") or ""}
    if p.get("commit_id"):
        out["commit_id"] = p["commit_id"]
    comments = []
    for c in p.get("comments") or []:
        side = (c.get("side") or "RIGHT").upper()
        line = c["line"]
        start = c.get("start_line")
        if start and (c.get("start_side") or side).upper() != side:
            raise ForgeError(f"{c.get('path')}: a range across both sides of the diff has no Forgejo equivalent")
        first = start if (start and start < line) else line
        fc = {"path": c["path"], "body": c["body"]}
        fc["new_position" if side == "RIGHT" else "old_position"] = first
        if first != line:
            fc["extra_lines_count"] = line - first
        comments.append(fc)
    out["comments"] = comments
    return out


def review_decision(reviews, required=1):
    """gh's reviewDecision from the latest review of each reviewer."""
    latest = {}
    for r in sorted((r for r in reviews if r), key=lambda r: r.get("submitted_at") or ""):
        if r["state"] in ("APPROVED", "CHANGES_REQUESTED", "DISMISSED"):
            latest[r["user"]["login"]] = r["state"]
    states = list(latest.values())
    if "CHANGES_REQUESTED" in states:
        return "CHANGES_REQUESTED"
    if states.count("APPROVED") >= max(required, 1):
        return "APPROVED"
    return "REVIEW_REQUIRED"


def status_to_check_run(s):
    state = s.get("status")
    concl = {"success": "success", "failure": "failure", "error": "failure", "warning": "neutral",
             "skipped": "skipped"}.get(state)
    return {"name": s.get("context"), "status": "completed" if concl else "in_progress",
            "conclusion": concl, "details_url": s.get("target_url")}


def pr_state(pr):
    return "MERGED" if pr.get("merged") else ("OPEN" if pr.get("state") == "open" else "CLOSED")


def mergeable(pr):
    # Forgejo also reports a WIP (draft) PR as not mergeable; that is not a conflict.
    if pr.get("draft"):
        return "UNKNOWN"
    return {True: "MERGEABLE", False: "CONFLICTING"}.get(pr.get("mergeable"), "UNKNOWN")


# --- gh commands ----------------------------------------------------------------

def split_repo(repo):
    owner, _, name = (repo or "").partition("/")
    if not owner or not name:
        raise ForgeError(f"need OWNER/REPO, got {repo!r}")
    return owner, name


def origin_repo(host):
    """OWNER/REPO of the current directory's origin, if it is on this host."""
    try:
        url = subprocess.run(["git", "remote", "get-url", "origin"], capture_output=True,
                             text=True, check=True).stdout.strip()
    except (OSError, subprocess.CalledProcessError):
        return None
    m = (re.match(r"^[\w.-]+@([^:/]+):(?:\d+/)?(.+?)(?:\.git)?/?$", url)
         or re.match(r"^\w+://(?:[^@/]+@)?([^:/]+)(?::\d+)?/(.+?)(?:\.git)?/?$", url))
    if not m or m.group(1).lower() != host:
        return None
    return m.group(2)


class Gh:
    def __init__(self, forge):
        self.f = forge
        self._pr = {}

    def pr(self, repo, n):
        key = (repo, int(n))
        if key not in self._pr:
            self._pr[key] = self.f.get(f"repos/{repo}/pulls/{int(n)}")
        return self._pr[key]

    def reviews(self, repo, n):
        return [r for r in map(review_to_gh, self.f.get_all(f"repos/{repo}/pulls/{int(n)}/reviews")) if r]

    def comments(self, repo, n):
        out = []
        for r in self.f.get_all(f"repos/{repo}/pulls/{int(n)}/reviews"):
            if r.get("comments_count"):
                out += [comment_to_gh(c) for c in self.f.get(f"repos/{repo}/pulls/{int(n)}/reviews/{r['id']}/comments") or []]
        return thread_comments(out)

    def required_approvals(self, repo, branch):
        try:
            for p in self.f.get(f"repos/{repo}/branch_protections") or []:
                if p.get("rule_name") == branch or p.get("branch_name") == branch:
                    return p.get("required_approvals") or 1
        except ForgeError:
            pass
        return 1

    def view(self, repo, n, fields):
        pr = self.pr(repo, n)
        out = {}
        simple = {
            "number": lambda: pr["number"], "title": lambda: pr.get("title"),
            "body": lambda: pr.get("body") or "", "url": lambda: pr.get("html_url"),
            "state": lambda: pr_state(pr), "isDraft": lambda: bool(pr.get("draft")),
            "headRefName": lambda: pr["head"]["ref"], "headRefOid": lambda: pr["head"]["sha"],
            "baseRefName": lambda: pr["base"]["ref"], "baseRefOid": lambda: pr["base"]["sha"],
            "author": lambda: gh_user(pr.get("user")), "mergeable": lambda: mergeable(pr),
            "additions": lambda: pr.get("additions"), "deletions": lambda: pr.get("deletions"),
            "changedFiles": lambda: pr.get("changed_files"),
            "reviewRequests": lambda: [gh_user(u) for u in pr.get("requested_reviewers") or []],
            "labels": lambda: [{"name": l.get("name")} for l in pr.get("labels") or []],
        }
        reviews = None
        for f in fields:
            if f in simple:
                out[f] = simple[f]()
            elif f in ("reviews", "reviewDecision", "latestReviews"):
                reviews = reviews if reviews is not None else self.reviews(repo, n)
                if f == "reviewDecision":
                    out[f] = review_decision(reviews, self.required_approvals(repo, pr["base"]["ref"]))
                else:
                    out[f] = [{"author": r["user"], "state": r["state"], "body": r["body"],
                               "submittedAt": r["submitted_at"], "commit": {"oid": r["commit_id"]}}
                              for r in (latest_per_reviewer(reviews) if f == "latestReviews" else reviews)]
            elif f == "statusCheckRollup":
                statuses = self.f.get_all(f"repos/{repo}/commits/{pr['head']['sha']}/statuses")
                out[f] = [status_to_rollup(s) for s in latest_statuses(statuses)]
            elif f == "commits":
                out[f] = [{"oid": c.get("sha"),
                           "committedDate": ((c.get("commit") or {}).get("committer") or {}).get("date") or c.get("created")}
                          for c in self.f.get_all(f"repos/{repo}/pulls/{int(n)}/commits")]
            elif f == "files":
                out[f] = [{"path": x.get("filename"), "additions": x.get("additions"),
                           "deletions": x.get("deletions")}
                          for x in self.f.get_all(f"repos/{repo}/pulls/{int(n)}/files")]
            elif f == "comments":
                out[f] = [{"author": gh_user(c.get("user")), "body": c.get("body") or "",
                           "createdAt": c.get("created_at"), "url": c.get("html_url")}
                          for c in self.f.get_all(f"repos/{repo}/issues/{int(n)}/comments")]
            else:
                raise ForgeError(f"pr view: field {f!r} is not supported for Forgejo/Gitea")
        return out

    def post_review(self, repo, n, payload):
        r = self.f.request("POST", f"repos/{repo}/pulls/{int(n)}/reviews", review_payload_to_forgejo(payload))
        return review_to_gh(r) or r

    def reply(self, repo, n, to, body):
        target = next((c for c in self.comments(repo, n) if c["id"] == int(to)), None)
        if not target:
            raise ForgeError(f"no review comment {to} on {repo}#{n}")
        root = target["in_reply_to_id"] or target["id"]
        anchor = {"path": target["path"], "side": target["side"], "line": target["line"], "body": body}
        if target["start_line"]:
            anchor["start_line"] = target["start_line"]
        review = self.f.request("POST", f"repos/{repo}/pulls/{int(n)}/reviews", review_payload_to_forgejo(
            {"event": "COMMENT", "body": "", "commit_id": target["commit_id"], "comments": [anchor]}))
        posted = self.f.get(f"repos/{repo}/pulls/{int(n)}/reviews/{review['id']}/comments") or [{}]
        return {"id": posted[0].get("id"), "in_reply_to_id": root, "html_url": posted[0].get("html_url")}

    def api(self, path, method="GET", body=None, paginate=False, raw=False):
        path = path.lstrip("/")
        # GitHub's raw file contents (Accept: application/vnd.github.raw).
        m = re.match(r"^repos/([^/]+/[^/]+)/contents/(.+)$", path)
        if m and method == "GET" and raw:
            return RawText(self.f.request("GET", f"repos/{m.group(1)}/raw/{m.group(2)}", raw=True))
        m = re.match(r"^repos/([^/]+/[^/]+)/pulls/(\d+)/files$", path)
        if m and method == "GET":
            return [file_to_gh(f) for f in self.f.get_all(path)]
        m = re.match(r"^repos/([^/]+/[^/]+)/pulls/(\d+)/(comments|reviews)$", path)
        if m and method == "GET":
            repo, n, what = m.groups()
            return self.comments(repo, n) if what == "comments" else self.reviews(repo, n)
        if m and method == "POST" and m.group(3) == "reviews":
            return self.post_review(m.group(1), m.group(2), body or {})
        m = re.match(r"^repos/([^/]+/[^/]+)/pulls/(\d+)/comments/(\d+)/replies$", path)
        if m and method == "POST":
            return self.reply(m.group(1), m.group(2), m.group(3), (body or {}).get("body", ""))
        m = re.match(r"^repos/([^/]+/[^/]+)/commits/([^/]+)/check-runs$", path)
        if m and method == "GET":
            statuses = self.f.get_all(f"repos/{m.group(1)}/commits/{m.group(2)}/statuses")
            runs = [status_to_check_run(s) for s in latest_statuses(statuses)]
            return {"total_count": len(runs), "check_runs": runs}
        if path == "user" and method == "GET":
            return {"login": self.f.get("user")["login"]}
        if method == "GET":
            return self.f.get_all(path) if paginate else self.f.get(path)
        return self.f.request(method, path, body)


class RawText(str):
    """A non-JSON answer (file contents), written out as it is."""


# --- command line ---------------------------------------------------------------

def emit(value, jq_expr=None, slurp=False):
    if isinstance(value, RawText):
        sys.stdout.write(value)
        return
    if slurp:
        value = [value]
    text = json.dumps(value)
    if jq_expr:
        r = subprocess.run(["jq", "-r", jq_expr], input=text, capture_output=True, text=True)
        if r.returncode:
            raise ForgeError(f"jq: {r.stderr.strip()}")
        sys.stdout.write(r.stdout)
    else:
        sys.stdout.write(text + "\n")


def take(args, *names, flag=False):
    """Remove an option (and its value) from args; return the value."""
    for name in names:
        for i, a in enumerate(args):
            if a == name:
                del args[i]
                return True if flag else args.pop(i)
            if not flag and a.startswith(name + "="):
                del args[i]
                return a.split("=", 1)[1]
    return False if flag else None


def git_credential(forge, args):
    if args[:1] != ["get"]:
        return 0  # store / erase: nothing to keep
    fields = dict(line.split("=", 1) for line in sys.stdin.read().splitlines() if "=" in line)
    if fields.get("host", "").split(":")[0].lower() == forge.host:
        sys.stdout.write(f"username=prr\npassword={forge.token}\n")
    return 0


def main(argv):
    host = os.environ.get("PRR_FORGE_HOST", "").lower()
    if not host or host not in listed_hosts():
        raise ForgeError("PRR_FORGE_HOST must name a host listed in PRR_FORGEJO_HOSTS")
    forge = Forge(host)
    gh = Gh(forge)
    args = list(argv)
    if args[:2] == ["auth", "git-credential"]:
        return git_credential(forge, args[2:])
    jq_expr = take(args, "--jq", "-q")
    if args[:2] == ["repo", "view"]:
        take(args, "--json")
        repo = origin_repo(host)
        if not repo:
            raise ForgeError(f"the current directory's origin is not a repo on {host}")
        emit({"nameWithOwner": repo}, jq_expr)
    elif args[:1] == ["api"]:
        args = args[1:]
        paginate = take(args, "--paginate", flag=True)
        slurp = take(args, "--slurp", flag=True)
        method = (take(args, "--method", "-X") or "GET").upper()
        input_file = take(args, "--input")
        headers = []
        while (h := take(args, "-H", "--header")):
            headers.append(h)
        raw = any(h.lower().replace(" ", "") == "accept:application/vnd.github.raw" for h in headers)
        if len(args) != 1:
            raise ForgeError(f"api: expected one path, got {args}")
        body = None
        if input_file:
            body = json.load(sys.stdin if input_file == "-" else open(input_file))
        result = gh.api(args[0], method, body, paginate=paginate, raw=raw)
        emit(result, jq_expr, slurp=slurp and paginate)
    elif args[:2] == ["pr", "view"]:
        args = args[2:]
        repo = take(args, "--repo", "-R") or origin_repo(host)
        fields = [f for f in (take(args, "--json") or "").split(",") if f]
        if not args or not fields:
            raise ForgeError("pr view: needs a number and --json FIELDS")
        emit(gh.view(repo, args[0], fields), jq_expr)
    elif args[:2] == ["pr", "diff"]:
        args = args[2:]
        repo = take(args, "--repo", "-R") or origin_repo(host)
        sys.stdout.write(forge.request("GET", f"repos/{repo}/pulls/{int(args[0])}.diff", raw=True))
    elif args[:2] == ["pr", "list"]:
        args = args[2:]
        repo = take(args, "--repo", "-R") or origin_repo(host)
        head = take(args, "--head")
        author = take(args, "--author", "-A")
        if author == "@me":
            author = forge.get("user")["login"]
        state = (take(args, "--state") or "open").lower()
        limit = int(take(args, "--limit", "-L") or 30)
        fields = [f for f in (take(args, "--json") or "number").split(",") if f]
        prs = [p for p in forge.get_all(f"repos/{repo}/pulls?state={state if state != 'merged' else 'closed'}")
               if (not head or p["head"]["ref"] == head) and (state != "merged" or p.get("merged"))
               and (not author or (p.get("user") or {}).get("login") == author)][:limit]
        out = []
        for p in prs:
            gh._pr[(repo, p["number"])] = p
            out.append(gh.view(repo, p["number"], fields))
        emit(out, jq_expr)
    else:
        raise ForgeError(f"not supported for Forgejo/Gitea: gh {' '.join(argv)}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except ForgeError as e:
        print(f"forge.py: {e}", file=sys.stderr)
        sys.exit(1)
