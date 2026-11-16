#!/usr/bin/env bash
# branch-test.sh -- checks setup-review.sh --branch and post-review.sh for a
# branch review against a throwaway git repo under /tmp. A stub gh that fails
# if called is placed first on PATH, so any GitHub call fails the test. It
# removes only its own exact paths afterwards. Run: tests/branch-test.sh
#
# Author: Steve Woodruff (@sjwoodr)
# SPDX-License-Identifier: MIT
set -u
# An inherited identity overrides the throwaway repo's user.name and would
# change the author the view checks.
unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL
# post-review.sh logs every run for prrstat; a test run is not a review.
export PRR_RUN_LOG=off

root="$(cd "$(dirname "$0")/.." && pwd)"
setup="$root/scripts/setup-review.sh"
post="$root/scripts/post-review.sh"
tmp="$(mktemp -d /tmp/prr-branch-test.XXXXXX)"
fails=0

# Stub gh first on PATH: any call by a branch review is a failure.
stub_bin="$tmp/bin"
mkdir -p "$stub_bin"
cat > "$stub_bin/gh" <<'STUB'
#!/bin/sh
echo "gh must not be called by a branch review: $*" >&2
exit 1
STUB
chmod +x "$stub_bin/gh"
export PATH="$stub_bin:$PATH"

# Throwaway repo: a bare origin with a pushed main, a clone of it, and a
# topic branch with two commits ahead of origin/main.
origin="$tmp/origin.git"
work="$tmp/work"
git init -q --bare "$origin"
git init -q "$work"
git -C "$work" config user.email test@example.com
git -C "$work" config user.name "Test User"
# Independent of the runner's global config: no signing prompt, no hooks.
git -C "$work" config commit.gpgsign false
git -C "$work" config core.hooksPath /dev/null
echo one > "$work/a.txt"
git -C "$work" add a.txt
git -C "$work" commit -q -m "initial commit"
git -C "$work" remote add origin "$origin"
git -C "$work" push -q origin HEAD:refs/heads/main
git -C "$work" checkout -q -b topic
echo two > "$work/b.txt"
git -C "$work" add b.txt
git -C "$work" commit -q -m "first commit on topic"
echo "three" > "$work/c.txt"
git -C "$work" add c.txt
git -C "$work" commit -q -m "second commit on topic"
head_sha="$(git -C "$work" rev-parse HEAD)"
merge_base="$(git -C "$work" rev-parse origin/main)"
toplevel="$(git -C "$work" rev-parse --show-toplevel)"

# Make the Source C line deterministic regardless of the runner's environment.
unset PRR_SOURCE_C_SELF_REVIEW PRR_SOURCE_C_MODEL PRR_SELF_REVIEW_C 2>/dev/null || true

branch_key() {
  local csum
  csum="$(printf '%s' "$toplevel|$1" | cksum | awk '{print $1}')"
  echo $(( 9000000 + (csum % 1000000) ))
}
K="$(branch_key topic)"
art_prefix="/tmp/pr-${K}"

clean_key() {
  # Exact paths only, no globs; deregister the worktree first.
  git -C "$work" worktree remove "$art_prefix-wt" --force >/dev/null 2>&1 || true
  git -C "$work" worktree prune >/dev/null 2>&1 || true
  rm -rf "$art_prefix-wt"
  for f in "$art_prefix-view.json" "$art_prefix-diff.txt" "$art_prefix-comments.json" \
           "$art_prefix-reviews.json" "$art_prefix-mode" "$art_prefix-branch" \
           "$art_prefix-silent" "$art_prefix-started"; do
    rm -f "$f"
  done
}
trap 'clean_key; rm -rf "$tmp"' EXIT

check() {
  local name="$1" want="$2" got="$3"
  if [[ "$got" == "$want" ]]; then echo "ok   $name"; else
    echo "FAIL $name: want '$want', got '$got'"; fails=$((fails + 1))
  fi
}
line_of() {
  printf '%s\n' "$out" | grep "^  $1" | sed -n '1p' | sed 's/^  //' || true
}

# --- setup --branch -------------------------------------------------------
out="$(bash "$setup" --branch "$work" 2>/dev/null)"
check "setup exit status"  "0" "$?"
check "mode file"          "branch-review"     "$(cat "$art_prefix-mode")"
check "key in summary"     "branch review key $K" \
  "$(printf '%s\n' "$out" | awk '/branch review key/ {print $3 " " $4 " " $5 " " $6}')"
