#!/usr/bin/env bash
# bash32-lint-test.sh -- fails when a single-review script uses a bash 4+
# feature. Stock macOS runs `#!/usr/bin/env bash` as bash 3.2 when /bin comes
# first on PATH, and there `${var^}` killed post-review.sh after a draft PR's
# review had posted, before cleanup. Only the fan-out backends
# (prr-fanout-{tmux,wezterm,terminator}.sh) may use bash 4: prr-fanout.sh runs
# them under a bash 4 binary it finds itself. Comment lines are skipped, so a
# note like forge-env.sh's "no ${var,,}" does not trip it.
#
# A static check, not a run under bash 3.2: it catches the known feature forms,
# not every incompatibility. Run: tests/bash32-lint-test.sh
#
# SPDX-License-Identifier: MIT
set -u

root="$(cd "$(dirname "$0")/.." && pwd)"

# Case changes (${v^} ${v^^} ${v,} ${v,,}), ${v@Q}-style transforms, assoc
# arrays, namerefs, mapfile/readarray, wait -n, negative array indexes, and
# bash 5's EPOCH* variables.
pattern='\$\{[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?(\^|,)|\$\{[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?@[QEPAaUuLK]\}|(declare|local|typeset) +-[a-zA-Z]*[An]|\bmapfile\b|\breadarray\b|\bwait +-n\b|\[-[0-9]+\]\}|\bEPOCH(SECONDS|REALTIME)\b'

files=()
for f in "$root"/scripts/*.sh "$root"/scripts/forge-gh "$root"/tests/*.sh; do
  case "$(basename "$f")" in
    prr-fanout-tmux.sh|prr-fanout-wezterm.sh|prr-fanout-terminator.sh) continue ;;
    bash32-lint-test.sh) continue ;;
  esac
  [[ -f "$f" ]] && files+=("$f")
done

if ((${#files[@]} == 0)); then
  echo "FAIL: no scripts found under $root/scripts"
  exit 1
fi

# grep -n prints file:line:text; drop lines whose text starts with a comment.
hits="$(grep -nE "$pattern" "${files[@]}" | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' || true)"

if [[ -n "$hits" ]]; then
  echo "FAIL: bash 4+ features in scripts that run under bash 3.2:"
  printf '%s\n' "$hits" | sed "s|$root/||"
  exit 1
fi
echo "PASS: no bash 4+ features in ${#files[@]} scripts (fan-out backends excluded)"
