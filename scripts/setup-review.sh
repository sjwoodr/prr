#!/usr/bin/env bash
# setup-review.sh — prr skill step 1: resolve a PR, create an isolated
# detached worktree, gather the review artifacts, and detect the mode:
# a full review, a self-review of your own PR (full pass, report-only), or
# a re-review of a PR you already reviewed. --branch does the same for a local
# branch with no PR: a branch review, report-only, with no GitHub calls.
#
# Usage:  setup-review.sh [--silent] [--noeyes] [--full] [--allow-conflicts] [--auto=<level>] <PR-url-or-number> [owner/repo]
#         setup-review.sh --threads <PR-url-or-number> [owner/repo]
#         setup-review.sh --branch [<dir>] [--base=<ref>]
# A full PR URL works from any directory; a bare PR number must be run from
# inside the PR's git repo.
#
# --silent is stealth mode: suppress every Slack signal for this review, so
# nothing on the team's chat post says it is happening or how it ended.
#
# --noeyes skips only the :eyes: at start. The outcome reaction and thread
# reply still post if the review does. For a review started unattended, which
# has nobody there to see the review through. (:eyes: comes off at the gate in
# every review, via --threads.)
#
# A PR with merge conflicts is refused (exit 4) before anything is created:
# resolving them changes the code, so a review now would be spent again on the
# re-review after the fix. --allow-conflicts (or `conflicts`) reviews it anyway.
#
# --auto=<level> (or `auto=<level>`) sets this run's auto policy, which says
# when a review may be posted without the approval gate: off, merge-only,
# hybrid, full or comment. Without it PRR_AUTO_POLICY decides, default off.
# The level and the facts it rests on go to /tmp/pr-<N>-auto.json, which
# check-payload.py holds the payload to (scripts/auto_policy.py, auto.md).
#
# --threads touches nothing but the comment artifact: it re-reads the PR's
# inline comments and reviews, rewrites /tmp/pr-<N>-comments.json, and lists
# what other people posted since this review started, so a comment that lands
# mid-review (another reviewer, a bot, an author reply) is seen before the gate.
# It also clears the :eyes: from the chat post, since it runs at the gate, when
# the review work is done and the run may sit waiting for an answer.
#
# Author: Steve Woodruff (@sjwoodr)
# SPDX-License-Identifier: MIT
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/keyring-env.sh"

# Pull the stealth flag out of the arg list wherever it appears, so the
# positional parsing below is unaffected by it. The bare `silent` spelling is
# accepted alongside `--silent` because the skill's own front-door form reads
# `/prr silent <PR>`, mirroring `/prr test-mode <PR>`.
silent=0
noeyes=0
threads=0
force_full=0
allow_conflicts=0
branch_mode=0
base_ref=""
auto_arg=""
_args=()
for _a in "$@"; do
  case "$_a" in
    --silent|silent) silent=1 ;;
    --auto=*|auto=*) auto_arg="${_a#*=}" ;;
    --noeyes|noeyes) noeyes=1 ;;
    --threads) threads=1 ;;
    # A full review even when you already reviewed this PR (a major rework).
    --full|full) force_full=1 ;;
    --allow-conflicts|conflicts) allow_conflicts=1 ;;
    --branch|branch) branch_mode=1 ;;
    --base=*) base_ref="${_a#--base=}" ;;
    *) _args+=("$_a") ;;
  esac
done
# Guarded rather than a bare "${_args[@]}": bash 3.2 (stock macOS) errors on an
# empty array expansion under `set -u`, and `setup-review.sh --silent` with no
# PR is exactly that. Falling through to the usage error below is the point.
if ((${#_args[@]})); then set -- "${_args[@]}"; else set --; fi

if [[ -n "$base_ref" ]] && ((!branch_mode)); then
  echo "error: --base=<ref> applies only to --branch; a PR's base comes from GitHub" >&2
  exit 2
fi

# The Source C line of the self-review and branch-review context blocks,
# extracted so both print the same three variants from the same variables.
print_source_c_line() {
  self_c_on="$(printf '%s' "${PRR_SOURCE_C_SELF_REVIEW:-}" | tr '[:upper:]' '[:lower:]')"
  legacy_c="${PRR_SELF_REVIEW_C:-}"
  case "$legacy_c" in off|none|false|0) legacy_c="" ;; esac
  self_c=""
  case "$self_c_on" in
    1|on|true|yes) self_c="${PRR_SOURCE_C_MODEL:-$legacy_c}" ;;
    "")            self_c="$legacy_c" ;;
  esac
  if [[ -n "$self_c" ]]; then
    echo "  source C:        on by default, model $self_c (noC to skip)"
  elif [[ "$self_c_on" =~ ^(1|on|true|yes)$ ]]; then
    echo "  source C:        opt-in (PRR_SOURCE_C_SELF_REVIEW is on, but PRR_SOURCE_C_MODEL is unset)"
  else
    echo "  source C:        opt-in (set PRR_SOURCE_C_SELF_REVIEW=on to run it on every self-review)"
  fi
}