check "MODE line"          "MODE:            branch-review" "$(line_of "MODE:")"
check "repo line"          "repo:            $toplevel (local branch, no PR)" "$(line_of "repo:")"
check "branch line"        "branch:          topic" "$(line_of "branch:")"
check "base line" \
  "base:            origin/main at ${merge_base:0:9}, merge base ${merge_base:0:9}" "$(line_of "base:")"
check "fetch line"         "fetch:           ok" "$(line_of "fetch:")"
check "head sha line"      "head sha:        $head_sha" "$(line_of "head sha:")"
check "worktree line"      "worktree:        $art_prefix-wt" "$(line_of "worktree:")"
check "pr source line"     "pr source:       local branch" "$(line_of "pr source:")"
check "files changed line" "files changed:   2" "$(line_of "files changed:")"
check "prior comments line" "prior comments:  0" "$(line_of "prior comments:")"
check "posting line" \
  "posting:         none; there is no PR. Report findings to the user only" "$(line_of "posting:")"
check "ci line"            "ci:              not read; there is no PR" "$(line_of "ci:")"
check "uncommitted line absent" "" "$(line_of "uncommitted:")"
check "source C line" \
  "source C:        opt-in (set PRR_SOURCE_C_SELF_REVIEW=on to run it on every self-review)" \
  "$(line_of "source C:")"

# Worktree and artifacts.
[[ -d "$art_prefix-wt" ]] \
  && echo "ok   worktree exists" || { echo "FAIL worktree missing"; fails=$((fails + 1)); }
check "diff matches git diff" \
  "$(git -C "$work" diff "$merge_base" "$head_sha")" "$(cat "$art_prefix-diff.txt")"
jq_check() {
  local name="$1" want="$2" got
  got="$(jq -r "$3" "$art_prefix-view.json")"
  check "$name" "$want" "$got"
}
jq_check "view: number"        "$K"                    ".number"
jq_check "view: title"         "first commit on topic" ".title"
jq_check "view: headRefName"   "topic"                 ".headRefName"
jq_check "view: baseRefName"   "origin/main"           ".baseRefName"
jq_check "view: baseRefOid"    "$merge_base"           ".baseRefOid"
jq_check "view: mergeBaseOid"  "$merge_base"           ".mergeBaseOid"
jq_check "view: headRefOid"    "$head_sha"             ".headRefOid"
jq_check "view: author name"   "Test User"             ".author.name"
jq_check "view: author login"  ""                      ".author.login"
jq_check "view: state"         "LOCAL"                 ".state"
jq_check "view: reviewDecision" ""                     ".reviewDecision"
jq_check "view: reviews empty"  "[]"                   ".reviews | tostring"
jq_check "view: comments empty" "[]"                   ".comments | tostring"
jq_check "view: body" \
  "$(printf 'first commit on topic\n---\nsecond commit on topic')" ".body"
jq_check "view: files count"   "2"                     ".files | length"
check "view: numstat b.txt" \
  "$(jq -nc '{path:"b.txt",additions:1,deletions:0}')" \
  "$(jq -c '.files[] | select(.path == "b.txt")' "$art_prefix-view.json")"
check "comments.json" "[]" "$(cat "$art_prefix-comments.json")"
check "reviews.json"  "[]" "$(cat "$art_prefix-reviews.json")"
check "silent marker empty" "" "$(cat "$art_prefix-silent")"
[[ "$(cat "$art_prefix-started")" =~ ^[0-9]+$ ]] \
  && echo "ok   started stamp" || { echo "FAIL started stamp"; fails=$((fails + 1)); }
check "branch marker" \
  "$(printf '%s\n%s\n%s\n%s' "$toplevel" "$head_sha" "origin/main" "$merge_base")" \
  "$(cat "$art_prefix-branch")"
check "no gh output" "" \
  "$(bash "$setup" --branch "$work" 2>&1 >/dev/null | grep 'gh must not be called' || true)"
out="$(bash "$setup" --branch "$work" 2>/dev/null)"
bash "$stub_bin/gh" >/dev/null 2>&1 && { echo "FAIL stub gh broken"; fails=$((fails + 1)); } \
  || echo "ok   stub gh works"

# --- post-review.sh cleanup -----------------------------------------------
out="$(bash "$post" "$K" 2>/dev/null)"
rc=$?
check "post exit status" "0" "$rc"
check "cleanup verified" "cleanup verified: worktree gone, no $art_prefix-* artifacts left" \
  "$(printf '%s\n' "$out" | tail -1)"
leftovers=""
for f in "$art_prefix-view.json" "$art_prefix-diff.txt" "$art_prefix-mode" \
         "$art_prefix-branch" "$art_prefix-silent" "$art_prefix-started"; do
  [[ -e "$f" ]] && leftovers="$leftovers $f"
