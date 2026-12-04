# prr-fanout-common.sh — shared helpers for the prr fan-out backends
# (prr-fanout-tmux.sh and prr-fanout-wezterm.sh). This file is NOT executable;
# each backend `source`s it after setting TAG (its log prefix) and TEST. The
# functions read the caller's globals (TAG, TEST, refs, numbers, done_map) at
# call time, which is how the backends share state with them.
#
# Author: Steve Woodruff (@sjwoodr)
# SPDX-License-Identifier: MIT
# shellcheck shell=bash
# TAG, TEST, numbers, and done_map are provided by the sourcing backend at call
# time (bash dynamic scope); shellcheck cannot see those assignments from here.
# shellcheck disable=SC2154

# Parse a PR ref (full URL or bare number) to its number; same rule as
# setup-review.sh / post-review.sh.
prnum() {
  if [[ "$1" =~ ^https://github\.com/[^/]+/[^/]+/pull/([0-9]+) ]]; then
    echo "${BASH_REMATCH[1]}"
  elif [[ -n "${PRR_FORGEJO_HOSTS:-}" && "$1" =~ ^https://[^/]+/[^/]+/[^/]+/pulls/([0-9]+) ]]; then
    echo "${BASH_REMATCH[1]}"  # Forgejo/Gitea; setup-review.sh checks the host
  elif [[ "$1" =~ ^[0-9]+$ ]]; then
    echo "$1"
  else
    echo "$TAG: '$1' is neither a PR URL nor a number." >&2; return 2
  fi
}

# The shell command a single pane runs: $1 = PR ref, $2 = index. In test mode it
# mocks a review (no Claude) by writing its own result file after a staggered
# wait, then idling until the launcher closes it.
pane_cmd() {
  local ref="$1" idx="$2"
  if [[ "$TEST" -eq 1 ]]; then
    local n="${numbers[$idx]}" delay=$(( 3 + idx * 2 ))
    printf 'echo "[TEST MODE] mock review of PR %s; finishing in %ss"; sleep %s; echo "pr=%s status=test comments=%s" > /tmp/prr-fanout-%s.result; echo "[TEST MODE] PR %s result written; waiting for launcher to close this pane"; sleep 600' \
      "$n" "$delay" "$delay" "$n" "$idx" "$n" "$n"
  else
    # Stealth rides in as a leading `silent` on the pane's own /prr call, so each
    # pane suppresses its own Slack signals exactly as `/prr silent <N>` would.
    # PRR_FANOUT_SILENT is set by prr-fanout.sh; default 0 keeps a backend that is
    # invoked directly behaving as before.
    local silent="" source_c="" cmd="${PRR_FANOUT_COMMAND:-/prr}"
    if [[ "${PRR_FANOUT_SILENT:-0}" == "1" ]]; then silent="silent "; fi
    # Source C rides the same way (validated in prr-fanout.sh).
    if [[ -n "${PRR_FANOUT_SOURCE_C:-}" ]]; then source_c="${PRR_FANOUT_SOURCE_C} "; fi
    if [[ "${PRR_FANOUT_FULL:-0}" == "1" ]]; then source_c="full ${source_c}"; fi
    # The batch's auto policy (validated in prr-fanout.sh): auto=<level>.
    if [[ "${PRR_FANOUT_AUTO:-}" =~ ^auto=(off|merge-only|hybrid|full|comment)$ ]]; then
      source_c="${PRR_FANOUT_AUTO} ${source_c}"
    fi
    # PRR_FANOUT_COMMAND (validated in prr-fanout.sh) lets a skill layered on
    # prr reuse the fan-out with its own slash command.
    # PRR_AGENT_CLI names the agent binary each pane runs (default `claude`);
    # PRR_AGENT_ARGS is spliced in before the quoted prompt, e.g.
    # `PRR_AGENT_CLI=opencode PRR_AGENT_ARGS="run --agent build --auto"`.
    local cli="${PRR_AGENT_CLI:-claude}" extra=""
    [[ -n "${PRR_AGENT_ARGS:-}" ]] && extra=" ${PRR_AGENT_ARGS}"
    printf 'PRR_FANOUT_PANE=1 %s%s "%s %s%s%s"' "$cli" "$extra" "$cmd" "$silent" "$source_c" "$ref"
  fi
}

# PR numbers not yet accounted for (no result file seen yet). Reads numbers + done_map.
remaining() {
  local out=() n
  for n in "${numbers[@]}"; do [[ -n "${done_map[$n]:-}" ]] || out+=("$n"); done
  echo "${out[*]}"
}

# Marks when this fan-out started, so the rollup only names findings files that
# this run wrote (a self-review's report outlives its pane in
# /tmp/prr-findings-<n>.md; an older one from another run must not be named).
fanout_stamp="$(mktemp "${TMPDIR:-/tmp}/prr-fanout-stamp.XXXXXX")"

# Window size as COLSxROWS for $1 panes. One pane (`/prr bg <PR>`) gets an
# ordinary terminal; a grid gets room for its panes. PRR_FANOUT_GEOMETRY_SINGLE
# overrides the one-pane size, PRR_FANOUT_GEOMETRY every other (and the one-pane
# size too, when _SINGLE is unset).
fanout_geometry() {
  if (( $1 == 1 )); then
    echo "${PRR_FANOUT_GEOMETRY_SINGLE:-${PRR_FANOUT_GEOMETRY:-120x40}}"
  else
    echo "${PRR_FANOUT_GEOMETRY:-160x50}"
  fi
}

# Print the consolidated rollup of every PR's outcome. Reads numbers + done_map.
print_rollup() {
  echo
  echo "===== prr-fanout rollup ====="
  local n f
  for n in "${numbers[@]}"; do
    if [[ -n "${done_map[$n]:-}" ]]; then
      echo "  #$n  ${done_map[$n]}"
    else
      echo "  #$n  (no result — still open or aborted)"
    fi
    f="/tmp/prr-findings-$n.md"
    if [[ -f "$f" && "$f" -nt "$fanout_stamp" ]]; then echo "        findings: $f"; fi
    f="/tmp/prr-slack-$n.txt"
    if [[ -f "$f" && "$f" -nt "$fanout_stamp" ]]; then echo "        slack (post by hand): $(<"$f")"; fi
  done
  rm -f "$fanout_stamp"
}
