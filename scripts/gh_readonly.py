#!/usr/bin/env python3
"""gh_readonly.py -- refuse any gh command line that could change something.

scripts/forge-gh runs the gh commands SKILL.md gives the agent (CI checks, the
head re-check, a linked issue) for either backend: the real gh for a GitHub PR,
forge.py for a Forgejo/Gitea one. It is in sandbox.excludedCommands, so it runs
outside Claude Code's sandbox with your forge and GitHub logins, and the agent
can hand it any arguments. This check is what keeps that from being a way to
post, approve, merge or read a token: only the read-only shapes below pass.

  pr view|diff|list|checks, issue view, repo view   (never --web)
  api PATH                                          GET only: no -X/--method
                                                    other than GET, no fields
                                                    or --input, Accept headers
                                                    only, no graphql

Prints why and exits 2 for anything else; prints nothing and exits 0 when the
command may run.

Author: Steve Woodruff (@sjwoodr)
SPDX-License-Identifier: MIT
"""
import sys

READ_SUBCOMMANDS = {("pr", "view"), ("pr", "diff"), ("pr", "list"), ("pr", "checks"),
                    ("issue", "view"), ("repo", "view")}
# gh api flags allowed, and whether each takes a value.
API_FLAGS = {"--jq": True, "-q": True, "--paginate": False, "--slurp": False, "--method": True,
             "-X": True, "--header": True, "-H": True, "--hostname": True, "--include": False,
             "-i": False, "--silent": False, "--cache": True, "--template": True, "-t": True}


def split(token):
    """--flag=value -> ("--flag", "value"); anything else -> (token, None)."""
    if token.startswith("--") and "=" in token:
        flag, value = token.split("=", 1)
        return flag, value
    return token, None


def check_api(args):
    paths = []
    i = 0
    while i < len(args):
        flag, value = split(args[i])
        if not flag.startswith("-") or flag == "-":
            paths.append(flag)
            i += 1
            continue
        if flag not in API_FLAGS:
            return f"gh api {flag} is not allowed: only GET requests, with no fields or request body"
        if API_FLAGS[flag] and value is None:
            i += 1
            if i >= len(args):
                return f"gh api {flag} needs a value"
            value = args[i]
        if flag in ("--method", "-X") and value.upper() != "GET":
            return f"gh api {flag} {value} is not allowed: only GET"
        if flag in ("--header", "-H") and not value.lower().replace(" ", "").startswith("accept:"):
            return f"gh api header {value!r} is not allowed: only Accept headers"
        i += 1
    if len(paths) != 1:
        return f"gh api needs exactly one path, got {paths}"
    if paths[0].strip("/").lower() == "graphql":
        return "gh api graphql is not allowed: use the REST path"
    return ""


def check(argv):
    """"" if the gh command line argv is read-only, else why not."""
    if not argv:
        return "no gh command given"
    if argv[0] == "api":
        return check_api(argv[1:])
    if tuple(argv[:2]) not in READ_SUBCOMMANDS:
        return f"gh {' '.join(argv[:2])} is not allowed: forge-gh runs read-only commands only"
    for token in argv[2:]:
        if split(token)[0] in ("--web", "-w"):
            return "--web is not allowed"
    return ""


if __name__ == "__main__":
    why = check(sys.argv[1:])
    if why:
        print(f"forge-gh: {why}", file=sys.stderr)
        sys.exit(2)
