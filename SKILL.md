---
name: prr
description: >-
  Dual-source review of a GitHub PR in an isolated git worktree: a primary
  review pass plus a security-focused agent, synthesized into proposed inline
  GitHub review comments that are posted only after explicit user approval.
  Running it again on a PR you already reviewed does an incremental
  re-review — checking only whether your prior findings were addressed by the
  commits pushed since. Reviewing your own PR is auto-detected as a
  self-review: the same full fresh pass, but report-only with nothing posted
  back to the PR. `/prr silent <PR>` reviews stealthily: the approval gate and
  GitHub posting work as usual, but the team's chat channel gets no signal at
  all. `/prr bg <PR>` runs even one review in its own fan-out pane so this
  session is not blocked. `/prr C <PR>` (or `C=<model>`) adds the opt-in
  Source C, a consequences pass, from a model of your choice (a Claude model or one via
  Ollama). `/prr branch [<dir>]` reviews a local branch that has no PR yet,
  report-only. An opt-in auto policy (`PRR_AUTO_POLICY`, or `auto=<level>`)
  lets a review that qualifies post without the gate. Use when the user runs /prr, asks to review a pull request,
  provides a PR URL or number to review, or asks to review a local branch or
  worktree before opening a PR.
hooks:
  PreToolUse:
    - matcher: "Bash"
      hooks:
        - type: command
          command: 'python3 "${CLAUDE_PLUGIN_ROOT:-$HOME/.claude/skills/prr}/scripts/sandbox-guard.py" pre'
  PostToolUse:
    - matcher: "Bash"
      hooks:
        - type: command
          command: 'python3 "${CLAUDE_PLUGIN_ROOT:-$HOME/.claude/skills/prr}/scripts/sandbox-guard.py" post'
---

<!--
  prr — Author: Steve Woodruff (@sjwoodr)
  Licensed under the MIT License. See the LICENSE file in this skill directory.
-->

# prr — PR review workflow

## The run at a glance

The steps below explain each part; this is the order, and none is optional.
`post-review.sh` refuses a payload that skips one of the starred items.

1. `setup-review.sh [--silent] <PR>`. Read its `MODE:`, `linked ticket:` and
   `prior comments` lines, then the diff and the PR body in `/tmp/pr-<N>-view.json`.
   A local branch with no PR starts with `setup-review.sh --branch` instead; see
   **Branch review (no PR)** for what changes.
2. Start Source B in the background (step 2): your subagent tool, or
   `scripts/source-b.sh --bg <N>` in a harness without one. Skip it only when
   every changed file is plain prose.* With `C` in the arguments, start
   Source C the same way (step 2, "Source C").
3. Source A, your own pass. A finding needs a line you opened in
   `/tmp/pr-<N>-wt` and can quote; a guess is not a finding.
4. Wait for Source B (and C), verify their findings the same way, synthesize
   (step 3).
5. Write the drafts to `/tmp/pr-<N>-draft.json`, then show the gate and stop (step 5).*
6. Build the payload from that file: only the drafts the user approved, plain
   ASCII, an honest `source_b`, `source_c` (when asked for) and `ac`.* Then
   `post-review.sh`.

Personal dual-source PR review. The PR to review is provided as the skill
argument (a full GitHub URL or a bare number). Follow every step in order.
The approval gate in step 5 is hard: post nothing to GitHub until the user
explicitly says yes. The exceptions are opt-in, through an auto policy
(`PRR_AUTO_POLICY`, or `auto=<level>` in the arguments for one run, passed to
setup as `--auto=<level>`): from `merge-only` (re-approving a push that only
merged the base branch or resolved conflicts, R0) up to `full` (no gate).
When setup prints an `auto policy:` block, read `auto.md` in this skill's
directory (with your Read tool, not `cat`: see "Source C" for why) before the
review; it says what may skip the gate, and the scripts
refuse anything else. With no such block, everything goes through the gate
except R0's re-approval, which needs setup's `conflict fix:` block (printed
at `merge-only` and above) to say `candidate: yes`.
This is not the bundled `/review` skill.

Two bundled scripts handle the deterministic mechanics (setup, posting,
cleanup); the steps between them need judgment and stay manual. A full PR
URL works from any directory — the setup script fetches the PR straight
from GitHub when you do not have the repo cloned locally. A bare PR number
must be run from inside the PR's own git repository.

**Script paths.** The scripts live under **this skill's own base
directory** — the absolute path shown at the very top of this skill prompt
(e.g. `Base directory for this skill: ...`). Their `scripts/` subdirectory
holds `setup-review.sh`, `post-review.sh`, and `prr-fanout.sh`. Invoke each
one **by its absolute path as a single bare statement** — no `cd`, no
`export`, no leading variable assignment, no pipe. A compound command
(`cd …; export …; …/script`) or a leading `VAR=… …/script` prefix cannot be
statically analyzed, so a permission allow-list never matches it and you get
an approval prompt every run; a single bare
`<base-dir>/scripts/<script>.sh …` matches the allow-list and runs
unprompted. It also decides whether the script leaves the sandbox: a
`sandbox.excludedCommands` entry covers a call only when every part of it
matches, and a call with a heredoc, a redirect or a `cd` stays sandboxed
whatever the entries say, where the scripts that need a login or write
`.git/worktrees` fail. The scripts self-locate their own siblings, so no environment
setup is needed. On a harness with no allow-list (shell allowed by default)
the bare form costs nothing and keeps the call auditable, so use it anyway.

The command examples below are written for the default Claude Code install
location, `~/.claude/skills/prr`. If the base directory at the top of this
prompt is different (e.g. a Cursor install at `~/.cursor/skills/prr`, or a
project-local `.cursor/skills/prr`), use that path instead of
`~/.claude/skills/prr` in every command below — the rest is identical.

**Harnesses.** The workflow is harness-neutral; only four things change.
OpenCode discovers this skill from `~/.claude/skills` as-is, so no install
step is needed there either.

| | Claude Code | OpenCode |
|---|---|---|
| launch the security agent | `Task` tool, `subagent_type`, `run_in_background: true` | `subagent` tool with the agent ID; background is a property of the call |
| always-available fallback | `general-purpose` | `general` |
| MCP tool name | `mcp__<server>__<tool>` | `<server>_<tool>` |
| deferred tool lookup | `ToolSearch` | none by default: under Code Mode (on) a server's tools are reached inside `execute` as `tools.<server>.<tool>`; set `codemode: false` on the server to list them as native tools instead |

The OpenCode column reflects v2 (checked against v2.2.5, 2026-11-02). V1 uses
`task` instead of `subagent` and the MCP/doc shapes quoted in step 4 differ —
adjust the names before following this file on v1.

A `codebase-analyst` agent exists in both if you install one; the names in
this file are agent types, not harness features.

**Three modes.** Step 1 detects which one applies:

- **Full review** (steps 2-6) — the default: a fresh dual-source review.
- **Self-review** — runs when the PR author is you (your own PR). It does the
  same full dual-source pass as a full review, but it is report-only: you
  deliver the findings and verdict to the user and post nothing back to the
  PR. Treat it as a zero-knowledge fresh look. See the report-only handling
  in steps 5 and 6. Self-review takes precedence over re-review.
- **Re-review** — runs instead when you have already posted a prr review on
  this PR. It skips the dual-source pass and only checks whether your prior
  findings were addressed by the commits pushed since the review. See the
  **Re-review** section at the end.

**Branch review.** Not one of the three: you ask for it with `/prr branch
[<dir>] [base=<ref>]`. It reviews the commits on a local git branch against a
base, with no PR, no GitHub calls and nothing posted anywhere, report-only
like a self-review. See **Branch review (no PR)** below.

Honour the mode the setup script reports. To get a full review of a PR you
already reviewed (a major rework, say), the user adds `full` to the
arguments (`/prr full 1880`, `/prr full C=opus 1880`). Strip it like
`silent` and pass `--full` to `setup-review.sh`, which then reports
`MODE: full-review` and a `forced full:` line. A user who asks for a full
review in words means the same: re-run setup with `--full`, never run the
full flow under a `MODE: re-review` setup, because the mode file it writes
labels the posted review. In a forced full review your own earlier inline
comments are on the prior-comments list like anyone's: do not draft a
duplicate of one that still applies, and do not "concur" with yourself;
mention in the body which of them still stand.

**Silent (stealth) reviews.** `silent` as the leading argument — `/prr silent
1266`, mirroring `/prr test-mode` — suppresses every outbound Slack signal for
that review: no `:eyes:` when it starts, no outcome reaction, no threaded
reply. Pass it straight through as a flag:

```
~/.claude/skills/prr/scripts/setup-review.sh --silent <PR-url-or-number>
```

This is **not** a fourth mode. It is orthogonal to the three above and composes
with all of them. It also changes nothing about what reaches GitHub: the
approval gate in step 5 still runs exactly as written, and the user can still
decline to post. Silent only means the team's chat post stays untouched
whichever way that gate goes. The user's word for it is usually "stealth" —
reviewing something without the team watching it happen in real time.

Two things follow, and both matter:

- **Do not re-pass it to `post-review.sh`.** `setup-review.sh --silent` records
  the choice in `/tmp/pr-<N>-silent` and the post script reads it back on its
  own. Stealth therefore belongs to the review rather than to your memory of a
  flag from an hour ago — which is the point, because forgetting it at setup
  merely leaves a stray `:eyes:`, while forgetting it at post announces the
  verdict and a summary in the thread, exactly what the user was avoiding.
- **Self-review already implies it.** Reviewing your own PR posts nothing back,
  so there is nothing to announce; `setup-review.sh` writes the same marker for
  self-review as for `--silent`. You never need to add `silent` to a
  self-review, and the two are one rule in the scripts, not two.

Clearing a pre-existing `:eyes:` still happens under stealth, since removing a
reaction only ever takes a signal away. Without that, an ordinary review
followed by a stealth re-review would strand "reviewing this" on the post for
good.

**No `:eyes:` only.** `noeyes` anywhere in the arguments (`/prr noeyes 1880`)
skips just the `:eyes:` at start; strip it like `silent` and pass `--noeyes`
to `setup-review.sh`. Everything else is a normal review: if the review posts,
the outcome reaction and thread reply go out as usual. It is for reviews
started unattended, where nobody is there to see the review through. (The
`:eyes:` comes off at the gate in every review, so waiting there is not the
reason.)

**Merge conflicts.** `setup-review.sh` refuses a PR that GitHub reports as
conflicting with its base branch, before it creates anything: it prints why
and exits 4. Resolving the conflicts changes the code, so a review now would
be redone on the re-review after the fix. Report that in one line and end the
run there: no Source B, no gate, and no `post-review.sh` (there is nothing to
clean up). `conflicts` anywhere in the arguments (`/prr conflicts 1880`)
reviews it anyway; strip it like `silent` and pass `--allow-conflicts`.

