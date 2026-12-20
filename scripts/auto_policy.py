#!/usr/bin/env python3
"""auto_policy.py -- when a review may be posted without the approval gate.

  auto_policy.py level [<argument>]
  auto_policy.py setup <pr-number> --level L --source S --me LOGIN --head SHA
  auto_policy.py rule <pr-number> <payload.json>
  auto_policy.py gate-reason <pr-number> <payload.json>

PRR_AUTO_POLICY (or `/prr auto=<level>` for one run) picks a level:

  off         the default: every review stops at the gate.
  merge-only  an APPROVE skips the gate only when the push since your
              approval merged the base branch or resolved conflicts with it
              (R0, held to conflict-fix.py's evidence).
  hybrid      merge-only, plus an APPROVE of a re-review, or of a small change
              (at most PRR_AUTO_SMALL_MAX_LINES added plus deleted lines, under
              100 files, no path matching PRR_AUTO_SENSITIVE_RE) once the
              security pass completed. Anything else stops at the gate.
  full        no gate: APPROVE when nothing blocks and the security pass
              completed, otherwise the findings as COMMENT or REQUEST_CHANGES.
  comment     no gate, never approves: the findings as COMMENT or
              REQUEST_CHANGES.

full and comment post every review without a person, so they stop after
PRR_AUTO_MAX_LOOPS (default 2) re-review loops on one PR and post a handoff
note instead. PRR_REAPPROVE_CONFLICT_FIX=1 is the older spelling of
merge-only and counts only while PRR_AUTO_POLICY is unset.

`level` prints "<level> <source>". `setup` (setup-review.sh runs it) writes the
facts for this head to /tmp/pr-<N>-auto.json and prints the `auto policy:`
block. `check()` is what check-payload.py refuses with: a payload with
"gate": "auto" (or a conflict-fix "reapproved") must qualify under the level
and those facts. `rule` prints the rule a checked payload went out under, for
prr-meta and the run log: merge-only, small, rereview, full or comment, or
nothing for a review that went through the gate. `gate-reason` prints, for a
review posted through the gate at merge-only or hybrid, why it could not skip
it, for the run log. The facts also hold `basis` (see basis()), which
post-review.sh records beside the rule: whether a review without the gate
re-signs an approval you gave at the gate, or the policy decided.

Author: Steve Woodruff (@sjwoodr)
SPDX-License-Identifier: MIT
"""
import json
import os
import re
import sys

LEVELS = ("off", "merge-only", "hybrid", "full", "comment")
GATELESS = ("full", "comment")      # post every review without a person
CONFLICT_FIX = ("merge-only", "hybrid", "full")  # run conflict-fix.py (R0)
DEFAULT_SENSITIVE = (r"auth|login|session|token|secret|credential|password|permission|polic(y|ies)"
                     r"|iam|rbac|acl|crypto|payment|billing|ledger|money|tenant|migration"
                     r"|\.github/workflows/|\.tf$|\.tfvars$|dockerfile|\.env")
B_DONE_SMALL = ("returned", "skipped-prose")
B_DONE_FULL = ("returned", "skipped-prose", "rereview")
HANDOFF_MARKERS = ("<!-- prr-handoff -->", "<!-- prr-auto-handoff -->")


def truthy(v):
    return (v or "").strip().lower() in ("1", "on", "true", "yes")


def resolve(arg=None, env=None):
    """(level, source, warning) from a per-run argument, then the environment."""
    env = os.environ if env is None else env
    if arg:
        raw, source = arg, "argument"
    elif env.get("PRR_AUTO_POLICY", "").strip():
        raw, source = env["PRR_AUTO_POLICY"], "PRR_AUTO_POLICY"
    elif truthy(env.get("PRR_REAPPROVE_CONFLICT_FIX")):
        raw, source = "merge-only", "PRR_REAPPROVE_CONFLICT_FIX"
    else:
        return "off", "default", ""
    level = raw.strip().lower()
    level = {"none": "off", "0": "off", "false": "off", "no": "off", "merge": "merge-only"}.get(level, level)
    if level not in LEVELS:
        return "off", source, f"auto policy '{raw}' from {source} is not one of {', '.join(LEVELS)}; using off"
    return level, source, ""


def json_stream(text):
    """Every JSON value in text: `gh api --paginate` writes one array per page."""
    dec, i, out = json.JSONDecoder(), 0, []
    while True:
        while i < len(text) and text[i].isspace():
            i += 1
        if i >= len(text):
            return out
        v, i = dec.raw_decode(text, i)
        out.extend(v if isinstance(v, list) else [v])