# --- Branch review (no PR) -----------------------------------------------
# A review of the commits on a local git branch against a base. It never calls
# gh or Slack; its only network use is a best-effort `git fetch origin` when no
# --base is given. It runs to completion here and exits, before any PR-mode
# code below, so none of that can run in branch mode.
if ((branch_mode)); then
  dir="${1:-.}"
  if [[ ! -d "$dir" ]] \
     || ! git -C "$dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo "error: '$dir' is not inside a git work tree" >&2
    exit 2
  fi
  toplevel="$(git -C "$dir" rev-parse --show-toplevel)"
  head_sha="$(git -C "$dir" rev-parse --verify -q 'HEAD^{commit}')" || {
    echo "error: '$dir' has no commits to review" >&2
    exit 2
  }
  if branch_name="$(git -C "$dir" symbolic-ref --short HEAD 2>/dev/null)" && [[ -n "$branch_name" ]]; then
    branch_label="$branch_name"
    key_component="$branch_name"
  else
    branch_label="HEAD (detached)"
    key_component="$head_sha"
  fi

  fetch_note="not tried"
  if [[ -z "$base_ref" ]] && git -C "$dir" remote get-url origin >/dev/null 2>&1; then
    if git -C "$dir" fetch -q origin 2>/dev/null; then
      fetch_note="ok"
    else
      fetch_note="failed"
    fi
  fi
  if [[ -n "$base_ref" ]]; then
    base="$base_ref"
  else
    base=""
    for cand in "$(git -C "$dir" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null || true)" \
                origin/main origin/master main master; do
      [[ -n "$cand" ]] || continue
      if git -C "$dir" rev-parse --verify --quiet "${cand}^{commit}" >/dev/null 2>&1; then
        base="$cand"
        break
      fi
    done
    if [[ -z "$base" ]]; then
      echo "error: could not resolve a base branch for '${branch_label}'; pass --base=<ref>" >&2
      exit 2
    fi
  fi
  [[ "$fetch_note" == failed ]] && fetch_note="failed (using the last fetched $base)"

  merge_base="$(git -C "$dir" merge-base "$base" "$head_sha" 2>/dev/null)" \
    || { echo "error: no merge base between '$base' and '${branch_label}'" >&2; exit 2; }
  if [[ "$merge_base" == "$head_sha" ]]; then
    echo "nothing to review: ${branch_label} has no commits ahead of ${base}"
    exit 3
  fi

  # The branch key stands in for the PR number in every /tmp/pr-<K>-* path.
  # Ceiling: a real PR numbered 9000000-9999999, or two branches hashing alike,
  # would share these files. The key is deterministic, so re-running setup on
  # the same branch reuses it.
  csum="$(printf '%s' "${toplevel}|${key_component}" | cksum | awk '{print $1}')"
  key=$(( 9000000 + (csum % 1000000) ))

  wt="/tmp/pr-${key}-wt"
  view="/tmp/pr-${key}-view.json"
  diff_f="/tmp/pr-${key}-diff.txt"
  comments="/tmp/pr-${key}-comments.json"
  reviews="/tmp/pr-${key}-reviews.json"
  mode_f="/tmp/pr-${key}-mode"
  branch_f="/tmp/pr-${key}-branch"
  silent_marker="/tmp/pr-${key}-silent"

  # Stale artifacts from an earlier run of this same branch would mislead the
  # skill; the worktree is handled separately below.
  rm -f "$view" "$diff_f" "$comments" "$reviews" "$mode_f" "$branch_f" \
    "$silent_marker" "/tmp/pr-${key}-started" "/tmp/pr-${key}-prior-review.json" \
    "/tmp/pr-${key}-since-diff.txt" "/tmp/pr-${key}-drift.txt" "/tmp/pr-${key}-ticket.txt" \
    "/tmp/pr-${key}-conflict-fix.json" "/tmp/pr-${key}-conflict-fix.txt" \
    "/tmp/pr-${key}-source-b.md" "/tmp/pr-${key}-source-b.log" \
    "/tmp/pr-${key}-source-c.md" "/tmp/pr-${key}-source-c.log"
  date +%s > "/tmp/pr-${key}-started"

  # Drop whatever a previous run left registered at $wt, then detach a fresh
  # worktree of <head> from the reviewed repo itself. The registration lives in
  # the reviewed repo, so only that repo's git can remove it.
  if git -C "$toplevel" worktree list --porcelain 2>/dev/null | grep -qF "$wt"; then
    git -C "$toplevel" worktree remove "$wt" --force 2>/dev/null || true
    git -C "$toplevel" worktree prune 2>/dev/null || true
  fi
  rm -rf "$wt"
  git -C "$toplevel" worktree add --detach "$wt" "$head_sha" >/dev/null

  git -C "$toplevel" diff "$merge_base" "$head_sha" > "$diff_f"
  base_sha="$(git -C "$toplevel" rev-parse "${base}^{commit}")"
  # No rename detection (a rename is listed as its delete and its add) and no
  # path quoting, so every path is the file's real name, as in a PR's file list.
  files_json="$(git -C "$toplevel" -c core.quotePath=false diff --no-renames --numstat "$merge_base" "$head_sha" \
    | jq -Rn '[inputs
      | rtrimstr("\t")
      | split("\t")
      | {path: .[2],
         additions: (if .[0] == "-" then 0 else (.[0] | tonumber) end),
         deletions: (if .[1] == "-" then 0 else (.[1] | tonumber) end)}]')"

  # Title: the oldest commit's subject. Body: every commit's full message in
  # the range, oldest first, joined by a --- line. Author: the newest commit's.
  old_commit="$(git -C "$toplevel" rev-list --reverse "$merge_base..$head_sha" | head -1)"
  title="$(git -C "$toplevel" log -1 --format=%s "$old_commit")"
  body=""
  ci=0
  for c in $(git -C "$toplevel" rev-list --reverse "$merge_base..$head_sha"); do
    msg="$(git -C "$toplevel" log -1 --format=%B "$c")"
    ((ci)) && body="$body
