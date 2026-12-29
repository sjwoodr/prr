#!/usr/bin/env bash
# post-review.sh — prr skill final step: submit the review, then clean up.
# Works for a first review and for a re-review follow-up.
#
# Usage:
#   post-review.sh [--silent] <PR-url-or-number> <payload.json> [owner/repo]
#   post-review.sh [--silent] <PR-url-or-number>                  clean only
#   post-review.sh --handoff <PR-url-or-number>                   loop-cap note
#
# --handoff posts the auto policy's handoff note (a COMMENT saying a person
# takes it from here) and cleans up; it refuses unless setup's
# /tmp/pr-<n>-auto.json says the PR used up its re-review loops.
#
# --silent is stealth mode: post the review to GitHub as normal, but send no
# Slack signal at all. Normally inherited from setup-review.sh via the
# /tmp/pr-<n>-silent marker, so it does not have to be re-passed here.
#
# The payload JSON is built by the skill after the approval gate and must
# contain: commit_id, event (APPROVE|REQUEST_CHANGES|COMMENT), body, comments[].
# A hidden `<!-- prr -->` marker is appended to the body before posting so a
# later prr run recognises this as a prr review and switches to re-review, and
# a `<!-- prr-meta ... -->` line records mode, Source B outcome and timings.
# Optional payload fields: source_b (returned|skipped-prose|rereview|failed|
# stubbed|timeout); source_c and source_c_model for the opt-in Source C; gate
# ("auto" for a review posted without the approval gate, which
# check-payload.py holds to the auto policy). All are stripped before posting.
# A full PR URL works from any directory; a bare PR number must be run from
# inside the PR's git repo.
#
# Author: Steve Woodruff (@sjwoodr)
# SPDX-License-Identifier: MIT
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/keyring-env.sh"

# Stealth flag, accepted anywhere in the arg list and stripped before the
# positional parsing below. Usually redundant: setup-review.sh records the
# choice in a marker file that this script picks up on its own (see below).
silent=0
handoff=0
_args=()
for _a in "$@"; do
  case "$_a" in
    --silent|silent) silent=1 ;;
    --handoff) handoff=1 ;;
    *) _args+=("$_a") ;;
  esac