def load(path, default=None):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def small_facts(files, env):
    try:
        max_lines = int(env.get("PRR_AUTO_SMALL_MAX_LINES") or 150)
    except ValueError:
        max_lines = 150
    lines = sum(int(f.get("additions") or 0) + int(f.get("deletions") or 0) for f in files)
    out = {"ok": False, "lines": lines, "files": len(files), "max_lines": max_lines, "sensitive": []}
    try:
        sens = re.compile(env.get("PRR_AUTO_SENSITIVE_RE") or DEFAULT_SENSITIVE, re.I)
    except re.error as e:
        out["why"] = f"PRR_AUTO_SENSITIVE_RE is not a valid regex ({e}), so nothing counts as small"
        return out
    out["sensitive"] = [f.get("path", "") for f in files if sens.search(f.get("path", ""))][:5]
    if not files:
        out["why"] = "no changed files listed"
    elif len(files) >= 100:
        out["why"] = f"{len(files)}+ files"
    elif lines > max_lines:
        out["why"] = f"{lines} changed lines, over {max_lines}"
    elif out["sensitive"]:
        out["why"] = "sensitive paths: " + ", ".join(out["sensitive"][:3])
    else:
        out["ok"], out["why"] = True, f"{lines} changed lines in {len(files)} file(s), no sensitive paths"
    return out


def meta_of(body):
    """A review's prr-meta marker as a dict ({} without one)."""
    m = re.search(r"<!-- prr-meta ([^>]*?) -->", body or "")
    return dict(kv.split("=", 1) for kv in m.group(1).split() if "=" in kv) if m else {}


def gateless_count(mine):
    """Your reviews of this PR posted by a level with no gate at all."""
    n = 0
    for r in mine:
        body = r.get("body") or ""
        meta = meta_of(body)
        if (meta.get("gate") == "auto" and meta.get("auto_policy") in GATELESS) or "<!-- prr-auto -->" in body:
            n += 1
    return n


def unattended(body):
    """Posted without the gate: by an auto policy, or the retired unattended wrapper."""
    return meta_of(body).get("gate") == "auto" or "<!-- prr-auto -->" in (body or "")


def approval(r):
    """An approval, or one dismissed since (a push dismisses a stale approval).
    The forge keeps a dismissed review's verdict (dismissed_state); GitHub
    drops it, and there a dismissal is taken to be an approval's."""
    if r.get("state") == "DISMISSED":
        return (r.get("dismissed_state") or "APPROVED") == "APPROVED"
    return r.get("state") == "APPROVED"


BASES = ("user", "auto", "none")


def basis(earlier):
    """What a review posted without the gate rests on, from your earlier
    reviews of the PR ({state, body, dismissed_state}), recorded as prr-meta's
    `basis`:

      user  an earlier approval of yours was decided by a person: at prr's
            gate, or without prr. The policy re-signed it after a push.
      auto  every earlier approval was itself posted without the gate.
      none  no earlier approval (a first look, or a re-review after changes
            were asked for): the policy decided alone.

    A count of auto-approvals that ignores this reads every merge of main
    into a PR you approved as an approval the policy made."""
    approvals = [r for r in earlier if approval(r)]
    if any(not unattended(r.get("body")) for r in approvals):
        return "user"
    return "auto" if approvals else "none"


def setup_facts(number, level, source, me, head, tmp="/tmp", env=None):
    env = os.environ if env is None else env
    p = lambda name: os.path.join(tmp, f"pr-{number}-{name}")
    view = load(p("view.json"), {})
    try:
        mode = open(p("mode")).read().strip()
    except OSError:
        mode = ""
    try:
        reviews = json_stream(open(p("reviews.json")).read())
    except (OSError, ValueError):
        reviews = []
    # A thread reply is a COMMENTED review with an empty body, not a review.
    mine = [r for r in reviews if (r.get("user") or {}).get("login") == me
            and (r.get("state") != "COMMENTED" or (r.get("body") or "") != "")]
    prior = (load(p("prior-review.json"), {}) or {}).get("review") or {}
    prior_sha = prior.get("commit_id") or ""
    try:
        max_loops = int(env.get("PRR_AUTO_MAX_LOOPS") or 2)
    except ValueError:
        max_loops = 2
    used = max(0, gateless_count(mine) - 1)
    facts = {"pr": int(number), "level": level, "source": source, "mode": mode, "head": head,
             "prior_sha": prior_sha, "action": "review", "reason": "",
             "loops": {"used": used, "max": max_loops},
             "handed_off": any(m in (r.get("body") or "") for r in mine for m in HANDOFF_MARKERS),
             "basis": basis(mine),
             "small": small_facts(view.get("files") or [], env),
             "rereview": {"ok": False, "why": "a first review"}}
    if mode == "re-review":
        facts["rereview"] = ({"ok": True, "why": f"pushed since your review at {prior_sha[:9]}"}
                             if prior_sha and prior_sha != head else
                             {"ok": False, "why": "nothing pushed since your last review"})
    if level in GATELESS and mode == "re-review":
        if facts["handed_off"]:
            facts["action"], facts["reason"] = "stop", "already handed off to a person"
        elif prior_sha == head:
            facts["action"], facts["reason"] = "stop", "nothing pushed since your last review"
        elif used >= max_loops:
            facts["action"], facts["reason"] = "handoff", f"used {used} of {max_loops} re-review loops"
    return facts