---
"
    body="${body}${msg%$'\n'}"
    ci=1
  done
  author_name="$(git -C "$toplevel" log -1 --format=%an "$head_sha")"

  jq -n --argjson number "$key" --arg title "$title" --arg body "$body" \
    --arg headRefName "$branch_label" --arg baseRefName "$base" \
    --arg baseRefOid "$base_sha" --arg mergeBaseOid "$merge_base" \
    --arg headRefOid "$head_sha" --arg name "$author_name" --argjson files "$files_json" \
    '{number: $number, title: $title, body: $body,
      headRefName: $headRefName, baseRefName: $baseRefName,
      baseRefOid: $baseRefOid, mergeBaseOid: $mergeBaseOid, headRefOid: $headRefOid,
      author: {login: "", name: $name}, files: $files,
      reviews: [], comments: [], state: "LOCAL", reviewDecision: ""}' > "$view"
  printf '[]' > "$comments"; printf '[]' > "$reviews"
  printf 'branch-review\n' > "$mode_f"
  printf '%s\n%s\n%s\n%s\n' "$toplevel" "$head_sha" "$base" "$merge_base" > "$branch_f"
  : > "$silent_marker"

  printf 'prr setup complete\n'
  printf '  repo:            %s (local branch, no PR)\n' "$toplevel"
  printf '  pr:              none; branch review key %s  %s\n' "$key" "$title"
  printf '  branch:          %s\n' "$branch_label"
  printf '  base:            %s at %s, merge base %s\n' "$base" "${base_sha:0:9}" "${merge_base:0:9}"
  printf '  fetch:           %s\n' "$fetch_note"
  printf '  head sha:        %s\n' "$head_sha"
  printf '  worktree:        %s\n' "$wt"
  printf '  pr source:       local branch\n'
  printf '  files changed:   %s\n' "$(jq '.files | length' "$view")"
  printf '  prior comments:  0\n'
  printf '  MODE:            branch-review\n'
  echo "  source B model:  ${PRR_SOURCE_B_MODEL:-agent default (set PRR_SOURCE_B_MODEL to override)}"
  echo "  source C model:  ${PRR_SOURCE_C_MODEL:-none set (C=<model> picks one, or set PRR_SOURCE_C_MODEL)}"
  cat <<EOF
artifacts:
  view json:       $view
  diff:            $diff_f
  prior comments:  $comments
EOF

  # Linked ticket: the same ticket regex over the title and the body, plus a
  # key at the start of the branch name or after a slash (ABC-123-add-widget
  # and feature/ABC-123-add-widget both link ABC-123).
  tickets="$({ printf '%s\n' "$title"; printf '%s\n' "$body"; } \
    | grep -oE 'atlassian\.net/browse/[A-Z][A-Z0-9]+-[0-9]+|github\.com/[^/ ]+/[^/ ]+/issues/[0-9]+|^\[[A-Z][A-Z0-9]+-[0-9]+\]|^[A-Z][A-Z0-9]+-[0-9]+:' \
    | sed -E 's#.*/browse/##; s#^\[##; s#\]$##; s#:$##' \
    | awk '!seen[$0]++' || true)"
  branch_ticket="$(printf '%s\n' "$branch_label" | grep -oE '(^|/)[A-Z][A-Z0-9]+-[0-9]+' | sed 's#^/##' | head -1 || true)"
  tickets="$(printf '%s\n%s\n' "${tickets// /$'\n'}" "$branch_ticket" \
    | sed '/^$/d' | awk '!seen[$0]++' | paste -sd' ' -)"
  echo "linked ticket:     ${tickets:-none in the title, body or branch name}"
  jira_keys="$(tr ' ' '\n' <<<"$tickets" | grep -E '^[A-Z][A-Z0-9]+-[0-9]+$' | head -3 | paste -sd' ' - || true)"
  if [[ -n "$jira_keys" && -n "${JIRA_BASE_URL:-}" && -n "${JIRA_EMAIL:-}" && -n "${JIRA_API_TOKEN:-}" ]]; then
    # shellcheck disable=SC2086 # one argument per key
    python3 "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/jira-ticket.py" "$key" $jira_keys || true
  fi

  cat <<EOF
branch-review context:
  posting:         none; there is no PR. Report findings to the user only
  ci:              not read; there is no PR
EOF
  if [[ -n "$(git -C "$toplevel" status --porcelain --untracked-files=no)" ]]; then
    uncommitted="$(git -C "$toplevel" status --porcelain --untracked-files=no | wc -l | tr -d ' ')"
    echo "  uncommitted:     $uncommitted file(s) changed and not committed; the review covers commits only"
  fi
  print_source_c_line

  # Status-line marker, the same file PR mode writes; cleared by post-review.sh.
  printf 'prr: branch-reviewing %s\n' "$branch_label" \
    > "/tmp/prr-status-${CLAUDE_CODE_SESSION_ID:-nosession}" 2>/dev/null || true
  exit 0
fi

arg="${1:?usage: setup-review.sh [--silent] <PR-url-or-number> [owner/repo]}"
repo="${2:-}"

# Forgejo / Gitea, opt-in through PRR_FORGEJO_HOSTS (scripts/forge-env.sh).
# With it unset, sourcing this only defines gh() as a pass-through to gh.
# shellcheck source=forge-env.sh disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/forge-env.sh"
unset PRR_FORGE_HOST
prr_url_host="" prr_url_repo="" prr_url_number=""  # set by prr_forge_parse_url

