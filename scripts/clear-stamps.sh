#!/usr/bin/env bash
#
# clear-stamps.sh -- drop a PR's run stamps that are older than a given time.
#
#   clear-stamps.sh <pr-number> <epoch>
#
# setup-review.sh runs this with the time your latest review of the PR was
# submitted. Every stamp a run writes (its start, each pass's start and done)
# is written before that run posts, so one at or before that time belongs to
# the review already on the PR, not to the one starting now. They are normally
# gone by then: post-review.sh's cleanup removes them. They survive when that
# cleanup never ran or was cut off (the pane closed, Ctrl-C, a crash), and the
# next review of the PR would read them as its own: a leftover Source C start
# makes check-payload.py refuse a re-review's payload ("Source C was started"),
# and a leftover start stamp, kept because it is under a day old, makes the
# timings and the --threads "since" span the old review too.
#
# A re-run of this same review on a moved head keeps its stamps: they were
# written after the earlier review posted, so they are newer than the cutoff.
#
# A stamp holds the epoch it was written; one that does not (written by hand)
# is judged by its mtime. Prints the names it removed on one line, space
# separated, and nothing when there was nothing to remove. Always exits 0 on
# valid arguments: a stamp it cannot judge or remove is left for the scripts
# that read it.
#
# Author: Steve Woodruff (@sjwoodr)
# SPDX-License-Identifier: MIT
set -euo pipefail

number="${1:-}" cutoff="${2:-}"
# Digits only: the number lands in a /tmp path.
if ! [[ "$number" =~ ^[0-9]+$ && "$cutoff" =~ ^[0-9]+$ ]]; then
  echo "clear-stamps: usage: $(basename "$0") <pr-number> <epoch>" >&2
  exit 2
fi

removed=""
for name in started a-done sourceb-started b-done sourcec-started c-done; do
  f="/tmp/pr-${number}-${name}"
  [[ -f "$f" ]] || continue
  at="$(cat "$f" 2>/dev/null || true)"
  if ! [[ "$at" =~ ^[0-9]+$ ]]; then
    at="$(stat -c %Y "$f" 2>/dev/null || stat -f %m "$f" 2>/dev/null || true)"
    [[ "$at" =~ ^[0-9]+$ ]] || continue
  fi
  if ((at <= cutoff)) && rm -f "$f"; then
    removed="$removed $name"
  fi
done
[[ -z "$removed" ]] || echo "${removed# }"
exit 0
