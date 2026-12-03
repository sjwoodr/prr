#!/usr/bin/env python3
"""prr helper (optional): signal review progress on a PR's chat post.

Some teams post every PR as a one-liner to a chat channel (e.g. a Slack
"#code-reviews" channel) containing the GitHub pull URL. This helper finds that
post and signals review progress on it:

  - when a review STARTS, an :eyes: reaction is added ("someone is reviewing");
  - when it reaches the approval GATE, the :eyes: is removed (the work is done
    and the gate may wait hours on the user);
  - when the review is POSTED, the :eyes: is removed, an outcome reaction is
    added (:white_check_mark: for an approval, :speech_balloon: for feedback),
    and a short plain-language reply is dropped in the post's thread.

All three are independent operations on the same found post, selected by flag:
  --react EMOJI    add a reaction (e.g. eyes, white_check_mark, speech_balloon)
  --unreact EMOJI  remove a reaction (no-op if it was not there)
  --reply TEXT     post TEXT as a threaded reply under the post

Multiple flags may be combined in one call; they run in order unreact -> react
-> reply against the single post the helper locates.

A post that links several PRs (one message announcing a batch) is shared by
every review in it, so no reaction is added there, and the reply is prefixed
with the PR's own line from the post, e.g. "WID-10 Card reminders (#1915): ...".

This step is entirely OPT-IN via environment variables and is a no-op unless both
are set:
  SLACK_BOT_TOKEN          a Slack user OAuth token (xoxp-...; the env var keeps
                           this name, but a user token posts as you, not a bot)
                           with the user scopes groups:history (or
                           channels:history for a public channel),
                           reactions:write, and chat:write (for --reply)
  PRR_CODE_REVIEWS_CHANNEL the channel ID to search (e.g. C0XXXXXXX)

Nothing is hard-coded; with neither var set the skill behaves exactly as before.
Best-effort by design: any failure (missing config, post not found, Slack error)
prints a note and never aborts the review that was already posted. It exits 0,
except that a --reply which was not posted (for any of those reasons) exits
NOT_POSTED, so the caller can hand the text to the user instead.

Usage:
  slack_react.py --repo owner/name --number 754 --react eyes
  slack_react.py --repo owner/name --number 754 \
                 --unreact eyes --react white_check_mark --reply "looks good"

Author: Steve Woodruff (@sjwoodr)
SPDX-License-Identifier: MIT
"""
import argparse
import json
import os
import re
import sys
import urllib.parse
import urllib.request

MAX_PAGES = 6  # ~1200 messages back, plenty for a PRs-only channel


def _api(method, token, params=None, post=False):
    url = f"https://slack.com/api/{method}"
    headers = {"Authorization": f"Bearer {token}"}
    if post:
        headers["Content-Type"] = "application/json; charset=utf-8"
        req = urllib.request.Request(url, data=json.dumps(params).encode(), headers=headers)
    else:
        url += "?" + urllib.parse.urlencode(params or {})
        req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=20) as resp:
        return json.load(resp)


def _pr_pattern(repo, number):
    # The PR url path, repo-qualified, number not followed by another digit.
    # /pulls/ is the Forgejo/Gitea form (PRR_FORGEJO_HOSTS).
    return re.compile(rf"/{re.escape(repo)}/pulls?/{number}(?!\d)")


def _find_post(token, channel, repo, number):
    """Return (ts, text, error) of the newest message linking the PR."""
    pat = _pr_pattern(repo, number)
    cursor = None
    for _ in range(MAX_PAGES):
        params = {"channel": channel, "limit": 200}
        if cursor:
            params["cursor"] = cursor
        r = _api("conversations.history", token, params)
        if not r.get("ok"):
            return None, None, r.get("error", "unknown")
        for m in r.get("messages", []):
            if pat.search(m.get("text", "")):
                return m["ts"], m.get("text", ""), None
        cursor = r.get("response_metadata", {}).get("next_cursor")
        if not cursor:
            break
    return None, None, "post not found"


def _pr_count(text):
    """Distinct PRs a message links: GitHub's, and those on PRR_FORGEJO_HOSTS."""
    found = set(re.findall(r"github\.com/([\w.-]+/[\w.-]+)/pull/(\d+)", text))
    for host in filter(None, (h.strip() for h in os.environ.get("PRR_FORGEJO_HOSTS", "").split(","))):
        found |= set(re.findall(rf"{re.escape(host)}/([\w.-]+/[\w.-]+)/pulls/(\d+)", text, re.I))
    return len(found)