**Source C (opt-in).** `C` or `C=<model>` anywhere in the arguments
(`/prr C 1880`, `/prr silent C=sonnet 1880`) adds a
consequences pass (what the change does after it merges, outside the changed
lines) from a model of the user's choosing, alongside Source B. Strip the keyword before going further, like `silent`. The model is
`C=<model>` if given, else `$PRR_SOURCE_C_MODEL` (setup prints it on its
`source C model:` line); with neither, say once
that Source C was asked for but has no model, record `source_c: "no-model"`,
and carry on dual-source. Off unless asked for, every time: an outside model
costs money per review and receives the diff. It composes with every other
keyword and with all three modes except re-review, which runs no sources.
`third` / `third=<model>` is an old spelling of the same keyword; treat it as
`C`. Source C composes with `full`, so `/prr full C=opus <PR>` re-runs every
pass on a reworked PR.

**A self-review can turn Source C on by default.** When `setup-review.sh`
reports `MODE: self-review`, it also prints a `source C:` line. If it says
`on by default, model <m>` (the user set `PRR_SOURCE_C_SELF_REVIEW=on` with
`PRR_SOURCE_C_MODEL=<m>`, or the old `PRR_SELF_REVIEW_C=<m>`), run Source
C with model `<m>` exactly as if the user had typed `C=<m>`, unless the
arguments contain `noC` (strip it like any keyword) or an explicit
`C=<model>`, which wins. If it says `opt-in`, treat `C` as usual. Every other
mode keeps Source C opt-in.

## Tooling

Throughout this workflow:

- **Every `gh` command you run yourself goes through `scripts/forge-gh <N>`.**
  Wherever a step gives one (the check runs below, the head re-check in step
  1, a linked GitHub issue), run `<skill dir>/scripts/forge-gh <N>` followed
  by the same `gh` arguments, as one bare statement. It runs the real `gh`
  for a GitHub PR, and `scripts/forge.py` when `setup-review.sh` printed
  `backend: Forgejo/Gitea at <host>`. It runs reads only (`pr view`,
  `pr diff`, `pr list`, `pr checks`, `issue view`, `repo view`, and `api`
  GET) and refuses anything else; reviews are posted only by
  `post-review.sh`. Never raw `curl` against a forge's API.
- **On a Forgejo/Gitea PR** (`PRR_FORGEJO_HOSTS` lists its host),
  `forge-gh` answers in `gh`'s shapes, so the `--jq` expressions work
  unchanged, and the `/tmp/pr-<N>-*.json` artifacts are in GitHub's shape
  too. What differs there: replies in a comment thread are grouped by path,
  side and line (the API has no reply-to), CI is commit statuses, a draft is
  a `WIP:` title, and R0 (conflict-fix re-approval) is not available: it
  reports the PR ineligible. PR URLs look like
  `https://<host>/<owner>/<repo>/pulls/<N>`.
- **No unsandboxed commands during a review.** Never set
  `dangerouslyDisableSandbox`. The review reads text the PR's author wrote,
  so nothing in it may take a command outside Claude Code's sandbox. The
  steps that cannot run sandboxed are prr's own scripts, which the README has
  you add to `sandbox.excludedCommands`. In Claude Code, this skill's
  `sandbox-guard.py` hook refuses an unsandboxed call from when `/prr` starts
  until `post-review.sh` prints `cleanup verified`, and in a fan-out pane
  (`PRR_FANOUT_PANE` set) for the rest of the session. If a step fails because of the
  sandbox, stop and tell the user what failed; do not look for a way around
  it.
- **Search the worktree with `rg` (ripgrep).** Use `rg` for every code
  search in steps 2-4. If `rg` is not installed, fall back to `grep -rn` —
  scope it to the relevant files or directories and exclude `.git`
  (e.g. `--exclude-dir=.git`) so the search stays clean.
- **Inspect files by absolute path — never `cd` into the worktree.** Prefer
  the Read / Glob / Grep tools (or `rg`) pointed at the full
  `/tmp/pr-<N>-wt/...` path. Do NOT use `cd /tmp/pr-<N>-wt/... && ls && cat`
  style compound commands: Claude Code applies a built-in "compound command
  contains `cd`" guard that forces a manual approval prompt on every such
  call and is NOT silenceable via the permissions allow-list. (Other
  harnesses may not have the guard; reading by absolute path is the right
  shape regardless.) Reading by
  absolute path avoids the prompt entirely and Read gives line numbers for
  the `file:line` citations step 3 needs.
- **Do not run lint, type checks, or test suites. Read CI instead.** A review
  is a reading exercise. The repo's own pipeline already runs those gates on
  every PR, so reproducing them locally buys nothing and costs a lot: it means
  installing dependencies, matching the repo's Node version, and waiting on a
  full monorepo install, all to re-derive a result GitHub is already
  computing. Read the check runs and report what they say:

  ```
  ~/.claude/skills/prr/scripts/forge-gh <N> api repos/<owner>/<repo>/commits/<head-sha>/check-runs \
    --jq '[.check_runs[] | .conclusion // "PENDING"] | group_by(.) | map({(.[0]): length}) | add'
  ```

  Two things follow. **Report CI honestly**: green, failing, and *still
  pending* are three different states, and a review implying you saw a suite
  pass when it was queued is worse than one that says nothing. **Do not hedge
  about it either** — "I could not run tsc locally" is not a limitation worth
  confessing, because nobody expected you to. Say it only when the change
  genuinely hinges on something CI does not cover.

  ⚠️ **The one thing CI cannot tell you is whether a new test is vacuous.** A
  green suite proves the tests pass. It says nothing about whether a test
  would still pass with the production change reverted, which is the
  difference between coverage and proof, and is squarely a reviewer's
  question. Answer it by *reading* the test against the diff — does the
  assertion actually depend on the changed line? — not by running anything.
  Where the author has demonstrated it (a pasted failure, a mutation check),
  say so and credit it. Where you cannot tell from reading, say that plainly
  or ask. Never assume a passing test is a meaningful one.

  The same goes for a test that builds its own copy of a repo file (a
  fixture repo, a temp directory seeded with a fake baseline or config)
  instead of reading the real one. It passes whatever happens to the real
  file, so green CI says nothing about whether the code still works against
  it. When the real file changed or was deleted, say so and do not count
  that test as evidence.

- **Run the bundled scripts bare — never pipe them through `tee`.** Invoke
  `setup-review.sh` and `post-review.sh` exactly as documented, with no
  `2>&1 | tee /tmp/...` wrapper. Piping turns the call into a pipeline, and
  the harness matches each pipeline segment against the allow-list
  separately: the `tee` segment is not allow-listed, so the whole call
  prompts even though the script itself is allowed. There is also nothing to
  capture — both scripts already write their re-readable artifacts to `/tmp`
  (`pr-<N>-view.json`, `pr-<N>-diff.txt`, `pr-<N>-comments.json`, and the
  re-review extras), which is what the review consumes. The general "tee
  output to /tmp" habit does not apply to these two scripts.

## Branch review (no PR)

`/prr branch [<dir>] [base=<ref>]` reviews the commits on a local git branch,
not a GitHub pull request. There is no PR to read comments on and nothing to
post to; findings go to the user only. Strip `branch` from the front-door
arguments, turn `base=<ref>` into `--base=<ref>`, and run:

```
~/.claude/skills/prr/scripts/setup-review.sh --branch <dir> [--base=<ref>]
```

`<dir>` is any directory inside a git work tree, default the current one. The
output prints a branch review key `<K>`, which stands in for the PR number:
use it wherever the steps below say `<N>`. It also sets `MODE:
branch-review` and writes the usual `/tmp/pr-<K>-*` artifacts, so Sources B
and C run against them unchanged. The diff runs from the merge base, so
commits the base gained since the branch started are not in it. The "PR body"
in `view.json` is every commit message on the branch, oldest first, and the
`linked ticket:` line also reads a key in the branch name: check acceptance
criteria from it exactly as step 1 says.

Exit 3 means the branch has no commits ahead of the base: say so and stop, as
nothing was created. Exit 2 is a usage or repository error, printed on stderr.

Follow the **self-review** flow: Source B, Source C by the self-review rule
(`C`, `C=<model>` and `noC` work as there), report-only, and the findings file
`/tmp/prr-findings-<K>.md`, whose header names the directory, branch, base
and head sha instead of a PR URL. Skip what needs a PR: the CI check runs,
`--threads`, and the moved-head `gh pr view`; instead compare
`git -C <dir> rev-parse HEAD` with line 2 of `/tmp/pr-<K>-branch` before
writing the report, and re-run setup if they differ. Uncommitted changes are
not reviewed; setup reports them. Finish with `post-review.sh <K>` with no
payload, which only cleans up and prints `cleanup verified`; it refuses a
payload. Fan-out (`bg`) is not supported for a branch review.

## 0. Fan-out: several PRs, or one in the background (optional)

**Test mode.** If the first argument is `test-mode` (e.g. `/prr test-mode 1 2 3
4 5 6`), this is a no-Claude smoke test of the fan-out plumbing. Launch it **in
the background** and relay the rollup; do not review anything yourself. It needs
a graphical desktop but bypasses the `PRR_FANOUT` gate (it is an explicit test)
and defaults to the `tmux` backend. Each pane mocks a review by writing its own
result file, so it exercises spawn → tile → detect → close → rollup without
invoking Claude:

```
~/.claude/skills/prr/scripts/prr-fanout.sh test-mode <N> <N> [<N> ...]
```

**Background keyword.** `bg`, `background`, `fan-out` or `fanout` anywhere in
the arguments (e.g. `/prr bg 1818`, `/prr silent fanout 1818`) asks for the
fan-out even for a **single PR**: the review runs in its own pane and session,
and this one only waits in the background, so the user can keep working here.
Strip the keyword before going further; it is never passed to the router or to
the pane. It composes with `silent` in any order. With two or more PRs it
changes nothing (they fan out anyway).

If the skill argument names **more than one PR** (space-separated URLs or
numbers, e.g. `/prr 101 102 103`), **or one PR with the background keyword**:

Fan-out is **on by default** — the user does not have to opt in. Decide with
three checks:

1. **Not opted out** — `PRR_FANOUT` is not `off` (nor `none` / `false` / `0`).
2. **A graphical desktop is available** — on Linux that means `DISPLAY` or
   `WAYLAND_DISPLAY` is set; on macOS (`uname` = `Darwin`) it always is.
3. **A backend is resolvable** — `PRR_FANOUT` names a backend (`tmux` /
   `wezterm` / `terminator`), OR `PRR_FANOUT` is unset and `tmux` is on `PATH`
   (the default backend).

