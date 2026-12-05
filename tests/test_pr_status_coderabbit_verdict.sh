#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# Regression test: pr-status.sh reads CodeRabbit's verdict for the CURRENT head
# out of its single, in-place-edited issue comment — and reports it without
# letting it open the merge gate.
#
# Why this is a test: CodeRabbit never posts a review, so every review-shaped
# field stays empty on a pull request it cleared minutes ago and the report says
# "NONE on current head". An operator who cannot see the verdict either
# re-derives it by hand or writes a self-review note claiming no bot review was
# obtainable when one was. The opposite failure is worse: if the verdict ever
# fed has_review_on_head, a bot comment would clear the gate, so every case here
# asserts that field stays false.
#
# Runs pr-status.sh against a stubbed `gh`, so it needs no network and no repo.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/skills/git-workflow/scripts/pr-status.sh"
STUB_DIR="$(mktemp -d)"
trap 'rm -rf "$STUB_DIR"' EXIT

fail=0
HEAD="a473028eac16e0dbfdf1f28047b4c675f945fbb2"
PREV="4fca1b33fea21e0d3fb4874bebb3f85b8a7c1336"
OLDER="0dcc7ea19bbf0c4a4d1a0bd5c1d0f0e2a3b4c5d6"

printf '%s\n' '[]' > "$STUB_DIR/rules.json"