def describe(facts, skill_dir):
    level, mode = facts["level"], facts["mode"]
    src = {"argument": "this run's auto= argument", "default": "default"}.get(facts["source"], facts["source"])
    skips = {
        "off": "nothing: every review goes through the gate",
        "merge-only": "an APPROVE re-approving a push that only merged the base or resolved conflicts (R0)",
        "hybrid": "an APPROVE that is a merge-only re-approval, a re-review, or a small change",
        "full": "every review: APPROVE with no blockers once the security pass completed, else the findings",
        "comment": "every review, never as an APPROVE: the findings as COMMENT or REQUEST_CHANGES",
    }[level]
    lines = ["auto policy:",
             f"  level:           {level} ({src})",
             f"  skips the gate:  {skips}"]
    if level == "hybrid":
        s = facts["small"]
        if mode == "re-review":
            r = facts["rereview"]
            lines.append(f"  re-review:       {'yes' if r['ok'] else 'no'}, {r['why']}")
        else:
            lines.append(f"  small change:    {'yes' if s['ok'] else 'no'}, {s['why']}")
    if level in GATELESS:
        lines.append(f"  loops:           {facts['loops']['used']} of {facts['loops']['max']} re-review loops used")
    act = facts["action"] + (f" ({facts['reason']})" if facts["reason"] else "")
    lines.append(f"  action:          {act}")
    lines.append(f"  read:            {os.path.join(skill_dir, 'auto.md')} now, before the review")
    return "\n".join(lines)


def check(payload, facts, mode):
    """Problems with a payload that skips the gate; [] when it qualifies."""
    gate = payload.get("gate")
    reap = payload.get("reapproved") == "conflict-fix"
    if gate not in (None, "auto", "user"):
        return [f'gate is "{gate}"; it is "auto" for a review posted without the gate, else left out']
    if gate == "user" and reap:
        return ['a conflict-fix re-approval skips the gate: gate is "auto" or left out']
    if gate != "auto" and not reap:
        return []
    level = (facts or {}).get("level", "off")
    if level == "off":
        return ["posted without the gate, but the auto policy is off: every review goes through the gate"]
    out = []
    if facts.get("action") != "review":
        out.append(f"the auto policy says {facts.get('action')} ({facts.get('reason')}): post nothing "
                   "(a handoff posts with post-review.sh --handoff)")
    if mode == "self-review":
        out.append("a self-review posts nothing")
    if payload.get("commit_id") != facts.get("head"):
        out.append("commit_id is not the head the auto policy facts were taken at: re-run setup-review.sh "
                   "on the new head")
    if payload.get("replies"):
        out.append("a review posted without the gate carries no thread replies: say it in one line of "
                   "the body and leave the thread to a person")
    event = payload.get("event")
    source_b = payload.get("source_b") or ("rereview" if mode == "re-review" else None)
    if level == "comment":
        if event == "APPROVE" or reap:
            out.append("auto policy comment never approves: post the findings as COMMENT, or "
                       "REQUEST_CHANGES for a blocker")
        return out
    if level == "full":
        if event == "APPROVE" and not reap and source_b not in B_DONE_FULL:
            out.append(f"auto policy full approves only once the security pass completed (source_b is "
                       f"{source_b or 'missing'}): post it as COMMENT")
        return out
    # merge-only and hybrid: only an APPROVE skips the gate.
    if event != "APPROVE":
        out.append(f"at auto policy {level} only an APPROVE skips the gate; a {event or 'missing'} "
                   "event goes through the gate")
        return out
    if reap:
        return out  # check-payload.py holds it to conflict-fix.py's evidence
    if level == "merge-only":
        out.append("auto policy merge-only skips the gate only for a merge or conflict-fix "
                   're-approval ("reapproved": "conflict-fix"); this review goes through the gate')
    elif mode == "re-review":
        if not facts["rereview"]["ok"]:
            out.append(f"not a re-review that may skip the gate: {facts['rereview']['why']}")
    elif mode == "full-review":
        if not facts["small"]["ok"]:
            out.append(f"not a small change ({facts['small']['why']}): this review goes through the gate")
        if source_b not in B_DONE_SMALL:
            out.append(f"a small change skips the gate only once the security pass completed (source_b "
                       f"is {source_b or 'missing'}): go through the gate")
    else:
        out.append(f"mode {mode or 'unknown'} never skips the gate")
    return out


