#!/usr/bin/env bash
# prr-fanout.sh — multi-PR fan-out router. Selects a backend from
# PRR_FANOUT=[tmux|wezterm|terminator] and hands the whole batch to
# prr-fanout-<backend>.sh:
#
#   tmux       -> prr-fanout-tmux.sh       one window, a tiled tmux pane per PR
#                                          (portable; the default backend)
#   wezterm    -> prr-fanout-wezterm.sh    wezterm-native panes, no tmux (Linux only)
#   terminator -> prr-fanout-terminator.sh Terminator-native panes via a generated
#                                          layout, no tmux (Linux/X11; finished
#                                          panes do not auto-close)
#
# Each backend does the real work and its own guards (GUI present, tools on PATH,
# etc.); this script only resolves the selection and execs. The human approval
# gate lives in the per-PR `/prr` review, untouched by either backend.
#
# Config (env):
#   PRR_FANOUT   "tmux", "wezterm", or "terminator" forces that backend. UNSET is
#                default-on: auto-pick "tmux" when tmux is on PATH, else exit 3 so
#                the skill reviews sequentially. "off" (also none/false/0) forces
#                sequential (exit 3) even with tmux installed. Back-compat:
#                PRR_FANOUT=true and the legacy PRR_TMUX_FANOUT=true both mean tmux.
#   PRR_FANOUT_COMMAND  the slash command each pane runs before the PR ref
#                (default "/prr"), for skills layered on prr.
#   PRR_AGENT_CLI  the agent binary each pane runs (default "claude"). Set it to
#                another harness's CLI, e.g. "opencode".
#   PRR_AGENT_ARGS extra argv spliced in before the quoted prompt, e.g.
#                "--prompt" (pairs with PRR_AGENT_CLI=opencode). Both are
#                validated below like PRR_FANOUT_COMMAND: they land inside a
#                quoted shell string every backend runs, and the pane session
#                must stay interactive, so an auto-approve or non-interactive
#                flag (--auto, -p/--print, --dangerously-skip-permissions,
#                opencode's `run` subcommand) is rejected.
#   (PRR_FANOUT_TIMEOUT_MINS / PRR_FANOUT_GEOMETRY / PRR_FANOUT_TERMINAL are read
#    by the backends; see their headers.)
#
# Usage (run in the BACKGROUND from the skill; blocks until every review ends):
#   prr-fanout.sh <PR-url-or-number> [<PR-url-or-number> ...]   (one PR: /prr bg)
#   prr-fanout.sh silent <PR> [<PR> ...]    stealth: each pane runs `/prr silent`
#   prr-fanout.sh test-mode <N> <N> ...     no-Claude plumbing smoke test
#
# Author: Steve Woodruff (@sjwoodr)
# SPDX-License-Identifier: MIT
set -euo pipefail

# The backends use associative arrays (`declare -A`), which are bash 4.0+, but
# macOS still ships bash 3.2 as /bin/bash and `#!/usr/bin/env bash` finds it
# whenever a newer bash sits later on PATH. Resolve an interpreter good enough
# for the backend here and hand it down explicitly, since exec'ing the backend
# by path would just re-resolve its own shebang back to 3.2.
bash4() {
  local b
  if (( BASH_VERSINFO[0] >= 4 )); then echo "$BASH"; return 0; fi
  for b in /opt/homebrew/bin/bash /usr/local/bin/bash /usr/bin/bash; do
    [[ -x "$b" ]] || continue
    if [[ "$("$b" -c 'echo ${BASH_VERSINFO[0]}' 2>/dev/null || echo 0)" -ge 4 ]]; then
      echo "$b"; return 0
    fi
  done
  return 1
}
if ! BASH4="$(bash4)"; then
  # Exit 3 is the same "review sequentially" signal the opt-out and missing-tmux
  # paths use, so a too-old bash degrades instead of dead-ending.
  echo "prr-fanout: needs bash >= 4 for the backends (found $BASH_VERSION); install one (brew install bash) or review sequentially." >&2
  exit 3
fi

# Leading flags, accepted in any order before the PR list:
#   test-mode        no-Claude smoke test; bypasses the enable gate but still
#                    honors the backend selection (tmux when PRR_FANOUT is unset).
#   silent|--silent  stealth, from `/prr silent <PR> <PR>`. Not a backend concern:
#                    it rides to the panes as PRR_FANOUT_SILENT so pane_cmd can
#                    re-add it to each per-PR `/prr` call. Parsed here because the
#                    alternative failure is silent and bad either way: unparsed it
#                    reaches prnum() as a bogus PR ref, and merely dropped it
#                    would announce every review in chat, which is the one thing
#                    a stealth batch exists to prevent.
#   C|C=<model>      the opt-in Source C, from `/prr C <PR> <PR>`; rides to the
#                    panes as PRR_FANOUT_SOURCE_C for the same reason. The
#                    model lands in a quoted pane command, so it must be plain
#                    (letters, digits and . _ : / -). `third` is an old alias; `noC`
#                    skips the Source C a self-review runs by default.
#   full             a full review even of a PR you already reviewed; rides to
#                    the panes as PRR_FANOUT_FULL.
#   auto=<level>     this batch's auto policy (off, merge-only, hybrid, full,
#                    comment; see auto.md); rides to the panes as
#                    PRR_FANOUT_AUTO, since a pane may not inherit this shell's
#                    PRR_AUTO_POLICY.
TEST=0
SILENT=0
SOURCE_C=""
FULL=0
AUTO=""
while :; do
  case "${1:-}" in
    test-mode)       TEST=1;   shift ;;
    silent|--silent) SILENT=1; shift ;;
    C|third)         SOURCE_C="C"; shift ;;
    noC)             SOURCE_C="noC"; shift ;;
    full)            FULL=1; shift ;;
    auto=*|--auto=*)
      [[ "${1#*=}" =~ ^(off|merge-only|hybrid|full|comment)$ ]] \
        || { echo "prr-fanout: bad auto policy in '$1' (off, merge-only, hybrid, full or comment)" >&2; exit 2; }
      AUTO="auto=${1#*=}"; shift ;;
    C=*|third=*)
      [[ "${1#*=}" =~ ^[A-Za-z0-9._:/-]+$ ]] \
        || { echo "prr-fanout: bad Source C model in '$1'" >&2; exit 2; }
      SOURCE_C="C=${1#*=}"; shift ;;
    *) break ;;
  esac