done
# Guarded expansion: bash 3.2 errors on an empty array under `set -u`.
if ((${#_args[@]})); then set -- "${_args[@]}"; else set --; fi

arg="${1:?usage: post-review.sh [--silent] <PR-url-or-number> [payload.json] [owner/repo]}"
payload="${2:-}"
repo="${3:-}"

# Forgejo / Gitea, opt-in through PRR_FORGEJO_HOSTS (scripts/forge-env.sh).
# With it unset, sourcing this only defines gh() as a pass-through to gh.
# shellcheck source=forge-env.sh disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/forge-env.sh"
unset PRR_FORGE_HOST
prr_url_host="" prr_url_repo="" prr_url_number=""  # set by prr_forge_parse_url

if [[ "$arg" =~ ^https://github\.com/([^/]+)/([^/]+)/pull/([0-9]+) ]]; then
  repo="${repo:-${BASH_REMATCH[1]}/${BASH_REMATCH[2]}}"
  number="${BASH_REMATCH[3]}"
elif prr_forge_parse_url "$arg"; then
  repo="${repo:-$prr_url_repo}"
  number="$prr_url_number"
  export PRR_FORGE_HOST="$prr_url_host"
elif [[ "$arg" =~ ^[0-9]+$ ]]; then
  number="$arg"
  # The backend setup-review.sh recorded for this PR, if it was a Forgejo one.
  if prr_forge_load "$number"; then
    repo="${repo:-$prr_marker_repo}"
  fi
else
  echo "error: '$arg' is neither a PR URL nor a number" >&2
  exit 2
fi

wt="/tmp/pr-${number}-wt"
marked="/tmp/pr-${number}-review.posted.json"
silent_marker="/tmp/pr-${number}-silent"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Branch review: /tmp/pr-<K>-branch exists, so there is no PR: skip the gh
# repo lookup below and defer any posting to the branch block further down.
is_branch=0
[[ -f "/tmp/pr-${number}-branch" ]] && is_branch=1

# setup-review.sh records "send this review no outbound Slack signal" here, for
# --silent and for self-review alike. Inheriting it means stealth survives the
# gap between the two invocations without the skill having to remember a flag.
[[ -f "$silent_marker" ]] && silent=1

# Resolve the repo now so both the cleanup-only path and the post path can
# address the team's PR chat post (to clear the :eyes: marker, etc.).
# A branch review has no PR to look up and must never call gh.
[[ -z "$repo" ]] && ((is_branch == 0)) \
  && repo="$(gh repo view --json nameWithOwner -q .nameWithOwner)"

# Best-effort: drop the :eyes: "review in progress" marker setup-review.sh
# added. No-op unless the Slack env vars are set or the post is found.
#
# Deliberately NOT skipped under stealth, even though a silent setup never added
# one. Removing a reaction only ever takes a signal away, so it cannot blow the
# cover this is protecting, and skipping it would strand a real :eyes: in the
# one case that matters: an ordinary review of this PR that added the marker,
# followed by a stealth re-review. Leaving "steve is reviewing this" pinned to
# the post forever is louder than the API call it costs to clear it.
clear_eyes() {
  python3 "$script_dir/slack_react.py" \
    --repo "$repo" --number "$number" --unreact eyes || true
}

# Fan-out mode: when this review runs inside a prr-fanout.sh tmux pane
# (PRR_FANOUT_PANE set), drop a one-line result file that the launcher polls to
# learn this PR is done and close its pane. Keyed on the PR number so the
# launcher finds it. No-op outside fan-out.
#
# CALL THIS LAST, AFTER cleanup(). Writing it is what tells the launcher to kill
# this pane, so anything still running when it lands can be cut off mid-flight.
# It used to be called first, which raced cleanup and lost: a real run left the
# worktree with its .git already removed but nothing else, so the registration
# stayed prunable and 11 /tmp/pr-<n>-* artifacts orphaned. The next review of
# that PR then died in setup with "cannot remove working tree: '.git' does not
# exist" and had to be cleared by hand.
#
# cleanup() cannot delete this file: it globs /tmp/pr-<n>-*, and this is
# /tmp/prr-fanout-<n>.result, a different prefix (see the note in cleanup).
#
# The tradeoff is deliberate. If cleanup dies, the result never lands and the
# launcher waits instead of closing the pane, so the failure is visible in the
# pane and named in the launcher's still-open list, rather than silent debris
# that only surfaces on the next review of the same PR.
write_fanout_result() {
  [[ -n "${PRR_FANOUT_PANE:-}" ]] || return 0
  printf 'pr=%s status=%s event=%s comments=%s\n' \
    "$number" "$1" "${2:-none}" "${3:-0}" > "/tmp/prr-fanout-${number}.result"
}

# The auto policy setup recorded (auto_policy.py): its level, when one is on,
# and for a review posted without the gate, the rule that allowed it. Read
# here, before cleanup deletes the file; gate_kind is set once a review posts.
auto_f="/tmp/pr-${number}-auto.json"
auto_policy="$(jq -r '.level // empty' "$auto_f" 2>/dev/null || true)"
[[ "$auto_policy" =~ ^(merge-only|hybrid|full|comment)$ ]] || auto_policy=""
gate_kind="" auto_rule="" gate_reason="" basis=""

stamp() { local v; v="$(cat "/tmp/pr-${number}-$1" 2>/dev/null || true)"; [[ "$v" =~ ^[0-9]+$ ]] && echo "$v"; return 0; }
since() { [[ -n "$1" && -n "$2" ]] && echo $(($2 - $1)) || echo -; }
# When the gate was shown: the drafts file is written just before it, so its
# mtime splits the run into review time (start to gate) and the wait for a
# yes (gate to post). A file older than this run's start is a leftover and
# counts as no stamp. Rewriting the drafts at the gate moves the stamp later.
gate_stamp() {
  local f="/tmp/pr-${number}-draft.json" m t0
  m="$(stat -c %Y "$f" 2>/dev/null || stat -f %m "$f" 2>/dev/null || true)"
  t0="$(stamp started)"
  [[ "$m" =~ ^[0-9]+$ && -n "$t0" && "$m" -ge "$t0" ]] && echo "$m"
  return 0
}

# What the opt-in conflict-fix check made of a re-review (conflict-fix.py's
# evidence, plus the model's call from the payload's `conflict_fix`), as
# prr-meta fields: cf=ineligible-<why> when a hard limit ruled it out, else
# cf=conflict-fix|not|unclear and the per-file tag counts the call rested on.
# Empty when the check did not run. $1 is the payload (may be empty).
cf_fields() {
  local ev="/tmp/pr-${number}-conflict-fix.json" call=""
  [[ -f "$ev" ]] || return 0
  if [[ -n "${1:-}" && -f "$1" ]]; then
    call="$(jq -r 'if .reapproved == "conflict-fix" then "conflict-fix" else (.conflict_fix // "") end' "$1" 2>/dev/null || true)"
  fi
  jq -r --arg call "$call" '
    def n(t): [.files // {} | .[] | select(. == t)] | length;
    def safe: tostring | gsub("[^a-z0-9-]"; "");
    if .eligible != true then "cf=ineligible-\(.code // "unknown" | safe)"
    else "cf=\(if ($call | test("^(conflict-fix|not|unclear)$")) then $call else "unrecorded" end)"
         + " cf_clean=\(n("clean")) cf_resolved=\(n("resolved")) cf_new=\(n("new-lines")) cf_differs=\(n("differs"))"
    end' "$ev" 2>/dev/null || true
}

# One JSON line per run in a local log, written from the stamps before cleanup
# deletes them: which sources started and finished, and seconds per pass. It is
# the only record a self-review or a declined gate leaves, since neither posts.
# Best-effort, and never written for a PR that setup never touched.
# PRR_RUN_LOG overrides the path; PRR_RUN_LOG=off turns it off.
#
# "Touched" means the mode file setup writes, not the start stamp. A run whose
# start stamp went missing (deleted by hand, or by an agent clearing an earlier
# run's leftovers) still posted a review, and a missing line hides it from
# prrstat and from anything that waits on this log to learn the run finished.
# Without a start the timings are null; the rest of the line is still true.
log_run() {
  local log="${PRR_RUN_LOG:-${XDG_STATE_HOME:-$HOME/.local/state}/prr/runs.jsonl}"
  [[ "$log" == "off" ]] && return 0
  [[ -f "/tmp/pr-${number}-mode" || -f "/tmp/pr-${number}-started" ]] || return 0
  local t; t="$(cat "/tmp/pr-${number}-started" 2>/dev/null || true)"
  [[ "$t" =~ ^[0-9]+$ ]] || t=""
  {
    mkdir -p "$(dirname "$log")"
    local st n=$(date +%s)
    st() { local v; v="$(cat "/tmp/pr-${number}-$1" 2>/dev/null || true)"; [[ "$v" =~ ^[0-9]+$ ]] && echo "$v" || echo ""; }
    jq -nc \
      --arg repo "$repo" --argjson number "$number" \
      --arg mode "$(cat "/tmp/pr-${number}-mode" 2>/dev/null || echo unknown)" \
      --arg outcome "$1" --arg event "${2:-}" --arg silent "$silent" \
      --arg trigger "$(t="${PRR_TRIGGER:-}"; [[ "$t" =~ ^[a-z0-9-]{1,32}$ ]] && echo "$t")" \
      --arg t0 "$t" --arg now "$n" \
      --arg a "$(st a-done)" --arg g "$(gate_stamp)" --arg cf "$(cf_fields "${payload:-}")" \
      --arg bs "$(st sourceb-started)" --arg bd "$(st b-done)" \
      --arg cs "$(st sourcec-started)" --arg cd "$(st c-done)" \
      --arg gate "$gate_kind" --arg rule "$auto_rule" --arg policy "$auto_policy" \
      --arg reason "$gate_reason" --arg basis "$basis" '
      def num: if . == "" then null else tonumber end;
      def dur(a; b): if (a | num) == null or (b | num) == null then null else (b | num) - (a | num) end;
      {at: ($now | num | todate), repo: $repo, number: $number, mode: $mode,
       outcome: $outcome, event: (if $event == "" then null else $event end),
       silent: ($silent == "1"), trigger: (if $trigger == "" then null else $trigger end),
       b: {started: ($bs != ""), done: ($bd != "")},
       c: {started: ($cs != ""), done: ($cd != "")},
       sources: (if $mode == "re-review" then 0
                 else 1 + (if $bd != "" then 1 else 0 end) + (if $cd != "" then 1 else 0 end) end),
       a_s: dur($t0; $a), b_s: dur($bs; $bd), c_s: dur($cs; $cd),
       gate_s: dur($t0; $g), wait_s: dur($g; $now), total_s: dur($t0; $now),
       cf: (if $cf == "" then null else $cf end),
       gate: (if $gate == "" then null else $gate end),
       auto_rule: (if $rule == "" then null else $rule end),
       basis: (if $basis == "" then null else $basis end),
       gate_reason: (if $reason == "" then null else $reason end),
       auto_policy: (if $policy == "" then null else $policy end)}
      ' >> "$log"
  } 2>/dev/null || echo "prr: could not write the run log $log" >&2
  return 0
}

cleanup() {
  # Local-worktree mode registers $wt as a git worktree; standalone mode leaves
  # a throwaway repo directory. Handle both, and tolerate being run from outside
  # any git repo.
  #
  # Resolve the main worktree from $wt itself BEFORE moving, then hop out of $wt
  # and drive git with `git -C`. This makes removal work even when the caller's
  # shell is parked inside $wt (a reviewer cd'd in, despite the skill saying not
  # to) — otherwise `git worktree remove` and `rm -rf` both fail on the cwd with
  # "Unable to read current working directory".
  # Guarded on $wt existing, and `|| true` on the pipeline. Without both, an
  # already-gone worktree makes `git -C "$wt"` fail to chdir, and `set -e` plus
  # `pipefail` abort cleanup right here — exit 128, before a single artifact is
  # removed and before the confirmation line the skill relies on. That turned a
  # missing directory into every /tmp/pr-<n>-* file being left behind, which is
  # the opposite of what this function is for. Reachable whenever cleanup runs
  # twice, or the worktree was removed by hand between the two script calls.
  #
  # $wt is compared against git's own output below, which always prints the
  # REALPATH of a worktree (symlinks resolved) — on macOS /tmp is a symlink to
  # /private/tmp, so git reports /private/tmp/pr-<n>-wt while $wt is spelled
  # /tmp/pr-<n>-wt. Canonicalize to $wt_real before any comparison. Without
  # this, standalone mode's own main tree (git prints it as its OWN "worktree "
  # line in its own porcelain output) was compared to $wt as bare strings: they
  # differ, so the code assumed $wt was a LINKED tree of some other repo — and
  # a later `grep -qF "$wt"` then "confirmed" that with a substring match,
  # since "/private/tmp/pr-<n>-wt" contains "/tmp/pr-<n>-wt" as text. That sent
  # a standalone checkout into `git worktree remove`, which git correctly
  # refuses ("fatal: ... is a main working tree") since it IS the main tree —
  # aborting cleanup before a single artifact was removed. Comparing realpaths,
  # and matching the whole porcelain line instead of a substring, closes both
  # holes: a real linked worktree of some OTHER repo still resolves to a
  # different realpath than that repo's own main tree, so the true case this
  # branch exists for is unaffected (verified: a linked `git worktree add`
  # still hits the `git worktree remove` branch and succeeds).
  local wt_real=""
  [[ -d "$wt" ]] && wt_real="$(cd "$wt" 2>/dev/null && pwd -P)"
  local main_wt=""
  if [[ -n "$wt_real" ]]; then
    main_wt="$(git -C "$wt" worktree list --porcelain 2>/dev/null \
               | awk '/^worktree /{print $2; exit}' || true)"
  fi
  cd /tmp 2>/dev/null || cd / || true
  if [[ -n "$main_wt" && -n "$wt_real" && "$main_wt" != "$wt_real" ]] \
     && git -C "$main_wt" worktree list --porcelain 2>/dev/null \
          | grep -qFx "worktree $wt_real"; then
    git -C "$main_wt" worktree remove "$wt" --force
    git -C "$main_wt" worktree prune
    echo "worktree removed: $wt"
  elif [[ -e "$wt" ]]; then
    rm -rf "$wt"
    echo "pr checkout removed: $wt"
  else
    echo "pr checkout already gone: $wt"
  fi
  # Removal is a GLOB, deliberately the SAME pattern the verification loop below
  # walks. It used to be a hand-maintained list of the filenames these scripts
  # create, which meant removal covered strictly less than verification checked,
  # and every new artifact had to be remembered or the review self-reported as
  # littered. Two features already walked into that: the stealth marker and the
  # source-b spawn stamp each shipped a fix adding themselves to the list.
  #
  # The case an enumeration can NEVER cover is the one that made this worth
  # changing: files a review SESSION writes at runtime rather than a script.
  # Drafting inline comment bodies or a review body to their own files (to dodge
  # shell quoting when assembling the payload) is a reasonable thing for an
  # assistant to do, and those names are invented on the spot, so no commit
  # exists in which anyone could have listed them. They orphaned permanently and
  # every later review of the same PR reported INCOMPLETE for them.
  #
  # $number is matched as [0-9]+ at parse time, so the prefix is always bounded
  # and can never widen to something unrelated.
  #
  # rm -rf, not rm -f: a session can leave a DIRECTORY under the prefix, and
  # rm -f would skip it, leaving verification to report it forever. $wt is
  # skipped because it is handled above; without that, a failed worktree removal
  # would come back here as an rm on a live git worktree.
  local artifact
  for artifact in "/tmp/pr-${number}-"*; do
    if [[ -e "$artifact" && "$artifact" != "$wt" ]]; then
      rm -rf "$artifact"
    fi
  done
  # Clear the "reviewing PR #N" status-line marker for this session (opt-in
  # statusLine, see setup-review.sh / README). Harmless if it was never written.
  rm -f "/tmp/prr-status-${CLAUDE_CODE_SESSION_ID:-nosession}"

  # Verify rather than assume, and print one line the caller can trust as THE
  # cleanup confirmation. The skill reads this and runs no follow-up check of
  # its own: an ad hoc `ls /tmp/pr-N-*` + `git worktree list | grep N` pipeline
  # embeds the PR number, so it can never match the permission allow-list and
  # prompts for approval on every single review.
  #
  # Plain string rather than an array: bash 3.2 (stock macOS) errors on an
  # empty array expansion under `set -u`. /tmp/prr-fanout-<n>.result is
  # deliberately not checked -- it outlives cleanup for the fan-out rollup, and
  # does not match this glob anyway.
  local leftovers=""
  if [[ -e "$wt" ]]; then
    leftovers="$wt"
  fi
  # `artifact` is already declared local by the removal loop above.
  for artifact in "/tmp/pr-${number}-"*; do
    # $wt is itself /tmp/pr-<n>-wt, so the glob re-matches it; skip to avoid
    # naming the worktree twice in the INCOMPLETE line.
    if [[ -e "$artifact" && "$artifact" != "$wt" ]]; then
      leftovers="${leftovers:+$leftovers }$artifact"
    fi
  done
  if [[ -n "$leftovers" ]]; then
    echo "cleanup INCOMPLETE, still present: $leftovers"
  else
    echo "cleanup verified: worktree gone, no /tmp/pr-${number}-* artifacts left"
  fi
}

# Branch review: no PR to post to and no GitHub, no Slack. A payload is
# refused unread; with no payload, record the run and run the same cleanup a
# PR cleanup-only run does, ending with the usual cleanup verified line.
if ((is_branch)); then
  if [[ -n "$payload" ]]; then
    echo "error: branch review ${number} has no PR to post to; run post-review.sh ${number} with no payload to clean up" >&2
    exit 2
  fi
  repo="local:$(sed -n '1p' "/tmp/pr-${number}-branch")"
  echo "branch review: nothing to post; cleaning up"
  log_run not-posted
  cleanup
  exit 0
fi

# --handoff: an auto policy that posts without a gate (full, comment) used up
# its re-review loops on this PR, so post one note saying a person takes it
# from here, instead of another round. Only when setup's facts say so. The
# note carries <!-- prr-handoff --> and NOT <!-- prr -->: with the prr marker,
# this finding-less note would become the "prior review" the next re-review
# checks against.
if ((handoff)); then
  if [[ -n "$payload" ]]; then
    echo "error: --handoff takes no payload" >&2; exit 2
  fi
  if [[ "$(jq -r '.action // empty' "$auto_f" 2>/dev/null || true)" != "handoff" ]]; then
    echo "error: --handoff, but setup's auto policy facts ($auto_f) do not say handoff; nothing posted" >&2
    exit 2
  fi
  rounds="$(jq -r '(.loops.used // 0) + 1' "$auto_f")"
  head_sha="$(jq -r '.head // empty' "$auto_f")"
  body="I've been through this one ${rounds} times now, so I'm stopping the back and forth here and will pick it up by hand.

<!-- prr-handoff -->"
  if ! jq -n --arg c "$head_sha" --arg b "$body" '{commit_id: $c, event: "COMMENT", body: $b}' \
      | gh api "repos/${repo}/pulls/${number}/reviews" --method POST --input - \
          --jq '"posted handoff review id=\(.id) url=\(.html_url)"'; then
    echo "error: could not post the handoff note; nothing was posted" >&2
    clear_eyes
    log_run not-posted
    cleanup
    write_fanout_result not-posted
    exit 1
  fi
  if ((silent)); then
    clear_eyes
  else
    python3 "$script_dir/slack_react.py" --repo "$repo" --number "$number" \
      --unreact eyes --react speech_balloon \
      --reply "Stopping the back and forth on this one after ${rounds} rounds, I'll take it from here by hand." || true
  fi
  gate_kind="auto" auto_rule="handoff"
  log_run posted COMMENT
  cleanup
  write_fanout_result posted COMMENT 0
  exit 0
fi

# No payload: cleanup-only mode (declined gate, self-review, re-review report).
# Nothing gets posted, so clear the in-progress :eyes: and tear down.
if [[ -z "$payload" ]]; then
  echo "cleanup-only: no payload given, not posting a review"
  clear_eyes
  log_run not-posted
  cleanup
  write_fanout_result not-posted
  exit 0
fi

[[ -f "$payload" ]] || { echo "error: payload not found: $payload" >&2; exit 2; }
jq empty "$payload" 2>/dev/null \
  || { echo "error: payload is not valid JSON: $payload" >&2; exit 2; }

# The skill's hard rules, checked here rather than trusted: ASCII, only the
# comments drafted at the gate, an honest source_b and ac. A refusal leaves the
# worktree and payload in place so the review can be fixed and re-run.
if ! python3 "$script_dir/check-payload.py" "$number" "$payload"; then
  echo "       Nothing was posted; worktree and payload left in place." >&2
  exit 2
fi

# PRR_POST=off: a posting guard for runs where the approval gate rests on a
# model nobody has vetted yet (another harness, another model). The script,
# not the model, refuses: the payload is kept outside the /tmp/pr-<n>-* glob
# so a human can read what would have been posted, and the run cleans up as
# if the gate had been declined.
case "$(printf '%s' "${PRR_POST:-on}" | tr '[:upper:]' '[:lower:]')" in
  off|0|false|no|none)
    blocked="/tmp/prr-would-post-${number}.json"
    cp "$payload" "$blocked"
    echo "PRR_POST=off: not posting. The review that would have been posted is in $blocked"
    clear_eyes
    log_run blocked
    cleanup
    write_fanout_result not-posted
    exit 3
    ;;
esac

# Pull out the optional plain-language thread summary, then strip it from the
# body posted to GitHub (the reviews endpoint should only see real review
# fields). Append the prr marker (idempotent) so future runs detect this.
slack_summary="$(jq -r '.slack_summary // empty' "$payload")"

# A second hidden marker records how the review was produced, for metrics
# gathered later from the reviews API: the mode, what happened to Source B
# (the payload's optional `source_b`), whether it ran in a fan-out pane, the
# finding and ticket checks (below), and seconds per pass from the stamps
# setup-review.sh and source-b-clock.sh leave. "-" means no stamp.
# Kept apart from <!-- prr -->, which re-review detection matches exactly.
mode="$(cat "/tmp/pr-${number}-mode" 2>/dev/null || echo unknown)"
source_b="$(jq -r '.source_b // empty' "$payload")"
[[ -z "$source_b" && "$mode" == "re-review" ]] && source_b="rereview"
case "$source_b" in
  returned|skipped-prose|rereview|failed|stubbed|timeout) ;;
  *) source_b="unknown" ;;
esac
# Source B's model: the payload's source_b_model, else PRR_SOURCE_B_MODEL when
# B ran (setup's "source B model:" line comes from the same variable). Absent
# when neither names one, so older markers stay unchanged. Cut to a safe
# charset like c_model: it lands inside an HTML comment.
b_model="$(jq -r '.source_b_model // empty' "$payload")"
case "$source_b" in
  returned|failed|stubbed|timeout) b_model="${b_model:-${PRR_SOURCE_B_MODEL:-}}" ;;
esac
b_model="$(printf '%s' "$b_model" | tr -cd 'A-Za-z0-9._:/-' | cut -c1-60)"
now="$(date +%s)"
# Source C is opt-in, so its fields appear only when it was asked for, keeping
# every older review's marker unchanged. The model name is cut to a safe
# charset: it lands inside an HTML comment.
source_c="$(jq -r '.source_c // empty' "$payload")"
source_c_meta=""
if [[ -n "$source_c" ]]; then
  case "$source_c" in
    returned|failed|stubbed|timeout|skipped-prose|no-model) ;;
    *) source_c="unknown" ;;
  esac
  c_model="$(jq -r '.source_c_model // "-"' "$payload" | tr -cd 'A-Za-z0-9._:/-' | cut -c1-60)"
  source_c_meta=" source_c=${source_c} c_model=${c_model:--} c_s=$(since "$(stamp sourcec-started)" "$(stamp c-done)")"
  # What it contributed, from the gate's Sources block: the numbers that say
  # whether the extra pass earns its cost. Counts only, as for `ac`.
  c_counts="$(jq -r '
    def n(k): (.[k] // 0) | (tonumber? // 0) | floor | if . < 0 then 0 else . end;
    .source_c_counts | if type == "object" then
      "c_found=\(n("found")) c_only=\(n("only")) c_kept=\(n("kept")) c_only_kept=\(n("only_kept"))"
    else empty end' "$payload")"
  source_c_meta="${source_c_meta}${c_counts:+ $c_counts}"
fi
t0="$(stamp started)"
gate="$(gate_stamp)"
fanout=0; [[ -n "${PRR_FANOUT_PANE:-}" ]] && fanout=1
# Optional PRR_TRIGGER names what started the review when it was not a person
# typing /prr (e.g. "watch" for a scheduled watcher), so stats can count those
# apart. Restricted to [a-z0-9-] because it lands in a hidden comment.
trigger="${PRR_TRIGGER:-}"; [[ "$trigger" =~ ^[a-z0-9-]{1,32}$ ]] || trigger=""
# A re-approval posted without the gate (check-payload.py has already held it
# to conflict-fix.py's evidence), so stats can count those apart.
reapproved="$(jq -r '.reapproved // empty' "$payload")"; [[ "$reapproved" == "conflict-fix" ]] || reapproved=""
cf="$(cf_fields "$payload")"
# Posted without the gate under the auto policy (check-payload.py has already
# held it to the policy): which rule allowed it, for prr-meta and the run log,
# where a launcher reads "gate": "auto" as auto-approved.
auto_rule="$(python3 "$script_dir/auto_policy.py" rule "$number" "$payload" 2>/dev/null || true)"
[[ "$auto_rule" =~ ^(merge-only|small|rereview|full|comment)$ ]] || auto_rule=""
if [[ -n "$auto_rule" ]]; then gate_kind="auto"; else gate_kind="user"; fi
# What a review posted without the gate rests on (auto_policy.basis(), from
# setup's facts): user when an earlier approval of yours went through the gate,
# so this one re-signs your decision after a push; auto or none when the policy
# decided. Without it a count of gate=auto reads every merge of main into a PR
# you approved as an approval the policy made.
if [[ -n "$auto_rule" ]]; then
  basis="$(jq -r '.basis // empty' "$auto_f" 2>/dev/null || true)"
  [[ "$basis" =~ ^(user|auto|none)$ ]] || basis=""
fi
# Through the gate at merge-only or hybrid: why it could not skip it, from the
# facts or the review's own `gate_reason`, for the run log only (free text
# stays out of prr-meta, a hidden comment anyone can read).
if [[ "$gate_kind" == "user" ]]; then
  gate_reason="$(python3 "$script_dir/auto_policy.py" gate-reason "$number" "$payload" 2>/dev/null || true)"
fi
# The payload's optional `prior` (re-review: status of each earlier finding)
# and `ac` (ticket acceptance criteria) become counts, never text: the line
# is hidden only from rendering. ac is no-ticket, no-criteria or unread when
# there was nothing to check, and those three are kept apart: a ticket that
# could not be fetched is not one without criteria. A missing
# or malformed field records nothing rather than a guess.
checks="$(jq -r '
  def n(k): (.[k] // 0) | (tonumber? // 0) | floor | if . < 0 then 0 else . end;
  [ (.prior | if type == "object" then
        "prior_fixed=\(n("fixed")) prior_partly=\(n("partly")) prior_open=\(n("open")) prior_moot=\(n("moot")) prior_unclear=\(n("unclear"))"
      else empty end),
    (.author_replies | if type == "object" then
        "reply_fixed=\(n("fixed")) reply_deferred=\(n("deferred")) reply_disagrees=\(n("disagrees")) reply_question=\(n("question")) reply_none=\(n("none"))"
      else empty end),
    (.ac | if . == "no-ticket" or . == "no-criteria" or . == "unread" then "ac=\(.)"
      elif type == "object" then
        "ac=\(n("done") + n("partly") + n("missing") + n("unclear")) ac_done=\(n("done")) ac_partly=\(n("partly")) ac_missing=\(n("missing")) ac_unclear=\(n("unclear"))"
      else empty end)
  ] | join(" ")' "$payload")"
# The prr commit that posted this review (short sha, "+" with local edits), so
# usage stats can tell who runs an old copy. Only when prr is its own git
# checkout: inside some other repo, rev-parse would name that repo's commit.
prr_root="$(cd "$script_dir/.." && pwd -P)"
version=""
if [[ "$(git -C "$prr_root" rev-parse --show-toplevel 2>/dev/null)" == "$prr_root" ]]; then
  version="$(git -C "$prr_root" rev-parse --short=7 HEAD 2>/dev/null || true)"
  if [[ -n "$version" && -n "$(git -C "$prr_root" status --porcelain --untracked-files=no 2>/dev/null)" ]]; then
    version="${version}+"
  fi
fi
meta="<!-- prr-meta ${version:+v=$version }mode=${mode} source_b=${source_b}${b_model:+ b_model=$b_model} fanout=${fanout}${trigger:+ trigger=$trigger}${reapproved:+ reapproved=$reapproved}${cf:+ $cf}${auto_rule:+ gate=auto auto_rule=$auto_rule}${basis:+ basis=$basis}${auto_policy:+ auto_policy=$auto_policy} a_s=$(since "$t0" "$(stamp a-done)") b_s=$(since "$(stamp sourceb-started)" "$(stamp b-done)")${source_c_meta} gate_s=$(since "$t0" "$gate") wait_s=$(since "$gate" "$now") total_s=$(since "$t0" "$now")${checks:+ $checks} -->"

# Thread replies (payload `replies`: [{in_reply_to, body}]) are posted after
# the review, in the existing threads; they are never part of the review.
replies="$(jq -c '[.replies // [] | .[] | select((.in_reply_to | type) == "number" and ((.body // "") != ""))]' "$payload")"

jq --arg meta "$meta" 'del(.slack_summary, .source_b, .source_b_model, .source_c, .source_c_model, .source_c_counts, .prior, .ac, .author_replies, .replies, .reapproved, .conflict_fix, .gate)
    | if ((.body // "") | contains("<!-- prr -->")) then .
      else .body = ((.body // "") + "\n\n<!-- prr -->") end
    | if ((.body // "") | contains("<!-- prr-meta ")) then .
      else .body = (.body + "\n" + $meta) end' \
  "$payload" > "$marked"

event="$(jq -r '.event // "COMMENT"' "$marked")"
ncomments="$(jq '.comments | length' "$marked")"

# Refuse to post a review pinned to a head that is no longer current. A moved
# head means commits landed after the findings were formed, so the review was
# not written against the code it would be approving. Retargeting it to the new
# head (which this script used to do on GitHub's 422) turns that into an
# approval of code nobody read.
#
# No override flag, on purpose: the way through is to review the commits that
# landed and rebuild the payload with the new commit_id, and then this check
# passes by itself. An escape hatch here would be an escape hatch around the
# only thing enforcing that.
#
# Fail-open if the head cannot be resolved (network blip): GitHub's own 422
# below is the backstop, and it no longer retries.
#
# The same call reads the draft flag, so the chat reply can say the PR was
# reviewed as a draft. Unknown counts as not a draft.
payload_sha="$(jq -r '.commit_id // empty' "$marked")"
live_state="$(gh pr view "$number" --repo "$repo" --json headRefOid,isDraft -q '"\(.headRefOid) \(.isDraft)"' 2>/dev/null || true)"
live_sha="${live_state%% *}"
is_draft="${live_state##* }"
if [[ -n "$live_sha" && -n "$payload_sha" && "$live_sha" != "$payload_sha" ]]; then
  echo "error: the PR head moved after this review was prepared; refusing to post." >&2
  echo "         reviewed: $payload_sha" >&2
  echo "         current:  $live_sha" >&2
  echo "       Re-run '$script_dir/setup-review.sh $number' to fetch and move the worktree" >&2
  echo "       to the new head, review what landed in between:" >&2
  echo "         git -C /tmp/pr-${number}-wt log --oneline ${payload_sha}..${live_sha}" >&2
  echo "         git -C /tmp/pr-${number}-wt diff ${payload_sha}..${live_sha}" >&2
  echo "       then rebuild the payload with commit_id set to the new head." >&2
  echo "       Worktree and payload left in place; nothing was posted." >&2
  exit 1
fi

echo "posting review to $repo #$number — event=$event, inline comments=$ncomments"

# Post the review. GitHub rejects a stale commit_id with 422 "pull request has
# been updated since you started reviewing" — the same moved-head condition the
# pre-flight check above catches, reached here when the head moved in the gap
# between that check and this call, or when the check could not resolve the head.
#
# This used to re-resolve the head, rewrite commit_id and retry. That silently
# posted the review against commits the reviewer never saw, which is the whole
# problem: an APPROVE is a statement about specific code. Now it refuses and
# says what to re-read. Never restore the retry.
post_review() {
  gh api "repos/${repo}/pulls/${number}/reviews" \
    --method POST --input "$marked" \
    --jq '"posted review id=\(.id) state=\(.state) url=\(.html_url)"'
}

if out="$(post_review 2>&1)"; then
  echo "$out"
elif grep -qiE 'updated since you started reviewing' <<<"$out"; then
  fresh_sha="$(gh pr view "$number" --repo "$repo" --json headRefOid -q .headRefOid 2>/dev/null || true)"
  stale_sha="$(jq -r '.commit_id // empty' "$marked")"
  echo "$out" >&2
  echo "error: the PR head moved while this review was being posted; nothing was posted." >&2
  echo "         reviewed: ${stale_sha:-unknown}" >&2
  echo "         current:  ${fresh_sha:-unresolved}" >&2
  echo "       Re-run '$script_dir/setup-review.sh $number', review the commits that landed," >&2
  echo "       and rebuild the payload with commit_id set to the new head." >&2
  echo "       Worktree and payload left in place." >&2
  exit 1
else
  echo "$out" >&2
  exit 1
fi

# From here on the review is on the PR, so a late failure (a bash 3.2 "bad
# substitution" in the draft note did exactly this) must not leave the
# worktree and artifacts behind or swallow the Slack fallback. Armed only now:
# every exit above keeps the worktree and payload ON PURPOSE, for a retry.
# It does not write the fan-out result: as write_fanout_result explains, a
# failed run keeps its pane open so the failure stays visible.
slack_attempted=0
on_late_exit() {
  local rc=$?
  ((rc)) || return 0
  set +e
  trap - EXIT
  echo "error: the review is posted, but post-review.sh failed after it (exit $rc); cleaning up" >&2
  if ((slack_attempted == 0 && silent == 0)) && [[ -n "${slack_summary:-}" ]]; then
    echo "slack: reply not posted, post this in the PR's chat thread yourself:"
    echo "  $slack_summary"
  fi
  log_run posted "$event"
  cleanup
  exit "$rc"
}
trap on_late_exit EXIT

# Replies in existing threads, approved at the gate with the review. Best
# effort: the review is posted, so a failed reply is reported, not fatal.
while IFS= read -r r; do
  [[ -n "$r" ]] || continue
  to="$(jq -r .in_reply_to <<<"$r")"
  if ! jq '{body}' <<<"$r" | gh api "repos/${repo}/pulls/${number}/comments/${to}/replies" \
       --method POST --input - --jq '"posted thread reply id=\(.id) in thread \(.in_reply_to_id)"'; then
    echo "warning: could not post the reply in thread ${to}" >&2
  fi
done < <(jq -c '.[]' <<<"$replies")

# Optional: signal the review outcome on the team's PR chat post. No-op unless
# both SLACK_BOT_TOKEN and PRR_CODE_REVIEWS_CHANNEL are set. We clear the
# in-progress :eyes:, add an outcome reaction (check mark for an approval,
# speech balloon for a COMMENT or REQUEST_CHANGES, "has feedback to read"), and
# drop a short plain-language reply in the post's thread if the skill provided
# one. Best-effort: the review is already posted, so never let this abort.
# Under stealth the review still lands on GitHub in full; only the outcome
# reaction and the thread reply are withheld. The :eyes: unreact still runs:
# this path never calls clear_eyes (it folds the unreact into the same call
# below), so skipping outright would strand a marker left by an earlier
# ordinary review of this PR.
if ((silent)); then
  slack_attempted=1
  clear_eyes
  echo "slack: silent mode — no outcome reaction and no thread reply"
else
  case "$event" in
    APPROVE) react_emoji="white_check_mark" ;;
    *)       react_emoji="speech_balloon" ;;
  esac
  if [[ "$is_draft" == "true" ]]; then
    # The summary usually opens with its own "Took a look,"; drop it so the
    # draft note does not say it twice.
    shopt -s nocasematch
    if [[ "$slack_summary" =~ ^(took a look|had a look|reviewed it|looked it over)[,.]?( and)?[[:space:]]* ]]; then
      slack_summary="${slack_summary:${#BASH_REMATCH[0]}}"
    fi
    shopt -u nocasematch
    # Capitalize what is left with tr: ${var^} is bash 4+, and stock macOS
    # runs this under bash 3.2, where it is a fatal "bad substitution".
    if [[ -n "$slack_summary" ]]; then
      first="$(printf '%s' "${slack_summary:0:1}" | tr '[:lower:]' '[:upper:]')"
      slack_summary="I know this is still a draft, but I took a look. ${first}${slack_summary:1}"
    else
      slack_summary="I know this is still a draft, but I took a look."
    fi
  fi
  slack_attempted=1
  slack_rc=0
  python3 "$script_dir/slack_react.py" \
    --repo "$repo" --number "$number" \
    --unreact eyes --react "$react_emoji" \
    ${slack_summary:+--reply "$slack_summary"} || slack_rc=$?
  # A nonzero exit means the reply was not posted (Slack not configured, post
  # not found, Slack error, or the helper crashed), so hand the message to the
  # user to post by hand. A fan-out pane closes as soon as this script ends, so
  # there it also goes to a file for the rollup; the prr- prefix keeps it out of
  # cleanup's /tmp/pr-<n>-* glob, like the findings file. Best-effort: a failed
  # write must not stop cleanup or the fan-out result below.
  if [[ -n "$slack_summary" ]] && ((slack_rc)); then
    echo "slack: reply not posted, post this in the PR's chat thread yourself:"
    echo "  $slack_summary"
    if [[ -n "${PRR_FANOUT_PANE:-}" ]]; then
      { printf '%s\n' "$slack_summary" > "/tmp/prr-slack-${number}.txt"; } 2>/dev/null \
        || echo "slack: could not write /tmp/prr-slack-${number}.txt" >&2
    fi
  fi
fi

log_run posted "$event"
cleanup

write_fanout_result posted "$event" "$ncomments"
