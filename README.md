# prr — automated PR reviews (Claude Code & Cursor skill)

`prr` is a [Claude Code](https://claude.com/claude-code) skill that runs a
structured, two-pass review of a GitHub pull request and posts inline review
comments — but only after you have seen and approved every one. It is a
personal tool: reviews post under your own GitHub account.

## What it is

A Claude Code *skill* is a packaged workflow you invoke with a slash command.
`prr` turns "review this PR" into a repeatable process:

- Checks the PR out under `/tmp`, isolated from your work — a detached
  **git worktree** when you run it inside the PR's repo, or a **standalone
  checkout** fetched straight from GitHub when you do not have that repo
  cloned locally. Your working tree and current branch are never touched.
- Runs **two independent review passes**: a primary correctness and
  conventions review, and a security-focused pass by a separate agent
  (cross-tenant isolation, auth, secrets, error handling, blast radius,
  test gaps).
- **Synthesizes** both passes, drops false positives, and ranks each
  finding **blocker / notable / nit**. Anything an existing reviewer
  (e.g. Copilot) already raised gets no duplicate inline comment, but is
  acknowledged in the review summary so you can see the second pass landed
  on it too.
- Drafts one **inline GitHub comment per finding**, anchored to a file and
  line.
- **Stops at an approval gate** — shows you every drafted comment and the
  proposed verdict, then a short **select menu** (approve as recommended,
  approve with no nits, comment only). Nothing is posted until you choose,
  and the prompt's own escape hatches let you discuss it first instead.
- Submits the review through the GitHub CLI and removes the temporary checkout.

## Installing

Install into your Claude Code skills directory so the skill lives at
`~/.claude/skills/prr/`. Either method works.

**Option A — clone the repo:**

```bash
git clone https://github.com/sjwoodr/prr ~/.claude/skills/prr
```

**Option B — download and extract the zip:**

```bash
unzip prr.zip -d ~/.claude/skills/
```

That is all — `/prr` is now available in Claude Code.

### Cursor

`prr` uses the portable `SKILL.md` Agent Skills format, so it also works in
**Cursor** (2.4+). Cursor discovers skills in `~/.cursor/skills/`,
`~/.agents/skills/`, and a project `.cursor/skills/` — and, for compatibility,
in `~/.claude/skills/`, so an existing `~/.claude/skills/prr` install is picked
up as-is with no changes. To install it specifically for Cursor instead:

```bash
git clone https://github.com/sjwoodr/prr ~/.cursor/skills/prr
```

Invoke it the same way: type `/` in Cursor's Agent chat and pick `prr`, or let
it trigger automatically from the `description`. The bundled scripts are
resolved via `$SKILL_DIR` (the skill's own directory), so they run correctly
from whichever location Cursor loaded the skill.

**Caveat — the security pass.** `prr` was designed around Claude Code running
the security review as a **separate background agent** (the "dual-source" pass
in step 2). How Cursor handles that second agent is **not yet verified** — it
may run the security review inline within the single agent rather than as a
true parallel sub-agent. The review still covers both the primary and security
lenses; only the parallelism/isolation may differ. (The "this is not the
bundled `/review` skill" line in `SKILL.md` refers to a Claude Code built-in
and is harmless to ignore in Cursor.)

## Claude Code: skip the permission prompts (optional)

During a review Claude Code asks you to approve the helper-script runs
(`setup-review.sh`, `post-review.sh`, `source-b-clock.sh` for the bounded
security-agent wait, `source-c.sh` for the opt-in Source C, and
`prr-fanout.sh` for the multi-PR fan-out) and the one
file write of the review payload to
`/tmp/pr-<N>-review.json`. To pre-approve just those (scoped to the prr
scripts and that one payload path, nothing else), add them to your
**user** settings allow-list. Requires `jq`; the command is idempotent, safe
to re-run, and leaves any existing settings untouched:

```bash
mkdir -p ~/.claude
F=~/.claude/settings.json
[ -f "$F" ] || echo '{}' > "$F"
TMP=$(mktemp)
jq --arg h "$HOME" '
  ([
    "Bash(\($h)/.claude/skills/prr/scripts/setup-review.sh:*)",
    "Bash(\($h)/.claude/skills/prr/scripts/post-review.sh:*)",
    "Bash(\($h)/.claude/skills/prr/scripts/source-b-clock.sh:*)",
    "Bash(\($h)/.claude/skills/prr/scripts/prr-fanout.sh:*)",
    "Bash(\($h)/.claude/skills/prr/scripts/source-c.sh:*)",
    "Bash(\($h)/.claude/skills/prr/scripts/forge-gh:*)",
    "Bash(~/.claude/skills/prr/scripts/setup-review.sh:*)",
    "Bash(~/.claude/skills/prr/scripts/post-review.sh:*)",
    "Bash(~/.claude/skills/prr/scripts/source-b-clock.sh:*)",
    "Bash(~/.claude/skills/prr/scripts/prr-fanout.sh:*)",
    "Bash(~/.claude/skills/prr/scripts/source-c.sh:*)",
    "Bash(~/.claude/skills/prr/scripts/forge-gh:*)",
    "Bash(\"$SKILL_DIR\"/scripts/setup-review.sh:*)",
    "Bash(\"$SKILL_DIR\"/scripts/post-review.sh:*)",
    "Bash(\"$SKILL_DIR\"/scripts/source-b-clock.sh:*)",
    "Bash(\"$SKILL_DIR\"/scripts/prr-fanout.sh:*)",
    "Bash(\"$SKILL_DIR\"/scripts/source-c.sh:*)",
    "Bash(\"$SKILL_DIR\"/scripts/forge-gh:*)",
    "Edit(/tmp/pr-*-review.json)"
  ]) as $new
  | .permissions.allow = ((.permissions.allow // []) + ($new - (.permissions.allow // [])))
' "$F" > "$TMP" && mv "$TMP" "$F"
jq '.permissions.allow' "$F"
```

Restart Claude Code if it does not pick the change up live. The scope is
limited to the prr scripts and the `pr-<N>-review.json` payload file under
`/tmp` (throwaway space). Three rule forms are installed because Claude Code's
permission matcher compares the command string literally — it does not expand
`~`, `$HOME`, or `$SKILL_DIR` before matching, so a rule only fires when its
form matches how the command is written. SKILL.md tells the agent to invoke
each script by its absolute path, taken from the skill's base directory, so
the absolute-path rules are the ones that normally match. The tilde rules cover
an agent that copies the `~/.claude/skills/prr/...` examples in SKILL.md
literally, and the path-independent `$SKILL_DIR` rules cover any custom
invocation that uses that form.

Two notes:

- Invoke the helper scripts **bare** - do not pipe them through `tee` or
  redirect their output. A pipeline makes Claude Code match each segment of
  the command separately, so the un-allow-listed `tee` (or redirect) segment
  re-triggers a prompt even though the script itself is allowed. Both scripts
  already write their re-readable artifacts to `/tmp`, so there is nothing to
  capture. Two matcher gotchas for the payload-write rule: (1) it must be an
  `Edit(...)` rule, not `Write(...)` - `Edit` rules cover every file-writing
  tool (Write, Edit, NotebookEdit), while `Write(...)` rules match nothing and
  only emit a startup warning; and (2) use a single-slash absolute path, since a
  leading double slash (e.g. `//tmp/**`) silently fails to match `/tmp/...`.
- These rules only silence the **permission** prompts. The "post this review?"
  question at the end of every review is a deliberate safety gate, not a
  permission prompt - it cannot (and should not) be allow-listed away. prr
  never writes to GitHub until you say so.

## Claude Code: running under the sandbox (optional)

With Claude Code's sandbox on (`sandbox.enabled`), shell commands can only
write to the project and the temporary folder (all of `/tmp` on Linux, only
`/tmp/claude` on macOS), and only reach allow-listed hosts. Some prr
steps cannot work inside it, so add their scripts to
`sandbox.excludedCommands`, which runs them outside the sandbox:

- `setup-review.sh` and `post-review.sh` create and remove the review
  worktree with `git worktree add` / `remove`. Those write the repo's
  `.git/worktrees`, which the sandbox keeps read-only. `post-review.sh` also
  appends to the run log under `~/.local/state/prr`.
- `prr-fanout.sh` opens terminal panes or windows.
- `source-b.sh` and `source-c.sh` run an outside model through pi, opencode
  or codex, which need their own network access and state.
- `forge-gh` runs the `gh` commands the agent issues itself (CI checks, the
  head re-check, a linked issue) with your `gh` or `tea` login, which the
  sandbox hides. It runs reads only and refuses anything else
  (`scripts/gh_readonly.py`), so excluding it does not let the agent post,
  approve, merge or print a token: only `post-review.sh` posts.

`source-b-clock.sh` writes its timing stamps to `/tmp/pr-<N>-*`. That works
inside the sandbox on Linux, but on macOS only `/tmp/claude` is writable, so
it is excluded too (on Linux the exclusion is harmless). Run this yourself (in Claude Code, prefix it with
`!`: the sandbox does not let Claude write your settings file):

```bash
F=~/.claude/settings.json
[ -f "$F" ] || echo '{}' > "$F"
TMP=$(mktemp)
jq --arg h "$HOME" '
  ([ "setup-review.sh", "post-review.sh", "prr-fanout.sh", "source-b.sh", "source-b-clock.sh", "source-c.sh", "forge-gh" ]
   | map("\($h)/.claude/skills/prr/scripts/\(.) *", "~/.claude/skills/prr/scripts/\(.) *")) as $new
  | .sandbox.excludedCommands = ((.sandbox.excludedCommands // []) + ($new - (.sandbox.excludedCommands // [])))
' "$F" > "$TMP" && mv "$TMP" "$F"
jq '.sandbox.excludedCommands' "$F"
```

Notes:

- Both path forms are needed for the same reason as the allow-list above:
  the match is literal and `~` is not expanded. A `~/...` entry alone does
  not exclude a run invoked by its absolute path, and the run then fails
  inside the sandbox at `git worktree remove`.
- Every command in a call must match for the exclusion to apply, which is
  one more reason to invoke the scripts bare.
- Do not shorten the entries to a leading wildcard such as
  `*/prr/scripts/setup-review.sh *`. That would also match any script of the
  same name anywhere on disk and let it run outside the sandbox.
- Excluding a command does not approve it: the allow-list above still
  decides whether it runs without a prompt.
- The excluded scripts make their own calls to GitHub, Slack and Jira from
  outside the sandbox, so those hosts do not need to be on your network
  allowlist for them. The same goes for `forge-gh`, which makes the agent's
  own `gh` calls.
- On macOS, `gh` and other Go programs currently fail TLS verification inside
  the sandbox (`x509: OSStatus -26276`), a known Claude Code issue. The
  agent's `gh` calls go through the excluded `forge-gh`, so they are not
  affected.
- **Forgejo / Gitea** ([below](#forgejo--gitea-opt-in-prr_forgejo_hosts)):
  set `PRR_FORGEJO_HOSTS` in the settings' `env`, not only in your shell
  profile. A session started without it gets `PRR_FORGEJO_HOSTS=...` written
  in front of the script, and an excluded command matches only when the
  script comes first, so the run stays sandboxed and cannot reach the forge.
  The forge's host does not need to be in `sandbox.network.allowedDomains`:
  every call to it comes from an excluded script.

  ```bash
  jq '.env.PRR_FORGEJO_HOSTS = "git.example.com"' ~/.claude/settings.json
  ```

### No unsandboxed commands during a review

A review reads text the PR's author wrote: the body, the diff, the comments.
None of it should be able to talk the model into running a command outside the
sandbox, so a review never sets `dangerouslyDisableSandbox`. SKILL.md says so,
and a hook enforces it: SKILL.md's frontmatter registers
`scripts/sandbox-guard.py` for Bash calls, from when `/prr` starts.

- It denies any unsandboxed call until `post-review.sh` prints
  `cleanup verified`. After that an interactive session can step outside the
  sandbox again, with the usual permission prompt. A new `setup-review.sh`
  run starts the guard again.
- In a fan-out pane (`PRR_FANOUT_PANE` set, also by any other launcher that
  runs reviews unattended) the guard stays on for the rest of the session.
- The "review over" marker is kept in the skill's `.guard/` folder, which the
  sandbox cannot write, so a sandboxed command cannot fake it.
- With the sandbox off, there is nothing to guard: every command already runs
  with your full access.
- Skill hooks do not run for subagents. Source B on the `codebase-analyst`
  agent has no shell, but Source C, and Source B's `general-purpose`
  fallback, do. To cover them as well, set `sandbox.allowUnsandboxedCommands`
  to `false` in the settings of the session that runs the review (for
  example a `--settings` file the review's pane starts with). Claude Code
  then ignores `dangerouslyDisableSandbox` in every agent; excluded commands
  still run outside the sandbox.

The guard depends on prr's own sandbox-escaping steps being in
`sandbox.excludedCommands`, `forge-gh` included (above): without that, a
sandboxed step that needs a login fails, and the review says so and stops.

## Using it

With a full PR URL, from any directory:

```
/prr https://github.com/owner/repo/pull/583
```

Or, from inside the PR's own repository, just `/prr 583`.

No PR yet? `/prr branch` reviews the branch checked out in the current
directory, `/prr branch ~/work/myrepo base=develop` another one against a base
you name. See [Branch review mode](#branch-review-mode).

## The workflow

| Step | What happens |
|------|--------------|
| 1. Setup | Resolves the PR, checks it out under `/tmp/pr-<N>-wt` (local worktree, or standalone checkout if the repo is not cloned), gathers the diff, description, and prior review threads. |
| 2. Dual-source review | Your primary review runs alongside a background security agent. |
| 3. Synthesize | Findings merged, de-duplicated, ranked blocker / notable / nit. Findings an existing reviewer already raised move to a "concurred" list - no duplicate inline comment, named once in the summary body instead. |
| 4. Draft comments | One inline comment per finding; when a fix is obvious and small, the comment carries a `suggestion` block so you can accept it with GitHub's "Commit suggestion" button. A decisive verdict is chosen — APPROVE (no blockers) or REQUEST_CHANGES (at least one blocker); COMMENT only when the change is too unclear to decide and needs author input. |
| 5. Approval gate | You see every comment verbatim and the verdict, then pick from a select menu: approve as recommended / approve with no nits / comment only. REQUEST_CHANGES and re-reviews get their own options, and re-reviews add "report only". The prompt's built-in choices cover discussing it first. Nothing is posted yet. See [The approval gate](#the-approval-gate). |
| 6. Post & clean up | Your pick is submitted (or nothing is, if you chose report only). The worktree and temp artifacts are removed either way. Optionally reacts on the PR's chat-channel post (see [Optional: chat reaction](#optional-chat-reaction-on-the-pr-post)). |

### The approval gate

Step 5 is the one you interact with, so it is worth knowing what to expect.
The gate is asked through Claude Code's `AskUserQuestion` tool, so you **pick
an option** instead of typing an answer. Arrow keys and `Enter` work in any
renderer; clicking a row with the mouse additionally needs [fullscreen
rendering](https://code.claude.com/docs/en/fullscreen) (`/tui fullscreen`) on
Claude Code v2.1.208 or later. What you are offered depends on the verdict:

| Verdict | Options |
|---|---|
| `APPROVE` | approve as recommended / approve with no nits / comment only, no approval |
| `REQUEST_CHANGES` | request changes as recommended / comment only, do not block |
| `COMMENT` | post the comment review / change to APPROVE / change to REQUEST_CHANGES |
| Re-review | the same, plus **report only** (post nothing), since posting nothing is a normal re-review outcome |

The tool appends two choices of its own below a separator: **Chat about this**
and **Type something**. Either one posts nothing — you discuss first, and the
menu comes back afterwards, revised if the discussion changed anything. `prr`
deliberately does not add its own "chat" entry, because it would show up twice.

**If your host has no `AskUserQuestion`** (an older Claude Code, or a
non-Claude-Code install such as Cursor) the gate degrades to the same options
as a plain numbered list you answer with a digit, with a "Chat about this"
entry written in by hand since there is no built-in one to inherit. Seeing a
list you have to type into, rather than one you arrow through, means you are
on that path and not that something is broken.

Whatever you pick, cleanup still runs. `post-review.sh` removes the worktree
and the `/tmp/pr-<N>-*` artifacts and then checks its own work, ending with
`cleanup verified: ...` or `cleanup INCOMPLETE, still present: <paths>`.

**If the author pushes while you are reviewing, the run stops rather than
posting.** A review is a statement about specific code, so approving a head
you never read is the one failure worth being strict about. The head is
re-checked before the payload is built, and `post-review.sh` refuses to post
when the payload's `commit_id` is no longer the live head. Recovering means
re-running `setup-review.sh`, reading the commits that landed, and going back
through the gate against the new head; the menu pick you already made does not
carry over. There is no override flag, and the script no longer retargets a
stale review to the new head on GitHub's 422 (it used to, which is exactly how
an approval could land on unread commits).

**The gate waits for the security agent** (`PRR_SOURCE_B_TIMEOUT`)

The primary review pass usually finishes first. The gate does not open then --
it opens when the background security agent returns, because otherwise you get
asked to approve a set of findings, and then asked again when the agent lands
with something the primary pass missed. The second ask is the problem: your
first answer was given against findings you had been told were complete, so it
cannot carry over, and the review you approved is not the review that would be
posted.

While it waits, the primary pass keeps verifying its own findings rather than
idling.

That wait is bounded, because an agent can also just never answer -- a stalled
stream, a terminal API error, or a reply that comes back as a preamble with no
report in it. A stub gets one resume (its context is intact, so resuming
recovers the work where re-running from scratch would throw it away). A death
does not. Past the cap, the review proceeds from the primary pass alone and
says so, naming which of the three happened, since "died", "stubbed twice" and
"still running at the cap" say different things about whether the missing pass
is worth re-running later.

- `PRR_SOURCE_B_TIMEOUT` — how long the gate waits for the security agent, in
  seconds; default `900` (15 minutes); `0` = wait indefinitely. A non-numeric
  or negative value logs a notice and falls back to the default rather than
  silently disabling the wait, since a typo that reads as an expired budget
  would quietly make every review single-source.

```bash
export PRR_SOURCE_B_TIMEOUT=900   # be more patient on large diffs
export PRR_SOURCE_B_TIMEOUT=0     # never give up on the agent
```

For calibration, agent runs on real PRs have landed between roughly 100 and
300 seconds, so the default leaves a wide margin. Raising it costs nothing
except the wait itself; lowering it below about 300 makes single-source reviews
routine, which defeats the point of having two passes.

**Source B's model** (`PRR_SOURCE_B_MODEL`). Unset, Source B runs on its agent
type's own model. `export PRR_SOURCE_B_MODEL=sonnet` runs it on a cheaper one:
B reads code against known patterns, and Source A still verifies everything it
reports. Setup prints the model it will use on a `source B model:` line.

**Opt-in Source C** (`/prr C <PR>`, `PRR_SOURCE_C_MODEL`)

Source A reads the diff for correctness and Source B hunts security problems,
so both look at the changed lines. Source C has a different job:
what the change does to the system after it merges. Its brief walks eight
lenses, and each must end in a finding or a note of what was checked:

1. Claims in the PR body, commit messages, comments and docs, tested against
   the code.
2. Time: schedules, windows, TTLs, alarm periods, the first run after deploy.
3. Rollout: deploy order, first deploy, backfills, rollback, what CI never
   builds.
4. Data shapes: empty, partial, duplicated, negative and malformed inputs,
   and output that looks healthy when it is not.
5. Consumers outside the diff.
6. Tests: would each one fail if its production line were reverted?
7. House rules (CLAUDE.md, AGENTS.md and the like) and helpers it duplicates.
8. Platform behaviour the change assumes.

It pays off most on a self-review, where Source A shares the author's
assumptions. It costs about as much as Source B, so it is opt-in everywhere
by default. `export PRR_SOURCE_C_SELF_REVIEW=on` runs it on every self-review
without asking, on `PRR_SOURCE_C_MODEL` (which `/prr C <PR>` also uses); add
`noC` to skip it for one run. On anyone else's PR it stays opt-in. The old
`PRR_SELF_REVIEW_C=<model>` still works when the new setting is unset.

On a self-review with a Claude model, Source C also probes instead of only
reading (`scripts/source-c-probes.md`), at `xhigh` effort with a 40-minute
budget. In its own throwaway checkout it reverts each new test's production
line and runs the test, runs it on empty input, searches the repo for other
instances of the mechanism the change fixes, and builds small fixtures for
risky inputs. A pass that only reads the author's own PR tends to share the
author's assumptions; running things is what finds the sibling bug and the
test that cannot fail. Non-Claude models run read-only, so they skip this.

Pick the model per review:

```bash
/prr C=sonnet 1880                        # a Claude model: a subagent, no extra cost
/prr C=ollama/glm-5.3:cloud 1880          # anything else: through pi, read-only
export PRR_SOURCE_C_MODEL=ollama/glm-5.3:cloud   # the model a bare `C` uses
```

prr does not care where the report comes from: both paths use the same brief
(`scripts/source-c-brief.md`) and output contract, and Claude verifies every
Source C finding in the code before it reaches the gate, whatever the pass
claimed. The gate names the findings only Source C raised, so you can see
whether it earns its keep. It is never on by default: an outside model costs
money per review and receives the diff.

- A non-Claude model runs in an outside agent harness, so it can open files
  and search the code instead of seeing only the diff: [pi](https://www.npmjs.com/package/@earendil-works/pi-coding-agent),
  [opencode](https://opencode.ai) or [codex](https://github.com/openai/codex),
  in that order of preference. `PRR_PASS_HARNESS=pi|opencode|codex` picks
  one; unset, the first one installed is used. The model has to be one the
  harness knows (pi: `~/.pi/agent/models.json`; opencode: a provider in its
  config; codex: `ollama/<tag>` goes through the local Ollama, anything else
  to codex's own provider).
- Every harness runs the model **read-only, with no shell and no network**,
  from a directory prr creates, never from the PR's worktree:
  - pi: only the read, grep, find and ls tools.
  - opencode: a `prr-readonly` agent that denies everything but reading. prr
    checks that the agent loaded before running and refuses otherwise, and
    never passes `--auto`.
  - codex: `-s read-only`, its OS sandbox: any command the model runs can
    read but not write or reach the network. The PR's `AGENTS.md` is ignored.

  Why not the worktree: opencode and codex read config and instructions from
  the directory they start in, so a PR could ship an `opencode.json` that
  gives the "read-only" agent a shell. That was tried against opencode
  2.0.24 and worked; its environment overrides for config were ignored.
- Every run gets a closed stdin. Thinking (`PRR_PASS_THINKING`) defaults to
  `high`, except `off` for a local Ollama model: local Gemma 4 thinking
  without a budget ran 690 s through pi and returned nothing, and reported
  in 40 s with it off. A run under 30 seconds (`PRR_PASS_MIN_SECONDS`) or an
  empty report counts as failed, not returned.
- `PRR_SOURCE_C_TIMEOUT` bounds the wait like `PRR_SOURCE_B_TIMEOUT`.
- The gate tags every finding with its sources (`[A]`, `[B]`, `[C]`, `[A+C]`)
  and ends with a Sources block: per source, the model, seconds, findings
  raised and kept, and every finding only that source raised ("only C:
  none" when that is the answer), with the reason for each one dropped.
- The posted review's `prr-meta` marker records `source_c`, the model, its
  seconds and the counts (`c_found`, `c_only`, `c_kept`, `c_only_kept`), so
  whether Source C earns its cost can be read off posted reviews; older
  markers are unchanged.
- From two trials on one PR (Ollama cloud, pay as you go, 2026-10-14):
  glm-5.3 cost $1.91 for a whole review and found one real point the Claude
  passes missed; kimi-k2.7-code cost $1.44 and both its findings were wrong.
  A Source C pass alone costs less than a whole review, but budget a dollar
  or so per run.

## Parallel multi-PR review (`PRR_FANOUT`)

Reviewing a batch (say a colleague's eight open PRs)? Pass several at once and
`prr` can fan them out into a grid of interactive sessions:

```
/prr 101 102 103 104
```

A multi-PR run opens **one window** with one pane per PR, each pane running
`/prr` on a single PR. You review and **approve each post in its own pane** — the
approval gate is never bypassed. As each review finishes, its pane closes; when
the last one closes you get a consolidated rollup back in the original session.

**tmux is the recommended backend, and the one `prr` uses by default.** It is the
most stable and proven path: portable across terminals, with a free auto-tiling
grid. You do **not** need to opt in — when `PRR_FANOUT` is unset, a multi-PR run
fans out with tmux automatically, as long as `tmux` is on your `PATH` and a
graphical session is available. Set `PRR_FANOUT=off` to force sequential review
instead.

- **`PRR_FANOUT=tmux`** (the default) — one terminal running **tmux** with a
  tiled pane per PR. `PRR_FANOUT=true` and the legacy `PRR_TMUX_FANOUT=true` are
  aliases for it.

The other backends are **reference implementations** — drop the tmux layer and
drive a terminal's own splitting directly. They are kept mainly as a worked
example for anyone who wants to extend the fan-out to a terminal that is not in
the tmux backend's detection list. They are **not** the recommended path; reach
for one only if tmux genuinely does not fit your setup:

- **`PRR_FANOUT=wezterm`** — **wezterm-native** panes, no tmux (Linux only). See
  [the wezterm-native backend](#wezterm-native-backend-prr_fanoutwezterm) below.
- **`PRR_FANOUT=terminator`** — **Terminator-native** panes via a generated
  layout, no tmux (Linux/X11). Native GTK with focus-follows-mouse and
  mouse-resizable panes; finished panes self-close after a short grace period.

The skill routes through `scripts/prr-fanout.sh`, which resolves `PRR_FANOUT` and
hands off to the matching `scripts/prr-fanout-<backend>.sh`.

The wait between approvals is a plain shell sleep loop, so an idle batch (you
walked away) costs **no tokens** — only the active reviews do.

**One PR in the background.** A long review would otherwise block the session
you started it from. Add `bg` (or `background`, `fan-out`, `fanout`) and even a
single PR goes to its own pane, while your session waits in the background and
stays free for other work:

```
/prr bg 1818
/prr silent bg 1818
```

The pane is an ordinary single-PR review with the approval gate; the rollup
arrives in your session when it finishes. The keyword composes with `silent` in
any order, and with several PRs it changes nothing.

**This assumes a graphical desktop session** (Linux X11/Xwayland or Wayland, or
macOS), because the panes have to be visible for you to approve them. Over SSH
or headless, or when the selected backend's tools are missing, the fan-out
refuses and the PRs are reviewed **one at a time** instead (the normal single-PR
flow per PR). A single-PR run without `bg` ignores `PRR_FANOUT` entirely; with
`bg` it follows the same checks and, when they fail, reviews in your session.

**The fan-out also needs bash >= 4** (the backends use associative arrays);
single-PR reviews do not. This bites on **macOS**, which still ships bash 3.2 as
`/bin/bash`, so `#!/usr/bin/env bash` picks 3.2 whenever a newer bash sits later
on your `PATH` — and Homebrew's `bash` is often exactly that. `prr-fanout.sh`
handles it: it looks for a bash >= 4 (`/opt/homebrew/bin/bash`,
`/usr/local/bin/bash`, `/usr/bin/bash`) and hands that interpreter to the
backend explicitly, since exec'ing the backend by path would just re-resolve its
shebang back to 3.2. If it cannot find one, the fan-out declines and the PRs are
reviewed one at a time — `brew install bash` is the fix.

Tune (or opt out) via environment:

- `PRR_FANOUT` — controls fan-out for multi-PR runs:
  - **unset** (default) — auto: fan out with **tmux** when `tmux` is on `PATH`
    and a graphical session is present, otherwise review sequentially. No opt-in
    needed to get the tmux fan-out.
  - **`off`** (also `none` / `false` / `0`) — force **sequential** review; never
    fan out, even with tmux installed.
  - **`tmux`** — force the tmux backend (`true` and the legacy
    `PRR_TMUX_FANOUT=true` are aliases).
  - **`wezterm`** / **`terminator`** — use a reference backend instead (see the
    backend list above). Single-PR runs ignore `PRR_FANOUT` entirely.
- `PRR_FANOUT_COMMAND` — the slash command each pane runs before its PR ref;
  default `/prr`. Lets a skill layered on prr reuse the fan-out. Only a slash
  command plus plain words is accepted.
- `PRR_AGENT_CLI` — the agent binary each pane runs; default `claude`. Set it
  to another harness's CLI, e.g. `opencode`. Whatever it is, the command must
  stay **interactive**: the fan-out depends on each pane stopping at the
  approval gate and waiting for a person.
- `PRR_AGENT_ARGS` — extra argv spliced in between the CLI and the quoted
  prompt, e.g. `--prompt` (pairs with `PRR_AGENT_CLI=opencode`, so a pane runs
  `opencode --prompt "/prr 1818"`). Both variables are validated like
  `PRR_FANOUT_COMMAND` (plain words/flags only), and a non-interactive or
  auto-approve flag (`--auto`, `-p`/`--print`, `--dangerously-skip-permissions`,
  `opencode run`) is rejected, since any of those means nobody is at the gate.
- `PRR_FANOUT_TIMEOUT_MINS` — global wall-clock cap on the run; default `240`
  (4h). `0` disables the cap (safe, since waiting is token-free). On timeout the
  launcher stops, reports which PRs are still open, and **leaves your in-progress
  panes alone** (it prints the `tmux attach` command to finish them by hand).
- `PRR_FANOUT_TERMINAL` — force the terminal, skipping detection. On **Linux**
  the auto-detection order is `tilix`, `terminator`, `wezterm`, `kitty`,
  `gnome-terminal`, `x-terminal-emulator` (the desktop default via
  `update-alternatives`), then `xterm`. On **macOS** the order is **Warp** when you
  started from it (`$TERM_PROGRAM` is `WarpTerminal`), then **iTerm2**, then the
  built-in **Terminal.app** — macOS apps are not on `PATH`, so detection asks
  LaunchServices (`osascript -e 'id of app "iTerm"'`), which resolves a bundle id
  without launching anything. Set this to any app name (e.g. `Ghostty`, `WezTerm`,
  `Alacritty`) to override. **iTerm2 is driven through AppleScript**
  (`create window with default profile`) so the batch always lands in a new
  **window**: handing iTerm2 a `.command` file via `open` lets its own "open files
  in" preference decide, and on a default install that is a *tab* in the window you
  are already working in — which also means the resize escape below resizes that
  window rather than a fresh one. Every other macOS app is spawned with
  `open -b <bundle-id>` when the name resolves and `open -a <name>` when it does
  not, opened on the attach command with a Terminal-style resize escape; if the app
  ignores that, the window just opens at its default size. The AppleScript path
  needs macOS Automation permission for iTerm2 on first use (detection does not —
  `id of app` only queries LaunchServices without controlling the app); if it is
  denied or iTerm2's AppleScript support is off, prr falls back to `open`
  automatically. **Warp** gets a new **tab** in the current window instead: its
  `warp://` URIs cannot run a command, so prr writes a Tab Config
  (`~/.warp/tab_configs/prr-fanout-<pid>.toml`, removed when the batch ends)
  that attaches and exits, and opens it with `warp://tab_config/prr-fanout-<pid>`.
  The tab closes when the panes finish; a new window would stay open after its
  last tab closed. No resize escape is sent, so `PRR_FANOUT_GEOMETRY` does not
  apply to Warp. If no client attaches within 10 seconds, prr falls back to `open`, whose tab
  stays open after the batch, since Warp runs the `.command` inside its own shell.
- `PRR_FANOUT_GEOMETRY` — size of the spawned window as `COLSxROWS`; default
  `160x50`, or `120x40` when there is only one PR (`/prr bg <PR>`).
  On Linux it is applied via the terminal's geometry flag
  (`tilix`/`terminator`/`gnome-terminal` `--geometry=`, `xterm` `-geometry`); on macOS
  iTerm2 has `columns`/`rows` set directly on the new window, and every other app
  self-resizes with a terminal escape that Terminal.app honors.
  Terminals that ignore the escape (or other Linux terminals) open at their
  default size — the panes still tile evenly and re-tile if you resize the
  window. `wezterm` has no geometry flag, so the size is applied through its
  `--config initial_cols`/`initial_rows` overrides instead, and `kitty` through
  `-o initial_window_width`/`initial_window_height` in cells (with
  `remember_window_size=no`, or it reuses its last window's size). Bump it for big
  batches so the tiled panes stay readable (e.g. `220x60` for a 3x3 grid of
  eight).
- `PRR_FANOUT_GEOMETRY_SINGLE` — the window size for a single-PR fan-out
  (`/prr bg <PR>`) only, as `COLSxROWS`. Unset, one PR uses `PRR_FANOUT_GEOMETRY`
  if that is set, else `120x40`.

Notes: `gnome-terminal` runs its command in a background server, so depending on
your profile's "When command exits" setting the window may linger after the
panes close; `wezterm`, `tilix`, `kitty`, and `xterm` close cleanly. On **macOS** Terminal.app leaves
the spawned window on "[Process completed]" when the panes finish (the panes
always close inside tmux regardless). To have it close automatically, set
Terminal's shell-exit action once, then relaunch Terminal:

```bash
defaults write com.apple.Terminal ShellExitAction -int 1   # 1 = close if clean; 2 = always close
```

If that key does not take on your macOS version, set it in the GUI instead:
Terminal → Settings → Profiles → Shell → "When the shell exits" → "Close the
window". Bare PR numbers must be run from inside the PR's repo (as usual); full
PR URLs work from anywhere.

### wezterm-native backend (`PRR_FANOUT=wezterm`)

On a **wezterm** daily driver you can drop the tmux layer entirely. Set
`PRR_FANOUT=wezterm` and a multi-PR run hands off to `prr-fanout-wezterm.sh`,
which drives wezterm directly via `wezterm cli` instead of running tmux inside a
window. Everything else is identical: one window, one pane per PR, the approval
gate intact, panes closing as each review finishes, then the same rollup.

It opens its **own** isolated gui instance (`wezterm start --class prr-fanout-<pid>
--always-new-process`) and addresses it only through that instance's private gui
socket, so your existing wezterm windows are never touched. Panes are tiled into a
near-square grid (`cols = ceil(sqrt(N))`); a finished pane's space is absorbed by
its sibling with **no rebalance-on-close** (these runs last minutes, so survivors
just getting bigger is fine, and not re-tiling avoids yanking panes around mid-read).

This backend is **Linux-only** — not because wezterm is (it runs fine on macOS),
but because the backend's launch + isolation mechanics are: it detaches the gui
with `setsid` (absent on macOS) and locates the new instance's socket under the
XDG runtime dir. On macOS, use `PRR_FANOUT=tmux`, which drives wezterm just fine.
`PRR_FANOUT_TIMEOUT_MINS`, `PRR_FANOUT_GEOMETRY` and `PRR_FANOUT_GEOMETRY_SINGLE`
apply the same way; the
geometry sizes the window via wezterm's `initial_cols`/`initial_rows`. Smoke-test
it with `PRR_FANOUT=wezterm /prr test-mode 1 2 3 4 5`.

**Smoke-testing the fan-out.** `/prr test-mode <N> <N> ...` (e.g. `/prr test-mode
1 2 3 4 5 6`) runs the whole launcher **without invoking Claude**: it opens the
tiled window and each pane mocks a review by writing its result file (staggered,
so panes close one by one), letting you verify the spawn, layout, sizing,
pane-close, and rollup quickly. It bypasses the enable gate (no `PRR_FANOUT`
needed) and defaults to the `tmux` backend; prefix `PRR_FANOUT=wezterm` to
smoke-test the wezterm-native backend instead.

## Re-review mode

When a PR author pushes fixes, run `/prr` on the same PR again. It detects
your earlier prr review and switches to an **incremental re-review**:

- It does **not** repeat the full two-pass review.
- It looks only at the commits pushed since your review and marks each prior
  finding **Fixed / Partially fixed / Not addressed / No longer applies /
  Unclear**, and sorts the author's reply to each (see
  [JEB](#jeb-just-evidence-buddy)).
- It checks what a merge of the base branch changed around the PR's files
  (`scripts/base-drift.py`): every changed path the PR's files mention, by
  path, file name or name stem, deletions first. A PR whose own files did
  not change can still break when the merge deletes a file it reads.
- It reads CI on the new head and says whether your earlier review still
  counts or was dismissed.
- It proposes an updated verdict (e.g. APPROVE once every blocker is
  resolved).
- When the commits since your review add scope you never reviewed, it
  recommends **Full review now** at the gate, which runs the full review in
  the same session (nothing is posted first) instead of signing off on code
  a re-review cannot vouch for.

To force a full fresh review of an already-reviewed PR (say, after a major
rework), add `full`: `/prr full <PR>`, or `/prr full C=opus <PR>` to run all
three passes. It works in a fan-out batch too.

## Auto policy: posting without the gate (`PRR_AUTO_POLICY`)

By default every review stops at the approval gate. An auto policy lets some
reviews post without it, from the narrowest case up to none at all:

| `PRR_AUTO_POLICY` | posted without the gate | everything else |
|---|---|---|
| `off` (default) | nothing | the gate |
| `merge-only` | an APPROVE re-approving a push that only merged the base branch or resolved conflicts with it | the gate |
| `hybrid` | merge-only, plus an APPROVE of a re-review, or of a small change outside sensitive paths | the gate |
| `full` | every review: APPROVE with no blockers, otherwise the findings as COMMENT or REQUEST_CHANGES | no gate |
| `comment` | every review, never as an APPROVE | no gate |

```bash
export PRR_AUTO_POLICY=merge-only   # your own /prr runs
```

`/prr auto=<level> <PR>` overrides it for one run (and `auto=<level>` passes
through a fan-out batch). A harness that runs prr unattended sets its own
level per review in the environment, e.g. `PRR_AUTO_POLICY=full` for a run
nobody watches.

The scripts enforce it, not the model. `setup-review.sh` records the level
and the facts it rests on for the head under review (`/tmp/pr-<N>-auto.json`,
from `scripts/auto_policy.py`) and, above `merge-only`, prints an
`auto policy:` block; only then does the skill read [`auto.md`](./auto.md),
its instructions for this (`merge-only` needs none: SKILL.md's re-review
section covers its one case, so it runs like any other review). A
payload marked `"gate": "auto"` that the level and those facts do not allow
is refused by `check-payload.py`, and nothing is posted.

- **Small** means at most `PRR_AUTO_SMALL_MAX_LINES` added plus deleted lines
  (default 150), under 100 files, and no changed path matching
  `PRR_AUTO_SENSITIVE_RE`, a case-insensitive regex whose default covers
  auth, secrets, permissions, payments, tenancy, migrations, CI workflows,
  Terraform, Dockerfiles and `.env` files. A small change also needs the
  security pass (Source B) to have completed.
- **A re-review** qualifies when something was pushed since your review and
  the verdict is APPROVE. One whose new commits add scope you never read goes
  to the gate, which recommends a full review.
- **Never without the gate:** a REQUEST_CHANGES or COMMENT below `full`, a
  thread reply (an author's question or disagreement), or anything on a
  self-review, which posts nothing anyway.
- **Loop cap.** `full` and `comment` post every round with nobody at the
  gate, so after `PRR_AUTO_MAX_LOOPS` re-review loops on one PR (default 2)
  the next run posts a short handoff note (`post-review.sh --handoff`) and
  later runs stop, leaving the PR to a person.
- **Recorded.** A review posted without the gate carries
  `gate=auto auto_rule=<rule>` in its `prr-meta` marker, and the run log line
  gets `"gate": "auto"` and `"auto_rule"` (`merge-only`, `small`, `rereview`,
  `full`, `comment`, or `handoff`), plus `basis`: `user` when it re-approves
  an approval you gave at the gate after a push dismissed it (often just a
  merge of main), `auto` or `none` when the policy decided. So `gate=auto`
  alone overstates what the policy approved; prrstat counts the two apart
  ("re-sign"). A review that went through the gate logs
  `"gate": "user"`, and at `merge-only` or `hybrid` a `"gate_reason"` saying
  why it could not skip it (e.g. "not a small change: 212 changed lines, over
  150", or the review's own "a thread needs an answer"). Both record
  `auto_policy`, the level in force.

`PRR_REAPPROVE_CONFLICT_FIX=1`, the older setting, still means `merge-only`
while `PRR_AUTO_POLICY` is unset.

### The merge-only re-approval

You approve a PR, then the author merges main into it (resolving any
conflicts), and the push usually dismisses your approval. Nothing you
approved changed, yet the re-review would wait at the gate. At `merge-only`
and above it re-approves on its own, and only in that case:

- `scripts/conflict-fix.py` checks the hard limits: your last review is an
  approval (still standing, or dismissed by the push), something was pushed
  since, no check that passed then fails now (running checks are ignored, and
  so is one already failing at your approval), and the PR touches the same
  files.
- It replays your approved version onto the new base with a 3-way merge and
  tags each file against the new head: `clean` (identical), `resolved`
  (conflicts filled only from either side), `new-lines` or `differs`.
- The model classifies that evidence as a merge or conflict fix, not one, or
  unclear. Only a fix posts, as a bare APPROVE with
  `reapproved=conflict-fix` in the `prr-meta` marker; anything else is the
  ordinary re-review, which names the reason.
- `check-payload.py` refuses such a re-approval unless the evidence found the
  PR eligible at the same head, and it carries no inline comments or replies.

## JEB: Just Evidence, Buddy

A review is full of small decisions that are really multiple choice: is this
ticket criterion done, was that finding fixed, is the author's reply a fix,
a plan or a pushback? Left as prose, those calls drift from one review to the
next and can't be counted. JEB turns them into typed checks: a fixed set of
answers, one answer per item, and evidence for every answer.

| Check | When | Answers |
|---|---|---|
| Ticket acceptance criteria | every review with a linked Jira ticket or GitHub issue | done / partly / missing / unclear |
| Earlier findings | re-reviews | fixed / partly / open / no longer applies / unclear |
| Author replies to those findings | re-reviews | fixed / deferred (with a plan) / disagrees / question / none |
| New comments from others | just before every gate | re-read with `setup-review.sh --threads` (which also clears the chat `:eyes:`) |

**Reading the Jira ticket.** With `JIRA_BASE_URL`, `JIRA_EMAIL` and
`JIRA_API_TOKEN` set (an [Atlassian API token](https://id.atlassian.com/manage-profile/security/api-tokens)),
`setup-review.sh` reads the linked ticket over REST with a hard 30 second limit
and writes its summary, status, acceptance criteria and description to
`/tmp/pr-<N>-ticket.txt`; past the limit the review goes on without it. Without
them, the model uses the Atlassian MCP, which can hang for minutes; it is told
to move on after about 30 seconds.

The rule that gives it its name: **no evidence, no answer.** "Done", "fixed"
or "no longer applies" without a `file:line` (or a cited reply from the
author) is recorded as "unclear", and an honest unclear is treated as the
useful answer, not a failure. What happens next follows from the answer:

- Missing or partly done criteria become findings, quoting the criterion.
- Unclear criteria become **questions** to the author ("can you confirm ...?"),
  never claims. They are usually things the code can't show, like a
  dashboard setting or a deploy step, and the author is the one person who
  can answer.
- A deferral with a concrete plan (a follow-up PR, a ticket) gets no repeat
  comment. A disagreement or a question gets a thread reply drafted at the
  gate, never a restated finding.
- Nothing from JEB blocks on its own or overrides your pick at the gate.

**Inspired by Jev.** [Jev](https://docs.typesafe.ai/) is TypeSafe AI's
"System One" model: instead of generating text, it answers typed questions
(yes/no, multiple choice, a score) with calibrated probabilities. Its
[cookbooks](https://docs.typesafe.ai/cookbooks), especially
[classification using confidence](https://docs.typesafe.ai/cookbooks/classification_using_confidence.md),
make the case for narrow questions with fixed answers and for falling back
to something safer when the answer is uncertain. JEB borrows that shape, but
the model already doing the review answers the questions, so there is no
extra service, no subscription, and no code sent anywhere it wasn't already
going. What it gives up is the calibrated probability; the evidence rule
and the explicit "unclear" stand in for it. JEB is not affiliated with
TypeSafe AI.

Every answer is recorded as a count, never as text, in the review's hidden
`prr-meta` marker (`ac_*`, `prior_*`, `reply_*`; see
[Good to know](#good-to-know)), so you can tally how often criteria were
missing or findings stayed unclear across all your reviews:

```bash
gh api --paginate repos/OWNER/REPO/pulls/N/reviews \
  --jq '.[].body | capture("<!-- prr-meta (?<m>[^>]*) -->").m'
```

## Self-review mode

When the PR author is you, `prr` auto-detects a **self-review**. It runs the
same full two-pass review as a normal run, but it is **report-only**: you get
the ranked findings and a proposed verdict in the chat and nothing is posted
back to the PR. (GitHub does not let you approve your own PR anyway, and the
point is a fresh zero-knowledge read of your own work.) Self-review takes
precedence over re-review.

A self-review also writes the full report to **`/tmp/prr-findings-<PR>.md`**,
with a header naming the PR, the head sha reviewed, and whether the pass was
dual-source. Findings on your own unmerged branch are a worklist rather than
something you read once, so they should not live only in chat scrollback where
they scroll away mid-fix. The file survives the end-of-run cleanup on purpose:
cleanup removes `/tmp/pr-<PR>-*`, and this is `prr-`-prefixed, the same trick
`/tmp/prr-fanout-<PR>.result` uses. Nothing ever deletes it for you, so clear
out old ones yourself if they pile up.

## Branch review mode

`/prr branch [<dir>] [base=<ref>]` reviews the commits on a local git branch
that has no PR yet: the same full pass as a self-review, report-only, with no
GitHub or Slack calls. `<dir>` is any directory inside the work tree (default
the current one), so a linked worktree works too.

- **Base.** `base=<ref>` if you give one. Otherwise setup fetches `origin`
  (best-effort; it says whether that worked) and uses the first of
  `origin/HEAD`, `origin/main`, `origin/master`, `main`, `master` that exists.
  The diff runs from the merge base, so commits the base gained after the
  branch started are not in it.
- **What is reviewed.** Committed work only, at the branch head, in a detached
  worktree like a PR's. Uncommitted changes are reported, not reviewed. The
  description the review checks is the branch's commit messages, and a ticket
  key in the branch name (`ABC-123-add-widget`, `feature/ABC-123-x`) counts as
  the linked ticket.
- **The key.** A number in the 9000000 range, derived from the repository path
  and branch name, stands in for the PR number, so every `/tmp/pr-<N>-*`
  artifact, the Source B and C runners and the clock work unchanged. The same
  branch always gets the same key. The report is `/tmp/prr-findings-<key>.md`.
- **Nothing to post.** `post-review.sh <key>` only cleans up, and refuses a
  payload. There is no CI to read and no thread to re-check; fan-out (`bg`) is
  not supported.

A branch with no commits ahead of the base exits 3 and creates nothing. Under
the Claude Code sandbox, setup needs the same unsandboxed `git worktree add`
as a PR review run from inside its repo.

## Silent (stealth) mode

```
/prr silent 1266
```

Reviews the PR without your team seeing it happen. Silent mode changes nothing
about what can reach GitHub — the approval gate still runs, and if you approve
posting, the review lands in full with its inline comments and verdict — but the
chat post gets no `:eyes:` when the review starts, no outcome reaction when it
lands, and no threaded summary reply. Useful when you want to read something
over before it becomes a visible review-in-progress, or when the channel does
not need a running commentary of everything you look at.

`silent` goes first, mirroring `test-mode`. `/prr 1266 silent` and the
script-level `--silent` work too.

It composes with the multi-PR fan-out: `/prr silent 1292 1293` makes every
review in the batch stealthy. The skill hands it to the router as
`prr-fanout.sh silent <PR> <PR>`, which re-adds it to each pane's own `/prr`
call, so the panes are individually silent rather than trusting the launcher to
suppress anything on their behalf.

This is not a fourth mode. It composes with all three, and it never overrides
the approval gate: whatever you pick there still decides what reaches GitHub,
including declining to post at all. The only thing silent changes is what
reaches chat.

Two details worth knowing:

- **It sticks for the whole review.** `setup-review.sh --silent` records the
  choice in `/tmp/pr-<N>-silent`, and `post-review.sh` reads it back rather than
  needing the flag again. That matters because the two run far apart, and the
  failure modes are lopsided: forgetting at setup leaves a stray `:eyes:`, while
  forgetting at post announces your verdict and a summary in the thread. The
  marker is cleared on any non-silent run of the same PR and swept by cleanup.
- **Self-review already implies it.** Reviewing your own PR posts nothing back,
  so there is nothing to announce. The scripts write the same marker for
  self-review as for `--silent` and treat them as one rule, so you never need to
  ask for both.

Clearing an existing `:eyes:` still happens under stealth. Removing a reaction
only ever takes a signal away, and skipping it would strand the marker from an
earlier ordinary review of the same PR on the post permanently.

If you want every review silent, just leave `PRR_CODE_REVIEWS_CHANNEL` unset —
the whole chat integration is opt-in already.

## Optional: chat reaction on the PR post

If your team announces each PR in a chat channel (with the GitHub pull URL),
`prr` can react on that post to mirror the review outcome:

- review starts -> `:eyes:`
- review reaches the approval gate -> `:eyes:` removed, so a run waiting on your
  answer (say you are away from the keyboard) does not keep others from reviewing
- APPROVE -> `:white_check_mark:`
- COMMENT or REQUEST_CHANGES -> `:speech_balloon:`
- nothing posted (gate declined, self-review, re-review report-only) -> no reaction
- [silent mode](#silent-stealth-mode) -> no reaction and no thread reply, even
  though the review itself could be posted to GitHub

It is fully opt-in and a no-op unless both of these are set in the environment:

- `SLACK_BOT_TOKEN` — a Slack **user** OAuth token (`xoxp-...`). The env var
  keeps this name, but the token is a user token so the reaction and threaded
  reply appear as **you**, not a bot. It needs the user scopes `reactions:write`,
  `chat:write`, and history access for the channel (`channels:history` for a
  public channel, `groups:history` for a private one); the account that owns the
  token must be a member of the channel. See
  [Creating the Slack app](#creating-the-slack-app) below for the step-by-step.
- `PRR_CODE_REVIEWS_CHANNEL` — the channel ID to search (e.g. `C0XXXXXXX`)

With either one unset, prr posts nothing to Slack. Whenever a posted review's
thread reply does not reach Slack (not configured, post not found, or a Slack
error), prr prints the reply at the end of the run (and in the fan-out rollup)
so you can post it by hand. The step is best-effort: if the post is
not found or the chat API errors, it logs a note and never fails the review that
was already posted.

### Creating the Slack app

The chat-reaction step talks to Slack with your own token, so the reaction and
the threaded reply show up as **you**. Create a personal Slack app once and
reuse its token:

1. Go to **https://api.slack.com/apps** and click **Create New App -> From
   scratch**. Give it a name (e.g. `prr`) and pick your workspace.
2. Open **OAuth & Permissions** in the left sidebar.
3. Under **User Token Scopes** (the *user* list, not *Bot* Token Scopes), add:
   - `reactions:write` — add and remove the `:eyes:` / `:white_check_mark:` /
     `:speech_balloon:` reactions
   - `chat:write` — post the threaded reply
   - `channels:history` — find the PR post in a public channel
   - `groups:history` — same, for a private channel (skip if your channel is
     public)
4. Scroll up and click **Install to Workspace**, then authorize.
   - **Workspace admin approval:** most workspaces restrict who can install
     apps, so this will likely create a *pending request* rather than install
     right away. Ask a Slack workspace admin/owner to approve it (they do this
     under Slack settings -> Manage apps, or via the approval link Slack emails
     them). The token is not issued until the app is approved and installed.
5. Back on **OAuth & Permissions**, copy the **User OAuth Token** (it starts with
   `xoxp-`).
6. Make sure you are a **member of the channel** you announce PRs in (the token
   can only read history and react where you are present). Copy its channel ID:
   open the channel, click its name, and the ID (`C0XXXXXXX`) is at the bottom of
   the details pane.
7. Export both variables (add them to your shell profile to persist):

   ```bash
   export SLACK_BOT_TOKEN=xoxp-your-user-token
   export PRR_CODE_REVIEWS_CHANNEL=C0XXXXXXX
   ```

That is it — the next `/prr` run signals progress on the matching PR post.

**Keeping the tokens out of your profile (Linux).** An exported token reaches every
process your shell starts, the agent's sandboxed commands included. Instead, store
`SLACK_BOT_TOKEN` and `JIRA_API_TOKEN` in the login keyring, and `setup-review.sh`
and `post-review.sh` read them from there when they are not set
(`scripts/keyring-env.sh`):

```bash
printf '%s' 'xoxp-your-user-token' | secret-tool store --label=SLACK_BOT_TOKEN env SLACK_BOT_TOKEN
printf '%s' 'your-api-token' | secret-tool store --label=JIRA_API_TOKEN env JIRA_API_TOKEN
```

Claude Code's Bash sandbox blocks the D-Bus socket the keyring answers on, so a
sandboxed command cannot read them. The prr scripts run outside it.

## Optional: PR status line (Claude Code)

Show the PR you are currently reviewing on the Claude Code status line, and fall
back to the working directory + git branch when no review is running. Like the
chat reaction, this is fully opt-in and off unless you add one line to your
`settings.json`.

`scripts/prr-statusline.sh` reads the session id Claude Code pipes to a
`statusLine` command and, while a review is in progress, prints the
`prr: reviewing #<PR>` line `setup-review.sh` leaves in `/tmp` (cleared by
`post-review.sh`, on both the posted and declined paths). The verb tracks the
mode, so they are distinguishable at a glance once the setup output has
scrolled away: `prr: reviewing #<PR>` for a full pass, `prr: re-reviewing #<PR>`
for an incremental one, `prr: self-reviewing #<PR>` for your own PR (which
posts nothing back), and `prr: branch-reviewing <branch>` for a branch with no
PR. It is keyed per
session, so parallel fan-out panes each show their own PR. When idle it prints
`~/path (branch) [<model>] <ctx>` instead, e.g.
`~/src/platform (main) [Opus 5] 123k/1M`. The model comes from the status blob's
`display_name` with any trailing parenthetical dropped (`Opus 5 (1M context)`
shows as `Opus 5`), falling back to the raw model id. The context size is Claude
Code's own `context_window` figure (`total_input_tokens` against
`context_window_size`). Claude Code shows a token count above the prompt in some
layouts but not all, so it is included, but only when it fits whole within the
cap: it is the first thing left off, and never a reason to trim the path. It is
also left off when the status blob has no `context_window` block.

In a linked worktree named after its branch (`.worktrees/ABC-1-fix` on branch
`ABC-1+fix` or `ABC-1/fix`), the path shown is the main checkout's: the branch
beside it already says which worktree, so the room goes to the model and the
context size. A worktree named anything else shows its own path.

Both forms are capped at 90 characters by default (override with the
`PRR_STATUSLINE_WIDTH` env var, set the same way as `PRR_FANOUT`). A long path is
trimmed from the left with a leading `...`, so its deep end (a worktree or
project name), the branch and the model stay visible; if the branch and model
alone fill the cap, only they are shown. The review line is trimmed with a
trailing `...`.

While the session is joined to Remote Control, the idle line shows `[RC]`
before the model: `~/src/app (main) [RC] [Opus 5.5] 177k/1M`. Claude Code sends
no such field to a status line, so this reads its session registry
(`$CLAUDE_CONFIG_DIR/sessions/<pid>.json`, default `~/.claude`), where a
session joined to Remote Control carries a `bridgeSessionId`. That file is
Claude Code's own and undocumented: if it is missing or changes shape, the tag
is left off rather than guessed. It needs `jq`; set `PRR_STATUSLINE_RC=0` to
turn it off.

Under either form, a second line shows the open PR for the branch, if any, and
how the last turn went:

```text
PR #123 · ⏱ last turn 47.2s · 8 calls · out 3.1k · new in 12k · cache hit 98%
```

The PR is looked up with `gh pr list --head <branch> --state open` for the branch
on the first line (never `main`, `master` or a detached HEAD), so it stays put
when Claude Code's own footer badge, which follows the session's directory,
drops out. It is coloured by review state: green approved, gold awaiting review,
red changes requested, grey draft. `gh` never runs inside a render: the answer
is cached per repo and branch in `/tmp/prr-statusline-pr-*` for 60 seconds and
refreshed in the background, one lookup at a time, so the first render on a new
branch shows no PR and the next one does. A failed lookup (offline, `gh` not
logged in) keeps the last answer and retries after the same 60 seconds. It
needs `gh`; set `PRR_STATUSLINE_PR=0` to turn it off.

It is read from the session transcript Claude Code names in the status blob, so
it needs no hooks. A turn runs from the last prompt you typed to the last reply;
while one is still running (the transcript ends on a tool call or its result) it
reads `so far` instead of `last turn`. Times show as seconds under a minute,
then `5m50s`, then `1h05m`. `calls` counts the model requests in the
turn, `out` its output tokens, `new in` the input that was not served from the
prompt cache, and `cache hit` the share that was: a low hit rate on a long
session means it is rereading its context. Only the transcript's tail is read,
so it stays fast on very long sessions. It needs `jq`; without it, or on any
error, the line is simply left off. The timings are on by default; set
`PRR_STATUSLINE_TIMINGS=0` to turn them off.

Each part has its own colour, set by an environment variable (the review
line's title keeps your terminal's normal colour):

| Part | Variable | Default |
|---|---|---|
| working directory | `PRR_STATUSLINE_DIR_COLOR` | `73` (teal) |
| branch | `PRR_STATUSLINE_BRANCH_COLOR` | `114` (green) |
| `RC` (Remote Control) | `PRR_STATUSLINE_RC_COLOR` | `81` (sky blue) |
| model | `PRR_STATUSLINE_MODEL_COLOR` | `176` (orchid) |
| context size | `PRR_STATUSLINE_CONTEXT_COLOR` | `179` (gold) |
| timings line | `PRR_STATUSLINE_TIMINGS_COLOR` | `75` (light blue) |
| review line: `prr: <verb>` | `PRR_STATUSLINE_REVIEW_COLOR` | `179` (gold) |
| review line: PR number | `PRR_STATUSLINE_PR_COLOR` | `114` (green) |
| review line: ticket key in the title | `PRR_STATUSLINE_TICKET_COLOR` | `73` (teal) |

Each takes a name (`blue`, `cyan`, `green`, `yellow`, `magenta`, `red`, `white`,
`grey`, or `brightblue` and the other `bright...` names), a 256-colour number
(`0`-`255`), a hex `#rrggbb` on true-colour terminals, or `none` for no colour.
Anything else falls back to no colour. Setting `NO_COLOR` (the common
convention) turns all of them off. Colours do not count against the width cap:
the line is trimmed as plain text first.

Enable it by pointing a `statusLine` command at the bundled script in
`~/.claude/settings.json`:

```jsonc
{
  "statusLine": {
    "type": "command",
    "command": "<SKILL_DIR>/scripts/prr-statusline.sh"
  }
}
```

Or add it non-destructively with `jq` (merges into any existing settings, keeps
your other keys):

```bash
# Single-quoted on purpose: this writes the literal string $HOME into the
# config, rather than expanding it here and baking in an absolute path.
SKILL_DIR='$HOME/.claude/skills/prr'   # adjust for Cursor / project-local installs
SETTINGS="$HOME/.claude/settings.json"
mkdir -p "$(dirname "$SETTINGS")"
[ -f "$SETTINGS" ] || echo '{}' > "$SETTINGS"
tmp="$(mktemp)"
jq --arg cmd "$SKILL_DIR/scripts/prr-statusline.sh" \
   '.statusLine = {type: "command", command: $cmd}' \
   "$SETTINGS" > "$tmp" && mv "$tmp" "$SETTINGS"
```

Claude Code runs a `statusLine` command through a shell, so a literal `$HOME` in
the config is expanded at run time. That is worth preferring over an absolute
path if you use more than one machine: a config carrying `/home/you/...` renders
nothing on a Mac (and vice versa), and it fails silently, because a `statusLine`
command that cannot be found just draws an empty bar. An absolute path that is
already working is fine and needs no change.

If you already have a `statusLine`, that snippet replaces it — merge by hand to
keep custom rendering. Nothing else depends on the config: `setup-review.sh` and
`post-review.sh` always write and clear the tiny session-scoped state file, so if
you never add the `statusLine` block nothing reads it and there is no effect.

## Experimental: review with a local model (`prr-local`)

> **No local model tested so far is accurate enough to trust**
> (`qwen3:8b`, `qwen2.5-coder:7b`, `gemma4:26b-a4b-it-qat` as of 2026-09-30;
> no finding survived checking). Letting Gemma think first (`--think-budget`)
> cut the noise but kept a confident, wrong blocker, and uncapped thinking ran
> for over ten minutes on one file. It is here so a new model can be tried
> without rebuilding the pipeline.

`scripts/prr-local.py` runs a single-source review (no security pass) against
a local [Ollama](https://ollama.com) model. The model's job is kept narrow, and
code handles everything else. It gets one file at a time, with line numbers
already filled in, and its output is held to a JSON schema. Every anchor is
checked against the diff, and the verdict comes from the findings' severities.
It reuses `setup-review.sh` and `post-review.sh`, so posting, the head-sha
check, re-review detection and cleanup behave as in prr.

```
python3 scripts/prr-local.py <PR> [--model TAG] [--silent]         # interactive gate
python3 scripts/prr-local.py <PR> --think-budget 1000 --save-only  # reason first, capped per file
python3 scripts/prr-local.py <PR> --save-only                      # report, save, stop
python3 scripts/prr-local.py <PR> --post-saved APPROVE|APPROVE_BARE|REQUEST_CHANGES|COMMENT|DISCARD [--note TEXT]  # DISCARD posts nothing; --note appends your words
python3 scripts/prr-local.py <PR> --no-model --silent --save-only  # plumbing check, no model
python3 scripts/prr-local.py --selftest
```

The model comes from `--model`, else `$PRR_LOCAL_MODEL`. Every call uses one
context size (`$PRR_LOCAL_NUM_CTX`, default 32768), because Ollama reloads a
model whenever it changes. `--think` lets the model reason before each file's
findings. It is uncapped, so prefer `--think-budget N`, which stops the reasoning
at N tokens and asks for findings from the notes so far. Ollama cloud models
(`gpt-oss:120b-cloud`, `glm-5.3:cloud`) work through the local Ollama: they
ignore `format`, so they get the schema in the system prompt as well, and the
diff leaves the machine, so use one only where that's allowed. gpt-oss can't turn
reasoning off and runs at `low` without `--think`. Every review run
logs to `/tmp/prr-local-<N>.log` as it goes (`tail -f` it; cleanup leaves it
in place). `prr-local/SKILL.md` is for agent harnesses running
a local model. It sits inside this directory, so Claude Code (which finds only
top-level skills) never loads it. Point the harness at that path, and not at
prr's own `SKILL.md`, which is far too long for a local context window.

Before trusting any result, read the `reviewing N file(s)` line. A PR you
already reviewed, with no commits since, reviews zero files and still proposes
APPROVE.

### Running it from an agent harness (pi)

The harness's model only launches the script; the script does the review. The
setup below is for [pi](https://www.npmjs.com/package/@earendil-works/pi-coding-agent)
talking to Ollama, but each piece has an equivalent in other harnesses. pi
suits a local model: its own system prompt is ~1.4k tokens, against ~13k for
prime-agent (the harness this was first wired into, replaced by pi on 2026-10-07), and
every prompt token is read at a few hundred tokens/s on an iGPU.

**1. Make the skill visible.** pi discovers skills in `~/.agents/skills`. Link
this skill there, never prr's own `SKILL.md` (far too long for a local context
window, and written for Claude Code):

```
mkdir -p ~/.agents/skills
ln -s ~/.claude/skills/prr/prr-local ~/.agents/skills/prr-local
```

Then `/prr-local <PR-url>` in pi runs a review. Put the PR in the same message:
a bare `/prr-local` leaves a small model reading the skill and waiting. The
skill's command adds `--save-only --think-budget 400`; ask for another budget,
or none, in the same message. pi also loads the `AGENTS.md` of the directory it
starts in, so start it outside a big repo to keep the prompt small.

**2. Pin the context size.** pi reaches Ollama through its OpenAI-compatible
`/v1` endpoint, which sends no `num_ctx`, so a model serves whatever size Ollama
has already loaded for it, and a prompt that doesn't fit is silently cut short.
Pin it with a Modelfile tag (keep the Modelfile somewhere permanent, to rebuild
the tag):

```
printf 'FROM gemma4:26b-a4b-it-qat\nPARAMETER num_ctx 32768\n' > Modelfile.gemma4-32k
ollama create gemma4-26b-a4b-32k -f Modelfile.gemma4-32k
```

Keep the model entry's `contextWindow` equal to the pin. prr-local.py itself
calls `/api/chat` with `num_ctx` 32768 (`$PRR_LOCAL_NUM_CTX`) on every call to
match, so it reuses the runner pi loaded rather than reloading it.

**3. The model entry in `~/.pi/agent/models.json`.** Gemma 4 thinks by default
even on `/v1`, where Ollama honours only `reasoning_effort: "none"` to stop it
(`think: false` is ignored). pi sends that for its "off" level only when the
entry says the model reasons, accepts an effort level, and maps off to none:

```json
{"providers": {"ollama": {
  "baseUrl": "http://127.0.0.1:11434/v1",
  "api": "openai-completions",
  "apiKey": "ollama",
  "models": [{
    "id": "gemma4-26b-a4b-32k:latest",
    "contextWindow": 32768,
    "maxTokens": 4096,
    "reasoning": true,
    "compat": {"supportsReasoningEffort": true},
    "thinkingLevelMap": {"off": "none"}
  }]
}}}
```

Any non-empty `apiKey` works. pi lists only the models in this file, not
everything Ollama has pulled. The harness model needs no thinking to drive the
skill (the review's own thinking is the script's `--think-budget`), so set
`"defaultThinkingLevel": "off"` in `~/.pi/agent/settings.json`, next to
`"defaultProvider": "ollama"` and `"defaultModel"`. Shift+Tab changes the level
in a session.

## Forgejo / Gitea (opt-in, `PRR_FORGEJO_HOSTS`)

prr reviews GitHub PRs through `gh`. To also review PRs on a Forgejo or Gitea
server, list its host:

```bash
export PRR_FORGEJO_HOSTS=git.example.com   # comma-separated for several
```

A PR on a listed host, given as `https://git.example.com/<owner>/<repo>/pulls/<N>`
or as a bare number inside a clone whose `origin` is on that host, then goes
through `scripts/forge.py` instead of `gh`. Everything else still goes to `gh`,
and with the variable unset prr behaves exactly as before.

`forge.py` answers the `gh` calls prr makes, in `gh`'s shapes, so the rest of
the workflow (the review passes, the approval gate, the payload checks) does
not change. It authenticates with `PRR_FORGEJO_TOKEN`, or with the token of
your [`tea`](https://gitea.com/gitea/tea) login for that host. It needs
`python3` and `jq`; `gh` is not needed for those PRs.

Differences from GitHub, all forced by the API:

- **Threads:** the API has no reply-to, so a reply is posted as a comment on
  the same path, side and line, which the forge shows as one conversation;
  comments read back are grouped into threads the same way.
- **CI** is read from commit statuses (no check runs).
- **Drafts** are PRs whose title starts with `WIP:`.
- **R0, re-approving a conflict fix,** reads GitHub's issue timeline and is not
  available: it reports the PR ineligible and the review runs as usual.
- **No 422 on a moved head:** Forgejo accepts a review against an older
  commit, so the pre-flight head check in `post-review.sh` is the only guard.
  It runs before every post.

Tested against Forgejo 17. Gitea serves the same API and is expected to work,
but is untested.

## Review stats (`prrstat`)

`scripts/prrstat` reads back what prr records: the hidden markers on the
reviews you posted (see [Good to know](#good-to-know)) and the local run log.

```bash
~/.claude/skills/prr/scripts/prrstat                  # your reviews, last 7 days
~/.claude/skills/prr/scripts/prrstat --days 30 --repo OWNER/REPO --verbose
~/.claude/skills/prr/scripts/prrstat --usage          # everyone's reviews in this repo
```

On a terminal it draws a dashboard: verdicts, which tool posted each review
(`prr`, `auto:<rule>` for one posted without the gate, `no-tool`), rounds per
PR, authors, how the reviews ran (mode, fan-out, `PRR_TRIGGER`, the sources
that returned) and time to the gate versus time waiting on you, plus the JEB
counts. Self-reviews post nothing, so they come from the run log and cover
only this machine. `--plain` (or a pipe) prints a text summary, `--json` the
same for scripts, and `--hide-auto` counts reviews posted without the gate
as plain prr, for output you share. `--usage` lists every reviewer of the
repo's PRs in the window, how many of their reviews ran prr, and how far
behind prr's default branch (`PRR_UPSTREAM`, default `sjwoodr/prr`) the
version their latest review recorded is. It needs `gh`, logged in; link it
onto your `PATH` to run it as `prrstat`.

With [`PRR_FORGEJO_HOSTS`](#forgejo--gitea-opt-in-prr_forgejo_hosts) set, it
also reads your reviews on each listed host, with the same token `forge.py`
uses, and counts them with GitHub's. A forge PR's repo is `HOST/OWNER/REPO`, so
a number that exists on both stays two PRs, and `--repo HOST/OWNER/REPO` reads
that host only. A PR migrated from GitHub whose author has no account on the
forge shows the forge's ghost user, unless the migration kept the original
login. A host that fails is skipped with a warning, and so is GitHub when a
host is listed, so a forge-only setup works without `gh`. A `tea` login on a
host the variable leaves out gets a warning, since its reviews would be
missing. `--usage` reads the forge when the current directory's `origin` is on
a listed host, or with `--repo HOST/OWNER/REPO`.

## Requirements

- **Claude Code**, or **Cursor** (2.4+) — `prr` uses the portable `SKILL.md`
  format both support (see [Cursor](#cursor) above for the sub-agent caveat)
- **GitHub CLI (`gh`)**, authenticated against an account with access to the
  repo (for Forgejo/Gitea PRs instead: `python3`, `jq`, and a `tea` login or
  `PRR_FORGEJO_TOKEN`; see [Forgejo / Gitea](#forgejo--gitea-opt-in-prr_forgejo_hosts))
- **ripgrep (`rg`)** — recommended for code search; the skill falls back to
  `grep` if it is not installed
- A full PR URL works from **any directory** — the skill fetches the PR from
  GitHub when you do not have the repo cloned. A bare PR number must be run
  from inside the PR's own git repository.
- A **graphical desktop session** (Linux X11/Xwayland or Wayland, or macOS) plus
  the selected backend's multiplexer — **tmux** for `PRR_FANOUT=tmux`, **wezterm**
  for `PRR_FANOUT=wezterm` — optional, only for the parallel multi-PR fan-out.
  Without them, multi-PR runs review sequentially instead.

### Installing a fan-out backend

Only needed if you want the parallel fan-out (`PRR_FANOUT`); single-PR review
needs neither.

**tmux** (default backend) is in the standard repos:

```bash
brew install tmux                  # macOS
sudo apt install tmux              # Ubuntu/Debian
```

**wezterm** is *not* in Ubuntu's default repos — on macOS it is a Homebrew cask,
on Ubuntu/Debian you add WezTerm's apt repository first:

```bash
# macOS
brew install --cask wezterm

# Ubuntu/Debian (official apt repo)
curl -fsSL https://apt.fury.io/wez/gpg.key | sudo gpg --yes --dearmor -o /usr/share/keyrings/wezterm-fury.gpg
echo 'deb [signed-by=/usr/share/keyrings/wezterm-fury.gpg] https://apt.fury.io/wez/ * *' | sudo tee /etc/apt/sources.list.d/wezterm.list
sudo chmod 644 /usr/share/keyrings/wezterm-fury.gpg
sudo apt update
sudo apt install wezterm
```

If you would rather not add the repo, WezTerm also ships as a Flatpak
(`flatpak install flathub org.wezfurlong.wezterm`) or an AppImage / `.deb` from
its [GitHub releases](https://github.com/wezterm/wezterm/releases). (The
wezterm backend is Linux-only; on macOS use `PRR_FANOUT=tmux`, which drives
wezterm too.)

## Bundle contents

```
prr/
├── SKILL.md              # the workflow definition Claude follows
├── auto.md               # the auto policy's instructions, read only when one is on
├── README.md             # this file
├── LICENSE               # MIT license
└── scripts/
    ├── setup-review.sh   # worktree + artifacts + full/self/re-review detection; --branch for a local branch
    ├── post-review.sh    # submit the review and clean up
    ├── source-b-clock.sh # bounds how long the gate waits for Source B (and C)
    ├── clear-stamps.sh   # setup: drops run stamps an earlier review's cut-off cleanup left
    ├── source-b.sh       # Source B in an outside harness, for harnesses with no subagent tool
    ├── source-c.sh       # opt-in Source C in pi, opencode or codex (non-Claude models)
    ├── source-c-brief.md # Source C's brief, shared by the pi and subagent paths
    ├── source-c-probes.md # self-review addendum: probes for the Claude subagent path
    ├── pass-common.sh    # shared read-only runner (pi, opencode, codex) for source-b.sh and source-c.sh
    ├── check-payload.py  # the rules post-review.sh enforces before posting
    ├── auto_policy.py    # opt-in: when a review may post without the gate (PRR_AUTO_POLICY)
    ├── conflict-fix.py   # opt-in: evidence for re-approving a merge or conflict fix
    ├── forge.py          # opt-in: Forgejo/Gitea backend, answers prr's gh calls (PRR_FORGEJO_HOSTS)
    ├── forge-env.sh      # opt-in: routes gh to forge.py for listed hosts, sourced by the scripts
    ├── forge-gh          # the read-only gh commands SKILL.md runs by hand: gh, or forge.py for a Forgejo PR
    ├── gh_readonly.py    # forge-gh's check: refuses any gh command line that is not a read
    ├── sandbox-guard.py  # Claude Code hook (SKILL.md frontmatter): no unsandboxed commands in a review
    ├── base-drift.py     # re-review: paths a base merge changed that the PR mentions
    ├── jira-ticket.py    # linked Jira ticket over REST, 30 s limit (JIRA_BASE_URL/EMAIL/API_TOKEN)
    ├── prr-statusline.sh # optional: Claude Code status line (opt-in via settings.json)
    ├── prr-fanout.sh     # optional: multi-PR fan-out router (PRR_FANOUT=tmux|wezterm)
    ├── prr-fanout-tmux.sh    # backend: tiled tmux panes (portable; default)
    ├── prr-fanout-wezterm.sh # backend: wezterm-native panes, no tmux (Linux only)
    ├── prr-fanout-common.sh  # shared helpers sourced by both fan-out backends
    ├── prr-local.py      # experimental: single-source review by a local Ollama model
    ├── prrstat           # stats from the review markers and the run log (GitHub and listed forge hosts)
    └── slack_react.py    # optional: react on the PR's chat post (opt-in via env)
prr-local/
└── SKILL.md              # the prr-local skill, for agent harnesses on a local model (link it into ~/.agents/skills)
```

## Good to know

- **Nothing posts without your approval** unless you turn on an
  [auto policy](#auto-policy-posting-without-the-gate-prr_auto_policy). The
  gate is hard, and you can edit or drop any comment before posting.
- Reviews post under **your** GitHub identity; `prr` is a personal reviewer's
  aid, not a bot account.
- Each posted review ends with two hidden HTML comments. `<!-- prr -->` is how
  re-review mode finds your earlier review. `<!-- prr-meta ... -->` records the
  prr version that posted it (`v=4b42fcc`, the checkout's short commit, with a
  `+` when it has local edits; left out when prr is not a git checkout), the
  mode, what happened to the security pass (`source_b=returned`, `timeout`,
  `failed`...), whether it ran in a fan-out pane (`fanout=1`), `reapproved=conflict-fix` on a re-approval posted without the
  gate (see above), `gate=auto auto_rule=<rule>` on any review posted without
  the gate and `auto_policy=<level>` whenever an auto policy is on, what the
  conflict-fix check made of a re-review when it
  ran (`cf=ineligible-checks`, or `cf=conflict-fix` / `not` / `unclear` with
  `cf_clean=6 cf_resolved=1 cf_new=0 cf_differs=0`), seconds per
  pass (`a_s`, `b_s`), the run split at the approval gate (`gate_s` from the
  start to the gate, `wait_s` from the gate to the post, taken from when the
  drafts file was written; `total_s` is both), and two checks as counts:
  - `ac=6 ac_done=4 ac_partly=1 ac_missing=0 ac_unclear=1`: the linked
    ticket's acceptance criteria, each checked against the diff. With nothing
    to check it says why: `ac=no-ticket`, `ac=no-criteria` (the ticket has
    none) or `ac=unread` (a ticket is linked but could not be fetched).
  - `prior_fixed=3 prior_partly=1 prior_open=1 prior_moot=0 prior_unclear=1`
    (re-reviews only): what became of each finding from the last review.
  - `reply_fixed=1 reply_deferred=1 reply_disagrees=0 reply_question=0 reply_none=0`
    (re-reviews only): how the author answered each of those findings.

  For later metrics:

  ```bash
  gh api --paginate repos/OWNER/REPO/pulls/N/reviews \
    --jq '.[].body | capture("<!-- prr-meta (?<m>[^>]*) -->").m'
  ```

  They are hidden only from rendering; anyone reading the raw body sees them.
- **A local run log** covers what GitHub never sees: a self-review, a declined
  gate, a `PRR_POST=off` trial. Every run that went through setup appends one
  JSON line to `~/.local/state/prr/runs.jsonl` (under `$XDG_STATE_HOME` when
  set): the PR, the mode, the outcome (`posted`, `not-posted`, `blocked`),
  for a posted review whether the gate passed it (`"gate": "user"`) or the
  auto policy did (`"gate": "auto"`, with `auto_rule`; through the gate at
  `merge-only` or `hybrid`, `gate_reason` says why), which sources started
  and finished, `sources` (1 to 3, or 0 for a re-review,
  which runs none), and seconds per pass. It is read from the clock stamps,
  just before cleanup removes them; a run whose start stamp is gone still
  gets its line, with the timings null. Set `PRR_RUN_LOG` to another path, or
  to `off`. It is local to the machine: reviews run on another computer are in
  that computer's log.

  A review started by a tool rather than a person can say so: set
  `PRR_TRIGGER` (lowercase letters, digits and `-`, e.g. `watch` for a
  scheduled watcher) and it is recorded as `trigger=` in the `prr-meta` line
  and `trigger` in the run log, so stats can count those reviews apart.

  ```bash
  jq -r '"\(.mode) \(.sources)"' ~/.local/state/prr/runs.jsonl | sort | uniq -c
  ```

## Author and license

Author: Steve Woodruff (@sjwoodr)

Licensed under the MIT License — see [`LICENSE`](./LICENSE).