done

# Resolve the backend. Aliases: PRR_FANOUT=true and legacy PRR_TMUX_FANOUT=true
# both mean "tmux"; off/none/false/0 are an explicit opt-out.
backend="${PRR_FANOUT:-}"
case "$backend" in
  true)              backend="tmux" ;;
  off|none|false|0)  backend="__off__" ;;
esac
[[ -z "$backend" && "${PRR_TMUX_FANOUT:-}" == "true" ]] && backend="tmux"

if [[ "$TEST" -eq 1 ]]; then
  # test-mode is an explicit smoke test: ignore the opt-out and default to tmux.
  [[ -n "$backend" && "$backend" != "__off__" ]] || backend="tmux"
elif [[ "$backend" == "__off__" ]]; then
  echo "prr-fanout: PRR_FANOUT=off; fan-out disabled, reviewing sequentially." >&2; exit 3
elif [[ -z "$backend" ]]; then
  # Default-on: nothing set -> use tmux when available, else fall back to sequential.
  if command -v tmux >/dev/null 2>&1; then
    backend="tmux"
  else
    echo "prr-fanout: PRR_FANOUT unset and tmux not on PATH; reviewing sequentially." >&2; exit 3
  fi
fi
case "$backend" in
  tmux|wezterm|terminator) ;;
  *) echo "prr-fanout: PRR_FANOUT must be 'tmux', 'wezterm', 'terminator', or 'off' (got '$backend')." >&2; exit 3 ;;
esac

# The pane command lands inside a quoted shell string, so allow only a slash
# command plus plain words.
if [[ -n "${PRR_FANOUT_COMMAND:-}" && ! "$PRR_FANOUT_COMMAND" =~ ^/[A-Za-z0-9:_-]+(\ [A-Za-z0-9_-]+)*$ ]]; then
  echo "prr-fanout: PRR_FANOUT_COMMAND must be a slash command plus plain words (got '$PRR_FANOUT_COMMAND')." >&2; exit 2
fi

# PRR_AGENT_CLI / PRR_AGENT_ARGS feed the same quoted pane command, so both are
# validated here, next to PRR_FANOUT_COMMAND. A stray quote, `;` or newline
# would run something the user never asked for or break the generated pane
# script; PRR_AGENT_CLI must also be a single bare token so every backend's
# `command -v` guard checks the exact word the pane will run.
if [[ -n "${PRR_AGENT_CLI:-}" && ! "$PRR_AGENT_CLI" =~ ^[A-Za-z0-9._/-]+$ ]]; then
  echo "prr-fanout: PRR_AGENT_CLI must be a single command token (got '$PRR_AGENT_CLI')." >&2; exit 2
fi
if [[ -n "${PRR_AGENT_ARGS:-}" && ! "$PRR_AGENT_ARGS" =~ ^[A-Za-z0-9._,:=/@+-]+(\ [A-Za-z0-9._,:=/@+-]+)*$ ]]; then
  echo "prr-fanout: PRR_AGENT_ARGS must be plain words and flags, no quotes or shell separators (got '$PRR_AGENT_ARGS')." >&2; exit 2
fi
# The fan-out's guarantee is that each pane STOPS at the approval gate and
# waits for a person. An auto-approve or non-interactive flag defeats it (the
# pane either exits unanswered or answers the gate itself), so reject the known
# ones outright rather than trusting the user to remember.
case " ${PRR_AGENT_ARGS:-} " in
  *" -p "*|*" --print "*|*" --auto "*|*" --yes "*|*" -y "*|*" --yolo "*|*" --dangerously-skip-permissions "*|*" run "*)
    echo "prr-fanout: PRR_AGENT_ARGS may not contain a non-interactive or auto-approve flag (offender in '$PRR_AGENT_ARGS'); every pane must stop at the approval gate." >&2; exit 2 ;;
esac

# Hand off to the selected backend. Export the normalized value so the backend's
# own guard sees the canonical name regardless of which alias was used.
export PRR_FANOUT="$backend"
# Stealth travels by env rather than positionally: every backend already routes
# its pane command through the shared pane_cmd, so exporting it here means all
# three stay untouched.
export PRR_FANOUT_SILENT="$SILENT"
export PRR_FANOUT_SOURCE_C="$SOURCE_C"
export PRR_FANOUT_FULL="$FULL"
export PRR_FANOUT_AUTO="$AUTO"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
target="$here/prr-fanout-$backend.sh"
[[ -x "$target" ]] || { echo "prr-fanout: backend script not found: $target" >&2; exit 3; }
if [[ "$TEST" -eq 1 ]]; then
  exec "$BASH4" "$target" test-mode "$@"
else
  exec "$BASH4" "$target" "$@"
fi
