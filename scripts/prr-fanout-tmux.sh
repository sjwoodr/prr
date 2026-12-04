#!/usr/bin/env bash
# prr-fanout-tmux.sh — tmux backend of the prr multi-PR fan-out. Reviews several
# PRs in parallel, each in its own interactive Claude session in a tiled tmux
# pane, with the human approval gate fully intact.
#
# Selected by the prr-fanout.sh router when PRR_FANOUT=tmux (the default backend,
# and what PRR_FANOUT=true / legacy PRR_TMUX_FANOUT=true normalize to). Assumes a
# GUI session (X11/Xwayland/Wayland, or macOS) because the panes must be VISIBLE
# for you to approve each post; over SSH/headless this refuses and the skill falls
# back to sequential review.
#
# Usage (normally via the router; it blocks until every review finishes, which is
# a human-paced wait):
#   PRR_FANOUT=tmux prr-fanout-tmux.sh <PR-url-or-number> <PR-url-or-number> ...
#
# Lifecycle:
#   1. Open ONE terminal running tmux with one tiled pane per PR, each pane
#      running `claude "/prr <ref>"` with PRR_FANOUT_PANE=1 set.
#   2. Poll for each PR's /tmp/prr-fanout-<number>.result file (written by
#      post-review.sh when that PR's review finishes — posted, declined, or
#      self-review), closing each pane as its result lands. The poll is a pure
#      shell sleep loop: it costs CPU only, never tokens, so an idle wait is free.
#   3. When all PRs are accounted for (result file, or pane/session gone), print
#      a consolidated rollup and exit. The terminal closes itself when tmux ends.
#
# Shared helpers (prnum, init_refs, pane_cmd, remaining, print_rollup) live in
# prr-fanout-common.sh, sourced below.
#
# Config (env):
#   PRR_FANOUT               must be "tmux" (the router sets this); test-mode bypasses it
#   PRR_FANOUT_TIMEOUT_MINS  global wall-clock cap; default 240 (4h); 0 = no cap
#   PRR_FANOUT_TERMINAL      force a terminal, skipping auto-detection (a binary on
#                            Linux, an app name on macOS e.g. iTerm / Ghostty / WezTerm / Warp;
#                            unset on macOS, Warp comes first when you started from it)
#   PRR_FANOUT_GEOMETRY      spawned window size as COLSxROWS; default 160x50, or 120x40 for one PR
#   PRR_FANOUT_GEOMETRY_SINGLE  the one-PR size, overriding the above
#
# Author: Steve Woodruff (@sjwoodr)
# SPDX-License-Identifier: MIT
set -euo pipefail
TAG="prr-fanout-tmux"
# shellcheck source-path=SCRIPTDIR source=prr-fanout-common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/prr-fanout-common.sh"

# --- test mode + guard -------------------------------------------------------
# `test-mode` as the first arg runs a no-Claude smoke test of the plumbing: each
# pane mocks a review by writing its own result file (no claude invoked), so you
# can exercise spawn -> tile -> detect -> close -> rollup quickly. It bypasses the
# enable gate and the claude check, but still needs tmux + a GUI.
TEST=0
if [[ "${1:-}" == "test-mode" ]]; then TEST=1; shift; fi

# Run only as the tmux backend. The router normalizes PRR_FANOUT (incl. the
# back-compat aliases) and execs us with PRR_FANOUT=tmux; a direct caller must set
# it themselves.
[[ "$TEST" -eq 1 || "${PRR_FANOUT:-}" == "tmux" ]] \
  || { echo "$TAG: not selected (PRR_FANOUT != tmux); refusing." >&2; exit 3; }