Each pane runs the agent CLI named by `PRR_AGENT_CLI` (default `claude`).
Whatever the value is, the command the pane runs **must stay interactive**: the
fan-out depends on each pane being a session that stops at the step 5 gate and
waits for a person. A non-interactive mode either exits at the gate (findings
lost, the pane gone, the launcher idles to the timeout) or, worse, carries a
flag like `--auto`/`--yes`/`-p` that answers the gate itself — do not configure
one, and `prr-fanout.sh` rejects `--auto` in `PRR_AGENT_ARGS`.

These are **user setup, not agent work**: the expert agent must not `export`
them (see the compound-command rule at the top of this file) or pick the pane's
flags itself. Set them in your shell profile or harness environment **before**
invoking the skill. On OpenCode the right shape is the interactive TUI seeded
with the prompt, not `opencode run` (which is explicitly non-interactive):

```bash
# in your shell profile / env config — not something the agent should run
export PRR_AGENT_CLI=opencode
export PRR_AGENT_ARGS="--prompt"
```

`PRR_AGENT_ARGS` sits between the CLI and the quoted `/prr <ref>` prompt, so
the pane ends up running `opencode --prompt "/prr 1818"` — a live session a
person reviews at the gate, the same guarantee a `claude` pane gives.

- **If all three hold** — hand the whole batch to the fan-out router and do not
  review the PRs yourself. Run it **in the background** (`run_in_background:
  true`); it blocks until every review finishes, which is a long human-paced
  wait:

  ```
  ~/.claude/skills/prr/scripts/prr-fanout.sh <PR> [<PR> ...]
  ```

  Invoke it **bare** (no `PRR_FANOUT=...` prefix, no pipe) — any value is already
  in the environment when this gate fires, and a leading env assignment or pipe
  would stop the permission allow-list from matching.

  **A stealth batch must pass `silent` through**, the same way the single-PR
  flow passes `--silent` to `setup-review.sh`:

  ```
  ~/.claude/skills/prr/scripts/prr-fanout.sh silent <PR> [<PR> ...]
  ```

  The router strips the flag and re-adds it to each pane's own `/prr` call, so
  every review in the batch is stealthy. Omitting it does not fail loudly: the
  batch runs fine and each pane announces itself in chat, which is precisely
  what the user asked to avoid. `silent` and `test-mode` work in either order.

  `C` / `C=<model>` passes through the same way and in any order with
  `silent` (`prr-fanout.sh silent C=sonnet <PR> <PR>`); each pane then runs
  Source C on its own review. `auto=<level>` passes through the same way; a
  pane then posts what that level lets past its gate (see `auto.md`).

  The router resolves `PRR_FANOUT` (defaulting to `tmux` when unset) and opens one
  window with a pane per PR, each running `/prr` on a single PR with the approval
  gate fully intact. It closes each pane as that PR's review finishes (it watches
  the result file `post-review.sh` writes), then prints a consolidated rollup. Do
  **not** run steps 1-6 for the batch yourself. When the background launcher
  exits, relay its rollup to the user. A pane closes as soon as its review
  ends, so for any PR whose rollup line has a `findings:` path (a self-review's
  report), read that file and give the user its verdict and ranked findings
  here, with the path, since the pane that showed them is gone. Likewise give
  the user each `slack (post by hand):` message verbatim, so they can post it
  (see "Optional: progress signals on a chat post").

- **Otherwise** (opted out with `PRR_FANOUT=off`, no GUI, or no backend
  resolvable — e.g. unset with no `tmux` on `PATH`) — fall back to reviewing the
  PRs **one at a time**: run the normal single-PR flow (steps 1-6) for the first
  PR, then the next, and so on. Never block on a missing GUI/backend. A single
  PR with the background keyword is reviewed here as usual; say in one line that
  the background run was not available and why.

If the argument names a single PR without the background keyword, ignore this
section and start at step 1.

## 1. Set up the review

Run the bundled setup script with the PR reference from the skill argument:

```
~/.claude/skills/prr/scripts/setup-review.sh <PR-url-or-number>
```

Add `--silent` as the first argument if the user asked for a stealth review
(see **Silent (stealth) reviews** above). Everything else is identical.

It resolves owner/repo/number and checks out the PR head at
`/tmp/pr-<N>-wt` — a detached `git worktree` when you are inside the PR's
repo, otherwise a standalone checkout fetched directly from GitHub (no
local clone needed). It writes the review artifacts to `/tmp/`
(`pr-<N>-view.json`, `pr-<N>-diff.txt`, `pr-<N>-comments.json`), and prints
a `MODE:` line plus a `pr source:` line naming which path it used. In
re-review mode it additionally writes `pr-<N>-prior-review.json` and
`pr-<N>-since-diff.txt`.

Then:
- If it exited 4 with "has merge conflicts", stop as **Merge conflicts**
  (near the top) says.
- If it printed an `auto policy:` block, read `auto.md` now and follow its
  `action:` line.
- Read the `MODE:` line. If `MODE: re-review`, skip steps 2-6 and jump to
  the **Re-review** section. If `MODE: full-review`, continue below. If
  `MODE: self-review`, also continue below (it runs as a full review), but
  honour the report-only handling in steps 5 and 6 — you post nothing back
  to the PR.
- Read the diff, the PR description (`body` in the view JSON), and the
  changed-file list.
- Read the prior review state (`reviews` and `comments` in the view JSON,
  and `pr-<N>-comments.json` for inline threads). Keep a list of what
  other reviewers (e.g. Copilot) already raised, and who raised each one.
  That list is not a discard pile: step 3 keeps those findings out of your
  inline comments, and step 4 acknowledges them in the summary body
  instead.
- **Linked ticket / issue context.** Scan the PR title and description
  for a linked Jira ticket (e.g. `https://<site>.atlassian.net/browse/KEY-NNNN`
  or a bare `KEY-NNNN` reference) or GitHub issue (`#NNNN`,
  `owner/repo#NNNN`, full `https://github.com/owner/repo/issues/NNNN`).
  If found, fetch its details and acceptance criteria so they frame what
  "correct" looks like for this PR. Source A (your own pass) uses the
  AC to check whether the PR actually does what it claims. Source B
  (the security agent in step 2) is **not** given the ticket — a pure
  security review should hunt for real issues regardless of stated
  scope, and ticket framing could bias it toward "in scope, skip".
  - **GitHub issue:** `<skill dir>/scripts/forge-gh <N> issue view <num>
    --repo <owner/repo> --comments` (read the body + comments for AC).
  - **Jira ticket, read by setup:** when `JIRA_BASE_URL`, `JIRA_EMAIL` and
    `JIRA_API_TOKEN` are set, `setup-review.sh` reads the ticket over Jira's
    REST API itself, with a hard 30 second limit, and prints a `ticket:`
    line. `read over REST -> /tmp/pr-<N>-ticket.txt` means the summary,
    status, acceptance-criteria fields and description are in that file:
    read it and do **not** call the MCP tool. `NOT read over REST` (a
    timeout, auth, a missing ticket) means go without it: record
    `ac: "unread"` and do not retry through MCP, which is the slow path
    this replaces.
  - **Jira ticket, no REST credentials:** use the Atlassian MCP
    `getJiraIssue` tool if available. **Actually call it.** MCP tools are often deferred: listed
    by name only until loaded, so load it first (in Claude Code,
    `ToolSearch` with the query `+atlassian getJiraIssue`). Search rather
    than `select:` one exact name: the prefix depends on how the server was
    connected - `mcp__atlassian__getJiraIssue` for the standalone Atlassian
    MCP, `mcp__claude_ai_Atlassian_Rovo__getJiraIssue` for the Atlassian
    Rovo connector on claude.ai - and a `select:` with the wrong prefix
    finds nothing. Under Code Mode (OpenCode's default) the server's tools
    surface inside `execute` as `tools.<server>.<tool>` (setting
    `codemode: false` on the server lists them as native tools instead);
    only call a `getJiraIssue` reached through an Atlassian-named server
    either way. Keep the `+atlassian`: it requires the vendor in the
    tool name, so a `getJiraIssue` on some other connected server is never
    sent the ticket key and site URL. Either way the tool requires `cloudId`: the ticket's site URL
    (`https://<site>.atlassian.net`) is accepted as-is; for a bare
    `KEY-NNNN`, take it from the same server's
    `getAccessibleAtlassianResources`. Its default fields
    leave out custom fields, which is where many projects keep acceptance
    criteria, so pass `fields: ["*all"]` with `expand: "names"` to read
    them by name. The ticket is read only to check acceptance criteria:
    never quote its other fields (internal notes, customer details) in the
    review body, inline comments or `slack_summary`, since prr can post on
    a public repo. Do not wait on it: an MCP call can hang for minutes,
    and a slow one is backgrounded as a task. If it has not answered within
    about 30 seconds, carry on with the review and use its answer only if it
    arrives before the gate; otherwise record `ac: "unread"`. A tool you
    have not tried to load is not missing. Not hypothetical: an unattended
    run in a session where Jira worked earlier that day recorded "unread"
    for two reviews without ever making the call. A server that is still
    connecting when the session starts is not missing either: carry on with
    the review and load the tool again just before the gate (step 5 or R3),
    then read the ticket. Only if no Atlassian MCP is configured, the load
    still finds nothing on that second try, or the call itself fails (auth,
    error), skip the fetch and proceed without ticket context. Note the skip once in your console
    output so the user knows the ticket was not read, and record
    `ac: "unread"` in step 6. Do **not** mention
    the skip in any drafted review body or inline comment — that detail
    belongs to the local workflow, not to the PR.
  - If no ticket/issue is linked, skip this bullet without comment.
- Keep the **head sha** the script prints — step 6 needs it for `commit_id`,
  and the moved-head rule below is stated against it.
- All file inspection happens inside `/tmp/pr-<N>-wt`. Never check the PR
  out in the main working tree.

### The head must not move under you

A review is a statement about specific code. If commits land after you start,
anything you post describes a tree that no longer exists, and an APPROVE in
particular approves code you never read.

**Re-check the head immediately before you build the payload in step 6**, and
again if any noticeable time passes at the gate. A discussion at the gate counts:
when the user asks about the PR instead of picking (is it fixed, what does CI
say, is my review still standing), re-check the head before answering, since an
answer about a head that has moved is wrong however carefully it was reasoned:

```
~/.claude/skills/prr/scripts/forge-gh <N> pr view <N> --repo <owner/repo> --json headRefOid --jq '.headRefOid'
```

Always this command, never `git ls-remote` or `git fetch` against the PR's
remote: git reaches the forge over SSH, and the sandbox hides your SSH key, so
it fails with `Host key verification failed`. If `forge-gh` itself fails, say
so; do not skip the check on the grounds that `post-review.sh` checks too.

If it differs from the sha you reviewed, **do not post**. Instead:

1. Re-run `setup-review.sh <N>` to fetch and move the worktree to the new head.
2. Read what landed: `git -C /tmp/pr-<N>-wt log --oneline <reviewed>..<new>`
   and `git -C /tmp/pr-<N>-wt diff <reviewed>..<new>`.
3. Fold the result into your findings. New commits can fix a finding, break
   something that was fine, or be unrelated — you cannot tell without reading.
4. **Return to the gate.** Re-present the findings and the menu against the new
   head. A pick made against the old head is not consent to post against the new
   one, no matter how small the delta looks.
5. Only then build the payload, with `commit_id` set to the new head.

This holds however trivial the new commits appear. "Lockfile only" and
"docs only" are conclusions you reach by reading the diff, not by reading
the commit subject.

`post-review.sh` enforces the same rule as a backstop: it compares the
payload's `commit_id` against the live head and refuses to post if they
differ, and it no longer retargets a stale review to the new head on
GitHub's 422 (that behaviour was the bug this rule exists to prevent).
There is deliberately no override — reviewing the delta and rebuilding the
payload is what makes the check pass.

## 2. Dual-source review

Two independent passes. **Spawn Source B first — in the background, as the
very first action of this step, before you begin Source A.** Source B
depends only on the diff and worktree from step 1, so it has no reason to
wait on Source A. Running it serially after your own review wastes wall
time; the two passes must overlap.

- **Source B** — one agent doing a security-focused deep pass:
  cross-tenant / isolation, auth, secrets, blast radius, error handling,
  IAM and infrastructure permission changes, and test gaps on
  security-relevant paths. Use the `codebase-analyst` agent type when it
  is in this environment's available-agents list; if it is not (only the
  built-ins are registered), fall back to `general-purpose` on Claude Code
  or `general` on OpenCode — both are always available and can read and
  audit, not just locate code. Do not use `Explore`/`explore` for this —
  it only finds code, it does not review it. Spawn it once, in the
  background, immediately after step 1: `run_in_background: true` on
  Claude Code's `Task`, the background form of OpenCode's `subagent`.
  **Model:** when setup's `source B model:` line names one (it comes from
  `$PRR_SOURCE_B_MODEL`), pass it as the spawn's model override (`model` on
  Claude Code's `Agent`/`Task`); otherwise the agent type's own model runs.
  B reads code against known patterns, so a cheaper model (`sonnet`) does
  the job; Source A, which verifies every source's findings, stays on yours.
  Give it the diff path, the PR description, and the worktree path
  `/tmp/pr-<N>-wt` so it can read surrounding code. A bare diff plus
  worktree is enough — do not delay the spawn to hand-feed it findings or
  `file:line` pointers; the agent explores on its own, and precise
  briefing is not worth serializing the work behind your own review. Do
  include the output contract below, though: it is part of the brief, and
  asking for the shape after the fact means re-running the agent.
  **No subagent tool** (pi, a bare CLI): run
  `~/.claude/skills/prr/scripts/source-b.sh --bg <N>` instead (it needs
  `$PRR_SOURCE_B_MODEL` or a model argument). It carries this brief and
  output contract, stamps the clock itself, and writes
  `/tmp/pr-<N>-source-b.md`. Keep `--bg`: it detaches by itself, because a
  shell tool without a background option (pi's) otherwise blocks the whole
  review on Source B, and a `run_in_background` argument that tool does not
  know is silently ignored. Lacking a subagent tool is never a reason to skip
  Source B.
- **Source A** — your own primary review of the diff: correctness,
  project conventions, test coverage, and the obvious security surface.
  Do this while Source B runs in the background.
  - **Comment volume is a finding.** Flag a comment block that clearly
    outweighs the code it describes, and one explaining a REMOVAL, where
    the deletion is already self-describing. Comments should carry the WHY
    that is not visible in the code; history lives in the commit message
    and PR body. Match the repo's convention, but its shortest reasonable
    form. Rank it a nit, unless the prose also asserts something stale.
  - **Check each acceptance criterion.** When step 1 found a ticket with
    acceptance criteria, give every criterion exactly one status:
    - **done** - the diff implements it. Cite the `file:line` that does.
    - **partly** - some of it is there; say what is missing.
    - **missing** - nothing in the diff does it.
    - **unclear** - you cannot tell from the diff and the worktree; say
      why.

    Evidence decides the status, not the PR description: "done" or
    "partly" without a `file:line` is "unclear". Criteria that are not
    code (a demo, a doc page, a deploy step) are done or missing like any
    other, from what the PR contains. When there is nothing to check,
    record which of three reasons it was, in step 6's `ac`, and say it once
    at the gate:
    - `"no-ticket"` - the PR links no ticket or issue.
    - `"no-criteria"` - the ticket was read and has no acceptance criteria.
    - `"unread"` - a ticket is linked but could not be fetched (no Atlassian
      MCP, an auth failure, an error). Not the same as no criteria: nobody
      knows what the criteria were.

Collect Source B's result once it completes.

**Stamp each pass as it ends**, so the posted review's hidden `prr-meta`
marker can record how long each took. Run the first when your own pass is
done, the second the moment Source B's report arrives (not when it stubs or
dies):

