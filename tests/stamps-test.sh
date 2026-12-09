#!/usr/bin/env bash
# stamps-test.sh -- checks what a run's stamps survive and what they leave:
#   - clear-stamps.sh drops the stamps written before your last review (an
#     earlier run whose cleanup was cut off) and keeps this review's own, so a
#     re-review no longer trips check-payload.py on a leftover Source C start;
#   - post-review.sh writes its run-log line for a PR setup touched even when
#     the start stamp is gone, with null timings, and still none for a PR
#     setup never touched.
# No network: a stub gh that fails if called is first on PATH, and the Slack
# variables are unset. Uses PR numbers no real review has and removes their
# /tmp files before and after. Run: tests/stamps-test.sh
#
# Author: Steve Woodruff (@sjwoodr)
# SPDX-License-Identifier: MIT
set -u
unset SLACK_BOT_TOKEN PRR_CODE_REVIEWS_CHANNEL PRR_FANOUT_PANE PRR_TRIGGER PRR_FORGEJO_HOSTS

root="$(cd "$(dirname "$0")/.." && pwd)"
clear="$root/scripts/clear-stamps.sh"
post="$root/scripts/post-review.sh"
check_payload="$root/scripts/check-payload.py"
N=999988
L=999987
tmp="$(mktemp -d /tmp/prr-stamps-test.XXXXXX)"
fails=0
clean() { rm -f /tmp/pr-${N}-* /tmp/pr-${L}-*; rm -rf /tmp/pr-${N}-wt /tmp/pr-${L}-wt; }
trap 'clean; rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bin"
cat > "$tmp/bin/gh" <<'STUB'
#!/bin/sh
echo "gh must not be called by this test: $*" >&2
exit 1
STUB
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH"

ok() { echo "ok   $1"; }
fail() { echo "FAIL $1"; fails=$((fails + 1)); }
check() { if [[ "$3" == "$2" ]]; then ok "$1"; else fail "$1: want '$2', got '$3'"; fi; }
present() { local out=""; for s in "$@"; do [[ -e "/tmp/pr-${N}-$s" ]] && out="$out $s"; done; echo "${out# }"; }
# Set a file's mtime portably (GNU and BSD touch take different date forms).
mtime() { python3 -c 'import os, sys; os.utime(sys.argv[1], (int(sys.argv[2]), int(sys.argv[2])))' "$1" "$2"; }

now="$(date +%s)"
review_at=$((now - 600))   # your last review posted ten minutes ago

# --- clear-stamps.sh ---------------------------------------------------------
# An earlier run stamped everything before its review posted; its cleanup never
# ran. A stamp written at the moment of posting counts as that run's too.
clean
for s in started a-done sourceb-started b-done sourcec-started; do
  echo $((review_at - 300)) > "/tmp/pr-${N}-$s"
done
echo "$review_at" > "/tmp/pr-${N}-c-done"
echo keep > "/tmp/pr-${N}-mode"
out="$("$clear" "$N" "$review_at")"; rc=$?
check "exit status" 0 "$rc"
check "names what it removed" "started a-done sourceb-started b-done sourcec-started c-done" "$out"
check "every stale stamp gone" "" "$(present started a-done sourceb-started b-done sourcec-started c-done)"
[[ -e "/tmp/pr-${N}-mode" ]] && ok "other artifacts untouched" || fail "removed the mode file"

# This review re-run on a moved head: its stamps came after the last review.
clean
echo $((review_at + 60)) > "/tmp/pr-${N}-started"
echo $((review_at + 400)) > "/tmp/pr-${N}-sourcec-started"
echo $((review_at - 300)) > "/tmp/pr-${N}-b-done"
out="$("$clear" "$N" "$review_at")"
check "only the older stamp goes" "b-done" "$out"
check "this review's stamps kept" "started sourcec-started" "$(present started sourcec-started b-done)"

# A stamp without an epoch in it is judged by its mtime.
clean
echo junk > "/tmp/pr-${N}-sourcec-started"; mtime "/tmp/pr-${N}-sourcec-started" $((review_at - 60))
echo junk > "/tmp/pr-${N}-c-done"; mtime "/tmp/pr-${N}-c-done" $((review_at + 60))
out="$("$clear" "$N" "$review_at")"
check "old junk stamp goes by mtime" "sourcec-started" "$out"
check "new junk stamp kept by mtime" "c-done" "$(present sourcec-started c-done)"

clean
check "nothing to remove prints nothing" "" "$("$clear" "$N" "$review_at")"
"$clear" "$N" 2>/dev/null; check "missing cutoff is a usage error" 2 "$?"
"$clear" "../x" "$review_at" 2>/dev/null; check "non-digit number is a usage error" 2 "$?"

# --- the re-review refusal it prevents ----------------------------------------
# A full review with Source C posted, then its cleanup was cut off. The
# re-review records no Source C (it runs no sources), so the leftover start
# stamp made check-payload.py refuse it.
clean
echo re-review > "/tmp/pr-${N}-mode"
echo $((review_at - 300)) > "/tmp/pr-${N}-sourcec-started"
echo '{"event": "APPROVE", "body": "All addressed."}' > "$tmp/payload.json"
out="$(python3 "$check_payload" "$N" "$tmp/payload.json" 2>&1)"
[[ "$out" == *"Source C was started"* ]] && ok "leftover stamp refuses the re-review" \
  || fail "leftover stamp did not refuse the re-review: $out"
"$clear" "$N" "$review_at" >/dev/null
python3 "$check_payload" "$N" "$tmp/payload.json" >/dev/null 2>&1 \
  && ok "cleared, the re-review payload passes" || fail "still refused after clearing"

# --- post-review.sh's run-log line --------------------------------------------
# Cleanup-only runs (no payload) against a full PR URL, so no gh lookup. Each
# run's log line is checked, then cleanup must still verify.
log="$tmp/runs.jsonl"
run_post() {
  : > "$log"
  (cd "$tmp" && PRR_RUN_LOG="$log" bash "$post" "https://github.com/acme/widgets/pull/$1" 2>&1)
}
field() { jq -r "$1" "$log" 2>/dev/null; }

clean
echo re-review > "/tmp/pr-${N}-mode"
out="$(run_post "$N")"
check "no start stamp: one line still written" 1 "$(wc -l < "$log" | tr -d ' ')"
check "no start stamp: outcome and mode" "not-posted re-review acme/widgets $N" \
  "$(field '"\(.outcome) \(.mode) \(.repo) \(.number)"')"
check "no start stamp: timings are null" "null null null" "$(field '"\(.total_s) \(.gate_s) \(.a_s)"')"
check "not posted: no gate and no gate reason" "null null" "$(field '"\(.gate) \(.gate_reason)"')"
[[ "$out" == *"cleanup verified"* ]] && ok "no start stamp: cleanup verified" || fail "cleanup: $out"

clean
echo full-review > "/tmp/pr-${N}-mode"
echo $((now - 120)) > "/tmp/pr-${N}-started"
echo $((now - 60)) > "/tmp/pr-${N}-a-done"
run_post "$N" >/dev/null
check "with a start stamp: timings filled" "true 60" \
  "$(field '"\(.total_s >= 120) \(.a_s)"')"

clean
out="$(run_post "$L")"
check "untouched PR: no line" 0 "$(wc -l < "$log" | tr -d ' ')"
[[ "$out" == *"cleanup verified"* ]] && ok "untouched PR: cleanup verified" || fail "cleanup: $out"

(( fails == 0 )) && echo "all passed" || echo "$fails failed"
(( fails == 0 ))