def rule(payload, facts, mode):
    """The rule a payload that passed check() went out under; "" through the gate."""
    if payload.get("gate") != "auto" and payload.get("reapproved") != "conflict-fix":
        return ""
    level = (facts or {}).get("level", "off")
    if payload.get("reapproved") == "conflict-fix":
        return "merge-only"
    if level in GATELESS:
        return level
    return "rereview" if mode == "re-review" else "small"


def said(text, limit=120):
    """A review's own words for the run log: one line, printable, short."""
    text = " ".join("".join(c if c.isprintable() else " " for c in str(text or "")).split())
    return text if len(text) <= limit else text[:limit - 1].rstrip() + "\u2026"


def gate_reason(payload, facts, mode):
    """Why a review posted through the gate did not skip it, in a few words:
    the first condition the level and this head's facts rule out, else the
    one the review named itself in its payload's `gate_reason` (a push too
    big to sign off on from a re-review, a thread that needs an answer).
    "" for a review that skipped the gate, and where no review may skip it:
    level off, full or comment (no gate at all), a self-review."""
    level = (facts or {}).get("level", "off")
    if rule(payload, facts, mode) or level == "off" or level in GATELESS or mode == "self-review":
        return ""
    own = said(payload.get("gate_reason"))
    event = payload.get("event")
    if event != "APPROVE":
        return {"REQUEST_CHANGES": "changes requested", "COMMENT": "a comment, not an approval"}.get(
            event, "not an approval")
    if level == "merge-only":
        return own or "not a merge or conflict-fix re-approval"
    if mode == "re-review":
        if not facts["rereview"]["ok"]:
            return facts["rereview"]["why"]
    elif mode == "full-review":
        if not facts["small"]["ok"]:
            return f"not a small change: {facts['small']['why']}"
        source_b = payload.get("source_b")
        if source_b not in B_DONE_SMALL:
            return f"the security pass did not complete ({source_b or 'missing'})"
    else:
        return f"a {mode or 'unknown'} run never skips the gate"
    return own or "not recorded"


def main(argv):
    here = os.path.dirname(os.path.abspath(__file__))
    if argv[:1] == ["level"] and len(argv) <= 2:
        level, source, warn = resolve(argv[1] if len(argv) == 2 else None)
        if warn:
            print(f"warning: {warn}", file=sys.stderr)
        print(level, source)
        return 0
    if argv[:1] == ["setup"] and len(argv) >= 2:
        number, opts = argv[1], dict(zip(argv[2::2], argv[3::2]))
        facts = setup_facts(number, opts.get("--level", "off"), opts.get("--source", "default"),
                            opts.get("--me", ""), opts.get("--head", ""))
        with open(f"/tmp/pr-{number}-auto.json", "w") as f:
            json.dump(facts, f, indent=1)
        # merge-only lets nothing past the gate but R0's re-approval, which
        # SKILL.md covers in full (setup's `conflict fix:` block starts it), so
        # it prints no block and the run reads no auto.md: the same run as the
        # older PRR_REAPPROVE_CONFLICT_FIX=1. The facts above still record it.
        if facts["level"] != "merge-only":
            print(describe(facts, os.path.dirname(here)))
        return 0
    if argv[:1] == ["rule"] and len(argv) == 3:
        number = argv[1]
        facts = load(f"/tmp/pr-{number}-auto.json")
        try:
            mode = open(f"/tmp/pr-{number}-mode").read().strip()
        except OSError:
            mode = ""
        print(rule(load(argv[2], {}), facts, mode))
        return 0
    if argv[:1] == ["gate-reason"] and len(argv) == 3:
        number = argv[1]
        facts = load(f"/tmp/pr-{number}-auto.json")
        try:
            mode = open(f"/tmp/pr-{number}-mode").read().strip()
        except OSError:
            mode = ""
        print(gate_reason(load(argv[2], {}) or {}, facts, mode))
        return 0
    print(__doc__.split("\n\n")[1], file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