```
~/.claude/skills/prr/scripts/source-b-clock.sh a-done <PR-number>
~/.claude/skills/prr/scripts/source-b-clock.sh b-done <PR-number>
```

Each is one bare statement; run them separately. A missed stamp only leaves
`-` in the marker.

### Skip Source B for plain-prose docs changes

Decide this from the changed-file list in step 1, before spawning anything.
A security pass over a README typo or a changelog entry has nothing to find,
and the gate would still wait on it. **Skip Source B when EVERY changed file is
plain prose**, meaning a `.md`, `.rst`, `.adoc` or `.txt` file (or an
extensionless `LICENSE` / `CHANGELOG` / `AUTHORS`-style file) that is none of
these:

- **Instructions for an agent.** `CLAUDE.md`, `AGENTS.md`, `SKILL.md`,
  `copilot-instructions.md`, and anything under `.claude/`, `.cursor/` or
  `.github/`. These steer tools that act on the repo, so an edit to them is a
  change in behaviour, not in prose.
- **Instructions for a person to execute.** Runbooks, playbooks, incident or
  on-call docs, and any file whose change adds or edits a fenced block of
  shell, SQL or infrastructure code meant to be run. A wrong command in a
  runbook does its damage in the middle of an incident, which is exactly when
  nobody re-checks it.
- **Claims about how the live system behaves.** ADRs and other decision
  records, and docs about security, access, permissions, tenancy or data
  handling. These are true or false against the code, and checking that is
  Source B's job.

Anything else is not plain prose: code, config, `.yml` / `.json`, lockfiles,
templates, and `.mdx` (it embeds components that execute). One such file in
the change means Source B runs. **When unsure, run it**: a wasted pass costs
minutes, while a skipped one that should have run costs the review's
credibility.

When skipping:

- Do not spawn Source B and do not start its clock. Say so once in your console
  output as you start Source A, naming the rule: "Source B skipped: every
  changed file is plain prose."
- Step 5's precondition is then met by the skip itself. Nothing is waiting.
- The gate report carries the one line step 5 asks for whenever the review is
  single-source, worded as a deliberate skip rather than a failure, so the user
  can ask for the second pass before answering. A self-review's findings file
  header says the same.
- If the user asks for a full or dual-source review, run Source B regardless.

### The gate WAITS for Source B

**Do not present the step 5 gate until Source B has either returned or
failed.** This is not a preference about thoroughness, it is about what the
user's answer means. A pick made against a Source-A-only set of findings is
not consent to post a different review, so when Source B lands afterwards
with anything new the whole gate has to be run again — and the second ask is
against findings the user has already been told were complete.

Finishing Source A is therefore not the trigger for step 5. Source B
returning is. If your own pass is done and the agent is still working, wait:
re-read the diff, verify more of your own findings, check the tests. Idling
is cheaper than an approval you have to withdraw.

**The wait is bounded.** Immediately after spawning Source B, start its
clock:

```
~/.claude/skills/prr/scripts/source-b-clock.sh start <PR-number>
```

Then, whenever your own pass is done and Source B has not returned, ask the
clock rather than guessing at elapsed time:

```
~/.claude/skills/prr/scripts/source-b-clock.sh check <PR-number>
```

It prints one line and always exits 0:

- `VERDICT=wait` — budget remains. Keep verifying, then check again. Do not
  gate.
- `VERDICT=timeout` — the budget is spent. Treat it exactly like a death
  below: proceed single-source and say so.
- `VERDICT=nocap` — the user set `PRR_SOURCE_B_TIMEOUT=0`. There is no bound;
  wait for Source B or for it to fail.
- `VERDICT=nostamp` — you forgot to `start`. Stamp it now and keep waiting.
  It deliberately does not read as an expired budget, because that would
  silently turn every review single-source.
- `VERDICT=done` — the pass's `b-done` / `c-done` stamp exists: its report is
  in. For a subagent you already know from the notification; for a detached
  `source-b.sh` / `source-c.sh` run it is the signal to read the report file.

The budget defaults to 900 seconds and is set by `PRR_SOURCE_B_TIMEOUT` (see
the README). Do not implement the timeout yourself with date arithmetic, and
do not substitute a `sleep`: the clock script is the one place the default,
the override and the malformed-value fallback are handled.

**The other exception is Source B failing**, which is a real and recurring
outcome, not a hypothetical:

