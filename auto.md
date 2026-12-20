<!--
  prr — Author: Steve Woodruff (@sjwoodr)
  Licensed under the MIT License. See the LICENSE file in this skill directory.
-->

# prr auto policy: when a review skips the gate

Read this only when `setup-review.sh` printed an `auto policy:` block. It
changes one thing: whether the approval gate (step 5, R3) asks, or the review
is posted without it. Everything before the gate stays exactly as SKILL.md
says: Source A, Source B (and C), verification, drafts, acceptance criteria,
the moved-head rule. An unverified finding is still dropped, never posted.

The level comes from `auto=<level>` in the arguments for one run (strip it
like `silent` and pass `--auto=<level>` to `setup-review.sh`, and again on
every re-run of setup in this review), else from `PRR_AUTO_POLICY`:

| level | posted without the gate | everything else |
|---|---|---|
| `off` (default) | nothing | the gate |
| `merge-only` | an APPROVE re-approving a push that only merged the base branch or resolved conflicts with it (R0) | the gate |
| `hybrid` | merge-only, plus an APPROVE of a re-review, or of a small change outside sensitive paths | the gate |
| `full` | every review: APPROVE with no blockers, otherwise the findings | no gate at all |
| `comment` | every review, never as an APPROVE | no gate at all |

The scripts hold you to this, not your judgment: `check-payload.py` refuses a
payload marked `"gate": "auto"` that the level and setup's facts for this
head (`/tmp/pr-<N>-auto.json`) do not allow. A refusal is not something to
argue with or route around: post it through the gate instead.

## The `action:` line

- `review` - carry on with the review.
- `stop` (full and comment only) - nothing pushed since your last review, or
  the PR was already handed off to a person. Run the cleanup-only
  `post-review.sh <PR>`, report the reason in one line, and end.
- `handoff` (full and comment only) - the PR used up its re-review loops
  (`PRR_AUTO_MAX_LOOPS`, default 2). Run
  `~/.claude/skills/prr/scripts/post-review.sh --handoff <PR>`: it posts a
  short note that a person takes it from here, and cleans up. Report it in one
  line and end.

## merge-only and hybrid: only a qualifying APPROVE skips the gate

**merge-only:** only R0. When R0 classifies the push as a merge or conflict
fix, post the re-approval as R0 says, with `"gate": "auto"`. Everything else
goes through the gate as usual. Setup prints no `auto policy:` block at this
level, since SKILL.md's R0 says all of it.

**hybrid:** R0 the same way, and also any review that meets all of these:

1. The setup block says `re-review: yes` (a re-review with a push since your
   last review) or `small change: yes` (a first review of a change of at most
   `PRR_AUTO_SMALL_MAX_LINES` added plus deleted lines, default 150, under 100
   files, with no path matching `PRR_AUTO_SENSITIVE_RE`).
2. Your verdict is `APPROVE`: no verified blocker is open, and no acceptance
   criterion is missing.
3. For a small change, Source B returned, or was skipped because every file
   is plain prose. A Source B that failed or timed out means the gate.
4. For a re-review, the push is not "too big to sign off on from a
   re-review" (R3): new scope you never read goes through the gate, which
   recommends a full review.
5. Nothing needs a thread reply: an author who disagrees with a finding or
   asks a question gets an answer at the gate, not from an unattended post.

When all hold, do everything the gate does except ask: re-read the threads
(`setup-review.sh --threads`), fold in anything new, save the drafts to
`/tmp/pr-<N>-draft.json`, and print the findings, the drafted comments, the
acceptance-criteria check, the Sources block and the verdict, as the gate
shows them, then one line `auto policy: posting without the gate (<rule>)`
(`small`, `rereview` or `merge-only`). Then step 6 (or R4): re-check the
head, build the payload as usual with `"event": "APPROVE"`, the drafted
inline comments (non-blocking ones ride along), no `replies`, and
`"gate": "auto"`, and run `post-review.sh`.

When any fails, show the gate exactly as SKILL.md says, with one line before
the verdict: `auto policy: gate (<which condition failed>)`, so the user sees
why it stopped. Leave `gate` out of a payload posted through the gate, and put
the same few words in it as `"gate_reason"` (e.g. "a thread needs an answer",
"the push is too big for a re-review"): the run log records why the gate was
shown, and a launcher can show it.

