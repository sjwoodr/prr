# shellcheck shell=bash
# Opt-in Forgejo / Gitea backend for prr, sourced by setup-review.sh,
# post-review.sh and prr-statusline.sh.
#
# PRR_FORGEJO_HOSTS is a comma-separated list of hosts (e.g. "git.example.com")
# whose PRs go through scripts/forge.py instead of gh. With it unset, nothing
# here changes anything: gh() calls the real gh, no URL or remote counts as a
# Forgejo one, and no marker is read.
#
# setup-review.sh records the PR's backend in /tmp/pr-<N>-forge ("<host>
# <owner/repo>"), so post-review.sh, conflict-fix.py and the model following
# SKILL.md use the same backend for that PR.
#
# bash 3.2 compatible (no ${var,,}, no associative arrays).
#
# Author: Steve Woodruff (@sjwoodr)
# SPDX-License-Identifier: MIT
#
# The prr_url_* and prr_marker_repo variables are outputs for the sourcing
# script, which shellcheck cannot see from here.
# shellcheck disable=SC2034

prr_forge_py="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/forge.py"

# Success if $1 is a host listed in PRR_FORGEJO_HOSTS.
prr_forge_listed() {
  [[ -n "${PRR_FORGEJO_HOSTS:-}" && -n "${1:-}" ]] || return 1
  local h list
  h="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  list=",$(printf '%s' "$PRR_FORGEJO_HOSTS" | tr '[:upper:]' '[:lower:]' | tr -d ' '),"
  [[ "$list" == *",$h,"* ]]
}

# A PR URL on a listed host, https://HOST/OWNER/REPO/pulls/N. Sets
# prr_url_host, prr_url_repo and prr_url_number.
prr_forge_parse_url() {
  [[ "${1:-}" =~ ^https://([^/]+)/([^/]+)/([^/]+)/pulls/([0-9]+) ]] || return 1
  prr_forge_listed "${BASH_REMATCH[1]}" || return 1
  prr_url_host="${BASH_REMATCH[1]}"
  prr_url_repo="${BASH_REMATCH[2]}/${BASH_REMATCH[3]}"
  prr_url_number="${BASH_REMATCH[4]}"
}

# The host of the current directory's origin remote, printed if it is listed.
prr_forge_origin_host() {
  [[ -n "${PRR_FORGEJO_HOSTS:-}" ]] || return 1
  local url host
  url="$(git remote get-url origin 2>/dev/null)" || return 1
  if [[ "$url" =~ ^[A-Za-z0-9._-]+@([^:/]+): ]]; then
    host="${BASH_REMATCH[1]}"
  elif [[ "$url" =~ ^[A-Za-z+]+://([^@/]+@)?([^:/]+) ]]; then
    host="${BASH_REMATCH[2]}"
  else
    return 1
  fi
  prr_forge_listed "$host" && printf '%s\n' "$host"
}

# Load the backend setup-review.sh recorded for PR $1, if any. Sets and exports
# PRR_FORGE_HOST, and prr_marker_repo.
prr_forge_load() {
  [[ -n "${PRR_FORGEJO_HOSTS:-}" && -f "/tmp/pr-${1}-forge" ]] || return 1
  local host repo
  read -r host repo < "/tmp/pr-${1}-forge" || true
  prr_forge_listed "$host" || return 1
  export PRR_FORGE_HOST="$host"
  prr_marker_repo="$repo"
}

# Every gh call in a script that sources this file comes through here.
gh() {
  if [[ -n "${PRR_FORGE_HOST:-}" ]]; then
    python3 "$prr_forge_py" "$@"
  else
    command gh "$@"
  fi
}