[[ $# -ge 1 ]] \
  || { echo "$TAG: need at least one PR to fan out." >&2; exit 3; }

os="$(uname)"
# macOS (Aqua) has no DISPLAY; a desktop GUI is assumed present. On Linux require
# an X11/Wayland session, since the panes must be visible to approve them.
if [[ "$os" != "Darwin" ]]; then
  [[ -n "${DISPLAY:-}" || -n "${WAYLAND_DISPLAY:-}" ]] \
    || { echo "$TAG: no GUI session (DISPLAY/WAYLAND_DISPLAY unset); cannot open panes." >&2; exit 3; }
fi
command -v tmux >/dev/null 2>&1 || { echo "$TAG: tmux not on PATH." >&2; exit 3; }
[[ "$TEST" -eq 1 ]] || command -v "${PRR_AGENT_CLI:-claude}" >/dev/null 2>&1 \
  || { echo "$TAG: ${PRR_AGENT_CLI:-claude} not on PATH." >&2; exit 3; }

timeout_mins="${PRR_FANOUT_TIMEOUT_MINS:-240}"

# Parse refs -> numbers (shared prnum), then clear stale result files from a
# previous run so we do not read them as done.
refs=("$@")
numbers=()
for r in "${refs[@]}"; do numbers+=("$(prnum "$r")"); done
for n in "${numbers[@]}"; do rm -f "/tmp/prr-fanout-${n}.result"; done

# --- pick a terminal ---------------------------------------------------------
# macOS: Warp when you started from it, then iTerm2 when it is installed, else
# the built-in Terminal.app; PRR_FANOUT_TERMINAL overrides all three (best-effort, see the spawn below). Linux:
# tilix, terminator, wezterm, kitty, gnome-terminal, x-terminal-emulator (the
# desktop default via update-alternatives), xterm; PRR_FANOUT_TERMINAL forces a
# binary.
term_bundle=""   # macOS: bundle id, when we can resolve one (see the spawn below)
if [[ "$os" == "Darwin" ]]; then
  # macOS apps are not on PATH, so `command -v` cannot see them the way the Linux
  # branch does. Ask LaunchServices instead: `id of app` resolves a bundle id
  # WITHOUT launching the app. Warp first when you started from it (only Warp is
  # read from $TERM_PROGRAM; nobody has tried the .command in the others), then
  # iTerm2, since someone who installed it is almost certainly
  # using it over the built-in; Terminal.app always exists and is the guaranteed
  # fallback.
  #
  # Keep the BUNDLE ID, not the name, and spawn with `open -b`. LaunchServices is
  # lenient about names (both "iTerm" and "iTerm2" resolve to com.googlecode.iterm2)
  # but `open -a` matches on the app bundle's actual name, so a name that probes
  # clean can still fail to launch. The bundle id has no such ambiguity. An override
  # is resolved the same way and falls back to `open -a` by name if it does not
  # resolve, so an unusual PRR_FANOUT_TERMINAL still behaves as it did before.
  probe_bundle() { osascript -e "id of app \"$1\"" 2>/dev/null || true; }
  term="${PRR_FANOUT_TERMINAL:-}"
  if [[ -n "$term" ]]; then
    term_bundle="$(probe_bundle "$term")"
  else
    here=""
    [[ "${TERM_PROGRAM:-}" == "WarpTerminal" ]] && here=Warp
    for t in $here iTerm iTerm2 Terminal; do
      b="$(probe_bundle "$t")"
      [[ -n "$b" ]] && { term="$t"; term_bundle="$b"; break; }
    done
    term="${term:-Terminal}"
  fi
else
  term=""
  for t in "${PRR_FANOUT_TERMINAL:-}" tilix terminator wezterm kitty gnome-terminal x-terminal-emulator xterm; do
    [[ -n "$t" ]] && command -v "$t" >/dev/null 2>&1 && { term="$t"; break; }
  done
  [[ -n "$term" ]] \
    || { echo "$TAG: no supported terminal (tilix/terminator/wezterm/kitty/gnome-terminal/x-terminal-emulator/xterm)." >&2; exit 3; }
fi
echo "$TAG: terminal: $term"

session="prr-fanout-$$"

# Build the session detached with a large virtual size so tiling many panes does
# not hit "no space for new pane"; it resizes to the real terminal on attach.
# -c "$PWD" so bare-number PRs resolve against the repo you launched from.
declare -A pane_of=()
first_pane="$(tmux new-session -d -s "$session" -n reviews -x 250 -y 60 -c "$PWD" \
              -P -F '#{pane_id}' "$(pane_cmd "${refs[0]}" 0)")"
pane_of["${numbers[0]}"]="$first_pane"
for i in "${!refs[@]}"; do
  (( i == 0 )) && continue
  p="$(tmux split-window -t "$session":reviews -c "$PWD" -P -F '#{pane_id}' "$(pane_cmd "${refs[$i]}" "$i")")"
  pane_of["${numbers[$i]}"]="$p"
  tmux select-layout -t "$session":reviews tiled >/dev/null
done
tmux set-option -t "$session" remain-on-exit off >/dev/null
# Re-tile evenly whenever the window attaches or is resized, so manually resizing
# the spawned window keeps the panes equal instead of leaving them lopsided.
tmux set-hook -t "$session" client-resized  'select-layout tiled' >/dev/null 2>&1 || true
tmux set-hook -t "$session" client-attached 'select-layout tiled' >/dev/null 2>&1 || true

# Open ONE visible terminal attached to the session, sized to PRR_FANOUT_GEOMETRY
# (COLSxROWS); tmux resizes the panes to fit on attach. macOS drives Terminal.app
# via AppleScript (no -e/--geometry there); Linux uses per-terminal flags
# (tilix/terminator/gnome-terminal --geometry=, xterm -geometry, wezterm --config
# initial_cols/initial_rows; others open default-sized).
geo="$(fanout_geometry "${#refs[@]}")"
cols="${geo%%x*}"; rows="${geo##*x}"
attach="tmux attach -t $session"
# Capture the terminal spawn's stderr so a failed launch (e.g. a bad flag) is not
# swallowed. Single file, overwritten (truncated) on each invocation.
spawnlog="/tmp/prr-fanout-spawn.log"
if [[ "$os" == "Darwin" ]]; then
  # Open the terminal on a throwaway .command that first resizes itself via the
  # xterm "CSI 8 ; rows ; cols t" escape (honored by Terminal.app and most
  # terminals) and then attaches. `open -a` is terminal-agnostic and needs no
  # Automation permission; if an app ignores the resize it opens default-sized,
  # and the client-resized hook still keeps the panes evenly tiled once it settles.
  cmdfile="${TMPDIR:-/tmp}/prr-fanout-$$.command"
  printf '#!/bin/sh\nprintf "\\033[8;%s;%st"\nexec %s\n' "$rows" "$cols" "$attach" > "$cmdfile"
  chmod +x "$cmdfile"
  spawned=0
  # iTerm2 is driven through AppleScript so the reviews land in a NEW WINDOW.
  # `open` hands the .command over as a document and lets iTerm2's own "open
  # files in" preference decide, which on a default install is a TAB in the
  # frontmost window. That is wrong twice over: the batch buries itself in the
  # window you are already working in, and the CSI resize above then resizes
  # THAT window instead of a fresh one. Creating the window explicitly is the
  # only way to guarantee window-not-tab, and it scopes the resize to it.
  #
  # This costs an Automation permission prompt on first use. probe_bundle's
  # `id of app` does NOT, because it only queries LaunchServices rather than
  # controlling the app. If permission is denied, or iTerm2's AppleScript
  # support is off, fall through to `open` and behave exactly as before.
  if [[ "$term_bundle" == "com.googlecode.iterm2" ]]; then
    osa="$(cat <<OSA
tell application "iTerm"
  activate
  set prrWindow to (create window with default profile)
  tell current session of prrWindow
    try
      set columns to $cols
      set rows to $rows
    end try
    write text "exec $attach"
  end tell
end tell
OSA
)"
    if osascript -e "$osa" >"$spawnlog" 2>&1; then
      spawned=1
    else
      echo "$TAG: iTerm2 AppleScript spawn failed (see $spawnlog); falling back to 'open'." >&2
    fi
  fi

  # Warp: a new TAB in the current window, not a window. A spawned window stays
  # open once its last tab closes, while a tab closes when its shell exits, so
  # the batch cleans up after itself. The warp:// URIs cannot run a command, so
  # prr writes a Tab Config that attaches and then exits. It is named per run,
  # so two batches started together cannot both read the second one's file,
  # and removed when this script exits. It skips the resize escape, which would
  # resize your window.
  #
  # `open` returning 0 only means the URL was handed to Warp, which can ignore
  # it (an older build) or close the tab at once (a failed attach). So wait for
  # tmux to see a client, and fall back to `open` when none shows up.
  if [[ "$spawned" -eq 0 && "$term_bundle" == dev.warp.Warp* ]]; then
    tcdir="$HOME/.warp/tab_configs"
    [[ "$term_bundle" == *Preview* ]] && tcdir="$HOME/.warp-preview/tab_configs"
    tcname="prr-fanout-$$"
    # Leftovers: the fixed name older versions used, and per-run files whose
    # run was killed before its EXIT trap (kill -9).
    rm -f "$tcdir/prr-fanout.toml"
    for f in "$tcdir"/prr-fanout-*.toml; do
      p="${f##*-}"; p="${p%.toml}"
      [[ "$p" =~ ^[0-9]+$ ]] && ! kill -0 "$p" 2>/dev/null && rm -f "$f"
    done
    trap 'rm -f "$tcdir/$tcname.toml"' EXIT
    if mkdir -p "$tcdir" \
      && printf 'name = "prr fan-out %s"\n\n[[panes]]\nid = "main"\ntype = "terminal"\ncommands = ["%s; exit"]\n' \
           "$$" "$attach" > "$tcdir/$tcname.toml" \
      && open "warp://tab_config/$tcname" 2>"$spawnlog"; then
      for _ in 1 2 3 4 5 6 7 8 9 10; do
        [[ -n "$(tmux list-clients -t "$session" 2>/dev/null)" ]] && { spawned=1; break; }
        sleep 1
      done
    fi
    if [[ "$spawned" -eq 0 ]]; then
      echo "$TAG: Warp did not attach through its tab config (see $spawnlog); falling back to 'open'." >&2
      printf '#!/bin/sh\nexec %s\n' "$attach" > "$cmdfile"   # no resize escape: Warp opens it as a tab
    fi
  fi

  # Prefer `open -b <bundle-id>`: it is exact, whereas `open -a <name>` matches on the
  # bundle's real name and can miss an app that LaunchServices happily resolved under
  # an alias (iTerm2 answers to both "iTerm" and "iTerm2"). Fall back to -a by name
  # when no bundle id resolved, which is the pre-existing behavior.
  if [[ "$spawned" -eq 0 ]]; then
    if [[ -n "$term_bundle" ]]; then
      open -b "$term_bundle" "$cmdfile" 2>"$spawnlog" \
        || echo "$TAG: could not open terminal '$term' ($term_bundle)." >&2
    else
      open -a "$term" "$cmdfile" 2>"$spawnlog" \
        || echo "$TAG: could not open terminal '$term' (is it installed?)." >&2
    fi
  fi
else
  if command -v setsid >/dev/null 2>&1; then SP=(setsid); else SP=(); fi
  case "$term" in
    wezterm)        "${SP[@]}" "$term" --config "initial_cols=$cols" --config "initial_rows=$rows" start --always-new-process -- tmux attach -t "$session" >"$spawnlog" 2>&1 & ;;
    tilix)          "${SP[@]}" "$term" --geometry="$geo" -e "$attach"                >"$spawnlog" 2>&1 & ;;
    terminator)     "${SP[@]}" "$term" --geometry="$geo" -e "$attach"                >"$spawnlog" 2>&1 & ;;
    gnome-terminal) "${SP[@]}" "$term" --geometry="$geo" -- tmux attach -t "$session" >"$spawnlog" 2>&1 & ;;
    xterm)          "${SP[@]}" "$term" -geometry "$geo"  -e "$attach"                >"$spawnlog" 2>&1 & ;;
    # kitty takes the program as trailing argv (no -e) and sizes in cells with a
    # `c` suffix; remember_window_size=no stops it reusing the last window's size.
    kitty)          "${SP[@]}" "$term" -o remember_window_size=no -o "initial_window_width=${cols}c" -o "initial_window_height=${rows}c" tmux attach -t "$session" >"$spawnlog" 2>&1 & ;;
    *)              "${SP[@]}" "$term" -e "$attach"                                   >"$spawnlog" 2>&1 & ;;
  esac