## full and comment: no gate at all

There may be no one there: never call `AskUserQuestion` and never wait for an
answer. Run the review as the mode says (a full review, or R0-R2 for a
re-review), then pick the event mechanically:

1. Any verified blocker still open (new, or a prior finding not fixed) ->
   `REQUEST_CHANGES`.
2. Otherwise, at `full`, with Source B `returned` or `skipped-prose` (or a
   re-review, which runs none) and no acceptance criterion missing ->
   `APPROVE`.
3. Otherwise -> `COMMENT`.

Notable findings and nits never block; they ride along as inline comments
under whichever event applies. In a re-review, comment only on findings still
open or newly regressed, as R4 says. A re-review whose push is too big to sign
off on runs the full review (R4, "Full review now", with `--auto=<level>`
again if this run's level came from an argument) and posts that.

Still print the findings, the drafted comments and the Sources block as the
gate would show them, and save the drafts to `/tmp/pr-<N>-draft.json`: the
run's output is the only record of what was weighed. Build the payload as
step 6 (or R4) describes, plus `"gate": "auto"`. Never include `replies`: where
prr would answer a disagreement or a question in a thread, say so in one line
of the body and leave the thread to a person. Do not add any note that the
review was unattended. Then `post-review.sh`.

**Head moved** (exit 1, "refusing to post"): do the moved-head steps once
(re-run setup, read what landed, fold it in, decide the event again, post).
If it moves a second time, run the cleanup-only `post-review.sh <PR>` and
report that the PR is still moving; the next run picks it up.

End with one line: the PR, the event, the inline-comment count and the
`cleanup verified:` line.

A self-review posts nothing at any level: setup prints no policy block for it.

## What gets recorded

A review posted without the gate carries `gate=auto auto_rule=<rule>
basis=<basis>` in its `prr-meta` marker, and the run log line
(`~/.local/state/prr/runs.jsonl`) gets `"gate": "auto"`, `"auto_rule"`
(`merge-only`, `small`, `rereview`, `full`, `comment`, or `handoff` for the
loop-cap note) and `"basis"`, what the review rests on, from setup's facts:

- `user`: an earlier approval of yours on the PR was decided by a person (at
  the gate, or without prr). A push dismissed it, often only a merge of the
  base branch, and this review re-signs that decision.
- `auto`: every earlier approval of yours was itself posted without the gate.
- `none`: no earlier approval (a first look, or a re-review after you asked
  for changes). The policy decided alone.

**Reading the record:** `gate=auto` alone does not mean the policy decided.
Under merge-only or hybrid, most auto approvals are re-approvals with
`basis=user`: you approved at the gate, someone merged main, and the
re-review signed your approval again. Count "approved by the policy" from
`basis` `none` or `auto`. prrstat does this, and for reviews from before
`basis` existed it works the basis out from your earlier reviews of the PR. A review posted through
the gate logs `"gate": "user"`, and at `merge-only` or `hybrid` also
`"gate_reason"`: the first condition the facts rule out (a COMMENT or
REQUEST_CHANGES, not a small change, the security pass did not complete),
else the payload's own `gate_reason`. Both record `auto_policy`, the level in
force. A harness that runs prr unattended can show "auto-approved" from
`"gate": "auto"` with `"event": "APPROVE"`.

## Settings

- `PRR_AUTO_POLICY` - `off` (default), `merge-only`, `hybrid`, `full` or
  `comment`. `auto=<level>` overrides it for one run. The older
  `PRR_REAPPROVE_CONFLICT_FIX=1` means `merge-only` while this is unset.
- `PRR_AUTO_SMALL_MAX_LINES` - the largest small change, in added plus
  deleted lines (default 150).
- `PRR_AUTO_SENSITIVE_RE` - a case-insensitive regex over changed paths; any
  match means not small. The default covers auth, secrets, permissions,
  payments, tenancy, migrations, CI workflows, Terraform, Dockerfiles and
  `.env` files.
- `PRR_AUTO_MAX_LOOPS` - re-review loops at `full` or `comment` before the
  handoff note (default 2).
