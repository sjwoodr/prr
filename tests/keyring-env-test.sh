#!/usr/bin/env bash
# keyring-env-test.sh -- checks scripts/keyring-env.sh against a stand-in
# secret-tool: it fills unset tokens from the keyring, leaves set ones alone,
# keeps a missing entry unset, and does nothing without secret-tool. Needs no
# real keyring. Run: tests/keyring-env-test.sh
#
# Author: Steve Woodruff (@sjwoodr)
# SPDX-License-Identifier: MIT
set -u

lib="$(cd "$(dirname "$0")/.." && pwd)/scripts/keyring-env.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fails=0
check() {  # name, want, got
  if [[ "$3" == "$2" ]]; then echo "ok   $1"; else echo "FAIL $1: want '$2', got '$3'"; fails=$((fails + 1)); fi
}

# Stand-in: `secret-tool lookup env NAME` prints from-keyring-NAME, except for
# names listed in $MISSING, which exit 1 as a real lookup with no entry does.
mkdir -p "$tmp/bin"
cat > "$tmp/bin/secret-tool" <<'EOF'
#!/usr/bin/env bash
[ "$1" = lookup ] && [ "$2" = env ] || exit 2
case " ${MISSING:-} " in *" $3 "*) exit 1 ;; esac
printf 'from-keyring-%s' "$3"
EOF
chmod +x "$tmp/bin/secret-tool"

# run PATH ENV...: prints SLACK_BOT_TOKEN|JIRA_API_TOKEN after sourcing the lib
# under set -u. bash is called by its own path, since PATH may hold no bash.
# shellcheck disable=SC2016  # the inner script expands in the child shell
run() {
  env -i PATH="$1" HOME="$tmp" "${@:2}" "$BASH" -c 'set -euo pipefail; . "$0"; printf "%s|%s" "${SLACK_BOT_TOKEN:-unset}" "${JIRA_API_TOKEN:-unset}"' "$lib"
}

with_tool="$tmp/bin:/usr/bin:/bin"
check "fills both from the keyring" "from-keyring-SLACK_BOT_TOKEN|from-keyring-JIRA_API_TOKEN" "$(run "$with_tool")"
check "keeps a token already set" "xoxp-set|from-keyring-JIRA_API_TOKEN" "$(run "$with_tool" SLACK_BOT_TOKEN=xoxp-set)"
check "an empty value counts as unset" "from-keyring-SLACK_BOT_TOKEN|from-keyring-JIRA_API_TOKEN" "$(run "$with_tool" SLACK_BOT_TOKEN=)"
check "a missing entry stays unset" "unset|from-keyring-JIRA_API_TOKEN" "$(run "$with_tool" MISSING=SLACK_BOT_TOKEN)"
mkdir -p "$tmp/empty"
check "no secret-tool: nothing changes" "unset|unset" "$(run "$tmp/empty")"
# shellcheck disable=SC2016  # the inner script expands in the child shell
check "leaves no helper variables behind" "unset" \
  "$(env -i PATH="$with_tool" "$BASH" -c 'set -u; . "$0"; printf "%s" "${prr_secret_name:-unset}${prr_secret_value:+set}"' "$lib")"

if [[ $fails -eq 0 ]]; then echo "PASS"; else echo "$fails FAILED"; exit 1; fi