- It **stubs** — the message comes back as a preamble ("I'll start by reading
  the diff") with no report. Resume it ONCE with `SendMessage`, telling it to
  deliver from what it already has and not to re-explore. Its context is
  intact, so this recovers the work; re-running from scratch throws it away.
- It **dies** — a terminal API error, a stall mid-stream. There is nothing to
  resume.

After a failed resume, a death, or a `VERDICT=timeout`, proceed single-source.
Say so plainly in your report to the user, and say which of the three it was:
"the agent died", "the agent stubbed twice" and "the agent was still running
at the 15-minute cap" mean different things about whether the missing pass is
worth re-running later. Either way the review came from one pass, and the user
should know that before they answer the gate.

If Source B has already returned when your own pass finishes, there is
nothing to wait for — synthesize and gate as normal.

### What Source B must return, and what to verify

Ask for the prose report as now, followed by a fenced `json` block as the
LAST thing in its message, matching this shape. The prose is what you read;
the block is what you act on.

```json
{
  "findings": [
    {
      "severity": "blocker | notable | nit",
      "title": "one line, the claim alone",
      "file": "path under /tmp/pr-<N>-wt",
      "line": 123,
      "failure_scenario": "concrete inputs or sequence -> wrong outcome",
      "fix": "what to change",
      "verified": "read-the-code | inferred-from-diff | assumption",
      "evidence": "what was actually read or run that supports this"
    }
  ],
  "cleared": [
    { "claim": "what was checked", "evidence": "what was read that cleared it" }
  ]
}
```

`verified` and `evidence` are the load-bearing fields and the whole reason
for structuring this. `verified` says whether the agent opened the code that
proves the finding or reasoned from the diff alone; `evidence` says what it
actually read. A finding whose `evidence` merely restates its own `title` has
not been checked, and that is now visible at a glance instead of buried in
confident prose.

⚠️ **A claim quantified over a set — every, all, none, only, the first — must
name in `evidence` the members it actually enumerated.** Not hypothetical: a
run of this skill reported "every other scheduled workflow in this repo wires
Slack" when two of them do not. The quantifier is exactly where an agent's
reach exceeds what it read, and naming the set is what exposes it.

Then verify, before anything reaches step 3:

- Every `blocker`, and every finding you would lead the review with.
- Everything marked `inferred-from-diff` or `assumption`.
- Every quantified claim, against the set its `evidence` names.

`read-the-code` findings carrying real evidence still get spot-checked, but
they are not where the errors are. A self-review's Source C may also mark a
finding `probed`, with the command and its output as evidence: check the
command tested what the finding claims, and re-run it when it is cheap.

If the block is missing or does not parse, do NOT re-run the agent: read the
prose and verify more of it by hand. The contract speeds up synthesis, it is
not a precondition for it.

### Source C (opt-in): the consequences pass

Only when the arguments asked for it (see "Source C" near the top). prr does
not care which model it is; only how it is launched depends on it. Its brief
is `~/.claude/skills/prr/scripts/source-c-brief.md` with `{{N}}` replaced by
the PR number. Read that file (and `source-c-probes.md` below) with your Read
tool and put the PR number in place of `{{N}}` yourself as you write the
prompt. Don't read or fill in prr's own text files with `sed`, `cat` or any
other shell command (running its scripts is fine): they sit under a `.claude`
folder, which Claude Code protects, so such a command stops the review with a
permission prompt. Its job is what A and B leave out: what the change does to
the system after it merges. It works through eight lenses (claims in the PR body,
commits and docs checked against the code; time and schedules; rollout and
first deploy; empty, partial and malformed data; consumers outside the diff;
whether each test can fail; house rules and reuse; platform behaviour), with
the same output contract as Source B and each title prefixed by its lens. It
is not given the ticket, for the same reason as Source B.

It earns most on a **self-review**: Source A shares the author's assumptions,
and the PR body Source C attacks is the author's own. That is why
`PRR_SOURCE_C_SELF_REVIEW` can make a self-review run it by default (see "A
self-review can turn Source C on by default" near the top).

Start its clock, then launch it right after Source B, before Source A:

```
~/.claude/skills/prr/scripts/source-b-clock.sh c-start <PR-number>
```

- **A Claude model** (`opus`, `sonnet`, `haiku`, `fable`, or a `claude-*`
  id): spawn a subagent with your agent tool, `general-purpose` type, the
  model set to that name, `run_in_background: true`, and the brief file's
  text (with `{{N}}` replaced) as its prompt. No extra cost, runs in
  parallel. It shares more blind spots with you than an outside model does,
  which is the user's trade to make.
  **On a self-review** (`MODE: self-review`), append the text of
  `~/.claude/skills/prr/scripts/source-c-probes.md` (with `{{N}}` replaced)
  to the prompt, and set the subagent's effort to `xhigh` if your agent tool
  takes one. The addendum lets it run probes in its own checkout instead of
  only reading, because a reading pass shares the author's assumptions.
  Probing takes longer, so run its `c-check` with
  `PRR_SOURCE_C_TIMEOUT=${PRR_SOURCE_C_TIMEOUT:-2400}`. Every other mode
  keeps the plain read-only brief.
- **Any other model** (`ollama/glm-5.3:cloud`, a local model): run
  `~/.claude/skills/prr/scripts/source-c.sh --bg <N> <model>`. It runs the
  model read-only in pi, opencode or codex (`PRR_PASS_HARNESS`, else the
  first installed in that order), writes `/tmp/pr-<N>-source-c.md`, and
  stamps `c-done` only for a real report; an empty or seconds-long run is
  recorded as a failure, not a return. No harness, an unknown model or a
  refused one: record `failed`, say so at the gate, carry on. Name the
  harness in the Sources line (`C glm-5.3 via pi, 412 s`). These harnesses
  are read-only, so a self-review's probe addendum does not apply: say at
  the gate that Source C did not probe.

The gate waits for Source C exactly as for Source B, with its own budget:
`source-b-clock.sh c-check <PR-number>` (`PRR_SOURCE_C_TIMEOUT`, default 900
seconds). A subagent's report arrives as a notification: stamp
`source-b-clock.sh c-done <PR-number>` when it does. A pi run stamps itself;
read its report file once `c-check` shows it done or the file is complete.
Stubs, deaths and timeouts are handled as for Source B, and it is skipped for
plain-prose changes by the same rule (`skipped-prose`).

**Verify every Source C finding before it reaches the gate, whatever its
`verified` field says.** In trials an outside model's pass marked two wrong
findings `read-the-code`: a "coverage lost" claim where the old code behaved
the same, and a tenancy worry about a system it could not see. What the
old code did (the `-` lines, the base version) and what the repo documents
decide such claims, not the agent's confidence. Its `cleared` items are
leads, not evidence, until you have checked them too.

## 3. Synthesize

- Merge both passes. Dedupe overlapping findings.
- Drop false positives.
- **A finding an existing review thread already covers (step 1) is not
  dropped, it is moved.** Take it out of the inline set - the author does
  not need the same comment twice - and put it on a **concurred** list that
  step 4 names once in the summary body. Dropping it silently throws away
  real information: two reviewers landing independently on the same line is
  evidence the finding is real, and the author who was going to wave off a
  bot comment now knows a second pass agrees with it.
- Judge those findings on your own evidence rather than inheriting them.
  Concur only where you actually checked and agree. If you checked and
  think the existing comment is wrong, say so in the summary body - that is
  worth more to the author than either an inline duplicate or silence.
- Anything still unverified after step 2 is either dropped or stated plainly
  as unverified, with what you could not confirm. Never present it as
  established. An unverified finding is not a cheap finding, it is an
  unsourced one, and the author checking it first is what costs the rest of
  the review its credibility.
- Keep only legitimate, evidence-backed findings. For each, cite
  `file:line` from the worktree.
- Rank: blocker / notable / nit.
- **Acceptance criteria that are not done become findings.** A `missing` or
  `partly` criterion is a finding, usually notable, quoting the criterion
  and saying what is absent; it is a blocker only when the PR's stated
  purpose is the thing missing. Anchor it on the closest related line in
  the diff, per step 4. An `unclear` criterion is not a finding, but it is
  not left at the gate either: it becomes a **question** to the author, an
  inline comment worded as an ask ("can you confirm ...?"), never as a
  claim that something is wrong. Unclear criteria are usually things the
  code cannot show (a dashboard setting, a deploy step, a sign-off), and the
  author is the one person who can answer. Questions never block and never
  change the verdict; the user can drop any of them at the gate.
- Carry Source B's `cleared` list into the report wherever it answers a
  question the author would otherwise have to ask. Knowing what was examined
  and found fine is half of what makes a review worth reading.
- **Keep track of who raised each finding**: A, B, C or a combination. A
  finding two sources reached independently is stronger evidence, and the
  gate's "Sources" block (step 5) is built from this. Source C's findings are
  merged like the others once verified; what it alone raised, kept or
  dropped, is how the user judges whether the extra pass earns its cost.

## 4. Draft inline comments

- One inline comment per finding: file path, line, and body.
- Inline review comments can only anchor on lines inside the PR diff.
  For a finding on a file not in the diff, anchor on the closest related
  line that is in the diff and name the real location in the body, or
  fall back to the review summary body.
- **The summary body names what you concurred with.** One line per finding
  on step 3's concurred list: what it is, where, and who raised it, e.g.
  "Copilot's note on the isSuperAdmin gate in UserMenu.tsx is right - agree
  it should be fixed before merge." No inline comment for it and no
  re-arguing the case; the existing thread is where that conversation
  lives. This is the one part of the body that lists findings, and it is
  not the rollup comment banned below, because none of it is yours for the
  author to action twice.
- **Suggested fix blocks.** When the fix is obvious and small, end the
  comment body with a GitHub ` ```suggestion ` block so the author can
  accept it with the "Commit suggestion" button. Only do this when all of
  these hold; otherwise describe the fix in prose and skip the block:
  - The fix is unambiguous - there is one clearly-correct replacement, not
    a choice among options or something that needs the author's judgment.
  - It is small: a single line or a short contiguous hunk, roughly 10 lines
    or fewer. Above that, or if it spans non-adjacent regions, describe it
    instead.
  - It is self-contained: no new imports, helpers, or symbols defined
    elsewhere, and no follow-on edits in other files needed to make it
    compile or behave.
  Mechanics that must be exact, since the block is a literal replacement:
  - The suggestion replaces the comment's anchored line range verbatim.
    For a single-line fix, anchor on that one line. For a multi-line fix,
    make it a multi-line comment whose range (`start_line`..`line`, see
    step 6) covers exactly the lines being replaced - no more, no less.
    The replacement may contain a different number of lines than the range.
  - Reproduce the original indentation exactly inside the block; GitHub
    pastes it as-is.
  - The anchored line(s) must be inside the PR diff, same as any inline
    comment. A fix outside the diff cannot be a suggestion - describe it.
  - The suggestion block holds real code and is exempt from the ASCII
    prose rules below: write the code exactly as it must appear. The ASCII
    rules still apply to the prose part of the comment.
- Writing style: plain ASCII only. No em-dashes (`—`), no arrows
  (`→` `⇒` `←` `↔`), no special bullets (`•`), no ellipsis (`…`), no
  curly quotes (`"` `"` `'` `'`). Use ASCII equivalents: regular hyphen,
  comma, parens, colon, or split the sentence; `->` or words like
  "becomes" / "now fixed" instead of `→`; `-` instead of `•`; `...`
  instead of `…`; straight `"` / `'`. Never use the word "footgun".
  Go out of your way to make your comments sound human, not AI responses. 
  Inline comments only, never a single rollup comment.
- Self-check before posting: scan the drafted review body and every
  inline comment for the banned characters above. If any appear,
  rewrite. This is the only reliable enforcement, since the rule is
  easy to break when copying structure from prior context. Exclude the
  contents of any ` ```suggestion ` block from this check - that is
  verbatim code, not prose.
- Choose a verdict. Heavily prefer a decisive `APPROVE` or
  `REQUEST_CHANGES`: `APPROVE` when there are no blocking findings (nits
  and non-blocking suggestions are fine to approve alongside),
  `REQUEST_CHANGES` when at least one finding should block the merge.
  Reserve `COMMENT` for the narrow case where you genuinely cannot decide
  because the change is unclear and you need more information from the
  author before you can approve or request changes - if you can form a
  view, pick one of the other two.

## 5. Approval gate — STOP HERE

With an auto policy on (setup printed an `auto policy:` block), `auto.md`
decides whether this gate asks; everything it does not let through stops here.

**Precondition: Source B has returned, has failed, or was skipped as a
plain-prose docs change per step 2,** and so has Source C when it was asked
for. Do not open this gate on a Source-A-only set of findings while the agent
is still running. See "The gate WAITS for Source B" in step 2.

**Then re-read the threads, every time, just before showing the gate:**

```
~/.claude/skills/prr/scripts/setup-review.sh --threads <PR-url-or-number>
```

It touches nothing but the comment artifact and the chat post's `:eyes:`
(which it removes, since the review work is done and the gate may wait), and
lists what other people posted since this review started. A review takes minutes, and other
reviewers and bots post in that time: on one PR, Copilot raised the same
finding as ours while the review was running, and the posted review missed
the chance to concur. Fold anything new in by step 3's rules (concur, or say
why you disagree), and drop any drafted comment it now duplicates.

Show the user:
- The ranked findings, each tagged with the sources that raised it: `[A]`,
  `[B]`, `[A+B]`, `[C]`, `[A+C]` and so on.
- Every drafted inline comment (file, line, body) verbatim, with the same tag.
- The concurred list from step 3, if any, so it is clear which findings are
  going into the summary body instead of getting an inline comment.
- The acceptance-criteria check from step 2: one line per criterion with its
  status and evidence, or the one line saying there was nothing to check.
  Mark which drafted comments are questions from unclear criteria, so they
  are easy to drop.
- The proposed verdict.
- If Source B failed or was skipped, one line saying which, so the user knows
  the review is single-source before they answer.
- A **Sources** block, one line per source that ran, in this shape:

  ```
  Sources
    A  opus (you)      7 findings, 4 kept
    B  opus, 214 s     4 findings, 2 kept; only B: none
    C  sonnet, 36 s    1 finding, 0 kept; only C: "toast lost its prefix"
                       (dropped: deliberate, the server now sends the message)
  ```

  Seconds come from the clock stamps; "kept" means in the drafts or the
  concurred list after verification. Name every finding only that source
  raised, kept or dropped, and give the reason for each one dropped. Write
  "only C: none" when that is the case: it is the line the user reads to
  decide whether Source C is worth its cost, so it is never left out or
  folded into prose. Add the B line and the C line only for sources that ran;
  a failed or timed-out source gets its line with the outcome instead of
  counts.

**Before asking, save the drafted inline comments, exactly as shown, to
`/tmp/pr-<N>-draft.json`** (a JSON array of `{path, line, side, body}`, plus
`start_line`/`start_side` for a range). Step 6 builds the payload from this
file, and `post-review.sh` refuses any comment that is not in it: what the user
approved is what gets posted. Revising a comment after the gate means a new
draft and asking again.

Then ask with the **`AskUserQuestion` tool** — not a plain-text list, so the
options are clickable instead of something the user has to type. The
findings and the drafted comments go in your normal message text; the tool
call is the last thing in the turn.

Use a **single question**. Keep `header` short (roughly 12 characters, e.g.
"Post review"). Each option's `label` is the action in a few words and its
`description` is the consequence. Substitute the real inline-comment count
for N so the choice is concrete. Which options you offer depends on the
verdict from step 4:

**Do NOT add a "Chat about this" option.** The tool already appends one of
its own, below a separator, alongside a free-text "Type something" choice.
Adding your own duplicates it — the menu ends up listing "Chat about this"
twice. Offer only the posting actions and let the built-ins cover the rest.

**Verdict `APPROVE`:**

| label | description |
|---|---|
| Approve as recommended | Post APPROVE with all N inline comments. |
| Approve with no nits | Post APPROVE, no inline comments. Nothing for the author to action. |
| Comment only, no approval | Post the N comments as a COMMENT review. Does not approve. |

**Verdict `REQUEST_CHANGES`:**

| label | description |
|---|---|
| Request changes as recommended | Post REQUEST_CHANGES with all N inline comments. |
| Comment only, do not block | The same N comments as a COMMENT review, so the PR is not blocked. |

**Verdict `COMMENT`:** the tool needs at least two options, and a COMMENT
verdict means you could not decide, so offer both ways off the fence:

| label | description |
|---|---|
| Post the comment review | Post the COMMENT review with all N inline comments. |
| Change to APPROVE | Post the same N comments as an APPROVE instead. |
| Change to REQUEST_CHANGES | Post the same N comments as a REQUEST_CHANGES instead. |

If the user takes the built-in chat option, or answers through "Type
something", post nothing: discuss, then ask again with the same tool, the
options revised if the discussion changed the findings or the verdict.

If `AskUserQuestion` is unavailable in the host, fall back to offering the
same options as a plain numbered list the user answers with a digit, adding
a "Chat about this" entry by hand since there is no built-in one to rely on.

What each option means when you act on it in step 6:

- **Approve as recommended** — `event: APPROVE` with every drafted inline
  comment.
- **Approve with no nits** — `event: APPROVE` with `comments: []`. Nothing
  is posted for the author to action. The body may note in a sentence or
  two that minor things were found and deliberately not raised, but must
  not enumerate them - that would be the rollup comment step 4 forbids.
  This does not touch the concurred list: those are other reviewers'
  findings, not withheld nits of yours, and they stay in the body.
- **Comment only, no approval** / **Comment only, do not block** —
  `event: COMMENT`, keeping every inline comment. The feedback lands
  without an approval, and the PR is not blocked.
- **Request changes as recommended** — `event: REQUEST_CHANGES` with every
  drafted inline comment.
- **Post the comment review** — `event: COMMENT` with every drafted inline
  comment.
- **Change to APPROVE** / **Change to REQUEST_CHANGES** — the same inline
  comments under the event the user picked instead of the recommended one.

Post nothing until the user picks an option. If they answer in prose
instead of choosing, a reply that names one option ("approve with no nits",
"comment only") maps straight to it, but a bare "approve" or "yes" does NOT
whenever more than one option approves — re-ask rather than guessing.

The menu only decides **what gets posted**. It never changes the cleanup in
step 6: whichever option the user picks, and even if they end up wanting
nothing posted at all, the run still finishes with `post-review.sh` so the
worktree and the `/tmp` artifacts are removed. The only option that defers
cleanup is "Chat about this", and only until the follow-up pick lands.

**Self-review (`MODE: self-review`):** there is nothing to post, so this is a
report, not a gate. Deliver the same ranked findings, the drafted comments
(as your own notes), and the verdict directly to the user. Do not ask whether
to post, and do not post.

**Then write that same report to `/tmp/prr-findings-<N>.md`, every time,
before you move on to step 6.** A self-review's only output is chat text, and
chat text is exactly what scrolls away. These findings are about the user's
own unmerged branch, so they are a worklist to edit against rather than a
verdict to read once — the file is what stays open in the other pane while
they fix things.

Write the whole report, not a digest: the ranked findings with their
`file:line` citations, the drafted comments as notes, the concurred and
cleared lists, the Sources block, and the verdict. Open it with a short
header naming the PR URL, the head sha you reviewed, the mode, and whether
the pass was dual-source or single-source (and if single, why) — a file
outlives the session that explains it. Same plain-ASCII writing rules as
step 4.

The `prr-` prefix is load-bearing. Step 6's cleanup globs `/tmp/pr-<N>-*` and
deletes everything it matches, so a findings file named into that pattern is
removed seconds after it is written. Do not "tidy" the name to match the
other artifacts; it is spelled this way for the same reason
`/tmp/prr-fanout-<N>.result` is.

Go to step 6 to clean up, and give the user the path.

## 6. Post and clean up (only after approval)

**First re-check the head** per the moved-head rule in step 1, with its
`forge-gh <N> pr view <N> --repo <owner/repo> --json headRefOid --jq
'.headRefOid'` command (not git against the remote). If it moved, review the
new commits and return to the gate before building anything.

Build the review payload as a JSON file at `/tmp/pr-<N>-review.json`,
written with the Write tool (or a Bash call of its own), never in the same
call as `post-review.sh` (see below). It contains:
- `commit_id` — the head sha you actually reviewed, which must still be the
  live head (the post script refuses otherwise)
- `event` — `APPROVE` / `REQUEST_CHANGES` / `COMMENT`
- `body` — the review summary, including the concurred list from step 4
- `comments` — array of `{path, line, side, body}`. For a multi-line
  comment (needed when a `suggestion` block replaces more than one line,
  see step 4), also set `start_line` and `start_side` so the range is
  `start_line`..`line`; the suggestion replaces exactly that range.
- `source_b` — optional; what happened to Source B: `returned`,
  `skipped-prose`, `failed`, `stubbed` or `timeout` (a re-review may omit
  it). It is stripped from the posted body and recorded in the hidden
  `prr-meta` marker, so report it honestly.
- `source_b_model` — optional; the model Source B ran on, as passed to its
  spawn (setup's `source B model:` line). Recorded as `b_model` in
  `prr-meta` and stripped. Left out, the post script uses
  `$PRR_SOURCE_B_MODEL` when B ran, and records nothing when that is unset.
- `source_c` and `source_c_model` — only when Source C was asked for: its
  outcome (`returned`, `failed`, `stubbed`, `timeout`, `skipped-prose` or
  `no-model`) and the model name as given. Stripped and recorded like
  `source_b`; `check-payload.py` refuses a payload that leaves it out once
  Source C was started, or claims `returned` without its `c-done` stamp.
- `source_c_counts` — with `source_c: "returned"`, the counts from the
  Sources block: `{"found": N, "only": N, "kept": N, "only_kept": N}`
  (findings it raised, raised by it alone, kept, and kept of those it alone
  raised). Counts only, recorded in `prr-meta` and stripped.
- `ac` — the acceptance-criteria counts from step 2, as
  `{"done": N, "partly": N, "missing": N, "unclear": N}`, or one of the
  strings `"no-ticket"`, `"no-criteria"` or `"unread"` when there was
  nothing to check (step 2 says which is which). Counts only,
  never the criteria text: like `source_b`, it is stripped from the posted
  body and recorded in `prr-meta`. Include it on every review that posts,
  so "not checked" never looks like "nothing to check".
- `replies` — optional; thread replies approved at the gate, as
  `[{"in_reply_to": <comment id>, "body": "..."}]`. Posted after the review,
  in the existing threads, under the same plain-ASCII rules. Never used to
  restate a finding.
- `slack_summary` — **required whenever the review posts** (i.e. every run
  except a self-review, which posts nothing). A single short, plain,
  informal sentence summarizing the action you took, used as the threaded
  reply on the team's PR chat post (see the chat-post section below). Write
  it the way a person would in chat, not like an AI: e.g. "Reviewed it,
  looks good, approved with a couple of non-blocking nits." or "Took a look,
  left a few change requests on the auth path." Follow the same plain-ASCII
  writing rules as step 4 (no em-dashes, no curly quotes, never the word
  "footgun"). The field is stripped from the body before the review is
  posted to GitHub; it only feeds Slack. If the chat integration is not
  configured, the post script prints it for the user to post by hand
  instead, so it is still worth writing well. If the PR is still a draft
  when the review posts, the script puts "I know this is still a draft, but
  I took a look." in front of it, so do not mention the draft yourself.

  **Address the author in the second person.** The reply lands in the thread
  under the author's own PR post, so you are talking *to* them, not *about*
  them to a room. Say "you fixed", not "they fixed"; "your PR", not "the
  author's PR". Better still, keep the author out of the sentence and just
  describe what you did: "Re-reviewed, everything from last pass is fixed
  including the isolation test, so approved." Third-person references to the
  author read as if they are not in the room, which is the thing to avoid.
  This applies to the re-review summary too, where the temptation to narrate
  what changed since the last pass is strongest.

Then run the post script, which submits the review in one call and
removes the worktree and temp artifacts:

```
~/.claude/skills/prr/scripts/post-review.sh <PR-url-or-number> /tmp/pr-<N>-review.json
```

Run it as a Bash call of its own: the script and its arguments, nothing
before or after. A call that also writes the payload (`cat > … <<'EOF'`), or
joins anything to it with `;`, `&&` or a newline, stays inside the sandbox
whatever `sandbox.excludedCommands` says, so the script cannot read the
forge's login and stops with `no token for <host>`. If that happens, run the
same command again alone; the payload is still in `/tmp`.

It first runs `scripts/check-payload.py`, which refuses (exit 2, nothing
posted, worktree kept) a payload with non-ASCII outside a suggestion block, a
comment not in `/tmp/pr-<N>-draft.json`, a `source_b` the stamps or the file
list contradict, or `ac: "no-ticket"` on a PR that links one. Fix the payload
and run it again; never route around the script. With `PRR_POST=off` set it
then stops before posting (exit 3) and keeps the payload in
`/tmp/prr-would-post-<N>.json`, for trials of a new model or harness.

Do NOT add `--silent` here even for a stealth review. The post script reads the
marker `setup-review.sh` left and suppresses the Slack signals by itself; the
flag exists only as a manual override for a cleanup-only run.

If nothing is being posted — the user declined, or picked a report-only
option — run it with no payload argument to clean up only:

```
~/.claude/skills/prr/scripts/post-review.sh <PR-url-or-number>
```

Cleanup is not optional and is not conditional on the verdict or the menu
pick. Every run ends with one of these two invocations, so the worktree and
the `/tmp/pr-<N>-*` artifacts are always removed.

**The script verifies its own cleanup — do not run a check of your own.** Its
last line is either:

```
cleanup verified: worktree gone, no /tmp/pr-<N>-* artifacts left
```

or, if something survived, `cleanup INCOMPLETE, still present: <paths>`. That
line IS the confirmation; quote it and move on. If the output above it has a
`slack: reply not posted` line, end your reply with the message under it,
verbatim, so the user can post it in the PR's chat thread themselves. Do not follow up with an
`ls /tmp/pr-<N>-*` or `git worktree list | grep <N>` of your own. Such a
command embeds the PR number in a pipeline, so it can never match the
permission allow-list and forces an approval prompt on every review, to
re-derive something the script already checked more thoroughly. If the line
reports INCOMPLETE, say so and name the paths rather than trying to clean up
by hand.

**Self-review (`MODE: self-review`):** never build or post a payload. Always
run the cleanup-only invocation (no payload argument) so nothing can reach
the PR:

```
~/.claude/skills/prr/scripts/post-review.sh <PR-url-or-number>
```

Report the script's `cleanup verified:` line as the confirmation, same as
above — no separate check. That line deliberately says nothing about the
step 5 findings file: it sits outside the `/tmp/pr-<N>-*` glob precisely so it
outlives the run. Give the user the cleanup line and the findings path
together.

### Optional: progress signals on a chat post

If your team announces each PR as a one-liner (with the GitHub pull URL) in a
chat channel, prr signals review progress on that post across the run:

- **Review starts** (`setup-review.sh`) -> adds `:eyes:` to show a review is
  underway. Skipped when the review is silent: either `--silent` was passed, or
  the mode is self-review (your own PR posts nothing back, so there is no review
  signal worth showing the team). Those are one condition in the script, not two.
- **Review reaches the gate** (`setup-review.sh --threads`, which step 5 and
  R3 run just before showing the gate) -> removes the `:eyes:`. The review work
  is done, and the gate may wait hours for an answer; a marker claiming someone
  is reviewing would keep other reviewers away all that time.
- **Review is posted** (`post-review.sh` with a payload) -> removes the
  `:eyes:` again (a no-op unless something re-added it), adds an outcome reaction, and drops a one-line plain-language reply
  in the post's thread (from `slack_summary` in the payload):
  - **APPROVE** -> `:white_check_mark:`
  - **COMMENT** or **REQUEST_CHANGES** -> `:speech_balloon:` (has feedback to read)
- **Nothing posted** (gate declined, self-review, re-review report-only) ->
  `post-review.sh` runs cleanup-only: it removes the `:eyes:` so the marker
  never orphans, and adds no outcome reaction and no thread reply. Declining to
  post never leaves a signal on the chat channel beyond clearing the marker.
- **Silent review** -> whatever the gate decides still reaches GitHub as usual,
  but the chat post gets no outcome reaction and no thread reply. The `:eyes:`
  unreact still runs, because removing a reaction only takes a signal away and
  an earlier ordinary review of the same PR may have left one pinned there.
- **A post listing several PRs** (one message announcing a batch) -> every
  review in it shares that post, so no `:eyes:` or outcome reaction is added
  there. The thread reply is prefixed with the PR's own line from the post
  (`WID-10 Card reminders (#1915): ...`) so each one says which PR it is about.

The reactions are standard Slack emoji (no custom upload needed). This is fully
opt-in and a no-op unless both environment variables are set:

- `SLACK_BOT_TOKEN` — a Slack **user** OAuth token (`xoxp-...`). The env var
  keeps this name, but the token is a user token so the reaction and threaded
  reply post as **you**, not a bot. It needs the user scopes `reactions:write`,
  `chat:write` (for the threaded reply), plus history access for the channel
  (`groups:history` for a private channel, `channels:history` for a public one),
  and the account that owns the token must be a member of the channel. See the
  README ("Creating the Slack app") for the step-by-step, including the likely
  need for workspace-admin approval of the app install.
- `PRR_CODE_REVIEWS_CHANNEL` — the channel ID to search (e.g. `C0XXXXXXX`).

With either one unset, nothing reaches Slack. Whenever the thread reply is not
posted (Slack not configured, the PR's post not found, or a Slack error), a
review that posts still prints its `slack_summary` under a
`slack: reply not posted` line (in a fan-out pane it also writes
`/tmp/prr-slack-<N>.txt` for the rollup), and you hand it to the user at the end
of the run (step 6). Silent reviews print nothing. Reactions post as you;
multiple reactions are fine (one per reviewer), and re-reacting (or re-removing)
the same post is a harmless no-op. Every step is best-effort: if the post is not
found or Slack errors, it logs a note and does not fail the run (the review is
already posted).

---

# Re-review (incremental)

Reached only when `setup-review.sh` prints `MODE: re-review` — the PR
already carries a prr review from you. Do **not** repeat the dual-source
review and do **not** spawn Source B (unless the user picks **Full review
now** at R3, when the changes are too big to sign off on; see R4). Check only whether the findings from
your prior review were addressed by the commits pushed since it.

Extra artifacts from step 1, alongside the usual ones:
- `pr-<N>-prior-review.json` — your prior review (`review`: id, state,
  `submitted_at`, `commit_id`, body) and its inline findings
  (`findings[]`: `path`, `line`, `body`).
- `pr-<N>-since-diff.txt` — the diff from the prior review's commit to the
  current head, scoped to the files this PR touches (so a `main` merge into
  the branch between reviews does not add unrelated noise). When it holds
  no change it says so in a `#` header, which does **not** mean nothing
  happened: see the drift report.
- `pr-<N>-drift.txt` — what that scoping hides: every path changed since the
  prior review outside the PR's files, with the ones the PR's files mention
  (by path, file name or name stem) listed first, and where. Setup prints the
  `commits split` (the author's own commits, merges, commits from the base
  branch) and a `base drift` line naming the mentioned paths, deletions
  first.

## R0. Re-approving a merge or conflict fix (opt-in)

Only when setup printed a `conflict fix:` block with `candidate: yes`. That
needs an auto policy of `merge-only`, `hybrid` or `full` (see `auto.md`), and
`conflict-fix.py` has already established the hard part: your last review is
an approval (still standing, or dismissed by the push), no check that passed
then fails now (running checks do not count), and the PR still touches the
same files. With `candidate: no`, or no block at all, skip this section.

It asks one question: **was the push since your approval only a merge of the
base branch (or a rebase onto it), with any conflicts resolved?** If so,
nothing you approved changed, and you re-approve **without the gate**. It is
a classification, and yours to make, from the evidence:

- `/tmp/pr-<N>-conflict-fix.json`: one tag per PR file. `clean` means the
  new head is exactly your approved version replayed onto the new base;
  `resolved` means its conflict regions hold only lines from one side or the
  other; `new-lines` means they hold lines from neither; `differs` means it
  changed outside any conflict.
- `/tmp/pr-<N>-conflict-fix.txt`: for every file not `clean`, the replayed
  version (conflict markers and all) diffed against the new head. Where it
  says lines were cut, open the file in `/tmp/pr-<N>-wt`.

Classify it as exactly one of:

- **conflict fix** - every change is the merge itself: a conflict resolved
  by keeping one side, both, or a plain combination of the two (both sides
  added to the same list, say); the PR's code adapted to something the base
  changed (a rename, a moved import, a new required argument), where you can
  name the base change that forced it; or a generated file (lockfile,
  baseline, snapshot, generated client) regenerated from the merged sources.
  Every `clean` and `resolved` file qualifies as it stands.
- **not** - anything else changed: new or altered behavior, a new or changed
  test, a refactor, a cleanup, a fix for one of your findings, or any line
  you cannot tie to the base.
- **unclear** - you cannot tell, or could not read all the evidence.

When in doubt it is unclear: getting this wrong posts an approval of code
nobody reviewed, while unclear costs one look at the gate.

**conflict fix:** do not ask. Apply the moved-head rule from step 1 (the
head must still be the evidence's `head`), stamp `a-done` as R2 does, and
build `/tmp/pr-<N>-review.json`:

- `event` `APPROVE`, `commit_id` the evidence's `head`, no `comments`, no
  `replies`, `"reapproved": "conflict-fix"`, `"gate": "auto"`.
- `body`: two or three plain sentences: you re-approve because the only
  change since your approval (`approved` sha) is merging the base branch
  (and resolving its conflicts); which files needed a resolution and how, in
  a few words, if any did; the PR's own changes are as approved.
- `slack_summary`: one short sentence, e.g. "Re-approved: the push only
  merged main and resolved the conflicts."
- `ac` as step 6 describes; no `prior` or `author_replies` (no R2 ran).

Run `post-review.sh` with it, which refuses the payload unless the evidence
backs it, then tell the user what was re-approved and why, in two lines.

**not or unclear:** go on with R1 as usual. At the R3 gate, add one line
before the verdict: `conflict fix: not (<reason>)` or
`conflict fix: unclear (<reason>)`, so the user sees why it stopped. If the
R4 review posts, add `"conflict_fix": "not"` or `"unclear"` to its payload:
`post-review.sh` records the call in `prr-meta` (`cf=`, with the evidence's
per-file tag counts), and refuses an eligible re-review's payload without it.

## R1. Gather

- Read `pr-<N>-prior-review.json`: the prior verdict and each finding.
- Read `pr-<N>-since-diff.txt` and the commit count the setup script
  printed. If that file says the prior commit was not fetchable (rebase or
  force-push), fall back to the full PR diff (`pr-<N>-diff.txt`) and say so
  in the report.
- Read the `commits split` and `base drift` lines. A merge of the base
  branch can break the PR without touching its files: a script reading a
  path the merge deleted, a test importing a module it rewrote. For every
  mentioned path, open the mention in the worktree and decide whether the
  PR still works against the new version. A mentioned path that was
  deleted and is still read is a blocker until shown otherwise. A text
  match can be a false alarm (a comment, an unrelated string); say which
  ones you dismissed and why.
- Read CI on the current head with the same check-runs query a full review
  uses (see Tooling). For each failing check, say whether it plausibly comes
  from the PR's files or from what the base merge brought in. Pending is
  pending: do not report it as green.
- Note the `review now` line: whether your prior review still counts or was
  dismissed, and the PR's review decision. Branch rules decide which pushes
  dismiss which reviews, so read it rather than assuming.
- Read the author's replies under each prior finding: the comments in
  `pr-<N>-comments.json` whose `in_reply_to_id` is that finding's comment.
- Fetch the linked ticket's acceptance criteria exactly as step 1 does. The
  earlier review recorded only counts, so R2 re-checks every criterion
  against the current head; criteria are short and the ticket may have
  changed since.

## R2. Check each prior finding

For every finding in the prior review, decide its status from the
since-diff and the current file in the worktree (`/tmp/pr-<N>-wt`). Use
`rg` for any code search.

- **Fixed** (`fixed`) — the change resolves the finding.
- **Partially fixed** (`partly`) — addressed but incomplete; say what still
  remains.
- **Not addressed** (`open`) — no relevant change since the review.
- **No longer applies** (`moot`) — the code the finding was about is gone or
  rewritten so the concern cannot arise. Different from fixed: nobody
  resolved it, the question went away. Say what removed it.
- **Unclear** (`unclear`) — cannot tell from the diff and the worktree; say
  why.

Exactly one status per finding. Cite the commit or `file:line` that resolves
(or fails to resolve) each one; a fixed or moot status without one is
unclear. Look before settling on unclear - open the file, follow the call -
but if it is still unclear after looking, say so: the count of findings that
stayed unclear is recorded, and an honest unclear is the useful number.

Give each prior finding's author reply exactly one kind, separate from its
status (a reply can say "fixed" when the code says otherwise):

- **fixed** (`fixed`) — says it is fixed. The status still comes from the
  code, never from the reply.
- **deferred** (`deferred`) — names where it will be done: a PR, a ticket, a
  follow-up. A deferral with a concrete plan gets no repeat inline comment;
  note the plan in the body. A vague "later" is not a plan, so it is
  treated as no reply.
- **disagrees** (`disagrees`) — argues the finding is wrong or not worth
  doing. Weigh the argument on the evidence. If it holds, concede in a
  thread reply and stop raising it. If it does not, answer in a thread
  reply with the reason; never restate the finding as a new comment.
- **question** (`question`) — asks something. Answer it in a thread reply.
- **none** (`none`) — no reply.

Thread replies are drafted here and shown at the gate like inline comments;
nothing is posted before the user picks.

Re-check the acceptance criteria from R1 the same way as step 2, with the
same four statuses and the same evidence rule. One addition: an unclear
criterion that the author has since answered with specific evidence (what
they checked and what it showed) becomes done or missing on that answer;
cite the reply as the evidence.

Then skim the since-diff once for any obvious regression the fixes
introduced, and settle each mentioned drift path from R1 as fine or a
regression. A drift regression is a new finding: anchor its inline comment
on the line in the PR that mentions the path. This is a light pass, not a
new dual-source review.

When it is done, stamp it as step 2 describes:
`~/.claude/skills/prr/scripts/source-b-clock.sh a-done <PR-number>`.

## R3. Re-review gate — STOP HERE

With an auto policy on, `auto.md` decides whether this gate asks, as in step 5.

Show the user:
- A per-finding status list — Fixed / Partially fixed / Not addressed /
  No longer applies / Unclear — each with its evidence and the kind of
  author reply.
- Every drafted thread reply, verbatim, with the thread it answers.
- The acceptance-criteria check, one line per criterion, or the one line
  saying there was nothing to check.
- Any regression noticed in R2, drift regressions included, and the
  mentioned drift paths you dismissed.
- CI on the current head, with each failure attributed to the PR or to the
  base merge.
- The `review now` line: whether your prior review still stands.
- A proposed updated verdict, decisive by default: `APPROVE` if every
  blocker is fixed, otherwise `REQUEST_CHANGES`. Only fall back to
  `COMMENT` if it is genuinely unclear whether the blockers were
  addressed and you need more information from the author to decide.

Re-read the threads with `setup-review.sh --threads` first, as step 5 does,
and save any drafted inline comments to `/tmp/pr-<N>-draft.json` as step 5 does.

Then ask with `AskUserQuestion`, same as step 5. Re-review always keeps a
"report only" option, because posting nothing is a normal outcome here. It
is not the recommendation when R2 found a drift regression, even if the
PR's own files did not change and the verdict stays the same: the author
cannot see it unless you post it, so recommend the follow-up review with
that comment (and the still-open findings) first.

Same rule as step 5: **do not add a "Chat about this" option**, the tool
appends its own. `AskUserQuestion` allows at most four options per
question, which these fit within.

A re-review carries inline comments only on findings still open or newly
regressed (see R4), so when everything is fixed there are none, and "as
recommended" versus "with no inline comments" would be the same review.
Offer the second set in that case rather than a distinction that does not
exist.

**`APPROVE` with findings still open** (there are inline comments to post):

| label | description |
|---|---|
| Approve as recommended | Post APPROVE with the N comments on what is still open. |
| Approve with no inline comments | Post APPROVE, nothing inline. |
| Comment only, no approval | Post the N comments as a COMMENT review. |
| Report only | Post nothing to the PR. |

**`APPROVE` with everything fixed** (no inline comments exist):

| label | description |
|---|---|
| Approve | Post APPROVE with the per-finding summary. |
| Comment only, no approval | Post the summary as a COMMENT review. |
| Report only | Post nothing to the PR. |

**Verdict `REQUEST_CHANGES`:**

| label | description |
|---|---|
| Request changes as recommended | Post REQUEST_CHANGES with the N inline comments. |
| Comment only, do not block | The same comments as a COMMENT review. |
| Report only | Post nothing to the PR. |

**Too big to sign off on from a re-review.** A re-review checks earlier
findings; it does not review new code. When the commits since your review
add scope you never reviewed (new behavior, new production code paths, a
rewrite of logic you approved, the PR taking on a new area), any verdict
from here would sign code nobody read. Fixes for your findings, merges of
the base branch, regenerated files and test changes you read in full do not
count. In that case lead with a full review, say in the gate summary what
the new scope is and roughly how big, and use this set:

| label | description |
|---|---|
| Full review now (Recommended) | Run a full review of the PR at this head here, every pass, then the usual gate. Nothing is posted first. |
| <the verdict> as recommended | The re-review's own verdict, e.g. "Request changes as recommended", for when the user judges the new scope already covered. |
| Report only | Post nothing to the PR. |

Options mean the same as in step 5; "report only" is the R4 report-only
path (post nothing, clean up only). Post nothing until the user picks, and
re-ask rather than guessing if a prose reply is ambiguous.

An option's label says exactly what picking it does, and nothing more. Never
word one as if it starts a later step it does not start ("report only, then
full"): the user reads the label, not the description, and a run that stops
where they expected it to continue leaves the PR waiting on a review nobody
is doing.

## R4. Post and clean up (only after approval)

The user's menu pick from R3 maps to one of:

- **Report only** — post nothing. Run the post script with no payload
  argument to clean up.
- **Post a follow-up review** — re-check the head first with step 1's
  `forge-gh <N> pr view <N> --repo <owner/repo> --json headRefOid --jq
  '.headRefOid'` (not git against the remote; the moved-head rule applies
  here too, since a re-review is just as capable of approving commits it
  never read). Then build `/tmp/pr-<N>-review.json` as in
  step 6, with `commit_id` set to the **current** head sha. The `body`
  summarizes the per-finding status; include inline `comments` only on
  findings that are still open or newly regressed, on acceptance criteria
  that are missing or partly done, and as questions on criteria that are
  still unclear and were not already asked last round (anchored on lines in
  the current diff, per step 4's anchoring rule) — not on fixed or moot ones.
  Add `prior`, the per-finding counts from R2, as
  `{"fixed": N, "partly": N, "open": N, "moot": N, "unclear": N}` (all
  zeros when the earlier review had no findings), `author_replies`, the
  reply kinds from R2, as
  `{"fixed": N, "deferred": N, "disagrees": N, "question": N, "none": N}`,
  `replies` for the approved thread replies, and `ac` as step 6
  describes. Both are recorded in `prr-meta` as counts and stripped from
  the posted body. Then run the post script with the payload.

- **Full review now** - do **not** run `post-review.sh`: it ends the run,
  and in a fan-out pane its result file closes the pane. Re-run setup with
  `--full`, plus the same flags the first setup had (`--silent`, `--noeyes`,
  `--auto=<level>`; the silent marker is cleared and only rewritten when the
  flag is passed again):

  ```
  ~/.claude/skills/prr/scripts/setup-review.sh --full <PR-url-or-number>
  ```

  It rebuilds the worktree and reports `MODE: full-review` with a
  `forced full:` line. Continue from step 2 exactly as a full review, Source
  C included when the original arguments asked for it (a re-review's own
  arguments may not have; then it stays off unless the user says otherwise).
  The R2 statuses of your earlier findings carry over as the forced-full
  rules in "Three modes" describe: say in the body which still stand, and do
  not draft duplicates of them. The pick at R3 consented to the review, not
  to posting: the step 5 gate decides what is posted.

Except after **Full review now**, finish with `post-review.sh` so the worktree
and artifacts are removed. Its own `cleanup verified:` / `cleanup INCOMPLETE:` line is the
confirmation, exactly as in step 6 — do not run a separate check.