cat > "$STUB_DIR/gh" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do
  case "\$a" in
    repos/*/rules/branches/*) cat "$STUB_DIR/rules.json"; exit 0 ;;
  esac
done
cat "$STUB_DIR/graphql.json"
STUB
chmod +x "$STUB_DIR/gh"

# $1 = CodeRabbit summary body, or the literal NONE for "the bot never posted"
# $2 = optional LATER CodeRabbit comment (a reply to @coderabbitai review)
build_payload() {
    python3 - "$STUB_DIR/graphql.json" "$HEAD" "$1" "${2-}" <<'PY'
import sys, json, os
out, head, body = sys.argv[1], sys.argv[2], sys.argv[3]
later = sys.argv[4] if len(sys.argv) > 4 else ""
# GraphQL returns the login WITHOUT the [bot] suffix REST appends.
comments = [] if body == "NONE" else [{
    "author": {"login": "coderabbitai", "__typename": "Bot"},
    "body": body, "url": "u", "createdAt": "2026-01-02T00:00:00Z"}]
if later:
    # LATER_AS_USER=1: the later comment comes from a lookalike user account.
    kind = "User" if os.environ.get("LATER_AS_USER") == "1" else "Bot"
    comments.append({"author": {"login": "coderabbitai", "__typename": kind},
                     "body": later, "url": "u2", "createdAt": "2026-01-03T00:00:00Z"})
# REQUEST_AT=<iso>: a human's `@coderabbitai review` at that time.
# SUMMARY_EDITED_AT=<iso>: when the summary was last edited.
if os.environ.get("REQUEST_AT"):
    comments.append({"author": {"login": "someone", "__typename": "User"},
                     "body": "@coderabbitai review", "url": "u3",
                     "createdAt": os.environ["REQUEST_AT"]})
if os.environ.get("SUMMARY_EDITED_AT") and comments:
    comments[0]["lastEditedAt"] = os.environ["SUMMARY_EDITED_AT"]
json.dump({"data": {"repository": {
    "nameWithOwner": "o/r",
    "mergeCommitAllowed": True, "rebaseMergeAllowed": False, "squashMergeAllowed": False,
    "pullRequest": {
        "number": 1, "title": "t", "state": "OPEN", "isDraft": False,
        "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "reviewDecision": None,
        "author": {"login": "someone"},
        "baseRefName": "main", "headRefName": "f", "headRefOid": head,
        "isCrossRepository": False,
        "comments": {"nodes": comments},
        "reviews": {"nodes": []},
        "reviewRequests": {"nodes": []},
        "reviewThreads": {"nodes": []},
        "commits": {"nodes": [{"commit": {"oid": head,
            **({"committedDate": os.environ["HEAD_AT"]} if os.environ.get("HEAD_AT") else {}),
            "statusCheckRollup": {
            "state": "SUCCESS", "contexts": {"pageInfo": {"hasNextPage": False}, "nodes": [
                {"__typename": "CheckRun", "name": "CI", "conclusion": "SUCCESS",
                 "status": "COMPLETED", "detailsUrl": "u",
                 "startedAt": "2026-01-01T00:00:00Z"}]}}}}]},
        "allCommits": {"nodes": [{"commit": {"oid": head,
                                             "signature": {"isValid": True}}}]},
    }}}}, open(out, "w"))
PY
}

run_json() { PATH="$STUB_DIR:$PATH" bash "$SCRIPT" -R o/r 1 --json; }
run_text() { PATH="$STUB_DIR:$PATH" bash "$SCRIPT" -R o/r 1 || true; }

check() { # label expected actual
    if [ "$3" = "$2" ]; then echo "  ok   $1"; else
        echo "  FAIL $1: expected '$2', got '$3'"; fail=1; fi
}

# --- case 1: reviewed clean on THIS head -------------------------------------
# The real shape: the marker sits ABOVE the line naming the range it covers.
# A CLEAN summary carries a Walkthrough section too. It sits BELOW the line
# naming the range — the opposite side from the findings shape in case 4e, where
# it is above — so it falls outside the scanned slice by position. Reproduced
# here so the difference is in the fixtures rather than only in a comment.
echo "case 1: no actionable comments on the current head"
build_payload "No actionable comments were generated in the recent review. 🎉
<details>
Reviewing files that changed from the base of the PR and between $PREV and $HEAD.
</details>
📝 Walkthrough
## Walkthrough
The change removes three symlinks.
**Merge Risk:** _⚪ Minimal_ · up to \`${HEAD:0:5}\`"
out="$(run_json)"
check "coderabbit_on_head" "clean" "$(jq -r .coderabbit_on_head <<<"$out")"
check "has_review_on_head stays false" "false" "$(jq -r .has_review_on_head <<<"$out")"
check "next.action is still request-review" "request-review" "$(jq -r .next.action <<<"$out")"
if grep -q 'coderabbit=clean' <<<"$(run_text)"; then
    echo "  ok   the reviews line names the verdict"
else
    echo "  FAIL the reviews line does not name the verdict"; fail=1
fi
if grep -qi 'CodeRabbit reviewed THIS head' <<<"$(jq -r .next.why <<<"$out")"; then
    echo "  ok   next.why names the bot review that exists"
else
    echo "  FAIL next.why does not mention the CodeRabbit verdict"; fail=1
fi

# --- case 2: refused as rate limited on THIS head ----------------------------
echo "case 2: rate limited on the current head"
build_payload "<!-- rate limited by coderabbit.ai -->
Reviewing files that changed from the base of the PR and between $PREV and $HEAD.
<!-- end -->
No actionable comments were generated in the recent review. 🎉
Reviewing files that changed from the base of the PR and between $OLDER and $PREV."
out="$(run_json)"
check "coderabbit_on_head" "rate-limited" "$(jq -r .coderabbit_on_head <<<"$out")"
check "has_review_on_head stays false" "false" "$(jq -r .has_review_on_head <<<"$out")"
check "no reset named, no retry time" "null" "$(jq -r .coderabbit_retry_at <<<"$out")"

# --- case 2b: the refusal names its reset ------------------------------------
# The block's own line, as CodeRabbit wrote it on
# netresearch/terraform-provider-ad#61. Nothing happens at that time, so the
# time is when to request again; a watcher waiting for the state to change read
# "Review rate limited" for 90 minutes on netresearch/terraform-provider-ad#66.
# The duration counts from the summary's last edit.
echo "case 2b: rate limited, the notice names the next included review"
SUMMARY_EDITED_AT="2026-01-02T14:03:00Z" build_payload "<!-- This is an auto-generated comment: rate limited by coderabbit.ai -->
> [!WARNING]
> ## Review limit reached
> You've used all free OSS reviews for now. Wait for the free limit to reset to keep reviewing this public repository.
> **Next included review available in 48 minutes.**
> Reviewing files that changed from the base of the PR and between $PREV and $HEAD.
<!-- end of auto-generated comment: rate limited by coderabbit.ai -->"
out="$(run_json)"
check "coderabbit_on_head" "rate-limited" "$(jq -r .coderabbit_on_head <<<"$out")"
check "retry time is the edit plus 48 minutes" "2026-01-02T14:51:00Z" "$(jq -r .coderabbit_retry_at <<<"$out")"
if grep -q 'coderabbit=rate-limited (request again after 2026-01-02T14:51:00Z)' <<<"$(run_text)"; then
    echo "  ok   the reviews line names the retry time"
else
    echo "  FAIL the reviews line does not name the retry time"; fail=1
fi
if grep -qF "send \`@coderabbitai review\` once after 2026-01-02T14:51:00Z" <<<"$(jq -r .next.why <<<"$out")"; then
    echo "  ok   next.why says when to request again"
else
    echo "  FAIL next.why does not say when to request again"; fail=1
fi

echo "case 2c: the reset is given in hours and minutes"
build_payload "<!-- rate limited by coderabbit.ai -->
> **Next included review available in 1 hour and 5 minutes.**
Reviewing files that changed from the base of the PR and between $PREV and $HEAD."
out="$(run_json)"
check "retry time is the comment plus 65 minutes" "2026-01-02T01:05:00Z" "$(jq -r .coderabbit_retry_at <<<"$out")"

# --- case 2e: a timestamp jq cannot parse -----------------------------------
# GitHub answers in UTC with a Z; an offset must give no time, not end the run.
echo "case 2e: the edit time carries an offset"
SUMMARY_EDITED_AT="2026-01-02T14:03:00+01:00" build_payload "<!-- rate limited by coderabbit.ai -->
> **Next included review available in 48 minutes.**
Reviewing files that changed from the base of the PR and between $PREV and $HEAD."
out="$(run_json)"
check "coderabbit_on_head" "rate-limited" "$(jq -r .coderabbit_on_head <<<"$out")"
check "an unparsable time gives no retry time" "null" "$(jq -r .coderabbit_retry_at <<<"$out")"

# --- case 2d: the reset line belongs to the block of another head ------------
# The newest block refuses THIS head without naming a reset; the line below the
# head belongs to the older block and must not answer for it.
echo "case 2d: only an older block names a reset"
build_payload "<!-- rate limited by coderabbit.ai -->
Reviewing files that changed from the base of the PR and between $PREV and $HEAD.
<!-- rate limited by coderabbit.ai -->
> **Next included review available in 5 minutes.**
Reviewing files that changed from the base of the PR and between $OLDER and $PREV."
out="$(run_json)"
check "coderabbit_on_head" "rate-limited" "$(jq -r .coderabbit_on_head <<<"$out")"
check "an older block's reset is not this head's" "null" "$(jq -r .coderabbit_retry_at <<<"$out")"

# --- case 3: the comment covers an OLDER head only ---------------------------
# The block naming $PREV must not be read as a verdict for $HEAD — this is the
# case that makes "one comment, many blocks" dangerous to grep for a phrase.
echo "case 3: the only block covers an older head"
build_payload "No actionable comments were generated in the recent review. 🎉
Reviewing files that changed from the base of the PR and between $OLDER and $PREV."
out="$(run_json)"
check "coderabbit_on_head" "none" "$(jq -r .coderabbit_on_head <<<"$out")"
if grep -q 'coderabbit=' <<<"$(run_text)"; then
    echo "  FAIL the reviews line claims a verdict for an unreviewed head"; fail=1
else
    echo "  ok   the reviews line stays silent for an unreviewed head"
fi

# --- case 4: actionable comments posted on THIS head -------------------------
echo "case 4: actionable comments on the current head"
build_payload "**Actionable comments posted: 3**
Reviewing files that changed from the base of the PR and between $PREV and $HEAD."
out="$(run_json)"
check "coderabbit_on_head" "findings" "$(jq -r .coderabbit_on_head <<<"$out")"

# --- case 4b: the short-sha shape, which no prefix compare may resolve -------
# "Merge Risk: … up to `2cf7a`" names a head without a range. Five hex digits
# collide, so guessing would report an older assessment as covering this head —
# the one direction that authorises a merge it should not. Must be "unknown".
echo "case 4b: a Merge Risk marker names a short sha and no range"
build_payload "No actionable comments were generated in the recent review. 🎉
**Merge Risk:** _🔵 Low_ · up to \`${HEAD:0:5}\`"
out="$(run_json)"
check "coderabbit_on_head" "unknown" "$(jq -r .coderabbit_on_head <<<"$out")"
check "has_review_on_head stays false" "false" "$(jq -r .has_review_on_head <<<"$out")"
if grep -q 'resolve it with git rev-parse' <<<"$(jq -r .next.why <<<"$out")"; then
    echo "  ok   next.why sends the reader to resolve the short sha"
else
    echo "  FAIL next.why does not explain the short-sha case"; fail=1
fi

# --- case 4c: still reviewing this head --------------------------------------
# A review in flight is not an absent one. The gate's own rule is never to merge
# over an announced review, so this must not collapse into "unknown" and send
# the operator off to resolve a sha that is not there.
echo "case 4c: CodeRabbit is still processing the current head"
build_payload "> [!NOTE]
> Currently processing new changes in this PR. This may take a few minutes, please wait...
Reviewing files that changed from the base of the PR and between $PREV and $HEAD."
out="$(run_json)"
check "coderabbit_on_head" "in-progress" "$(jq -r .coderabbit_on_head <<<"$out")"
if grep -q 'still reviewing THIS head' <<<"$(jq -r .next.why <<<"$out")"; then
    echo "  ok   next.why says to wait"
else
    echo "  FAIL next.why does not say a review is in flight"; fail=1
fi

# --- case 4d: a command reply is newer than the summary ----------------------
# THE case this was first written wrong for. "CodeRabbit keeps one comment" is
# true of the SUMMARY; a reply to @coderabbitai review is a second comment by
# the same author and it is the later one. Taking the newest CodeRabbit comment
# reads the reply and reports a reviewed head as never reviewed — measured on
# netresearch/matrix-skill#151, a 512-character reply after a 7334-character
# summary.
echo "case 4d: a reply to @coderabbitai review sits after the summary"
build_payload "No actionable comments were generated in the recent review. 🎉
Reviewing files that changed from the base of the PR and between $PREV and $HEAD." \
"⚠️ Action not completed
Already reviewed the last commit. Use \`@coderabbitai full review\` to rerun a review of the entire changeset."
out="$(run_json)"
check "coderabbit_on_head" "clean" "$(jq -r .coderabbit_on_head <<<"$out")"
check "has_review_on_head stays false" "false" "$(jq -r .has_review_on_head <<<"$out")"

# --- case 4e: a finished review WITH findings carries no block marker --------
# Its summary leads with a walkthrough and a risk table and has no "No
# actionable comments" line at all. Falling through to "unknown" would send the
# operator to resolve a sha while a finding sits unread. The fallback must not
# disturb case 1, where a clean summary ALSO contains the word Walkthrough,
# below the clean marker — which is why the fallback is not part of the
# positional scan. Shape taken from netresearch/git-workflow-skill#312.
echo "case 4e: a review with findings, no block marker"
build_payload "📝 Walkthrough
## Walkthrough
The change updates CodeRabbit detection.
**Merge Risk:** _🔵 Low_ · up to \`${HEAD:0:5}\`
<!-- change_assessment_commit:\"$HEAD\" -->"
out="$(run_json)"
check "coderabbit_on_head" "findings" "$(jq -r .coderabbit_on_head <<<"$out")"

# --- case 4f: review triggered, summary not yet naming the head --------------
# Between @coderabbitai review and the summary update the reply is the only
# trace; reading "none" there let a settled watch return while the review ran
# (netresearch/retro-skill#169: reply 10:39:34, summary 10:39:45).
TRIGGERED="<summary>Action performed</summary>
Review triggered.
> Note: CodeRabbit is an incremental review system and does not re-review already reviewed commits."
OLD_SUMMARY="Reviewing files that changed from the base of the PR and between $OLDER and $PREV."
echo "case 4f: a triggered review whose summary does not name the head yet"
HEAD_AT="2026-01-02T12:00:00Z" build_payload "$OLD_SUMMARY" "$TRIGGERED"
out="$(run_json)"
check "coderabbit_on_head" "in-progress" "$(jq -r .coderabbit_on_head <<<"$out")"
check "has_review_on_head stays false" "false" "$(jq -r .has_review_on_head <<<"$out")"

# --- case 4f2: rate limited on THIS head, then requested again ---------------
# The summary keeps its rate-limited block naming the head until the new
# review lands; the open request must win over it.
echo "case 4f2: a head refused as rate limited and requested again"
HEAD_AT="2026-01-02T12:00:00Z" build_payload "<!-- rate limited by coderabbit.ai -->
Reviewing files that changed from the base of the PR and between $PREV and $HEAD." "$TRIGGERED"
out="$(run_json)"
check "coderabbit_on_head" "in-progress" "$(jq -r .coderabbit_on_head <<<"$out")"

# --- case 4f3: requested, CodeRabbit has not answered at all yet -------------
# netresearch/git-workflow-skill#383: no reply was ever posted; the summary was
# edited to the outcome 9 minutes after the request.
echo "case 4f3: an unanswered @coderabbitai review"
HEAD_AT="2026-01-02T12:00:00Z" REQUEST_AT="2026-01-04T00:00:00Z" build_payload "$OLD_SUMMARY"
out="$(run_json)"
check "coderabbit_on_head" "in-progress" "$(jq -r .coderabbit_on_head <<<"$out")"

echo "case 4f4: the request answered by an edit to the summary"
HEAD_AT="2026-01-02T12:00:00Z" REQUEST_AT="2026-01-04T00:00:00Z" \
  SUMMARY_EDITED_AT="2026-01-04T00:09:00Z" build_payload "<!-- rate limited by coderabbit.ai -->
Reviewing files that changed from the base of the PR and between $PREV and $HEAD."
out="$(run_json)"
check "coderabbit_on_head" "rate-limited" "$(jq -r .coderabbit_on_head <<<"$out")"

echo "case 4f5: a request on a PR CodeRabbit never commented on"
HEAD_AT="2026-01-02T12:00:00Z" REQUEST_AT="2026-01-04T00:00:00Z" build_payload NONE
out="$(run_json)"
check "coderabbit_on_head" "none" "$(jq -r .coderabbit_on_head <<<"$out")"

echo "case 4f6: Review triggered from a lookalike user account"
HEAD_AT="2026-01-02T12:00:00Z" LATER_AS_USER=1 build_payload "$OLD_SUMMARY" "$TRIGGERED"
out="$(run_json)"
check "coderabbit_on_head" "none" "$(jq -r .coderabbit_on_head <<<"$out")"

echo "case 4f7: an in-progress summary from a lookalike user account"
HEAD_AT="2026-01-02T12:00:00Z" LATER_AS_USER=1 build_payload "$OLD_SUMMARY" "> Currently processing new changes in this PR. This may take a few minutes, please wait...
Reviewing files that changed from the base of the PR and between $PREV and $HEAD."
out="$(run_json)"
check "coderabbit_on_head" "none" "$(jq -r .coderabbit_on_head <<<"$out")"

# --- case 4g: the triggered reply predates the head ---------------------------
# A reply from before this head was committed belongs to an earlier one.
echo "case 4g: a triggered reply older than the head"
HEAD_AT="2026-01-04T00:00:00Z" build_payload "$OLD_SUMMARY" "$TRIGGERED"
out="$(run_json)"
check "coderabbit_on_head" "none" "$(jq -r .coderabbit_on_head <<<"$out")"

# --- case 4h: the reply was edited to its outcome -----------------------------
echo "case 4h: the reply now reads Review finished"
HEAD_AT="2026-01-02T12:00:00Z" build_payload "$OLD_SUMMARY" "<summary>Action performed</summary>
Review finished."
out="$(run_json)"
check "coderabbit_on_head" "none" "$(jq -r .coderabbit_on_head <<<"$out")"

# --- case 4i: CodeRabbit Free, a PR summary and no review --------------------
# On the Free plan CodeRabbit posts a summary with a Walkthrough ABOVE the line
# naming the head and no block marker at all: the shape case 4e reads as
# findings. It carries a seat-request block saying the plan includes PR
# summaries only, so no review exists and none is coming. Reading it as
# findings sent the operator to look for comments that were never posted.
# Body copied from a private repository on 2026-12-05, identifiers redacted
# (see the fixture's source field); driven with the head it names.
echo "case 4i: a Free-plan summary with no review"
FREE_FIX="$ROOT/tests/fixtures/coderabbit-summary/free-plan-summary-only.json"
SAVED_HEAD="$HEAD"
HEAD="$(jq -r .headRefOid "$FREE_FIX")"
build_payload "$(jq -r .body "$FREE_FIX")"
out="$(run_json)"
text="$(run_text)"
HEAD="$SAVED_HEAD"
check "coderabbit_on_head" "summary-only" "$(jq -r .coderabbit_on_head <<<"$out")"
check "has_review_on_head stays false" "false" "$(jq -r .has_review_on_head <<<"$out")"
check "next.action is still request-review" "request-review" "$(jq -r .next.action <<<"$out")"
why="$(jq -r .next.why <<<"$out")"
if grep -q 'CodeRabbit posted only a PR summary on THIS head' <<<"$why"; then
    echo "  ok   next.why says CodeRabbit posted only a summary"
else
    echo "  FAIL next.why does not say CodeRabbit posted only a summary"; fail=1
fi
if grep -qi 'actionable comments' <<<"$why"; then
    echo "  FAIL next.why claims a review verdict: $why"; fail=1
else
    echo "  ok   next.why claims neither findings nor a clean review"
fi
if grep -q 'coderabbit=summary-only' <<<"$text"; then
    echo "  ok   the reviews line names the verdict"
else
    echo "  FAIL the reviews line does not name the verdict"; fail=1
fi

# --- case 5: the bot never posted --------------------------------------------
echo "case 5: no CodeRabbit comment at all"
build_payload NONE
out="$(run_json)"
check "coderabbit_on_head" "none" "$(jq -r .coderabbit_on_head <<<"$out")"
check "has_review_on_head stays false" "false" "$(jq -r .has_review_on_head <<<"$out")"

exit $fail