def _label(text, repo, number):
    """The PR's own line in a post that lists several, minus the link.

    "WID-10 Card reminder claims - <https://.../pull/1915>" becomes
    "WID-10 Card reminder claims (#1915)". Falls back to "#1915".
    """
    pat = _pr_pattern(repo, number)
    line = next((l for l in text.splitlines() if pat.search(l)), "")
    # Drop the PR link itself (Slack wraps it as <url> or <url|label>), then
    # unwrap any other links to their visible text.
    line = re.sub(r"<[^>|]*" + pat.pattern + r"[^>]*>", "", line)
    line = re.sub(r"https?://\S*" + pat.pattern + r"\S*", "", line)
    line = re.sub(r"<[^>|]*\|([^>]*)>", r"\1", line)
    line = re.sub(r"<([^>]*)>", r"\1", line)
    line = line.strip(" \t-:|–—")
    return f"{line} (#{number})" if line else f"#{number}"


def _do_unreact(token, channel, ts, emoji):
    r = _api("reactions.remove", token,
             {"channel": channel, "timestamp": ts, "name": emoji}, post=True)
    if r.get("ok"):
        print(f"slack: removed :{emoji}: from the PR's chat post (ts {ts})")
    elif r.get("error") == "no_reaction":
        print(f"slack: :{emoji}: was not present (ts {ts}), no-op")
    else:
        print(f"slack: removing :{emoji}: failed ({r.get('error')}); remove it manually if needed")


def _do_react(token, channel, ts, emoji):
    r = _api("reactions.add", token,
             {"channel": channel, "timestamp": ts, "name": emoji}, post=True)
    if r.get("ok"):
        print(f"slack: added :{emoji}: to the PR's chat post (ts {ts})")
    elif r.get("error") == "already_reacted":
        print(f"slack: :{emoji}: already added (ts {ts}), no-op")
    else:
        print(f"slack: reaction :{emoji}: failed ({r.get('error')}); add it manually if needed")


def _do_reply(token, channel, ts, text):
    r = _api("chat.postMessage", token,
             {"channel": channel, "thread_ts": ts, "text": text}, post=True)
    if r.get("ok"):
        print(f"slack: posted a thread reply to the PR's chat post (ts {ts})")
        return True
    print(f"slack: thread reply failed ({r.get('error')})")
    return False


# Exit code for "a --reply was asked for and not posted". Distinct from 1 so a
# caller can tell it from a crash, though post-review.sh treats both the same.
NOT_POSTED = 3


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo", required=True)
    ap.add_argument("--number", required=True)
    ap.add_argument("--channel", default=os.environ.get("PRR_CODE_REVIEWS_CHANNEL"))
    ap.add_argument("--react", help="emoji to add (e.g. eyes, white_check_mark)")
    ap.add_argument("--unreact", help="emoji to remove (no-op if absent)")
    ap.add_argument("--reply", help="text to post as a threaded reply")
    # Backward-compat alias: older callers pass --emoji to add a reaction.
    ap.add_argument("--emoji", help=argparse.SUPPRESS)
    args = ap.parse_args()

    react = args.react or args.emoji  # --emoji is the legacy spelling of --react

    token = os.environ.get("SLACK_BOT_TOKEN")
    if not token or not args.channel:
        # Opt-in feature: silently do nothing unless both token and channel are set.
        return NOT_POSTED if args.reply else 0
    if not (react or args.unreact or args.reply):
        return 0  # nothing asked of us

    ts, text, err = _find_post(token, args.channel, args.repo, args.number)
    if not ts:
        print(f"slack: PR chat post not found ({err}); skipping reactions/reply")
        return NOT_POSTED if args.reply else 0

    # A post listing several PRs is shared by all their reviews. One reaction
    # cannot say which PR it is about, and the first review to finish would
    # clear everyone's :eyes:, so add none there and name the PR in the reply.
    # Removing still runs: it only ever clears a stale marker.
    reply = args.reply
    if _pr_count(text) > 1:
        if react:
            print(f"slack: post lists several PRs (ts {ts}); no :{react}:, the reply names the PR")
            react = None
        if reply:
            reply = f"{_label(text, args.repo, args.number)}: {reply}"

    # Order matters: clear the in-progress marker, set the outcome, then reply.
    if args.unreact:
        _do_unreact(token, args.channel, ts, args.unreact)
    if react:
        _do_react(token, args.channel, ts, react)
    if reply and not _do_reply(token, args.channel, ts, reply):
        return NOT_POSTED
    return 0


if __name__ == "__main__":
    sys.exit(main())