done
if [[ -z "$leftovers" && ! -e "$art_prefix-wt" ]]; then
  echo "ok   artifacts removed"
else
  echo "FAIL artifacts left:$leftovers"; fails=$((fails + 1))
fi

# --- post-review.sh with a payload is refused -----------------------------
bash "$setup" --branch "$work" >/dev/null 2>&1
out="$(bash "$post" "$K" "$tmp/payload.json" 2>&1)"
check "payload refusal exit" "2" "$?"
check "payload refusal message" \
  "error: branch review $K has no PR to post to; run post-review.sh $K with no payload to clean up" \
  "$(printf '%s\n' "$out" | tail -1)"
[[ -e "$art_prefix-mode" ]] && echo "ok   refusal touched nothing" \
  || { echo "FAIL refusal removed artifacts"; fails=$((fails + 1)); }
clean_key

# --- no commits ahead ------------------------------------------------------
out="$(bash "$setup" --branch "$work" --base=topic 2>/dev/null)"; rc=$?
check "nothing ahead exit" "3" "$rc"
check "nothing ahead message" \
  "nothing to review: topic has no commits ahead of topic" "$out"
[[ ! -e "$art_prefix-mode" ]] && echo "ok   nothing ahead created nothing" \
  || { echo "FAIL nothing-ahead left artifacts"; fails=$((fails + 1)); }

# --- detached head ---------------------------------------------------------
KD="$(branch_key "$head_sha")"
git -C "$work" checkout -q --detach HEAD
out="$(bash "$setup" --branch "$work" 2>/dev/null)"
check "detached branch line" "branch:          HEAD (detached)" \
  "$(printf '%s\n' "$out" | grep '^  branch:' | sed 's/^  //' || true)"
got="$(jq -r '.headRefName' "/tmp/pr-${KD}-view.json")"
check "detached headRefName" "HEAD (detached)" "$got"
check "detached body" \
  "$(printf 'first commit on topic\n---\nsecond commit on topic')" \
  "$(jq -r '.body' "/tmp/pr-${KD}-view.json")"
KP="$art_prefix"; art_prefix="/tmp/pr-${KD}"; clean_key; art_prefix="$KP"
# Back on topic, or every later case would run under the detached key and
# strand its worktree and artifacts in /tmp.
git -C "$work" checkout -q topic

# --- uncommitted changes are reported, not a failure -----------------------
echo dirty >> "$work/a.txt"
out="$(bash "$setup" --branch "$work" 2>/dev/null)"
check "setup still succeeds dirty" "0" "$?"
check "uncommitted line" \
  "uncommitted:     1 file(s) changed and not committed; the review covers commits only" \
  "$(line_of "uncommitted:")"
check "dirty: diff is commits only" \
  "$(git -C "$work" diff "$merge_base" "$head_sha")" "$(cat "$art_prefix-diff.txt")"
git -C "$work" checkout -q -- a.txt
clean_key

# --- the base gains a commit after the branch started -----------------------
# The diff must run from the merge base: diffing against the base tip would show
# the base's new file as deleted on the branch.
git -C "$work" checkout -q -b later origin/main
echo late > "$work/z.txt"
git -C "$work" add z.txt
git -C "$work" commit -q -m "later on main"
git -C "$work" push -q origin HEAD:refs/heads/main
git -C "$work" checkout -q topic
git -C "$work" branch -q -D later
out="$(bash "$setup" --branch "$work" 2>/dev/null)"
check "base moved: diff from the merge base" \
  "$(git -C "$work" diff "$merge_base" "$head_sha")" "$(cat "$art_prefix-diff.txt")"
check "base moved: base line" \
  "base:            origin/main at $(git -C "$work" rev-parse origin/main | cut -c1-9), merge base ${merge_base:0:9}" \
  "$(line_of "base:")"
clean_key

# --- renamed and non-ASCII paths are listed by their real names -------------
renamed="$(printf 'caf\303\251.txt')"
git -C "$work" mv a.txt "$renamed"
git -C "$work" commit -q -m "rename a.txt"
bash "$setup" --branch "$work" >/dev/null 2>&1
check "rename: delete and add, exact names" "a.txt,b.txt,c.txt,$renamed" \
  "$(jq -r '[.files[].path] | sort | join(",")' "$art_prefix-view.json")"
clean_key

# --- --base without --branch is refused, before any GitHub call --------------
out="$(bash "$setup" --base=main 123 2>&1)"; rc=$?
check "--base alone refused" "2" "$rc"
check "--base alone message" \
  "error: --base=<ref> applies only to --branch; a PR's base comes from GitHub" "$out"

(( fails == 0 )) && echo "all passed" || echo "$fails failed"
(( fails == 0 ))