# Accept a full GitHub PR URL, a PR URL on a PRR_FORGEJO_HOSTS host, or a bare
# number.
if [[ "$arg" =~ ^https://github\.com/([^/]+)/([^/]+)/pull/([0-9]+) ]]; then
  repo="${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
  number="${BASH_REMATCH[3]}"
elif prr_forge_parse_url "$arg"; then
  repo="$prr_url_repo"
  number="$prr_url_number"
  export PRR_FORGE_HOST="$prr_url_host"
elif [[ "$arg" =~ ^[0-9]+$ ]]; then
  number="$arg"
  # A bare number inside a clone whose origin is a listed Forgejo/Gitea host.
  if forge_host="$(prr_forge_origin_host)"; then
    export PRR_FORGE_HOST="$forge_host"
  fi
else
  echo "error: '$arg' is neither a PR URL nor a number" >&2
  exit 2
fi

# Identify the current directory's repo, if we are inside one at all.
current_repo=""
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  current_repo="$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null || true)"
fi

# A bare PR number carries no repo of its own, so it must be run from inside
# the PR's repo. A full PR URL carries owner/repo and works from anywhere.
if [[ -z "$repo" ]]; then
  if [[ -z "$current_repo" ]]; then
    echo "error: a bare PR number must be run from inside the PR's git repo;" \
         "pass a full PR URL to review a repo you do not have locally" >&2
    exit 2
  fi
  repo="$current_repo"
fi

# Record the PR's backend for post-review.sh, conflict-fix.py and the later
# steps, so they all talk to the same forge for this PR.
if [[ -n "${PRR_FORGE_HOST:-}" ]]; then
  printf '%s %s\n' "$PRR_FORGE_HOST" "$repo" > "/tmp/pr-${number}-forge"
  echo "backend: Forgejo/Gitea at $PRR_FORGE_HOST (scripts/forge.py stands in for gh)"
else
  rm -f "/tmp/pr-${number}-forge"
fi

if ((threads)); then
  comments="/tmp/pr-${number}-comments.json"
  started="$(cat "/tmp/pr-${number}-started" 2>/dev/null || echo 0)"
  [[ "$started" =~ ^[0-9]+$ ]] || started=0
  me="$(gh api user --jq .login)"
  gh api --paginate "repos/${repo}/pulls/${number}/comments" | jq -s 'add // []' > "$comments.tmp" \
    && mv "$comments.tmp" "$comments"
  reviews_now="$(gh api --paginate "repos/${repo}/pulls/${number}/reviews" | jq -s 'add // []')"
  # New since the stamp, and not yours. A review with an empty body is a
  # thread reply's wrapper; its comment is already in the inline list.
  new="$(jq -r --arg me "$me" --argjson t "$started" --argjson reviews "$reviews_now" '
    def recent(ts): (ts | sub("\\.[0-9]+"; "") | fromdateiso8601) >= $t;
    ( [ .[] | select(.user.login != $me and recent(.created_at))
        | "inline  \(.user.login)  \(.path):\(.line // .original_line // "-")\(if .in_reply_to_id then "  (reply in thread \(.in_reply_to_id))" else "" end)\n        \(.body | gsub("\n"; " ") | .[0:300])" ]
    + [ $reviews[] | select(.user.login != $me and .submitted_at != null and recent(.submitted_at) and ((.body // "") != ""))
        | "review  \(.user.login)  \(.state)\n        \(.body | gsub("\n"; " ") | .[0:300])" ] )
    | .[]' "$comments")"
  # GNU date takes -d @epoch, BSD/macOS date takes -r epoch.
  since='the beginning'
  if ((started)); then
    since="$(date -d "@$started" '+%H:%M:%S' 2>/dev/null || date -r "$started" '+%H:%M:%S')"
  fi
  echo "prr threads: ${repo} #${number}, since ${since}"
  if [[ -n "$new" ]]; then
    printf '%s\n' "$new"
  else
    echo "  nothing new from anyone else"
  fi
  # --threads runs just before every gate, so the review work is done: take
  # the :eyes: off the chat post now rather than at post time. The gate can
  # wait hours for an answer, and a marker saying "someone is reviewing this"
  # in that time keeps other reviewers away. Unconditional, like post-review's
  # clear_eyes: removing a reaction only takes a signal away, so it is safe
  # under stealth, and a no-op without Slack configured or with no marker.
  python3 "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/slack_react.py" \
    --repo "$repo" --number "$number" --unreact eyes || true
  exit 0
fi

# Refuse a PR with merge conflicts before touching anything (no worktree, no
# :eyes:, nothing to clean up). GitHub computes mergeability lazily and says
# UNKNOWN until it has, so ask a few times; still UNKNOWN means review it.
if ((!allow_conflicts)); then
  mergeable=UNKNOWN
  for _ in 1 2 3 4 5; do
    mergeable="$(gh pr view "$number" --repo "$repo" --json mergeable --jq .mergeable 2>/dev/null || echo UNKNOWN)"
    [[ "$mergeable" == UNKNOWN ]] || break
    sleep 2
  done
  if [[ "$mergeable" == CONFLICTING ]]; then
    echo "prr: #${number} has merge conflicts with its base branch; not reviewing it until they are resolved."
    echo "     Resolving them changes the code, so this review would be redone. To review it anyway: conflicts"
    # In a review-watch pane, the result file is what closes the pane.
    if [[ -n "${PRR_FANOUT_PANE:-}" ]]; then
      printf 'pr=%s status=conflicts event=none comments=0\n' "$number" > "/tmp/prr-fanout-${number}.result"
    fi
    exit 4
  fi
fi

wt="/tmp/pr-${number}-wt"
view="/tmp/pr-${number}-view.json"
diff="/tmp/pr-${number}-diff.txt"
comments="/tmp/pr-${number}-comments.json"
reviews="/tmp/pr-${number}-reviews.json"
prior_json="/tmp/pr-${number}-prior-review.json"
since_diff="/tmp/pr-${number}-since-diff.txt"
silent_marker="/tmp/pr-${number}-silent"

# Stale artifacts from an earlier run would mislead the skill. The silent marker
# is cleared here rather than left to the write below, so a stealth review of a
# PR cannot make an ordinary review of that same PR quietly stealthy later.
# An abandoned run's pass reports go too: an agent looking for this review's
# Source B found one holding only an earlier run's login error, and took it for
# this run's. Setup never runs while a pass is writing one (re-runs happen
# before the passes start, or at the gate after they end).
rm -f "$prior_json" "$since_diff" "$silent_marker" "/tmp/pr-${number}-drift.txt" \
  "/tmp/pr-${number}-ticket.txt" "/tmp/pr-${number}-auto.json" \
  "/tmp/pr-${number}-conflict-fix.json" "/tmp/pr-${number}-conflict-fix.txt" \
  "/tmp/pr-${number}-source-b.md" "/tmp/pr-${number}-source-b.log" \
  "/tmp/pr-${number}-source-c.md" "/tmp/pr-${number}-source-c.log"

# Start of the review, for the timings post-review.sh writes into its hidden
# meta marker. Kept across a re-run on a moved head (same review), but a stamp
# over a day old is a crashed run's leftover, not this review.
started="/tmp/pr-${number}-started"
if [[ -z "$(find "$started" -mmin -1440 2>/dev/null)" ]]; then
  date +%s > "$started"
fi

# Idempotent: drop whatever a previous run left at $wt. If it was a worktree
# of the repo we are currently in, deregister it first; then clear the path.
# (A worktree registered in a different repo can only be pruned from inside
# that repo — the directory removal still applies, and that repo prunes its
# own stale entry on its next prr run.)
if git rev-parse --is-inside-work-tree >/dev/null 2>&1 \
   && git worktree list --porcelain | grep -qF "$wt"; then
  git worktree remove "$wt" --force
  git worktree prune
fi
rm -rf "$wt"

# Materialize the PR head at $wt as a detached checkout. Two paths:
#   local-worktree — the current directory IS the PR's repo: a detached
#     git worktree of it, no extra clone, no extra download.
#   standalone — the PR lives in a repo not checked out here (or we are not
#     in a git repo at all): a throwaway repo whose origin is the PR's
#     GitHub repo. The review reads the same files either way.
if [[ -n "$current_repo" && "$current_repo" == "$repo" ]]; then
  pr_source="local worktree"
  git worktree add --detach "$wt" >/dev/null
  fetch=(git -C "$wt" fetch -q origin)
  depth=()  # worktree of the full local clone — history is already here
else
  pr_source="standalone (no local clone of $repo)"
  git init -q "$wt"
  if [[ -n "${PRR_FORGE_HOST:-}" ]]; then
    # Forgejo/Gitea: forge.py answers git's credential request with the same
    # token it uses for the API.
    git -C "$wt" remote add origin "https://${PRR_FORGE_HOST}/${repo}.git"
    fetch=(git -C "$wt" -c "credential.helper=!python3 '$prr_forge_py' auth git-credential" fetch -q origin)
  else
    git -C "$wt" remote add origin "https://github.com/${repo}.git"
    # Authenticate HTTPS fetches via gh's token so private repos work even
    # without a prior `gh auth setup-git`.
    fetch=(git -C "$wt" -c "credential.helper=!gh auth git-credential" fetch -q origin)
  fi
  # Shallow: a review needs the PR's file tree, not the repo's whole
  # history. --depth 1 keeps even a large monorepo checkout small.
  depth=(--depth 1)
fi

# Detached PR head. pull/N/head works for fork PRs too; in standalone mode
# origin is the PR's GitHub repo, so the same fetch works without a clone.
"${fetch[@]}" ${depth[@]+"${depth[@]}"} "pull/${number}/head"
git -C "$wt" checkout -q FETCH_HEAD
head_sha="$(git -C "$wt" rev-parse HEAD)"

# Artifacts the review pass reads.
gh pr view "$number" --repo "$repo" \
  --json number,title,state,headRefName,baseRefName,baseRefOid,reviewDecision,author,files,reviews,comments,body \
  > "$view"
# GitHub refuses diffs over 20,000 lines (HTTP 406); build it locally then.
if ! diff_err="$(gh pr diff "$number" --repo "$repo" 2>&1 >"$diff")"; then
  echo "diff: gh pr diff failed (${diff_err%%$'\n'*}); building it locally from git" >&2
  base_oid="$(jq -r .baseRefOid "$view")"
  git -C "$wt" cat-file -e "${base_oid}^{commit}" 2>/dev/null \
    || "${fetch[@]}" ${depth[@]+"${depth[@]}"} "$base_oid"
  # Diff from the merge base, as GitHub does. A shallow clone may not reach it,
  # and diffing against the base tip would show the base's later changes reversed.
  if ! merge_base="$(git -C "$wt" merge-base "$base_oid" HEAD 2>/dev/null)" \
    && [[ "$(git -C "$wt" rev-parse --is-shallow-repository)" == true ]]; then
    "${fetch[@]}" --unshallow "$base_oid" 2>/dev/null || true
    merge_base="$(git -C "$wt" merge-base "$base_oid" HEAD 2>/dev/null)" || true
  fi
  if [[ -z "$merge_base" ]]; then
    echo "diff: no merge base found; diffing against the base tip, which may include the base's own later changes" >&2
    merge_base="$base_oid"
  fi
  git -C "$wt" diff "$merge_base" HEAD > "$diff"
fi
gh api --paginate "repos/${repo}/pulls/${number}/comments" > "$comments"
gh api --paginate "repos/${repo}/pulls/${number}/reviews"  > "$reviews"

# --- Mode detection ------------------------------------------------------
# Three modes, in precedence order:
#   self-review — the PR author IS the current gh user (your own PR). Runs
#     the full dual-source pass but is report-only; GitHub does not allow
#     approving your own PR, and the intent is a fresh zero-knowledge look.
#   re-review   — you already reviewed this PR. Pick the latest of your
#     reviews, preferring one tagged with the prr marker; fall back to your
#     latest review overall (prr reviews predating the marker have no tag).
#   full-review — the default: a first, fresh review.
me="$(gh api user --jq .login)"
pr_author="$(jq -r '.author.login // ""' "$view")"

mode="full-review"
commits_since="0"
prior=""

# Self-review wins over re-review; only look for a prior review otherwise.
if [[ -n "$pr_author" && "$pr_author" == "$me" ]]; then
  mode="self-review"
else
  prior="$(jq -c --arg me "$me" '
    # A thread reply is a COMMENTED review with an empty body, not a review.
    [ .[] | select(.user.login == $me)
          | select(.state != "COMMENTED" or (.body // "") != "") ] as $mine
    | ( ( [ $mine[] | select((.body // "") | contains("<!-- prr -->")) ] | last )
        // ( $mine | last ) )
    // empty
  ' "$reviews")"
fi

# When your latest review was submitted, read before a forced full drops it:
# run stamps older than that are an earlier review's leftovers (below). GitHub
# gives UTC with a Z; Forgejo can give the server's offset (+01:00) instead,
# which fromdateiso8601 does not take. Anything else leaves it empty.
prior_at=""
[[ -n "$prior" ]] && prior_at="$(jq -r '
  .submitted_at // empty
  | capture("^(?<t>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(\\.[0-9]+)?(?<z>Z|[+-][0-9]{2}:?[0-9]{2})$")
  | (.t + "Z" | fromdateiso8601)
    - (if .z == "Z" then 0
       else (.z[0:1] + "1" | tonumber) * ((.z[1:3] | tonumber) * 3600 + (.z[-2:] | tonumber) * 60) end)
  ' <<<"$prior" 2>/dev/null || true)"

forced_full=""
if [[ -n "$prior" ]] && ((force_full)); then
  forced_full="$(jq -r '"\(.state) at \(.commit_id // "?" | .[0:9])"' <<<"$prior")"
  prior=""
fi

if [[ -n "$prior" ]]; then
  mode="re-review"
  review_id="$(jq -r .id <<<"$prior")"
  prior_sha="$(jq -r '.commit_id // ""' <<<"$prior")"

  # The inline comments belonging to that review are the prior findings.
  findings="$(jq --argjson rid "$review_id" '
    [ .[] | select(.pull_request_review_id == $rid)
      | { path, line: (.line // .original_line), body } ]
  ' "$comments")"
  jq -n --argjson review "$prior" --argjson findings "$findings" '
    { review: { id: $review.id, state: $review.state,
                submitted_at: $review.submitted_at,
                commit_id: $review.commit_id, body: $review.body },
      findings: $findings }
  ' > "$prior_json"

  # Incremental diff: what changed since the prior review, scoped to the
  # files this PR touches — a `main` merge into the branch between reviews
  # would otherwise flood the diff with unrelated changes.
  if [[ -n "$prior_sha" ]]; then
    "${fetch[@]}" ${depth[@]+"${depth[@]}"} "$prior_sha" 2>/dev/null || true
    if git -C "$wt" cat-file -e "${prior_sha}^{commit}" 2>/dev/null; then
      IFS=$'\n' read -r -d '' -a pr_files < <(jq -r '.files[].path' "$view" && printf '\0')
      if [[ ${#pr_files[@]} -gt 0 ]]; then
        git -C "$wt" diff "${prior_sha}..HEAD" -- "${pr_files[@]}" > "$since_diff"
      else
        git -C "$wt" diff "${prior_sha}..HEAD" > "$since_diff"
      fi
      # Two-dot diff above compares the two commits' trees directly, so it
      # is exact even on a shallow checkout. The commit count needs the
      # ancestry between them, which a shallow checkout lacks — flag it.
      commits_since="$(git -C "$wt" rev-list --count "${prior_sha}..HEAD" 2>/dev/null || echo unknown)"
      [[ -f "$wt/.git/shallow" && "$commits_since" != "0" ]] \
        && commits_since="$commits_since (approx; shallow checkout)"
      # An empty diff reads as "safe", but it only means the PR's own files did
      # not change; base-drift.py (below) covers what a merge did around them.
      if [[ ! -s "$since_diff" ]]; then
        printf '%s\n' "# No change to the PR's files since ${prior_sha:0:9} (${commits_since} commit(s))." \
          "# A merge of the base branch can still break the PR from outside its files;" \
          "# see /tmp/pr-${number}-drift.txt and the setup output's base drift line." > "$since_diff"
      fi
      base_oid="$(jq -r '.baseRefOid // ""' "$view")"
      [[ -n "$base_oid" ]] && { "${fetch[@]}" ${depth[@]+"${depth[@]}"} "$base_oid" 2>/dev/null || true; }
    else
      echo "prior review commit ${prior_sha} is not fetchable (likely a" \
           "rebase or force-push) — compare against the full PR diff instead" \
           > "$since_diff"
      commits_since="unknown (rebase/force-push)"
    fi
  fi
fi

printf '%s\n' "$mode" > "/tmp/pr-${number}-mode"

# Stamps written before your latest review was submitted belong to that review:
# its cleanup was cut off. Left alone, this run would take them as its own (the
# start stamp is kept for a day, and nothing else clears the pass stamps), and
# check-payload.py would refuse a re-review for a Source C the old run started.
# A start stamp that goes is written afresh, as for a first run.
stale_stamps=""
if [[ "$prior_at" =~ ^[0-9]+$ ]]; then
  stale_stamps="$("$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/clear-stamps.sh" "$number" "$prior_at" || true)"
  [[ -f "/tmp/pr-${number}-started" ]] || date +%s > "/tmp/pr-${number}-started"
fi

# The auto policy for this run: the auto= argument, else PRR_AUTO_POLICY
# (else the older PRR_REAPPROVE_CONFLICT_FIX=1, meaning merge-only), else off.
# Anything unreadable is off, which keeps the gate.
auto_level="off" auto_source="default"
read -r auto_level auto_source < <(python3 "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/auto_policy.py" \
  level ${auto_arg:+"$auto_arg"} || echo "off default") || true
case "$auto_level" in merge-only|hybrid|full|comment) ;; *) auto_level="off" ;; esac

# --- Summary -------------------------------------------------------------
cat <<EOF
prr setup complete
  repo:            $repo
  pr:              #$number  $(jq -r .title "$view")
  head sha:        $head_sha
  worktree:        $wt
  pr source:       $pr_source
  files changed:   $(jq '.files | length' "$view")
  prior comments:  $(jq 'length' "$comments")
  MODE:            $mode
EOF
if [[ -n "$forced_full" ]]; then
  echo "  forced full:     yes, your earlier review ($forced_full) is ignored"
fi
if [[ -n "$stale_stamps" ]]; then
  echo "  stale stamps:    removed $stale_stamps (left by your last review's run)"
fi
# Each source's model, printed so the spawn need not read the environment
# (SKILL.md step 2). Re-review runs no sources.
if [[ "$mode" != "re-review" ]]; then
  echo "  source B model:  ${PRR_SOURCE_B_MODEL:-agent default (set PRR_SOURCE_B_MODEL to override)}"
  echo "  source C model:  ${PRR_SOURCE_C_MODEL:-none set (C=<model> picks one, or set PRR_SOURCE_C_MODEL)}"
fi
cat <<EOF
artifacts:
  view json:       $view
  diff:            $diff
  prior comments:  $comments
EOF

# What the review has to account for, printed so no model has to dig it out of
# the JSON: the linked ticket (step 1 reads its acceptance criteria) and who
# already commented where (step 3 concurs instead of repeating them).
tickets="$(jq -r '(.title // "") + "\n" + (.body // "")' "$view" \
  | grep -oE 'atlassian\.net/browse/[A-Z][A-Z0-9]+-[0-9]+|github\.com/[^/ ]+/[^/ ]+/issues/[0-9]+|^\[[A-Z][A-Z0-9]+-[0-9]+\]|^[A-Z][A-Z0-9]+-[0-9]+:' \
  | sed -E 's#.*/browse/##; s#^\[##; s#\]$##; s#:$##' | awk '!seen[$0]++' | paste -sd' ' - || true)"
echo "linked ticket:     ${tickets:-none in the title or body}"
# Jira over REST when credentials are set: a hard 30 s per ticket, where an MCP
# call can hang for minutes (SKILL.md step 1 reads the file instead).
jira_keys="$(tr ' ' '\n' <<<"$tickets" | grep -E '^[A-Z][A-Z0-9]+-[0-9]+$' | head -3 | paste -sd' ' - || true)"
if [[ -n "$jira_keys" && -n "${JIRA_BASE_URL:-}" && -n "${JIRA_EMAIL:-}" && -n "${JIRA_API_TOKEN:-}" ]]; then
  # shellcheck disable=SC2086 # one argument per key
  python3 "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/jira-ticket.py" "$number" $jira_keys || true
fi
jq -r --slurpfile view "$view" '
  ( [ .[] | "  inline  \(.user.login)  \(.path):\(.line // .original_line // "-")  \(.body | gsub("\n"; " ") | .[0:120])" ]
  + [ $view[0].reviews[]? | select((.body // "") != "")
      | "  review  \(.author.login)  \(.state)  \(.body | gsub("\n"; " ") | .[0:120])" ] )
  | if length == 0 then "prior comments:    none" else "prior comments (concur, do not repeat):", .[] end
' "$comments" 2>/dev/null || true

if ((silent)); then
  cat <<EOF
silent mode:
  slack:           OFF for this review — no :eyes:, no outcome reaction, no
                   thread reply. post-review.sh inherits this automatically.
EOF
fi

if [[ "$mode" == "re-review" ]]; then
  cat <<EOF
re-review context:
  prior review:    $me / $(jq -r .review.state "$prior_json") / $(jq -r '.review.submitted_at' "$prior_json")
  review now:      $(jq -r 'if .review.state == "DISMISSED" then "dismissed (no longer counts)" else "still in force (\(.review.state))" end' "$prior_json"); PR decision: $(jq -r '.reviewDecision // "" | if . == "" then "none" else . end' "$view")
  prior findings:  $(jq '.findings | length' "$prior_json")
  commits since:   $commits_since
  prior review:    $prior_json
  since-diff:      $since_diff
EOF
  # The since-diff only covers the PR's files; this covers what a base merge
  # changed around them (SKILL.md R1).
  if [[ -n "${prior_sha:-}" ]] && git -C "$wt" cat-file -e "${prior_sha}^{commit}" 2>/dev/null; then
    python3 "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/base-drift.py" \
      "$number" "$wt" "$prior_sha" "${base_oid:-}" || true
  fi
  # Auto policy merge-only, hybrid or full: when the push since your approval
  # may only have merged the base or resolved conflicts with it, gather the
  # evidence for re-approving it without the gate (SKILL.md, R0). Best-effort:
  # no evidence file means an ordinary re-review.
  case "$auto_level" in
    merge-only|hybrid|full)
      python3 "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/conflict-fix.py" "$number" "$repo" "$wt" || true ;;
  esac
fi

# With an auto policy on, the facts it decides on (this head, the change size,
# the re-review loops) and the `auto policy:` block saying what may skip the
# gate. A self-review posts nothing, so no policy applies to it.
if [[ "$auto_level" != "off" && "$mode" != "self-review" ]]; then
  python3 "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/auto_policy.py" setup "$number" \
    --level "$auto_level" --source "$auto_source" --me "$me" --head "$head_sha" \
    || echo "auto policy: could not record its facts, so every review goes through the gate"
fi

if [[ "$mode" == "self-review" ]]; then
  cat <<EOF
self-review context:
  pr author:       $pr_author (you)
  posting:         disabled — report findings to the user only, post nothing
EOF
  # PRR_SOURCE_C_SELF_REVIEW=on runs Source C, on PRR_SOURCE_C_MODEL, on every
  # self-review, where the author's own assumptions and PR description are what
  # it attacks. Unset, it stays opt-in: a third pass costs about as much as
  # Source B. PRR_SELF_REVIEW_C=<model> is the old name; it still works when
  # the new one is unset.
  print_source_c_line
fi

# Two different reasons to send the team no Slack signal, and they turn out to
# be one rule. --silent is stealth: review the PR without the team seeing it
# happen. self-review posts nothing back to the PR at all, so there is no
# "someone is reviewing this" worth announcing either. They differ only in what
# reaches GITHUB (silent still posts the review; self-review never does), which
# is not this file's concern. So collapse them into one predicate rather than
# testing two conditions in two scripts and risking one drifting from the other.
#
# Recorded as a marker file because post-review.sh runs as a separate
# invocation, often a full review later. A flag it had to be re-passed would
# rest on the skill remembering it, and the failure modes are not symmetric:
# forgetting at setup leaves a stray :eyes:, while forgetting at post announces
# the verdict and a thread summary, which is the thing stealth exists to
# prevent. Marker means the property belongs to the review, not to one call.
slack_quiet=0
if ((silent)) || [[ "$mode" == "self-review" ]]; then
  slack_quiet=1
  : > "$silent_marker"
fi

# Optional: mark the team's PR chat post with :eyes: to show a review has
# started. No-op unless SLACK_BOT_TOKEN and PRR_CODE_REVIEWS_CHANNEL are set.
# Removed again by post-review.sh once the review is posted or cleaned up.
# Best-effort: never let it abort setup.
if ((noeyes && !slack_quiet)); then
  echo "slack: noeyes - no :eyes: on the chat post; the outcome reaction and reply still post"
elif ((!slack_quiet)); then
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  python3 "$script_dir/slack_react.py" \
    --repo "$repo" --number "$number" --react eyes || true
fi

# Optional: show "reviewing PR #N" on the Claude Code status line for this
# session. scripts/prr-statusline.sh renders this file if the user configured it
# as a `statusLine` command (see README). Session-scoped (keyed on the same
# session id the status line reads from stdin) so parallel fan-out panes each
# show their own PR. Cleared by post-review.sh. Best-effort and harmless when no
# statusLine is configured — nothing reads the file.
# The title is the PR author's text: drop control characters (C0, DEL, UTF-8 C1)
# so it cannot carry escape sequences into the terminal via the status line.
title="$(jq -r '.title // empty' "$view" 2>/dev/null | LC_ALL=C tr -d '\000-\037\177' \
  | LC_ALL=C sed "s/$(printf '\302')[$(printf '\200')-$(printf '\237')]//g" || true)"
# Verb tracks the mode. These are three different amounts of work with three
# different endings - a re-review only checks prior findings, and a self-review
# posts nothing back to the PR at all - and once the setup output has scrolled
# away the bar is the only place that distinction is still visible.
case "$mode" in
  re-review)   verb="re-reviewing" ;;
  self-review) verb="self-reviewing" ;;
  *)           verb="reviewing" ;;
esac
printf 'prr: %s #%s%s\n' "$verb" "$number" "${title:+ - $title}" \
  > "/tmp/prr-status-${CLAUDE_CODE_SESSION_ID:-nosession}" 2>/dev/null || true
