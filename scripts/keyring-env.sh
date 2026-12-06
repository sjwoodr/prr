# shellcheck shell=bash
# Optional keyring fallback, sourced by setup-review.sh and post-review.sh.
#
# Fills SLACK_BOT_TOKEN and JIRA_API_TOKEN from the login keyring (libsecret)
# when they are not in the environment, so the tokens need not be exported to
# every shell (and so to every process an agent starts). Store one with:
#
#   printf '%s' "$TOKEN" | secret-tool store --label=SLACK_BOT_TOKEN env SLACK_BOT_TOKEN
#
# Does nothing without secret-tool (macOS), for a variable that is already set,
# or when the keyring has no entry or does not answer within 10 seconds (a
# locked keyring can prompt and wait). The values reach only the sourcing
# script and its children. bash 3.2 compatible.
#
# Author: Steve Woodruff (@sjwoodr)
# SPDX-License-Identifier: MIT

if command -v secret-tool >/dev/null 2>&1; then
  for prr_secret_name in SLACK_BOT_TOKEN JIRA_API_TOKEN; do
    if [ -z "${!prr_secret_name:-}" ]; then
      if command -v timeout >/dev/null 2>&1; then
        prr_secret_value=$(timeout 10 secret-tool lookup env "$prr_secret_name" 2>/dev/null) || prr_secret_value=""
      else
        prr_secret_value=$(secret-tool lookup env "$prr_secret_name" 2>/dev/null) || prr_secret_value=""
      fi
      if [ -n "$prr_secret_value" ]; then export "$prr_secret_name=$prr_secret_value"; fi
    fi
  done
  unset prr_secret_name prr_secret_value
fi