fi

[[ "$TEST" -eq 1 ]] && echo "$TAG: *** TEST MODE *** mocking reviews, no Claude invoked"
echo "$TAG: launched ${#refs[@]} reviews in tmux session '$session' via $term"
echo "$TAG: PRs: ${numbers[*]}"
echo "$TAG: attach manually any time with: tmux attach -t $session"
echo "$TAG: terminal spawn log: $spawnlog (check it if no window appears)"
echo "$TAG: timeout=${timeout_mins}m (0=none); waiting for reviews to finish..."

# --- poll loop (pure shell sleep; no tokens) ---------------------------------
declare -A done_map=()
deadline=$(( $(date +%s) + timeout_mins * 60 ))

while :; do
  if [[ "$timeout_mins" -ne 0 && "$(date +%s)" -ge "$deadline" ]]; then
    echo "$TAG: TIMEOUT after ${timeout_mins}m; still open: $(remaining)" >&2
    break
  fi
  tmux has-session -t "$session" 2>/dev/null \
    || { echo "$TAG: tmux session ended (panes all closed)."; break; }

  for n in "${numbers[@]}"; do
    [[ -n "${done_map[$n]:-}" ]] && continue
    rf="/tmp/prr-fanout-${n}.result"
    if [[ -f "$rf" ]]; then
      done_map[$n]="$(cat "$rf")"
      rm -f "$rf"
      if [[ -n "${pane_of[$n]:-}" ]]; then tmux kill-pane -t "${pane_of[$n]}" 2>/dev/null || true; fi
      tmux select-layout -t "$session":reviews tiled >/dev/null 2>&1 || true
      echo "$TAG: done #$n -> ${done_map[$n]}"
    fi
  done

  [[ -z "$(remaining)" ]] && { echo "$TAG: all reviews complete."; break; }
  sleep 5
done

# --- rollup ------------------------------------------------------------------
print_rollup

if [[ -z "$(remaining)" ]]; then
  tmux kill-session -t "$session" 2>/dev/null || true
else
  echo "$TAG: left open panes in place; reattach to finish: tmux attach -t $session"
fi
