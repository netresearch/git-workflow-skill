<!-- SPDX-License-Identifier: CC-BY-SA-4.0 -->
<!-- SPDX-FileCopyrightText: Lufox Digital GmbH -->

# Pull Request Workflow

Covers the PR lifecycle for Lufox repos: branch and tooling checks
before opening a PR, commit discipline, merge strategies, review-thread
resolution, and the merge gate. See `references/commit-conventions.md` for
commit message formatting.

## Start Here: `scripts/pr-status.sh`

**Do not probe the merge gate one endpoint at a time.** `mergeStateStatus:
BLOCKED` never says *why*, and the reason lives in five different places:
checks, rulesets, review threads, whether a review exists on the *current*
head, and the repository's allowed merge methods.

The script is not on `PATH`, and you run it from the repository under
inspection, so a relative `./scripts/…` misses. Bind the skill directory once,
then call it by that path:

```bash
# sort -V, not plain sort: 1.10.0 must beat 1.9.0. A directly installed
# skill sorts after the cache paths and so wins when both exist.
GW=$(ls -d ~/.claude/skills/git-workflow \
        ~/.claude/plugins/cache/*/git-workflow/*/skills/git-workflow \
        2>/dev/null | sort -V | tail -1)

bash "$GW/scripts/pr-status.sh" -R owner/repo 123        # human summary + NEXT action
bash "$GW/scripts/pr-status.sh" -R owner/repo 123 --json # for scripts and merge drivers
bash "$GW/scripts/pr-status.sh" -R owner/repo 123 --watch
bash "$GW/scripts/pr-status.sh" -R owner/repo 123 --threads # every unresolved thread, readable
```

Two API calls (a third, admin-only, when the PR is review-blocked — it reads
classic branch protection, whose review gates like `require_last_push_approval`
are invisible to the rules endpoint; the same gate set in a *ruleset* is a
parameter of the `pull_request` rule and needs no admin token), and the output
ends in a computed `NEXT:` — rebase, fix-ci,
triage-ci, rerun-ci (every red job never got a runner), resolve-threads, address-comments, request-review, wait, stuck-queue-entry (a merge-queue entry that hangs in `AWAITING_CHECKS` after its queue runs finished green), or merge (with the method
this repo actually allows and a warning when a merge queue is active). The
JSON form carries each unresolved thread's `threadId` *and* `commentId`, which
is everything needed to reply and resolve without another query.

To read what those threads say, use `--threads` (GitHub only). It prints one
block per unresolved thread: the thread id, `path:line` (the original line
for an outdated thread), the author, the severity label when the first lines
of the comment carry one in bold or italics (CodeRabbit's `Critical`, `Major`,
`Minor`, `Nitpick`, `Trivial`), and the comment text without HTML comments,
`<details>` blocks (the agent prompt, committable suggestions), `<picture>`
and `<img>` tags, and runs of blank lines; control characters other than tab
and newline are dropped from everything it prints. It pages through all threads with
its own query, prints `0 unresolved threads` when there are none, and exits 2
without printing a count when the read fails. It does not combine with
`--watch` or `--json`.

`address-comments` covers the channel the other two miss. A reviewer who writes
under the pull request instead of on a line of the diff produces an *issue
comment*, which lives in neither `reviewThreads` nor the check rollup — so a
report built from those alone says `threads: 0 unresolved` while the findings
sit unread. Anything posted after the last word of the author or of you (the
authenticated viewer) counts as unanswered; comments from bots are shown but never drive the `NEXT:` line, so a
Renovate note cannot push its own pull request off the auto-merge rung.

CodeRabbit review bodies are a fourth channel. Some findings are not posted as
threads at all: the review body carries them in a section labelled
`Additional comments: N` or `Outside diff range comments (N)`, each with a
file, a line range and a severity. They never appear in
`reviewThreads`, so `threads: 0 unresolved` says nothing about them.
`pr-status.sh` reads every CodeRabbit review of the pull request, not only the
one on the head (beyond the 50 newest it reads the rest over REST, and stops
with an error when that read fails), prints a `review body :` line per review that has such a
section (count, review id, commit), lists them in `--json` as
`review_body_findings`, and answers `address-comments` until you or the author
comment on the pull request after that review. Read the findings, fix or reject
each, then say in a PR comment what was done; that comment clears the rung. A
comment that is only a bot command (`@coderabbitai review`) or the `Self-review:`
attestation does not count as that answer.
`Nitpick comments` are not counted.

Measured on a 40-PR rollout that did not have it: **183 of 370 shell calls
were PR-status probing**, the rulesets endpoint was queried exactly once, and
`copilot_code_review` blocked four merges by surprise.

**GitLab merge requests.** Name the project as `host/group/project` (any
number of subgroups) and pass the merge request iid:

```bash
bash "$GW/scripts/pr-status.sh" -R gitlab.example.com/group/project 123   # or --json, --watch
```

The first segment must be a host name; that is how the script tells a GitLab
project from a GitHub `owner/repo`. It reads the merge request with `glab api`
(`gh` is not needed): the merge request with its `head_pipeline`, the
approvals, the discussions, the project's merge settings and the jobs of the
head pipeline. NEXT uses the same actions as on GitHub, so `--watch` and
`--ignore-action` work unchanged.

`detailed_merge_status` names only the gates the project enforces, so the
pipeline, the unresolved threads and `has_conflicts` are read on their own: a
red pipeline answers `fix-ci` even where the project does not require a green
one. A pipeline whose `sha` is not the merge request's head answers `wait`,
except a merged results or merge train pipeline (`refs/merge-requests/<iid>/merge`
or `/train`) whose merge commit has the head as a parent.
A value the ladder does not map, such as the Jira-association or title-regex
check, answers `blocked` with the raw value in the reason.

On `NEXT: merge` the `cmd` line is a `glab api … /merge -f squash=false` call:
`pr-merge.sh` and `pr-sweep.sh` merge GitHub pull requests only and refuse a
GitLab project. `squash=false` matters because a project with
`squash_option: default_on` squashes a plain `glab mr merge`. A project with
`squash_option: always` answers `blocked`.

GitLab answers `mergeable` without an approval when the project has no
approval rule. The merge line then says that nobody approved; the review rule
of this skill still applies.

## Then Merge: `scripts/pr-merge.sh`

```bash
./scripts/pr-merge.sh -R owner/repo 123
./scripts/pr-merge.sh -R owner/repo 123 --dry-run   # print the command only
```

It reads `pr-status.sh --json` and refuses unless `NEXT` is `merge`, printing
the gate that is shut instead. With `--wait` it re-reads a waiting step
(`wait`, `await-review`, `await-checks`, `await-capacity`) until it turns into
`merge` or another step, and waits for a queue entry until it merges, within
`--max-wait`; see `references/merge-gate-watcher.md` § *Watching a queued
PR*. When it does merge it uses the method the repository allows and drops `--delete-branch` where a merge queue is active,
where the head branch lives in a fork (*Taking over a contributor's fork pull
request* below), or where another open pull request is based on that branch
(*Stacked PRs: retarget before you merge* below) — it asks
`gh pr list --base <head-branch> --state open` and keeps the branch when
anything comes back, naming the dependent pull requests so they can be
retargeted first. A query that fails, and a `pr-status.sh` too old to report
the head branch, both count as "something is stacked": an empty answer from a
question that was never answered reads exactly like "nothing is", and here the
difference decides whether somebody else's pull request survives.
Afterwards it reads the PR back and reports only what it observed — `merged`
when the state says so, `queued` when the PR really holds a queue entry, and a
failure with exit 2 otherwise. `gh pr merge` exiting 0 proves nothing on a
merge-queue repo; see *A pending auto-merge request silently swallows the
enqueue* below.

Both of those are silent traps for a hand-written `gh pr merge --merge
--delete-branch`. A repository with `allow_merge_commit: false` answers
"Merge commits are not allowed on this repository"; one with a merge queue
answers "Cannot use `--delete-branch` when merge queue enabled". A 54-repository
rollout hit each of them three times before the detection was written down
once. Squash is never used — it discards the atomic commits and their
signatures.

### A GitHub server error: read the state, then retry once

Three errors that come from GitHub's side, not from the request, all seen
within half an hour on one pull request (netresearch/typo3-core-contributions-skill#108,
2026-11-04), and each cleared by exactly one retry:

| Where | Message |
|---|---|
| `git push` | `! [remote rejected] HEAD -> <branch> (fatal error in commit_refs_rules)` |
| `gh` GraphQL, also inside `pr-status.sh` | `GraphQL: Something went wrong while executing your query` |
| `pr-merge.sh` / `gh pr merge` | `non-200 OK status code: 502 Bad Gateway` |

Before the retry, read what the failed call left behind: `git ls-remote <remote>
refs/heads/<branch>` after a push, with `<remote>` the one you pushed to, and
`pr-status.sh` after a merge. A failed call
can still have done its work, and a 502 on the merge left the PR outside the
queue — retrying blind would have hidden either outcome. Retry once; when the
same message comes back, read GitHub's own status before anything else:

```bash
curl -s https://www.githubstatus.com/api/v2/summary.json \
  | jq -r '.status.description, (.incidents[] | "\(.name) [\(.status)]"),
           (.components[] | select(.status != "operational") | "\(.name): \(.status)")'
```

All four errors of that day fell inside one open incident ("Pull Requests,
Git Operations and Issues", Pull Requests at `partial_outage`), the lost push
event in *merge-gate-watcher.md* included. During an incident, stop and report
it; a workaround built then fixes nothing that is yours.

### `--watch` returns on the first actionable event, not at full settle

An `until [ pending == 0 ]` loop learns nothing until the slowest matrix job
ends — long after the first failure was visible and workable. Across sessions,
45 such loops were written against 2 of any other shape. `--watch` returns as
soon as a check fails, a thread needs an answer, a review is missing, or the
required checks conclude. **Start fixing what is already red instead of
waiting for green checks you do not need.**

The first-event rule has one blind spot: an action already set at invocation
that retrying cannot clear — a `request-review` held open by an exhausted
Copilot quota — makes every re-arm return the same line within a second
(#165). Once you have seen that action and decided not to take it, re-arm
with `--watch --ignore-action <action>` (repeatable): the watch holds through
it, still returns on every other actionable event, and answers
`SETTLED: NEXT is still the ignored action` (exit 0) once the checks settle
with the ignored action still on top.

### A red check belongs to the PR only if the base branch is green

"Fix the CI failures of PR N" means the failures this PR causes. Before
changing anything for a red check, find out whether the base branch fails the
same way:

1. If the base has moved since the PR run, rebase the PR and let CI run again,
   so that the PR run and the base run test the same base commit.
2. Read the failing job and step of the PR run, and the same job in the run
   for that base commit (`gh pr view <n> --json baseRefOid` names it once the
   PR is rebased). No run for that commit means the comparison is
   inconclusive, not that the base is green:

   ```bash
   gh run view <pr-run-id> -R owner/repo --log-failed
   gh run list -R owner/repo --branch main --workflow <file>.yml --commit <base-sha>
   gh run view <base-run-id> -R owner/repo --log-failed
   ```

3. The failure is inherited only when the same job fails at the same step with
   the same error. Then it fails for a reason outside the PR (a dependency, the
   runner image, the workflow itself): its fix goes into a separate PR against
   the base, and the first PR names that PR as its prerequisite (see
   `references/merge-dependencies.md`). A different error in the same job stays
   the PR's to fix; rerun the PR once the base fix has landed.

Putting an inherited fix into the first PR widens its diff with work its
reviewers did not ask for. Seen on phpbu: the dependency install failed on `main` as well, so its fix
went to sebastianfeldmann/phpbu#405 and the feature PR
sebastianfeldmann/phpbu#404 kept its own scope.

### Never merge an unreviewed PR

If `pr-status.sh` reports `reviews: NONE on current head`, do not merge.
Request one and say so:

```bash
gh api repos/OWNER/REPO/pulls/N/requested_reviewers -X POST \
  -f "reviewers[]=copilot-pull-request-reviewer[bot]"
```

A force-push invalidates a prior review: the old review stays attached to the
old commit, so a repo with a `copilot_code_review` rule goes back to BLOCKED
and needs a fresh request against the new head.

It also throws away a review that has been *requested and not yet delivered*,
which is the more expensive half because nothing reports it. **Rebase before
requesting, never after.** On 2026-09-09 three reviews were requested, each
acknowledged, and the branches were then rebased onto a merged sibling: the
force-push discarded all three runs and no review ever arrived. The PRs sat
`CLEAN` with `reviews: NONE on current head` and nothing said why.

#### Before asking a person, measure who reviews and merges here

A rule like "a feature PR needs a landed review" assumes somebody exists who
reviews. Check that before planning around it, and when you need a human, pick
the one the history names rather than the one you remember. Two measurements,
taken per topic rather than per repository:

```bash
# Who merges: distribution over the last 100 merged PRs
gh pr list --repo OWNER/REPO --state merged --limit 100 --json mergedBy \
  --jq '[.[].mergedBy.login] | group_by(.) | map("\(length) \(.[0])") | .[]'

# Who works on what this change touches: authorship per path
git log --since=1.year --format='%an' origin/main -- <paths> | sort | uniq -c | sort -rn
```

The two often disagree. One maintainer can have merged most PRs overall while
the directory a change touches was worked on this year by someone else alone —
who then also wrote the commits the change collides with. Name that person,
with the counts. If the history shows a de-facto solo repository (every prior
PR self-merged without review, nobody else commits), the review rule cannot be
satisfied by another person. That does not license merging silently: read the
diff yourself, record it as described in "Putting the self-review on the
record" below, and state the deviation in the PR. Merge authority is a
separate question that the measurement does not answer.

#### CodeRabbit answers when it declines, and does not catch up afterwards

These properties decide whether waiting for CodeRabbit is worth anything:

- **It reviews on events, not on request backlog.** Its own wording: *"CodeRabbit
  is an incremental review system and does not re-review already reviewed
  commits."* A review that did not happen at push or ready-for-review time is not
  pending — it is not going to happen, and waiting produces nothing.
- **A rate limit is an answer, not silence.** The reply to `@coderabbitai review`
  is a comment reading `Review rate limited.` under an **`⚠️ Action not
  completed`** heading. Read it: a request that was refused looks identical to
  one still running if you only count `reviews: []`. The allowance is hourly and
  applies to public repositories independently of the organisation's plan — the
  same notice reports `Plan: Advanced`, `up to 1 included review per hour` and
  "you've used all free OSS reviews for now" together, so a paid plan is no
  reason to assume this does not apply.

- **The refusal names its reset, and nothing happens at that time.** The
  rate-limited block in the summary carries `Next included review available in
  48 minutes.` CodeRabbit does not come back to the refused head when the
  allowance returns, so the time is when to send `@coderabbitai review` once —
  wait for it with one timer, not with a watcher for a state change, which waits
  for ever. On netresearch/terraform-provider-ad#66 such a watcher read `Review
  rate limited` for 90 minutes until the request was sent by hand; the same
  session had done timer-then-request three times before a context compaction
  dropped the procedure. `pr-status.sh` reads the time from the block and prints
  it as `coderabbit=rate-limited (request again after …)`, and in `--json` as
  `coderabbit_retry_at`. It counts from the summary's last edit, so it can be
  later than the real reset, never earlier. `pr-merge.sh --wait
  --request-coderabbit` takes that timer and the one request off your hands
  (references/merge-gate-watcher.md, *CodeRabbit refused the head as rate
  limited*).

- **A clean review leaves no review object.** With nothing to report it posts a
  summary comment reading `No actionable comments were generated in the recent
  review.` and submits no review and no inline comments. `reviews[]` stays empty
  and `pr-status.sh` still says `reviews: NONE on current head` — identical to
  never having run.

- **On the Free plan it posts a summary and no review.** The summary comment
  carries a Walkthrough and a block reading `<org> is on CodeRabbit Free, which
  includes PR summaries. Ask your admin to upgrade for code reviews.`, and no
  `Actionable comments posted` or `No actionable comments` line. Nothing was
  reviewed and nothing is coming, so there is nothing to wait for or request;
  `pr-status.sh` reports it as `coderabbit=summary-only`, never as findings or
  clean.

- **It skips drafts, and its check still passes.** Unless the repository's
  `.coderabbit.yaml` sets `reviews.auto_review.drafts: true`, a draft PR gets no
  review, its check still reports `pass`, and the summary comment says
  `Draft PR not reviewed`. On a draft that green check is not evidence of a
  review. `gh pr ready` starts the review, and its verdict overwrites that same
  comment in place, so nothing new appears in the comment list — read it by
  commit range as below instead of sending `@coderabbitai review`, which answers
  `Already reviewed the last commit` when the review has already run and still
  counts against the hourly allowance.

So `reviews[]` alone cannot distinguish *refused*, *never triggered* and
*reviewed, nothing found*. This is the delivery-side twin of the request-side
trap below — an empty `requested_reviewers` has three producers of its own and
does not establish the Copilot wall. Same shape, different array, different
bot: neither array carries the reason it is empty. The summary comment is the
only place all three are told apart, and each is terminal — a wait loop keyed
on "a review will appear" spins forever through all of them:

**Read it by commit range, not by grepping for a phrase.** CodeRabbit keeps
**one** summary comment and edits it in place — `created_at` differs from
`updated_at`, there is no second comment — and it accumulates a block per push,
each naming the range it covers:

```text
<!-- rate limited by coderabbit.ai -->
> Reviewing files that changed … between 78e7936d and 0dcc7ea1     <- current head, REFUSED
<!-- end of auto-generated comment: rate limited by coderabbit.ai -->

No actionable comments were generated in the recent review. 🎉
Reviewing files that changed … between 8b867a4d and 78e7936d       <- previous head, clean
```

So the same body carries "rate limited" *and* "No actionable comments" at once,
about different commits. A grep for either phrase answers about whichever push
happened to leave it — on the body above, matching `No actionable comments`
reports the head as reviewed and clean when it was in fact refused, which is the
direction that authorises a merge it should not.

The sound read is to locate the block whose range **ends at the current head**
and see which marker encloses it:

```bash
R=owner/repo; PR=123
H=$(gh pr view "$PR" --repo "$R" --json headRefOid --jq .headRefOid)
gh api "repos/$R/issues/$PR/comments" > /tmp/cr.json

# 1. the comment that NAMES $H, if there is one — not the newest (see below)
jq -r --arg h "$H" '[.[] | select(.user.login=="coderabbitai[bot]")
                         | select(.body | contains($h))] | last | .body' /tmp/cr.json \
  | grep -nE "rate limited by coderabbit|Currently processing new changes|No actionable comments|and ${H}\."

# 2. nothing named $H -> the short-sha shape may still cover it. Search EVERY
#    CodeRabbit comment for it; never fall back to the newest comment, which can
#    be an `Already reviewed the last commit` reply describing a different head.
jq -r '.[] | select(.user.login=="coderabbitai[bot]") | .body' /tmp/cr.json \
  | grep -oE 'up to `[0-9a-f]+`'
# a hit here is NOT a verdict: resolve the sha below before believing it
```

Three of those markers are terminal states of a range-shaped block: refused,
reviewed-clean, never triggered. None of them will change by waiting. The fourth,
`Merge Risk`, is the shape that carries no range at all and is read differently.
`Currently processing new changes` is the one state that is **not** terminal — a
review in flight, which the merge gate says never to merge over.

**The gap is asymmetric, which is what makes it confusing.** When CodeRabbit has
findings it posts inline comments, and those DO register as a review — `reviews:
coderabbitai=COMMENTED`, plus an unresolved thread the gate already counts. It is
the **clean** pass that leaves nothing but the comment, so the only case where
`reviews: NONE on current head` is actively misleading is the case where there
was nothing to say. A reviewed-clean head and a never-reviewed head look
identical on that line; that is what `coderabbit_on_head` separates.

**`last` alone reads the wrong comment.** "It keeps one comment" is true of the
summary; a reply to `@coderabbitai review` is a second comment by the same author
and it is the *newer* one, so taking the last CodeRabbit comment lands on
`Already reviewed the last commit` and reports a reviewed head as never reviewed.
Select the comment that names `$H`, as the filter above now does — measured on
`netresearch/matrix-skill#151`, a 512-character reply sitting after a
7334-character summary.

**A fourth shape says which head was assessed without naming a range at all.**
The summary can carry a verdict block instead of the `between X and Y` line:

```text
**Merge Risk:** _🔵 Low_ · up to `2cf7a`
```

That `up to` sha is the head the assessment covers, and it is a **short** sha, so
a grep built from the full `$H` above misses it and reports "never reviewed" for
a pull request that was in fact reviewed — at an older commit.

Do not compare a fixed number of characters: five hex digits is short enough that
two commits in the repository can share them, and a prefix match then reports an
older assessment as covering the current head — the one direction that authorises
a merge it should not. Resolve it instead, and require it to name **exactly one**
commit:

```bash
SHORT=$(gh api "repos/$R/issues/$PR/comments" \
  | jq -r '[.[] | select(.user.login=="coderabbitai[bot]")] | last | .body' \
  | grep -oE 'up to `[0-9a-f]+`' | tail -1 | tr -d '`' | awk '{print $3}')
git rev-parse --verify --quiet "$SHORT^{commit}" >/dev/null \
  && [ "$(git rev-parse "$SHORT")" = "$H" ] \
  && echo "the block covers the current head"
# ambiguous, unknown, or a different commit -> treat this head as unreviewed
```

Run it where the commit is fetched — from a checkout of the pull request, not
from a clone that has never seen the branch, or an unfetched sha resolves to
nothing and reads as the ambiguous case. That fallback is the safe one, but it
is the wrong reason.

The marker is advisory, so every outcome other than "one commit, and it is `$H`"
falls back to unreviewed. When it names an earlier commit the automatic pass will
not come back for the current head — `@coderabbitai review` is the only way to
ask, and it may answer with the rate limit above. Observed 2026-09-17 on
`netresearch/skill-repo-skill#322`: `up to 2cf7a` while the head was `889fc34`,
two commits later.

`pr-status.sh` runs the **range-shaped** half of this for you and reports it as
`coderabbit_on_head` (`clean` · `findings` · `in-progress` · `rate-limited` ·
`summary-only` · `unknown` · `none`),
also on the prose `reviews` line as `coderabbit=…`. For `rate-limited` with a
reset in the block, the JSON adds `coderabbit_retry_at` and the prose line adds
`(request again after <time>)`. It does not resolve the
short-sha shape — that needs a checkout — so it answers `unknown` when a
`up to \`…\`` marker is the only thing naming a head, and the resolution above is
still yours to run. Nothing gates on the field: a comment is not a review, so
`has_review_on_head` and the merge gate are unchanged, and the value exists so a
self-review note can say what the bots did rather than claiming they said nothing.

**A passed SonarCloud Quality Gate can still carry new issues.** The default gate
fails on ratings, coverage and duplication, not on the issue count, so a code
smell lands on the base branch with every check green: on
`netresearch/data-tools-skill#97` the comment read "Quality Gate passed" and
"1 New issue", and after the merge the `python:S3776` finding stood open on
`main`. `pr-status.sh` reports the count from the newest SonarCloud comment as
`sonar_new_issues`, and prints a `sonar` line when it is above zero. Nothing
gates on it, and the comment names no commit, so it is the latest analysis
rather than provably the head. Before merging, read the issues it links and fix
them in the PR or decide to accept them; do not leave them for `main`.

When *both* reviewers are walled — Copilot out of monthly quota, CodeRabbit rate
limited — no bot review is obtainable and the documented path is to read the diff
yourself and merge on the attestation (`pr-merge.sh --self-reviewed`), noting in
the PR that the bot review was unavailable. That is not a shortcut around the
gate; it is the gate's own fallback, and it is worth doing properly: in the same
session, the one PR CodeRabbit *did* review returned a genuine defect, and the
hand review of the remaining three found four more.

**On a DRAFT PR the request is silently dropped.** The REST call above answers
200, but the returned object's `requested_reviewers` stays `[]` and no review
ever starts — nothing errors, the request just does not take. A
`copilot_code_review` ruleset triggers its review only when the PR leaves
draft (`gh pr ready`). So do not diagnose a "broken" reviewer request on a
draft: mark ready first, then check `requested_reviewers` / the reviews list.
The 2xx-is-not-proof rule applies — read the response body, not the status.
(Observed 2026-08-26, netresearch/ldap-manager#659: two 200-acknowledged
requests on the draft, zero effect; the ruleset review fired within a minute
of `gh pr ready`.)

#### A failed Copilot review looks exactly like a delivered one

Copilot reports its own failures *as a review* — a normal `COMMENTED` row whose
body is the error:

```text
Copilot encountered an error and was unable to review this pull request.
Copilot was unable to review this pull request because the user who requested
the review has reached their quota limit.
```

Nothing in the review's `state` distinguishes that from a real review, so
"a review exists on the head" is not the same as "this PR was reviewed".
`pr-status.sh` detects it and reports `copilot_review_errored: true` with
`NEXT: request-review` and a `copilot_error_count`. From the second failure on a
head it drops the retry command and tells you to review it yourself — in every
repo, with or without the `copilot_code_review` ruleset, since the generic
review gate re-requests the same bot. By hand, read the review **body**, not
just its state.

The action stays `request-review` even then, deliberately. The tool cannot
observe that a human read the diff — a review by the PR author is excluded from
the review gate by design — so a distinct "you are done now" action would be one
nothing could ever satisfy, and it would re-fire forever on the operator it was
written for.

The failure is also a failing `copilot-pull-request-reviewer` check-run — but
only in the REST `check-runs` API. It is **absent from GraphQL
`statusCheckRollup`**, so a rollup-based check cannot see it.

Re-request once. If it fails a second time, stop retrying and **review it
yourself**: an outage may clear, but a quota ceiling does not clear by asking
again, and the alternatives — merging unreviewed or waiting indefinitely on
third-party infrastructure — are both worse than a self-review that says so.

A body naming the **quota** is not an outage, so it costs no second strike:
`pr-status.sh` withholds the retry command on the first failure and remembers
the wall in
`${XDG_CACHE_HOME:-~/.cache}/pr-status/copilot-quota-exhausted-YYYY-MM`. The
quota is account-wide and monthly while the evidence is per PR — a pull request
nobody ever requested a review on carries none at all — so without that file
the next PR in the next repo is handed a `requested_reviewers` POST the same
exhausted quota rejects (`netresearch/maint` #52 and #53, hours after the wall
was proven elsewhere). Later runs read the marker, report
`copilot_quota_exhausted: true` and answer with the self-review guidance and no
command. The month is in the **filename**, so the marker stops applying at the
reset rather than being aged out; delete the file to undo a verdict recorded in
error.

The quota wall has a second, earlier face: the `requested_reviewers` POST
itself can be **silently dropped** — HTTP 200, but no pending request appears
and no errored review follows either (five requests across four repos were
swallowed this way on 2026-08-18 before a later errored review named the
quota).

An empty `requested_reviewers` does **not** establish that, and reading it as
the quota tell states a swallowed request where there was none. The array has
three producers and cannot tell them apart: the response body never echoes a
**bot** reviewer at all, a reviewer that has **started** drops off the list
without having submitted, and only the third case is a genuinely dropped POST.
Confirm off the **timeline** or the reviews list instead, as
`merge-gate-watcher.md` § *"What still works while GraphQL is drained"*
prescribes — an errored Copilot row on the head is the same wall, said out
loud, and `pr-status.sh` reports it as `copilot_quota_hit`. Once the wall is
established by either route, stop requesting everywhere and go to the
self-review path above.

A **404** from the POST is a status code, not a diagnosis. It reads like
"Copilot cannot be requested on this repository", and that is a claim about the
repository nobody measured: on 2026-09-18 a 404 there turned out to be the
account-wide wall, already recorded in the marker by an earlier session. One
observation does not make a 404 the quota tell either. Run `pr-status.sh` (or
read the marker **and its age** — it lapses after `PR_STATUS_QUOTA_TTL_HOURS`,
6 by default, and the file itself can outlive that) **before** requesting; after
an accepted request, wait for the delivered row and read its body — it says
whether the cause was the quota or an outage.
Never write the marker by hand while a request is still in flight.

A 404 has a second producer that has nothing to do with Copilot: the account
has no triage or write permission on the base repository, which is the normal
case for a fork contributor to an upstream project. GitHub answers a
`POST .../pulls/N/requested_reviewers` it will not accept from that account
with `404 Not Found`, for a human reviewer as much as for a bot. Check the
permission first:

```bash
gh api repos/OWNER/REPO --jq .permissions
```

Measured on 2026-09-26 on TYPO3-Documentation/TYPO3CMS-Guide-HowToDocument:
`{"admin":false,"maintain":false,"pull":true,"push":false,"triage":false}`, and
the POST requesting a human reviewer returned `404 Not Found`. Without
`triage`, do not request; a reply in the review thread already notifies the
reviewer.

### Putting the self-review on the record (#203)

"Review it yourself and say so in the PR" used to end outside the tooling: the
review-note comment satisfied the policy while `pr-merge.sh` still refused the
merge, so the merge ran as raw `gh pr merge` — three times in one sweep, past
the very script that exists to be the safe path. The fallback is now a
first-class input:

```bash
pr-merge.sh -R owner/repo 123 --self-reviewed
```

posts a PR comment whose body carries the line `Self-review: <head-sha>` (as
the PR author — the flag refuses any other authenticated user; hand-written
markers need at least the first 12 sha chars, since an 8-char prefix is
grindable by vanity-sha tools), then re-reads the gate and merges.
`pr-status.sh` reads the attestation back from the last 100 comments and
honours it where the refusing branch stamped a reason the author may satisfy in
person: `next.reason: review-required`, the ordinary case where the policy wants
a review and does not care whose, or `next.reason: bot-review-unsatisfiable`,
where the demanded bot review cannot arrive at all. **A review is mandatory; a
bot review is not.** Until 17 September 2026 the attestation counted only in the
second case, which tied the whole self-review path to Copilot — a bot most
repositories neither require nor have the quota for — and left a repository
without the `copilot_code_review` ruleset unable to merge a reviewed pull
request at all. What the policy demands is that somebody read the diff, and the
author reading it is somebody.

The one thing still worth waiting for is a bot review actually in flight: a
pending Copilot request keeps the attestation inert and the ladder answers
`await-review`, because requesting a reviewer commits you to waiting for its
answer. The flag keys on the stamped reason, never on the account-global quota
state, so a satisfiable refusal (say, classic `require_last_push_approval`)
can never receive a false attestation, and the comment body states which of the
two demands it satisfies rather than claiming an unsatisfiable bot where none
was demanded. That keying is necessary
and was not sufficient: until #214 the refusing branch itself stamped the reason
while an `APPROVED` review sat on the very same head, and seven approved PRs in
one sweep got the attestation anyway. The bot branches now also require that no
approval is on the current head — checked against the approval list rather than
`has_review_on_head`, which a failed Copilot review satisfies by being an
ordinary `COMMENTED` row. With a bot review in flight
the attestation changes nothing, a non-author comment never counts, the
attestation opens the gate only for a run authenticated as the PR author (read
by anyone else it is reported in `self_review_on_head` and changes nothing), a human
`CHANGES_REQUESTED` or a host-required approval keeps it inert, `--dry-run`
previews the comment without posting it, and the next push invalidates the
attestation because the sha stops matching. This is an explicit operator assertion the tool reads back, not a
state it claims to observe — the same reason the old "review-yourself"
*action* was removed. The attestation comment is permanent PR history: post
it only when the diff was actually reviewed, and say what was looked at in
the review-note comment beside it.

### After a rebase, `range-diff` is what says the review still holds

The attestation dies with the next push, and a rebase is a push. Under
`strict_required_status_checks_policy: true` every merge into the base makes the
remaining PRs stale, so a sweep of sibling PRs rebases each one in turn and
arrives at a fresh head with no review on it — while the review that *was* done
usually still describes the code exactly. Re-reading the whole diff to re-attest
is the honest expensive answer. The cheap one is to prove the patches did not
change:

```bash
git range-diff origin/main...<old-head> origin/main...<new-head>
```

Every commit printed with `=` is byte-identical in its patch; a `<`/`>` pair
with a diff-of-diffs beneath it is a commit the rebase altered, and that one
needs reading. A series that comes back all `=` means the rebase moved the base
and nothing else, so the earlier review — yours, a bot's, a human's — still
applies to the new head and can be cited as the basis for the attestation.
Naming the old and new sha in the review note is what makes that checkable
afterwards.

A rewritten commit message also turns a commit into `!`, so `range-diff` cannot
say whether the code changed when the same pass also edited messages — removed
trailers, a corrected sentence, an added sign-off. Compare the patch ids, which
leave the message out:

```bash
pid() { git rev-list --reverse --no-merges "$1" |
          git diff-tree --stdin -p --ignore-submodules=none |
          git patch-id --verbatim | cut -c1-12; }
old=$(pid origin/main..<old-head>); new=$(pid origin/main..<new-head>)
if [ -z "$old" ]; then echo "no patches read for the old head: check the sha"
elif [ "$old" = "$new" ]; then echo "same patches"
else echo "patches differ: read range-diff"; fi
```

An empty list is not a match: a mistyped or unreachable head makes
`git rev-list` fail inside the pipe, and two empty lists would compare equal.
`rev-list` and `diff-tree` are plumbing, so `color.diff`, `diff.external`,
textconv filters and `diff.relative` do not change the diff that `patch-id`
reads, as they change the output of `git show` or `git log -p`.
`--ignore-submodules=none` keeps submodule pointer changes even where
`diff.ignoreSubmodules` is set. `--verbatim` keeps whitespace, so
`value = "a b"` against `value = "ab"` counts as a change (the default and
`--stable` ids strip all whitespace; `--verbatim` needs git 2.39 or later).

`origin/main..<old-head>` still selects only the old commits, because the old
base is an ancestor of the moved `origin/main`; for a stacked branch use its
parent's old and new head instead. A patch id depends on the diff, not on the
base, so a clean rebase keeps it. Equal lists mean every commit carries the same
hunk text as the reviewed one; read the commit-message hunks of `range-diff` for
the rest. A patch id leaves out line numbers, so where a file repeats a block,
check in `range-diff` that the hunk still sits in the same place. The check
assumes a linear branch: `pid` skips merge commits, so after `--rebase-merges`
compare each merge against its parents separately.
(2026-11-16, ter: seven branches rebased with their
agent trailers removed came back `!` throughout; six had identical patch ids,
the seventh differed by the one import line its rebase conflict had touched.)

This answers a different question from the reference-merge check under *"I need
to rebase a long branch onto a base that moved"*: that one proves the resulting
**tree** is the intended end state, this one proves the **patches** are still
the ones somebody read. A rebase can land the right tree through changed
commits, and reviewers read commits.

It is also the check to run before reusing a bot review across a rebase.
CodeRabbit and Copilot both refuse heads while rate-limited or out of quota, and
a refusal is not a review — `range-diff` says whether the review you already
have is still about this code, which is the only part you can establish
yourself.

### A pull request you did not author takes the other path (#280)

The attestation is an assertion by the author, so it is unavailable on any pull
request that is not yours. A Renovate or Dependabot one is the obvious case —
nobody can authenticate as the bot — but the common one is finishing a
colleague's pull request: you are a perfectly good reviewer of it and you still
cannot post its author's attestation, and `--self-reviewed` refuses. That
leaves the ordinary path, which was open the whole time and went unnamed — a
human `APPROVED` review on the current head satisfies the
never-merge-unreviewed policy on its own, in the `copilot_code_review` branch
as well as the generic one:

```bash
gh pr review 123 --repo owner/repo --approve   # after reading the diff
pr-merge.sh -R owner/repo 123                  # no flag
```

Being someone other than the author is what makes that approval *count*: a
review by the author is excluded from the gate, so on your own pull request the
attestation is the only self-service route and on everyone else's the approval
is. The two cases never overlap.

A `COMMENTED` review is not enough — that is what a CodeRabbit note or a
thread reply registers as, and the gate reads the approval list, not
`has_review_on_head`. `pr-status.sh` reports `viewer`, `viewer_is_author` and
`attestation_available`, and swaps the attestation advice for this command
whenever the attestation cannot be posted — bot author or simply not you;
`pr-merge.sh --self-reviewed` names it in its refusal. Nothing about the gate is relaxed: a third party still cannot mint
an attestation for someone else's pull request, and the approval is a real
review on the record rather than a flag. This is the case `deps-no-automerge`
and `deps-major` route to a human by design — `netresearch/.github`'s
`auto-merge-deps.yml` excludes both labels, and its own documentation says
majors are approved but left for a human to merge.

**On a bot PR the `address-comments` rung measures against YOUR last word, not
the author's (#319).** Everywhere else it measures against the later last word
of the author and you (#426): you opened the pull request, somebody wrote under
it, you answer — or a third party wrote under someone else's pull request and
you answered for the maintainers. A bot author posts
once at creation and never again, so measuring against that would count every
later comment for the life of the pull request — the repository's own status
notes from Codecov, SonarCloud and Dependency Review, a CodeRabbit "review
skipped, bot user detected", and the approval note you just wrote — with no
action left that clears it, because answering adds one more comment that is
counted too. Observed before the fix on `netresearch/t3x-contexts_geolocation#56`:
`CLEAN`, 62 checks green, zero unresolved threads, an `APPROVED` review on the
head, and `pr-merge.sh` refusing.

The guarantee that does not change: a comment posted by somebody else *after*
your last word still raises the rung, on a bot pull request as anywhere else.

### Your pull request to a repository you cannot write to

With `READ` or `TRIAGE` access to the base repository (`viewerPermission`,
read by `pr-status.sh`), review, reviewer requests, workflow-run approval and
the merge all belong to the maintainers. Your part ends earlier:

1. Fix what is yours: conflicts, a stale base, red checks, open threads,
   unanswered comments, unsigned commits.
2. Take the pull request out of draft. This is the last step; `NEXT: ready`
   says so in its reason.
3. `NEXT: handed-over` follows. Nothing is left to do until a maintainer
   answers. `--watch` returns on it, and still holds while checks run.
   Its reason names what only a maintainer can clear (runs awaiting
   approval, a run to re-run, a required context never reported or only
   in a superseded run, an approved pull request still BLOCKED for a
   reason it cannot see), so you can pass it on.
   A review that requests changes on the current head turns it back into
   `resolve-threads` when it opened a thread, otherwise `address-comments`;
   once you push the fix,
   the review belongs to an older head and the pull request is handed over
   again.

The review and merge advice of the rungs below never reaches you: it named
`pr-merge.sh --self-reviewed` on FriendsOfTYPO3/fractor#443, where the author
had `READ` access and could merge nothing. An unknown permission keeps the
previous advice; GitHub returns none for a GitHub App token such as
`GITHUB_TOKEN` in Actions.

### Taking over a contributor's fork pull request (#308)

A contributor opens a pull request from their fork, CI cannot be satisfied from
their side, and they hand it over. `maintainerCanModify` is what makes the
takeover possible without a cherry-pick — check it first, because it decides
whether their authorship survives:

```bash
gh pr view <n> --repo OWNER/REPO --json maintainerCanModify,headRepositoryOwner,headRefName
git -C .bare remote add <their-login> https://github.com/<their-login>/<repo>.git
git -C .bare fetch <their-login>
git -C .bare worktree add ../pr-<n> -b <local-branch> <their-login>/<head-branch>
# rebase, then your fixes as your OWN commits on top — never amended into theirs
git -C ../pr-<n> push <their-login> HEAD:<head-branch> --force-with-lease
```

Their commits keep their author and their `Signed-off-by`; yours carry yours.
The rebase re-signs every commit with your key when signing is on as it starts
([A rebase signs only when signing is on as it starts](#a-rebase-signs-only-when-signing-is-on-as-it-starts)),
which is expected — the author field is what attribution rests on, not the
signature.

Three things about the merge differ from an ordinary pull request:

1. **The head branch is not yours to delete.** `gh pr merge --delete-branch`
   deletes it in the *fork* when your token has push rights there, and the
   contributor loses the branch their work sits on. `pr-merge.sh` reads
   `cross_repository` from `pr-status.sh` and drops the flag; a hand-written
   `gh pr merge` must drop it too.
2. **`--self-reviewed` is not available to you.** The attestation is an
   assertion by the author, and on a takeover you are not the author. The path
   is the one the bot-authored case above names: read the diff, `gh pr review
   <n> --approve` as yourself, then `pr-merge.sh` with no flag — **as long as
   you pushed none of the commits.** Once you have fixed the takeover on its
   branch, an approval from you approves your own code: it attests to no second
   reader, and an agent harness may deny it as self-approval (retro-skill#164,
   three of four commits by the viewer, `--approve` refused). `pr-status.sh`
   then counts your commits (`viewer_commits`; merge commits that only bring
   the base in do not count) and stops offering `--approve`. It also withholds
   it when a branch has more commits, or a commit more authors, than one query
   page reads (`authorship_complete: false`): unknown is not "none of yours".
   The review has to come from someone who wrote none of them, or the merge from
   an explicit instruction by whoever owns that decision; post the review you
   did do on the PR as a comment, saying which commits are yours. A `/pr-finish`
   run is that instruction: after the comment, approve with `gh pr review
   --approve` and a body that names the instruction and links the comment, then
   merge with `pr-merge.sh` — do not stop to ask for a manual approve
   (2026-10-23, netresearch/typo3_http_guard#21 and #23 each waited on a hand
   approve the command already covered). Under `require_last_push_approval` the
   host discounts an approval from the last pusher whatever the instruction
   says: `pr-status.sh` answers `request-review`, and someone other than the
   last pusher approves.
3. **Your own comments used to keep `address-comments` shut.** The rung
   measures against the *author*, the contributor has often stopped answering,
   and every comment you write is newer than their last word — so the counter
   rose with each one, including the comment answering the bot notices. The
   viewer is now excluded from it the way bots are, and your last comment
   counts as the last word next to the author's, so answering a third party
   who wrote under the contributor's pull request clears their comments too
   (#426, netresearch/jujutsu-workflow-skill#41). A reply from the
   contributor, the author, is a last word as well. A new comment from anyone
   else after the later of the two still raises the rung.

Pin the head commit on the merge, since a takeover has usually pushed twice:
`gh pr merge <n> --repo OWNER/REPO --merge --match-head-commit <full-sha>`.
Read it and answer it.

Where `viewer` is missing from the GraphQL response — an older `gh`, a stubbed
one — the rung falls back to the author and behaves as it did before, which is
the safe direction: it can hold a merge, never open one.

**One bot account reaches you under three logins**, so any check written
against a hardcoded name is wrong for two of them. Measured on
`netresearch/github-release-skill#110`, all three naming the same Renovate
install: GraphQL answers `renovate` with `__typename: Bot`, `gh pr view --json
author` answers `app/renovate` with `is_bot: true`, and the webhook payload
(what `auto-merge-deps.yml` matches on) answers `renovate[bot]`. `__typename`
is the only authority — prefer it, and anchor every login pattern you fall back
to, or `renovate-maintainer` reads as a bot and that person is refused
`--self-reviewed` on their own pull request.

### Before believing a script cannot do something: ask which copy is running

Every script in `scripts/` answers `--version`, and prints the resolved path beneath it:

```
$ pr-merge.sh --version
pr-merge.sh 1.27.0
path: /home/you/.agents/skills/git-workflow/scripts/pr-merge.sh
```

The version is read from the `SKILL.md` next to the script, never from a checkout elsewhere, so a cached copy reports the number it was packaged with. The path is there because the number alone is not enough: two installations on one machine declared the same version while shipping different scripts, and `--self-reviewed` existed in only one of them (#209). The flag was reported as missing — which reads exactly like a feature that was never built — and about a dozen PRs were merged by hand instead of through the attestation flow.

So when a documented flag is rejected as unknown, that is a question about the installation before it is a question about the tool. `--version` needs no repository, no network and no `gh`: it is the one thing that must still answer when everything else is broken.

## A Rebase Conflict Can Mean the PR Is Superseded

When `NEXT: rebase` turns into a conflict, look at **what the main side of the
hunk contains** before resolving anything. If main's side already implements
what the PR implements — the same feature, ported independently or landed via a
sibling PR — the conflict is not a merge problem, it is the discovery that the
PR is superseded. This is the normal fate of a fix PR that sat for days while
the incident it came from was also worked elsewhere.

The reflexive resolution — keep the PR's side, it is what you came to merge —
is exactly wrong here: main's version has usually moved on (hardening, an extra
call, review feedback the PR never saw), and preferring the PR side silently
**reverts** that. Observed 2026-08-18 on `netresearch/jira-skill` #194: main's
copy of the identical stdin feature had a mention-gate call integrated
(`check_mentions_cli`); taking the PR's hunk would have merged green and
dropped the gate.

What to do instead: diff the PR's intent against current main and keep only the
delta main lacks (`git reset --hard origin/main`, re-apply just that delta,
reword the commit) — or close the PR outright if nothing remains. Either way,
update the PR title and body to describe what it now is; a re-scoped PR wearing
its old description misleads its reviewer. And when reviewing a PR that is more
than a couple of days old, check `mergeable`/`mergeStateStatus` first — a
`CONFLICTING` docs-or-fix PR is a "has this landed already?" prompt before it
is a content-review task.

## Check the Default Branch Before Operating

Not every repo uses `main` — older repos often use `master`, and some use
`develop` or `trunk`. Before pushing, opening a PR, or scripting across many
repos, resolve the actual default branch instead of assuming:

```bash
gh repo view OWNER/REPO --json defaultBranchRef --jq '.defaultBranchRef.name'
```

Assuming the wrong name silently pushes to (or creates) the wrong branch, or
targets a PR at a branch that isn't the integration branch.

## After a Detour to Another PR, Switch Back — and Verify

Working two PRs at once, a fix for PR B often means checking out B's branch
mid-task. Nothing switches you back afterwards, and the next edits land on B
while you believe you are on A. Because `git status` looks normal — modified
tracked files, no conflict — the mistake surfaces only later, e.g. when a value
you "already added" reads back as absent.

Re-assert the branch before resuming edits, and again before staging:

```bash
git branch --show-current    # cheap; run it after ANY cross-PR detour
```

If edits did land on the wrong branch, move them rather than redoing them:

```bash
git stash push -m "misplaced work" -- <paths>   # path-scoped: leaves the branch's own work alone
git checkout <intended-branch>
git stash pop
```

Prefer a separate worktree per PR (`references/advanced-git.md`) when the two
are worked in parallel — then no checkout is shared and the detour cannot
misplace anything.

## Prefer the `gh` CLI / GitHub MCP Over Raw API or Web UI

For GitHub operations (PRs, issues, reviews, releases), reach for `gh` or the
GitHub MCP tools before hand-rolling `curl`/REST calls or clicking through the
web UI: consistent authentication, structured `--json` output, and clearer
errors. Drop to raw `gh api` only for endpoints the porcelain commands don't
cover yet.

### Two `gh` shapes that read as bugs and are not

`gh pr view --json merged` fails with `Unknown JSON field: "merged"` and then
prints the whole valid-field list starting at `additions`, which buries the
answer. There is no `merged` boolean: ask for `state` (`MERGED`), `mergedAt`,
or `mergeCommit`.

`gh repo fork <owner/repo> --remote=false` is refused outright —
`the --remote flag is unsupported when a repository argument is provided`. The
flag only applies when forking the repo you are standing in. To fork something
else without touching local remotes, pass only `--clone=false`.

Neither is worth a second attempt with the same shape, and they fail for
different reasons: the first names a JSON field that does not exist, the second
combines a flag with an argument it is not valid alongside.

### `gh` 2.106 adds a `hint:` block on stderr, and a merged stream captures it

`gh` 2.106.0 can print a multi-line block after `gh pr create` and after some
`gh pr view` calls (not every call). It starts with `hint: if you need to wait
for this pull request to be reviewed, merged, or closed` and suggests
`gh event listen`. The block goes to stderr, so `$(gh …)` in a shell does not
capture it. A harness that merges stderr into stdout (`2>&1`, the Claude Code
REPL's `$`) captures it into the value: a PR URL or head SHA then carries
several more lines, a `startsWith` check on the SHA fails, and a body or comment built
from that output publishes the hint. Observed on netresearch/t3x-nr-llm between
2026-11-28 and 2026-12-01: a review comment and PR bodies had to be edited, and
a merge step skipped a clean PR because the head SHA it compared started with
the hint.

Capture a value from `gh` with stderr sent to its own file, so a failure keeps
its message, and reject an empty value:

```bash
err=$(mktemp)
url=$(gh pr create --draft --fill 2>"$err") || { cat "$err"; exit 1; }
[ -n "$url" ] || { echo "gh returned no URL"; cat "$err"; exit 1; }
```

Before posting text that passed through `gh` output, refuse it when a line
starts with `hint:`.

### The quotas are session-shared pools — act, don't re-preflight

Every `gh` call in a session draws from a shared pool — REST 5,000/h and
GraphQL 5,000 points/h are SEPARATE pools, each shared across watchers,
agents and scripts, plus short burst limits on top. A heavy session (fleet
survey, repeated preflight batteries, parallel reviewers) usually kills the
**GraphQL pool first** — and `gh pr merge`, `gh pr view --json`, and
`pr-status.sh` are GraphQL-backed, so exactly the merge you verified
everything for stops working (observed 2026-08-13, between "all gates green"
and the merge).

Two practices keep this from biting:

- **When the full gate was verified on head X and nothing was pushed since,
  the action is ONE call — not another preflight battery.** The REST merge
  endpoint takes a `sha` pin whose 409 on mismatch IS the freshness check:

  ```bash
  gh api -X PUT "repos/$R/pulls/$PR/merge" \
    -f merge_method=merge -f "sha=$(git rev-parse HEAD)"
  ```

  Take the SHA from local git, never by retyping a short SHA into a long one
  — the pin rejects a fabricated tail exactly as it rejects a moved head.
- **GraphQL dead ≠ blocked.** The REST twins keep answering: merge (above),
  branch delete (`gh api -X DELETE repos/$R/git/refs/heads/<branch>`; a 422
  means auto-delete beat you to it), reviews and comments lists. `gh api
  rate_limit` is exempt and tells you both pools' reset times. Prefer one
  `--watch` over repeated status reads, and stop any watcher whose answer
  you already have.
- **`rate_limit` can read full while GraphQL refuses you.** A mutation
  answering `{"type":"RATE_LIMIT","code":"graphql_rate_limit","message":"API
  rate limit already exceeded for user ID <n>"}` is a per-user wall, not the
  points pool `rate_limit` reports — that endpoint showed `graphql.remaining:
  5000` in the same minute. So do not read `rate_limit` as clearance, and do
  not conclude the token lost a scope: the shape of the error body is what
  tells them apart. It lifts on its own; here in under 20 minutes.
- **Answering a review thread has a REST twin; resolving it does not.** Reply
  with `gh api repos/$R/pulls/$PR/comments/<comment_id>/replies -X POST -f
  body=…` (the id is the *first* comment of the thread, from
  `pulls/$PR/comments`), which lands in the same thread as the GraphQL
  `addPullRequestReviewThreadReply`. `resolveReviewThread` has no REST
  equivalent, so when GraphQL is walled the only move is to retry it — put the
  retry in the background and carry on rather than holding the session on it.

## Describing the Change (PR Body, Commit Message, Issue)

The rest of this file is about getting a change *merged*. This section is about
making it *reviewable*. A reviewer who cannot see what changed has to reproduce
your work before they can judge it.

### A short first paragraph, the details folded below it

A maintainer who reads only the top must know what merging does. Write the
first paragraph for that reader: two or three sentences on what changes when
this is merged, ending in `Fixes #N`. For an issue: the problem, a
reproduction, the expected behaviour, one sentence on the cause.

Each further topic gets its own `<details>` block, and only when it has
content. The `<summary>` lines stay visible and work as a table of contents:

```markdown
The CLI no longer writes `fractor.php` unasked when a config has no rules;
it prints a warning instead. Fixes #442

<details>
<summary>Why this approach</summary>

…
</details>

<details>
<summary>Known limits</summary>

…
</details>

<details>
<summary>Testing</summary>

…
</details>
```

Leave a blank line after `</summary>`. Without it, GitHub prints the Markdown
inside the block raw: a list item stays a line starting with a hyphen, and
inline code keeps its backticks (measured 2026-11-05 through
`gh api -X POST markdown` with `mode: gfm`).

There is no hard length limit. The folded blocks hold reasons, limits and
evidence. They never hold a narrative of what was done, a file-by-file list
of changes, or review history. A body that grows with every review round is
rewritten, not appended to.

Write the body as if it lands verbatim in the merge commit. On GitHub it does
when the repository sets `merge_commit_message` (or
`squash_merge_commit_message`) to `PR_BODY`; on GitLab when
`merge_commit_template` (or `squash_commit_template`) contains
`%{description}`. Read the setting with `gh api repos/OWNER/REPO` or
`glab api projects/<id>`, but write for the permanent record either way:
the setting can change, and a fork can set it differently. The line between
body and comment follows from that:

- **Body:** evidence that stays true after the merge — what was tested and
  how, the before/after output, the reason for the approach, known limits.
- **Comment on the PR/MR:** evidence that expires with the merge or is not
  meant for the record — pipeline and run numbers, local environment
  problems, intermediate metric arithmetic, merge order between sibling
  PRs, earlier states the branch no longer has.

A bare `#N` resolves against the repository the text lives in. To reference
an issue in another repository (the upstream of a fork, a dependency), write
`owner/repo#N` or the issue's full URL in the PR body or a commit message.
That is what puts the cross-reference on that issue's timeline, so its
maintainers see the PR; a bare `#N` there links a different issue, or none.

Three sources outrank this default, in this order:

1. The repository's own documents: `AGENTS.md`, `CONTRIBUTING.md`, the PR
   template, an AI policy.
2. A maintainer's direct request in a PR or issue comment. It binds every
   later PR and issue in that repository, so search the maintainers' recent
   comments before writing. On FriendsOfTYPO3/fractor#443 a maintainer asked
   for less text; a day later the repository wrote that request into its
   `CONTRIBUTING.md` and `AGENTS.md` (TYPO3 commit rules, a short commit
   body, a pull request of a one-to-three-sentence summary), which then
   govern as source 1.
3. This default.

The shape follows Google's guide to change descriptions (a first line that
stands alone, details below it) and the maintainers' discussion in
apache/texera#7377 ("a short, human-edited summary first", no hard limit).

### Show before/after for anything observable

If the change alters output, an error message, a rendered page, a CLI line or an
API response, the PR body carries **both states**. Not a description of them —
the captured text:

```markdown
**Before**

    Reason: An error occured on handling the request.

**After**

    Reason: An error occured on handling the request. (HTTP 500, code 1603956982)
```

Produce them the same way: run the old and the new code against the *same*
input. A stub server, a fixture, or `git checkout <base> -- <file>` for one run
and back again all work, and take a couple of minutes:

```bash
run_it > after.txt
git checkout <base> -- src/Thing.php   # old behaviour; <base> is the PR's target, not always main
run_it > before.txt
git checkout HEAD -- src/Thing.php     # restore; verify with git status
```

Say in the body that the transcripts are captured output rather than
illustrations — the difference matters to a reviewer deciding how much to trust
them.

Cover the shapes the change can meet, not only the motivating one. A table of
input → before → after exposes the cases you would otherwise never run.

### "Unchanged" is a claim, and needs the same proof

Negative claims escape verification because nothing looks wrong when you skip
them. "The fallback keeps its wording", "existing callers are unaffected",
"no behaviour change for empty input" — each asserts the result of a run you
have to actually perform.

Build the before/after table *before* writing the summary sentence. Filling in
the rows is what catches the case you assumed was untouched; writing the
sentence first only records the assumption.

### On a small, gated diff, point review rounds at the claims, not the code

A two-file change that every gate has already passed has very little room left
for a code defect, and a great deal of room for a wrong sentence about it. The
prose is the part nothing checks: no linter reads the commit message, no test
runs the PR body, and a maintainer decides from exactly those.

The asymmetry is easy to measure once you look for it. Across four review
rounds on a two-file config fix, the tree never changed — same hash through
four commit revisions — while every round found something: a mechanism claimed
backwards, a blast radius copied from an issue and never traced, a verification
matrix that claimed more coverage than was run, a `grep` quoted in a form that
returns different results than stated, a cited line number pointing at a file
the installed version no longer ships.

So when the diff is small and the gates are green, brief the reviewer on the
text: every number, every cited file and line, every version range, every
"affects X", every "I ran Y". Ask for the claim to be checked against the
source, not for an opinion on the code. Two things make this cheap and worth
repeating:

- Give the reviewer the SHA and require it back. That does not stop a finding
  from describing a revision you have already replaced — it makes the mismatch
  visible, which is the part you can act on.
- Verify each finding yourself before acting on it. A reviewer's premise can be
  wrong too, and a confidently wrong correction is worse than the error it
  replaces.

Stop when a round returns only wording, not substance. Rounds that converge on
phrasing have found the floor.

### "Review until no new findings" needs a bounded finding criterion from round one

A loop that runs until a round finds nothing may fail to end when the reviewer's
input space is open-ended. On code that reads an open-ended input -- a parser, a
heuristic over shell commands, a text classifier -- an adversarial reviewer may
construct another input the code gets wrong when such a defect exists, and the
loop can then continue instead of reaching zero. Each fix also adds new shapes
of its own, and the next round finds their variants.

Measured on one PR (netresearch/retro-skill#124): with the reviewer free to
construct inputs, rounds 1-10 found 6, 8, 7, 6, 5, 7, 5, 7, 7 and 6 defects. Once
the criterion was bounded, rounds 11-19 found 3, 4, 1, 1, 2, 1, 2, 1 and 0. In
rounds 13-18, 6 of the 8 findings were regressions of the previous round's fix.

So state the criterion in the first brief, not after round ten. A finding counts
when it:

- reproduces on real data (stored logs, transcripts, production input), or
- breaks a literal input an earlier round turned into a test, or
- contradicts a sentence the change's own documentation states, or
- sits in a part of the change that has no open input space.

Constructed variants outside these do not count; the documentation states the
limit instead. And before pushing a fix, probe the shapes the fix itself
introduces -- that is where the next round's findings come from.

### A PR body describes the branch it had, not the branch it has

A body written months ago documents a state the branch has since left. Every
rebase, revert and upstream merge invalidates part of it, and the tooling
notices at most that the body is older than the head, never which part went
stale. Before publishing an update, re-derive each factual claim from
`git diff <target>...HEAD` — image tags, memory limits, thresholds, and above
all the New/Changed column: a job listed as **New** that the target already has
hides whatever your version alters about it.

Observed in one MR: a "switched coverage to PCOV" section after PCOV had been
reverted, `php:8.3` images that were `8.4`, `MSI 70/80` against an actual
`19/77`, and a job marked **New** that existed upstream — which concealed that
the change also dropped its memory limit from 2G to 512M.

When a change is gone, **delete its section**. Rewording it to "X stays the
coverage driver" replaces a false statement with a true but empty one: the body
is the delta against the target, and something that does not change has no row
in it.

**Elapsed time is the obvious cause; a review is the frequent one, and it fires
within the hour.** The body was written to describe the first version of the
change, the review found that version wrong, and the fix replaced the approach
the body still explains. Seen on one PR the same day it opened: the body
documented an escape hatch read from the environment that the head commit had
already replaced with one read off the command line — the mechanism was gone,
the explanation was not.

Re-derive the body after every push that answers a review, not only after a
rebase, and **re-measure every number it states rather than copying it
forward**. Figures survive edits that invalidate them: the same PR claimed a
"63k-word corpus" while the code comment beside the measurement said 60k. Both
had been measured — of different corpora, weeks apart in reading order and
minutes apart in writing — which is exactly why the disagreement is worth
catching. Two figures for one quantity means at least one is answering a
question you are no longer asking.

`pr-status.sh` prints a `body` line when the head commit was committed after
the body was last edited (or written, if nobody edited it); `--json` carries the
comparison as `body_freshness`. It is a reminder, not a check: it compares two
timestamps, so a rebase that changed nothing the body says also trips it, and it
never changes the `NEXT:` line or the merge gate.

**Equal is not current.** Where the body is the commit message, or a copy of
it, checking that the two match proves only that both are equally stale.
Read each claim of the commit message itself against the final tree,
above all numbers and "was run on …" statements: they describe the version
they were written for, and a review round that rewrote the code leaves them
standing in both places at once.

**A state change invalidates the body as surely as a push, and is easier to
miss.** A push makes you re-read the body because you just wrote the change;
flipping a flag does not. Yet the body is the one place that *asserts* the state
in words, so it is the one place that can contradict it: a PR marked ready for
review while the body still reads "still in draft while it waits for a look"
says two different things to whoever opens it, and the sentence is the one they
believe.

Treat `gh pr ready`, `gh pr ready --undo` and `gh pr reopen` as edits to the
body's factual content. After each, search your own text for the words naming
the state you just left:

```bash
gh pr view "$PR" --json body --jq .body \
  | grep -niE 'draft|WIP|work in progress|waiting on|blocked on|once .* lands'
```

Observed on a PR whose body stayed accurate through three force-pushes and then
went stale the moment it was marked ready — the one change that did not involve
writing a diff.

An edit of the body or the title is also an event. A workflow whose
`pull_request` trigger lists `edited` runs again on every such edit, and while
it runs the gate reads it as pending. On netresearch/t3x-nr-llm, `pr-merge.sh`
refused a green PR right after a body update because `Release version`
(`types: [opened, synchronize, reopened, edited]`) had started again. Finish body
edits before the last gate read, or wait for those checks once more.

### Write the body in its own tool call, after the push

A body that cites a commit can only be written once that commit is on the
remote, and the hash belongs in it by lookup — `git rev-parse --short HEAD` or
`git log -1 --format=%h` — never typed from memory. A reader who follows a
wrong hash finds nothing, and the claim it supported becomes unverifiable.

That ordering has a second, sharper reason: **a denied command loses every side
effect it contained.** Bundling the push, a heredoc that writes the body file,
and `gh pr edit --body-file` into one shell invocation means a gate that rejects
any part of it rejects all of it — and the parts that already ran do not roll
back. Observed: the push landed, the heredoc never ran because the same call was
rejected for naming a not-yet-pushed hash, and the following command failed with
`no such file or directory` — a confusing error two steps downstream of the
actual refusal.

```bash
# ✅ Three calls, each with one job
git push
git rev-parse --short HEAD          # take the hash from here
# …write body.md…
gh pr edit 123 --body-file body.md

# ❌ One call: the gate rejects the whole thing, the push already happened,
#    and the body file that the next step needs was never created
git push && cat > body.md <<'EOF' … EOF && gh pr edit 123 --body-file body.md
```

The general rule: never bundle a file write with a push or an API call. Keep
state-changing steps separable, so a refusal costs you the step and not the
scaffolding around it.

### When you already have the fix, lead with it

Issue templates order evidence before solution — they are written for reports
where the cause is still unknown. When you arrive with a diagnosis *and* a
patch, that ordering buries the actionable part under everything that proves it,
and a maintainer reading top-down never reaches it.

State the fix in the summary, then keep the evidence below it:

```markdown
### Summary

<symptom, one paragraph>

**The fix is to <X>** — <why it is safe>. Diff under [Possible fixes](#possible-fixes)
below; everything in between is the evidence for the diagnosis.
```

### A revert PR's first fact is whether the break is in a release

Before arguing that something must be reverted — a regression, a removed class,
a changed default — establish whether the change ever shipped. The answer is one
command, it changes the argument, and it decides whether a backport is part of
the work:

```bash
SHA=<the merge commit being reverted>
git fetch origin --tags
git tag --contains "$SHA"            # empty  -> not in any tag
gh release list --repo "$OWNER/$REPO" --limit 5
jq -r '.targetBranchChoices[]' .backportrc.json 2>/dev/null   # if the repo backports
git branch -r --list "origin/<that branch>"                   # does it exist?
```

Each answer writes a different paragraph:

- **In no tag.** Say so, and say what follows from it: merging before the next
  release means no published version ever carried the break, and no backport is
  needed. This is usually the strongest sentence such a PR has, and it is also
  perishable — it names a deadline (the next tag) that a maintainer weighing the
  revert needs to know about.
- **In a tag.** Name the version the consumer is on today, and say whether the
  revert needs to reach a maintenance branch as well as the default branch. A
  reviewer asks this within one comment of reading "BC break"; answering it
  first saves the round-trip.
- **A backport branch is configured but does not exist.** Say that too — it
  stops the reviewer from looking for one.

Observed 2026-09-18 on phpDocumentor/guides#1397, a revert of a merged
`[TASK]` PR that had removed a class downstream test suites construct. The
merge was three months newer than the latest tag, so nothing was released and
the repo's `.backportrc.json` target branch did not exist upstream at all —
two facts that only reached the PR body on the second pass, because nobody had
asked the question in the first.

Keep the template's sections — reviewers navigate by them — and add the pointer
rather than reordering them.

## Atomic Commits (Default — No Squash Unless Asked)

**The project default is atomic commits preserved end-to-end.** Squash is destructive: it loses GPG signatures, collapses bisection granularity, and destroys narrative. Never squash unless the user asks for it in this task.

### What "atomic" means

- One commit = one self-contained logical change
- Each commit builds and passes tests independently
- No "WIP", "fixup", or "oops" commits in final history — rebase them away before merge
- Mixed changes get split (`git add -p`, `git commit --fixup`, `git rebase --autosquash`)

### Preferred merge strategies (in order)

1. **Rebase + merge commit** (`gh pr merge --merge` after `git rebase origin/main`): linear feature history with an explicit merge point. Preserves signatures. This is the default for Lufox repos.
2. **Fast-forward merge** (local `git merge --ff-only`): when signed commits are required AND only rebase is allowed (see "Signed Commits with Rebase Merge" below).
3. **Squash**: only when the user explicitly asks.

### If you catch yourself typing `--squash`

Stop. Re-read the task. Did the user say "squash"? If not, use `--merge` or `--rebase` (with the signed-commits caveat). The correction "no squash! atomic commits!" is a repeat interruption — prevent it by defaulting to merge-commit.

## Reviewing a PR: Read the Standing Review State First

Before composing review findings — your own or a subagent's — fetch the PR's
existing reviews and review threads in the same batch as the diff
(`gh pr view --json reviews` plus the unresolved-thread GraphQL query, or MCP
`pull_request_read: get_reviews` / `get_review_comments`). It costs no extra
round-trip, and the diff alone is not the review context:

- **Dedupe against standing feedback.** A finding another reviewer already
  raised gets referenced or skipped, not re-posted as new. Reposting reads as
  noise to the contributor and hides which comment is the actionable one.
- **A moved head may BE the response to a prior review.** When the latest
  commits were pushed after a CHANGES_REQUESTED review, new findings are often
  regressions introduced by exactly the changes that review demanded — which
  reframes severity and tone, and the connection is invisible from the diff
  alone.
- **The merge gate is the standing blocking review, not your new comment.** An
  open CHANGES_REQUESTED review keeps blocking after its points are addressed;
  the next action is that reviewer dismissing or re-reviewing, and a review
  posted without knowing that mis-states what happens next.

Observed (usercentrics-widgets#143): a four-comment review posted straight from
the diff duplicated one point of the repo owner's own standing CHANGES_REQUESTED
review and missed that the head under review was the contributor's response to
it — the "new" case-sensitivity finding was a regression introduced by that
review's requested guards, and the real next step (re-review of the standing
blocker) surfaced only after posting.

### Feedback sits on three surfaces — query all of them

"Read the comments on this PR" is three separate API calls, and each one returns
an empty list when the feedback lives on another surface:

| Surface | Query | Holds |
|---|---|---|
| issue comments | `gh api repos/$R/issues/$PR/comments --paginate` | the plain comment box under the PR |
| reviews | `gh api repos/$R/pulls/$PR/reviews --paginate` | a review's own body, including `suggestion` blocks written there |
| review comments | `gh api repos/$R/pulls/$PR/comments --paginate` | the inline comments anchored to diff lines |

A maintainer can put a whole review — prose, reasoning, several `suggestion`
blocks — into the review **body** rather than onto a diff line. Both other
queries then return `[]`, and "there are no comments on this PR" is wrong while
a full review is waiting. Observed on
TYPO3-Documentation/TYPO3CMS-Reference-CoreApi#6992, 2026-09-18: issue comments
0, review comments 0, and one `COMMENTED` review carrying two suggestions.

Two consequences for the reply. The committable-suggestion control belongs to a
**line comment on the Files-changed tab** — GitHub's own instruction is "to
suggest a specific change to the line or lines, click [the suggestion icon],
then edit the text within the suggestion block"
([Commenting on a pull request](https://docs.github.com/en/pull-requests/collaborating-with-pull-requests/reviewing-changes-in-pull-requests/commenting-on-a-pull-request)).
A `suggestion` block typed into a review body is therefore ordinary fenced
code: the change is made by hand, and "I committed your suggestion" mis-states
what happened. And the review body is not a thread, so there is nothing to
resolve — answer with a PR comment citing the commit SHA.

### Subagent findings: verify line anchors against the diff you fetched

Inline comments anchor to diff positions. A file:line pair reported by a review
subagent is a claim, not a coordinate — recompute it from the hunk headers
before posting (observed: a reported `:185` pointed at a context `}`; the
finding's code sat at 184). A wrong anchor lands the comment on an unrelated
line or fails the review submission outright.

### A review you post makes claims too: check each against what measured it

"Point review rounds at the claims" (above) is about the text of your own pull
request; the same holds for a review of someone else's. A review states facts
about the change ("converts to zero calls", "this format is used by versions X
to Y", "the detector then reports a false finding"), and the author acts on
them. Before the `POST`, list every factual sentence in the body and in each
inline comment next to the command that measured it and the scope it was
measured on: which versions, which files, which sample. A claim measured on a
subset is written as that subset.

The gap this closes is generalising from the part you measured to the whole.
On netresearch/retro-skill#168 a review stated a version range that started
at the wrong version, gave an output format measured on Codex 0.142.x as the
format of every version back to 0.38, and described an impact that no run had
shown. All three were corrected in a follow-up comment after the review had
gone out; the list would have caught each one before it.

### Posting a review with inline comments, and reading it back

One `POST` submits the verdict and every inline comment together. Build the
body as a JSON file with the Write tool, so no heredoc quoting touches the
backticks and fences inside the comments, and check it parses before sending:

```json
{
  "commit_id": "<head SHA>",
  "event": "REQUEST_CHANGES",
  "body": "Summary, one logical line per paragraph.",
  "comments": [
    { "path": "docs/guide.md", "line": 385, "side": "RIGHT", "body": "..." },
    { "path": "docs/guide.md", "start_line": 400, "start_side": "RIGHT",
      "line": 403, "side": "RIGHT",
      "body": "Why.\n\n```suggestion\nreplacement for lines 400 to 403\n```" }
  ]
}
```

```bash
python3 -c "import json,sys; json.load(open(sys.argv[1]))" review.json &&
  gh api -X POST "repos/$R/pulls/$PR/reviews" --input review.json \
    --jq '.id, .state, .html_url'
```

- **`line` is the line number in the file at `commit_id`**, with `side: "RIGHT"`
  for the new version. Take it from that exact revision
  (`gh api "repos/$R/contents/<path>?ref=<head SHA>" --jq .content | base64 -d | grep -n '<unique line>'`)
  rather than counting through a hunk by hand.
- **A multi-line comment adds `start_line` and `start_side`**, the first line
  of the range and its side; `line` is then its last. GitHub's reference lists
  `start_side` for multi-line comments; a range posted without it on
  netresearch/concourse-ci-skill#76 was stored with `start_side: "RIGHT"`, but
  set it explicitly rather than rely on that. A `suggestion` block in that
  comment's body replaces exactly the lines `start_line..line`, and unlike a
  `suggestion` block in the review body (see above) it is committable. Leave
  `start_line` and `start_side` out for a single-line comment.
- **`event` is `APPROVE`, `REQUEST_CHANGES` or `COMMENT`.** GitHub refuses the
  first two on a PR you authored, so check `author.login` against
  `gh api user --jq .login` first.
- **Read the anchors back from `pulls/$PR/comments`, not from
  `pulls/$PR/reviews/<id>/comments`.** The review-scoped endpoint returned
  `line: null` for all four comments of a correctly anchored review, while
  `pulls/$PR/comments` returned 385, 397, 301 and 405 for the same four
  (netresearch/docker-development-skill#97, 2026-09-27). A read-back through
  the review-scoped endpoint reports a working review as unanchored. The same
  holds for ranges: on netresearch/concourse-ci-skill#76 (review 5327789206,
  2026-09-27) it returned `start_line`, `side` and `start_side` as `null` too,
  with only `position` set, while `pulls/$PR/comments` returned
  `start_line: 1040, line: 1043` for the multi-line comment.

```bash
# $ID is the review id the POST printed
gh api "repos/$R/pulls/$PR/comments" --paginate \
  --jq ".[] | select(.pull_request_review_id == $ID)
        | \"\(.start_line) \(.line) \(.path) \(.html_url)\""
```

## Review Thread Resolution (SHA Citation Required)

**Never reply with "Addressed" or "Fixed" without citing the resolving commit SHA.** Review threads are resolved on GitHub's side, not by agent assertion.

### Correct reply pattern

```bash
# After pushing the fix
SHA=$(git rev-parse HEAD)

gh api graphql -f query='
  mutation($body: String!, $id: ID!) {
    addPullRequestReviewThreadReply(input: {body: $body, pullRequestReviewThreadId: $id}) {
      comment { id }
    }
  }' \
  -f body="Fixed in ${SHA:0:7} — <1-sentence explanation of what changed and why>." \
  -f id="PRRT_xxx"

# Then resolve the thread
gh api graphql -f query='mutation { resolveReviewThread(input: {threadId: "PRRT_xxx"}) { thread { isResolved } } }'
```

### Resolving is a claim about the whole ask, not about the file you edited

A finding often names more than one target — two config files, "the table *and*
the examples", every caller of a symbol. Fixing the one you opened, replying with
its SHA and resolving reads exactly like completion, and the thread then carries
a green mark that stops anyone looking. Nothing in the API checks the claim.

So before `resolveReviewThread`, re-read the comment and enumerate the targets it
names — by noun, not by impression — and confirm each. A reviewer that writes
"update the bootstrap table and all affected enforcement and maturity examples"
has named three things; a commit touching the first two satisfies neither the ask
nor the thread.

Two habits make this cheap: quote the ask's own list back in the reply and mark
each item, and grep for the defect's shape across the repository rather than
across the file you happened to open — the second file is usually the one the
reviewer could see and you could not.

Where you deliberately do *not* act on part of an ask, say which part and why in
the reply. "Resolved" with a silent omission is the failure this section exists
for; an explicit decline is a legitimate outcome the reviewer can argue with.

### Refusing the lazy pattern

These replies are banned:
- `Addressed` (no SHA, no explanation)
- `Fixed — merged` (merged what? where?)
- `Done` (done how?)
- `Good point, updated` (updated what, in which commit?)

Every resolving reply that changes code must include: commit SHA (7+ chars), one sentence of what changed, one sentence of why if not obvious from the diff. A reply that resolves a thread without a code change — the hunk is kept for a documented reason (next section) — carries no SHA; it names that reason and where it is written instead.

### Before changing a flagged hunk, read why it was written

A reviewer, human or bot, sees the diff, not the reasoning behind it. Before
changing a hunk a thread flags, read the PR description and the message of the
commit that introduced the hunk (`git log -L<start>,<end>:<file>` or
`git blame` names it). When they state a reason for exactly this change — a
rule ID such as SonarCloud S1172, a precedent commit, an ADR — answer the
thread with that reason instead of reverting the change. Change the code only
when the reason does not hold for this hunk, and say so in the reply.

The reason can hold while the flagged change still breaks something the
reviewer names — a caller, a test, a behaviour. Then keep the documented
change, fix the regression without undoing it, and say both in the reply: why
the change stays, and which commit fixes the regression. That reply changes
code, so it carries the SHA.

Such a reply changes no code, so it carries the reason where a fixing reply
carries a SHA: *"Kept on purpose: the PR description removes this parameter
for SonarCloud S1172, following f6b647b6, which did the same for
`setName()`."*

On `netresearch/timetracker#827` CodeRabbit asked to restore the `$day`
parameter of `Holiday::setDay()`, which the PR description said was removed
for S1172 following f6b647b6. Applying the suggestion first cost a commit, a
revert and a corrected thread reply.

### Verifying AI-reviewer claims before acting

AI reviewers (GitHub Copilot, Gemini Code Assist, SonarCloud) mix correct findings with confident hallucinations. Before applying **or** declining a review comment, verify its load-bearing factual claim against an authoritative source — the framework/library code, official docs, or a quick local probe — not the reviewer's assertion alone.

- **Applying blindly** ships wrong code (e.g. an edit based on a false API claim, which may also fail your own linter/type-checker).
- **Declining blindly** dismisses real bugs — the same reviewer is often right about the next comment.

Reply citing the evidence either way. When you applied a change, the reply must still carry the commit SHA and the what/why required above (e.g. `Verified against <source>: <fact> — applied in <SHA>, which …`); when you declined, state the source and fact (e.g. `Verified against <source>: <fact> — declining.`). When the suggestion is a code change, run the project's checks (lint, types, tests) on it before resolving, so the reply cites a green result rather than a guess.

**A bot's risk banner is a claim about CI, and CI answers it in one call.** The
section above is about review *comments*; the same reviewers also post a summary
comment with a merge-risk line and a pre-merge-checks table. That channel opens
no thread, so nothing forces a reply, and its assertions read as observations
rather than as claims. They are claims. CodeRabbit on
`netresearch/t3x-nr-passkeys-be#148` wrote *"Two CI matrix jobs fail during
dependency installation before tests run; regenerate the lock file before
merging"* against a head where all 24 matrix cells were green and the repository
tracks no lock file at all:

```bash
# What actually concluded on this head — tally before believing a banner
gh api "repos/$R/commits/$SHA/check-runs?per_page=100" --paginate \
  --jq '[.check_runs[] | .conclusion] | group_by(.) | map({(.[0]//"pending"): length}) | add'
gh api "repos/$R/commits/$SHA/check-runs?per_page=100" --paginate \
  --jq '.check_runs[] | select(.conclusion=="failure") | "\(.name)\t\(.html_url)"'
```

The second call is the one that matters: a `failure` line naming
`copilot-pull-request-reviewer` is the review quota, not a test job, and a
banner that counts it as "CI failing" is describing something else. Answer the
banner in the pull request with the tally either way — it is what a human reads
first, and an unanswered false claim outlives the merge.

**Intentional SAST findings on test code: dismiss the alert, don't contort the test.** A static-analysis finding (SonarCloud, CodeQL / GitHub Advanced Security) that fires on a *deliberate* test input — an SSRF test hitting `169.254.169.254`, a clear-text `http://…` URL a denial test asserts on, a synthetic secret fixture — is a false positive against the test's intent. Rewriting the test to satisfy the analyzer weakens the very case it exists to prove. Instead **dismiss the alert at its source**, which also clears the blocking `github-advanced-security` review thread that a plain reply cannot resolve:

```bash
# Find the alert number for the flagged file/rule, then dismiss:
gh api repos/$R/code-scanning/alerts --jq '.[]? | {number, rule: .rule.id, path: .most_recent_instance.location.path}'
gh api repos/$R/code-scanning/alerts/$N -X PATCH \
  -f state=dismissed -f dismissed_reason='used in tests' \
  -f dismissed_comment='Intentional test input — <one line why>.'
```

`dismissed_reason` is one of `false positive` / `won't fix` / `used in tests`; use `used in tests` for deliberate test inputs. SonarCloud has the equivalent "Won't fix / Safe" transition in its UI (auto-analysis ignores `sonar.issue.ignore.*`, so mark it there, not in config). Reply to the thread citing the dismissal, then resolve it.

**A GitHub dismissal of a SonarCloud-originated alert reaches SonarCloud.** For an issue, the PATCH above is enough, and the SonarCloud UI step is not needed. Measured 2026-10-22: dismissing code-scanning alert #93 of `netresearch/jira-to-openproject` (`shell:S5332`, SonarCloud type VULNERABILITY) as `false positive` turned SonarCloud issue `AZ-AJskE9KJrCoCmTo-1` from `OPEN` to `RESOLVED` / `FALSE-POSITIVE` in `api/issues/search?issues=<key>` about 20 seconds later. Dismissing two `docker:S8541` alerts on a pull request the same way flipped that pull request's quality gate (`new_security_rating`) to OK. Limits: measured for issues, not for security hotspots, and only in the direction GitHub to SonarCloud. Read the issue back with `api/issues/search` before relying on it.

**A SAST finding you actually fixed leaves its thread open too — and that thread still blocks the merge.** The case above is the *false positive*. The opposite case looks identical from `mergeStateStatus` and must not be handled the same way: you push a real fix, the analyzer re-scans and closes the issue, the quality gate flips to green — and the `github-advanced-security` review thread stays open, holding the PR at `BLOCKED` with zero failing checks and nothing obvious to fix. The thread is a snapshot of the commit it was posted against; a re-scan does not retract it.

Before assuming either case, ask the analyzer which one you are in:

```bash
# SonarCloud: is this issue actually resolved on the PR?
# Header auth, not `curl -u` — keeps the token out of the process list, and
# secret scanners flag the `-u` form on sight.
curl -s -H "Authorization: Bearer $SONAR_TOKEN" \
  "https://sonarcloud.io/api/issues/search?issues=$KEY&pullRequest=$PR&componentKeys=$PROJECT" \
  | jq '.issues[] | {rule, status, resolution}'
# -> {"status":"CLOSED","resolution":"FIXED"}  = you fixed it
# -> {"status":"OPEN"}                          = not fixed; fix or dismiss
```

The issue key is embedded in the thread body as `<!--SONAR_ISSUE_KEY:...-->`. For CodeQL, `gh api repos/$R/code-scanning/alerts/$N --jq '{state, fixed_at, dismissed_reason}'` answers the same question.

On `CLOSED / FIXED`, treat it as an ordinary already-fixed bot thread: reply with the fixing SHA and resolve. **Do not dismiss the alert** — dismissal records "we decided not to act" on a finding you did act on, which is a false audit trail and hides the rule from firing again. Dismissal is only for the intentional-finding case above.

Observed 2026-07-30 on a `docker:S8544` finding: gate `OK`, 0 open issues, 0 failing checks, `mergeStateStatus: BLOCKED` on one stale thread — a merge that looked inexplicably stuck until the thread was read.

### `gh pr update-branch` re-writes the head UNSIGNED

Both forms (merge and `--rebase`) create the new commit server-side, signed by
nobody. In a repo that requires signed commits — including a requirement
living in **classic branch protection**, which neither the rulesets endpoint
nor a non-admin protection query can see — the PR then sits at
`mergeStateStatus: BLOCKED` with every visible gate green (observed on a PR
that reported request-review for an hour while the real blocker was the
signature). Rebase locally instead, with signing switched on in the command:
`git rebase -S --force-rebase origin/main` replays and signs every commit,
also when the branch already sits on `origin/main` (`-S` alone replays
nothing there), and `git commit --amend --no-edit -S` signs HEAD alone. A
plain rebase signs only when `commit.gpgsign` is on as it starts
([A rebase signs only when signing is on as it starts](#a-rebase-signs-only-when-signing-is-on-as-it-starts)).
Then push with `--force-with-lease`. Two
traps in that push: a checkout created from `FETCH_HEAD` has no lease
baseline and fails with `stale info` — pass the lease explicitly as
`--force-with-lease=<branch>:<remote-sha>`; and that remote SHA must be
**measured** (`git ls-remote origin <branch>`), never retyped from memory.

### Signature verification: the GitHub API is the source of truth, not your keyring

For "is this commit signed?" in a review, ask the API:

```bash
gh api repos/OWNER/REPO/commits/SHA --jq '.commit.verification'   # verified: true|false, reason
```

Local `git log --show-signature` / `--format='%G?'` only consults the reviewer's local keyring — a status of `E` means "key not imported here", NOT "unsigned". Flagging `%G? = E` as a missing signature produces a false finding the contributor cannot fix (one such finding had to be publicly retracted; GitHub showed "verified" all along).

### A systemic failure mode gets fixed centrally — not per-symptom plus a follow-up issue

When a PR fixes one code path of a failure that can occur on every path (one endpoint catching a session-expiry redirect while all endpoints share the failure mode), the review recommendation is NOT "keep it narrowly scoped + open a follow-up for centralization". Rework the fix at the central layer (session hook, base class, middleware) — the symptom-fix then becomes unnecessary or trivial. Opening a follow-up issue "for the real fix later" is the smell that the current PR sits in the wrong place: it cements the wrong location, ships a known-imperfect fix, and adds tracking overhead to undo. The only accepted split: the central fix has a hard external dependency that genuinely cannot land in the same PR.

### Triage findings one by one — batched "out of scope" hides cheap fits

When several reviewers (or parallel review agents) return a list of findings, do not sort them into "applied" vs "out of scope" as a batch. Fit-check each finding individually first:

1. **Does it require a code change at all?** "Document the invariant" / "explain the discarded return" is a comment-only addition — it fits in any PR that touches the code it explains.
2. **If it needs code: is it under ~10 lines and inside already-touched files?** Then it fits.
3. **Is there a doc-only alternative?** A comment documenting the trade-off often satisfies the concern at near-zero cost.

Default to "fits" for comment- or docstring-only suggestions; reserve "out of scope" for real surgery (interface changes, cross-file refactors, unrelated pre-existing bugs). In one 12-finding round, batching hid two one-line doc-comment additions among genuinely out-of-scope refactors — the reviewer asked "none of them fit?" and the re-examination cost an extra round-trip.

When you do defer a finding, "filed as follow-up" is a claim of action: file the issue in the same turn and quote its URL in the summary, or ask explicitly whether to file — never write "will file" / "tracked separately" without the link in the same paragraph.

A scope word in a comment has a weaker and a stronger reading, and the stronger one is the expensive mistake. "Concentrate on", "focus on", "less on" and "edge case" can mean *shorten or move down* or *remove*; when removing would delete documentation or behaviour that still exists, apply the weaker reading or ask the author (or the user) first, and name the reading you chose in the thread reply before resolving the thread. On TYPO3-Documentation/TYPO3CMS-Guide-HowToDocument#571 (2026-09-26) the reviewer wrote "I would concentrate on linking the core changelog, everything else is real edge cases"; the response deleted the documentation of three forms that are still supported — links into other manuals, the local `#anchor` form and custom link text — and the user had to ask whether the feature documentation was gone.

### A suggestion against verbatim material is a suggestion to falsify it

Reviewers read a diff, not its provenance. When a comment proposes tidying something
that was **copied verbatim** — a captured transcript, a quoted log line, an error
string, a fixture recorded from a real system — check the source of truth before
touching it. Improving such a line does not improve the artifact; it turns evidence
into an approximation, and quietly breaks anyone who greps their own logs for the
string as it is actually emitted.

**Real case:** a review asked to correct "occured" to "occurred" in a before/after
transcript. The misspelling belonged to the server under discussion:

```php
// ter_rest/Classes/Http/RouteHandler.php:125, quoted as it stands
: $this->responseFactory->createErrorResponse($request, 1603956982, 'An error occured on handling the request.');
```

Declined, citing that line. The reply matters as much as the decision — a bare "no"
reads as resistance, while the quoted source makes the reason checkable in seconds.

The general form: before editing any line, know whether you are its author or its
witness. Prose you wrote is yours to improve; recorded output is not.

### Check whether the literal fix is complete before applying it

A correct diagnosis does not guarantee a sufficient remedy. A reviewer sees the line
they commented on, not the rest of the mechanism — so applying the suggestion exactly
as written can leave a half-change that is worse than the original.

**Real case:** a comment correctly objected to `time()` in a test-setup example as
non-deterministic and asked for a fixed instant. Applying that to the shown line alone
would have frozen the clock the code reads while the fixtures around it still came
from `time()` — putting the two years apart and failing every assertion as expired. A
rare flake would have become a certain failure. The fix that works pins **one**
constant and drives both from it.

Trace the suggested change through the code it touches before committing to it. When
it turns out to be incomplete, say so in the reply and describe what you did instead —
that is the part a reviewer cannot see, and the reason to prefer it over the literal
reading.

### AI-authored commits on the branch are untrusted

Distinct from a review *comment*: Copilot **Autofix**, Gemini "apply suggestion", and similar bot-authored **commits already pushed onto the PR branch** are patches, not settled work — they can carry real bugs, and they arrive looking done. In one `/pr-finish` run the autofix commits had (a) deleted a variable's initialization while keeping the line that reads it — an `UnboundLocalError` on every non-account query — and (b) added an unbounded `while True` pagination loop that later OOM-crashed the machine (see the *Cap memory when the fix activates or relies on a loop* bullet under *Fixing the failure*). Treat every bot commit like an untrusted patch:

- **Read its net diff against your last human commit**, not just the headline — `git diff <your-last-sha> HEAD -- <file>` (or `git show <bot-commit-sha>` for one specific commit). The fix a bot "applied" often removes or rewrites more than the comment implied.
- **Squash them into the atomic feature commit and re-run the FULL suite** — not only the check that was failing. A green "the failing check now passes" does not clear a bug the bot introduced *elsewhere*; only the whole suite does (this is the *Verify the activated code path* rule — a bot fix can make dead code live).
- Their missing `Signed-off-by`/signature is also why the DCO / signed-commits gate fails; squashing under your own signed, signed-off commit fixes correctness and the gate in one step.

### Minimizing bot-review rounds (collapse the ping-pong)

On a repo with an incremental AI-reviewer ruleset (`copilot_code_review`, Gemini), **every push re-triggers a fresh required review round** that re-BLOCKs the PR — and AI reviewers surface *semantic* nits a linter never catches (heading structure, code-wrap conventions, cross-reference/notation consistency). Pushing one fix per comment turns this into 3+ rounds of request → wait (minutes each) → re-block. Collapse it:

- **Semantic self-review before the first push.** Lint/markdownlint passing is not enough — re-read the diff for the convention nits an AI reviewer will flag, and fix them pre-emptively.
- **Batch all review fixes into ONE push**, not per-comment. Each push restarts the round; one push = one new round.
- **Pre-empt the recurring code-quality nit classes** — AI reviewers reliably re-flag the same gaps, so fixing them *before* the first push removes whole rounds. On new code, self-check: **bound every paginate-until-metadata loop** with a hard cap that raises (never trust the response to signal "last page"); **coerce external-payload fields to the expected type** before downstream use (a field documented as an object can arrive as a string — guarantee the shape, don't assume it); **availability probes treat 5xx and 401/403 as "unavailable," not only 404** (else an outage/auth failure selects the backend and dies on the real call); **add a test for every new code path** (an untested new path is both a coverage nit and where the worst bugs hide).

Expect 2–3 rounds even so; the loop *mechanics* (wait for the bot to review the latest head SHA, never merge over an in-flight re-review — see *Merge Gate*) still apply. This tactic reduces the **number** of rounds, not how you survive each one.

### Verifying thread state from GitHub, not memory

Before declaring a PR review-complete, re-fetch thread state from GitHub. Never trust your own belief about what you resolved:

```bash
gh api graphql -f query='
  query($owner: String!, $repo: String!, $pr: Int!) {
    repository(owner: $owner, name: $repo) {
      pullRequest(number: $pr) {
        reviewThreads(first: 100) {
          nodes { id isResolved comments(first: 1) { nodes { body author { login } } } }
        }
      }
    }
  }' -f owner=OWNER -f repo=REPO -F pr=NUMBER \
  | jq '.data.repository.pullRequest.reviewThreads.nodes[] | select(.isResolved == false) | {id, first_comment: .comments.nodes[0].body[:80]}'
```

If that returns any rows, the PR is not merge-ready.

#### Reading a bot body: strip the `<details>` blocks, never split on them

`body[:80]` above tells threads apart; it does not let you read one. CodeRabbit
opens every comment with a 54-character severity header (`_🎯 Functional
Correctness_ | _🟡 Minor_ | _⚡ Quick win_`), so 80 characters buy the header
plus about twenty of the title.

Splitting on the tag is the tempting fix and it fails silently, because the
blocks appear on **both sides** of the finding: "Supported by static analysis"
and web-search evidence before it, "Committable suggestion" and "Prompt for AI
Agents" after it. Over 18 CodeRabbit comments in one session, 7 had a block
before the finding — so `split("<details>")[0]` returns the bare severity header
about a third of the time, with nothing to say which third. `split("</details>")[-1]`
is worse: it returns the trailing `<!-- fingerprinting -->` comments.

Remove the blocks non-greedily across newlines instead, then the HTML comments:

```python
import re

body = re.sub(r"<details>.*?</details>", "", raw, flags=re.S)  # re.S load-bearing
body = re.sub(r"<!--.*?-->", "", body, flags=re.S)
body = re.sub(r"\n{3,}", "\n\n", body).strip()
```

This holds for any reviewer that folds evidence into `<details>`. Read the
finding, not the wrapper, before deciding whether a thread is actionable — and
before replying to it.

### Wait for the async re-review before trusting `unresolved == 0`

`unresolved == 0` is **not** merge-ready if you sampled it right after a push.
GitHub Copilot (and Gemini, and similar bot reviewers) re-review the PR
**asynchronously** — typically 1–2 minutes after each push — and each round can
post entirely **new** review threads against the fresh head. Reasoning about
merge-readiness on a zero count that predates the bot's re-review produces a
premature "threads clear" call; the bot then lands more valid findings a minute
later. In one session, sampling too early gave a false all-clear **twice**, and
the bot posted five more legitimate findings on each following round.

So don't check thread count first — **check that the bot has actually reviewed
the current head SHA first**, then re-check threads. Poll until a bot review
whose `commit_id` equals the PR head has landed:

```bash
HEAD=$(gh pr view "$PR" --repo "$R" --json headRefOid --jq .headRefOid)
# A Copilot review keyed to the current head must exist before you trust the count.
SEEN=$(gh api "repos/$R/pulls/$PR/reviews" \
  --jq "[.[]? | select(.user?.login? // \"\" | test(\"copilot\";\"i\")) | select((.commit_id? // \"\")==\"$HEAD\")] | length")
[ "${SEEN:-0}" -ge 1 ] || { echo "bot has not re-reviewed head $HEAD yet — keep polling"; }
```

Only once `SEEN >= 1` is the unresolved-threads query above meaningful. This is
the same "review the latest head SHA" gate the [Merge-Gate Watcher](merge-gate-watcher.md)
enforces — apply it here too, before ever declaring the review done.

## A Review Bot Can Be Older Than Your Toolchain

When a PR raises a toolchain or language version, some of what it enables is
newer than what the reviewing bot knows, and the bot can report those constructs
as **compile errors** with a suggested fix that undoes the upgrade. Observed
once, on a Go 1.27 promoted-field literal: two `Critical` findings on one
10-line diff, whose suggestion would have removed the feature the PR existed to
adopt. Which component produced such a finding is not observable from outside —
treat the pattern as the thing to recognise, not the mechanism.

The tell is a finding that contradicts an artefact you already have. So do not
reach for the editor. Answer with evidence and resolve:

1. **Name the run that disproves it — after checking it says what you need.**
   Two preconditions, both cheap and both easy to skip. The thread is a snapshot
   of the commit it was posted against, so confirm that commit is the head the
   run built; a stale thread is refuted by nothing. And confirm the run actually
   compiled the affected target with the toolchain the repository declares — a
   required check can be green without building the package in question, which
   is the same trap as treating a suite's existence as proof it runs.
2. **Add the version probe.** Build the same construct under the old and the new
   language version and paste both outputs — a compiler that says
   `requires go1.27 or later` (or the equivalent) settles it in one line, and
   makes the thread useful to a human reader later.
3. **Say which half of the suggestion is already true**, where one is. Bots
   often bundle a correct observation with a wrong diagnosis, and acknowledging
   the correct part is what stops the next round re-raising it.

Then resolve the thread, where the thread is one a reply can resolve — some
classes are not (see the note on `github-advanced-security` above), and resolving
does not clear a `CHANGES_REQUESTED` review, which still needs a re-review on the
new head. This is one of the few cases where "not applying this" is the right
outcome on a `Critical` finding, so the reply has to carry the evidence — a bare
"false positive" leaves the next reader with two claims and no way to choose.

The same shape appears without a version bump whenever a repository is ahead of
the bot: a new stdlib package, a new builtin, a lint rule the project adopted
deliberately. Check the artefact before the argument.

## Merge Strategies

### Merge Commit

```bash
# Creates a merge commit, preserves all history
git checkout main
git merge --no-ff feature/my-feature

# Result:
#   * Merge branch 'feature/my-feature'
#   |\
#   | * feat: add feature part 2
#   | * feat: add feature part 1
#   |/
#   * Previous main commit
```

**Use when:**
- Want to preserve complete branch history
- Complex features with meaningful intermediate commits
- Audit trail required

### Squash and Merge

```bash
# Combines all commits into one
git checkout main
git merge --squash feature/my-feature
git commit -m "feat: complete feature implementation"

# Result:
#   * feat: complete feature implementation
#   * Previous main commit
```

**Use when:**
- Feature branch has messy history
- WIP commits, fixups, "oops" commits
- Want clean linear history

### Rebase and Merge

```bash
# Replays commits on top of main
git checkout feature/my-feature
git rebase main
git checkout main
git merge --ff-only feature/my-feature

# Result:
#   * feat: add feature part 2
#   * feat: add feature part 1
#   * Previous main commit
```

**Use when:**
- Clean commit history in feature branch
- Each commit is meaningful and tested
- Want linear history without merge commits

### Comparison

| Strategy | History | Complexity | Traceability |
|----------|---------|------------|--------------|
| Merge | Preserved | High | High |
| Squash | Combined | Low | Medium |
| Rebase | Linear | Low | Medium |

## Merging Divergent Upstream History (Forks)

Catching a fork up with its upstream looks like a merge-strategy question. It is
mostly a **scope** question, and four traps sit between the two.

### "Merge" is a constraint on history rewriting — not an instruction to import everything

When a maintainer rejects a rebase because *"rebasing would break our releases"*
and says **"we need to merge"**, the load-bearing word is not *merge* — it is
*don't rewrite the SHAs our releases point at*. Merge is one mechanism that
satisfies that; **cherry-pick satisfies it too**, and so does doing nothing.

Establish the **net delta before choosing the mechanism**, and say it out loud:

```bash
UPSTREAM=hashicorp/some-project      # the repo you forked
FORK=your-org/some-project           # your fork

git fetch upstream
git log --oneline origin/main..upstream/main | wc -l   # what we would gain
gh api "repos/$UPSTREAM/compare/main...${FORK%%/*}:main" --jq '{ahead: .ahead_by, behind: .behind_by}'
# Where the conflict surface actually lives — often one directory dominates
gh api "repos/$UPSTREAM/compare/main...${FORK%%/*}:main?per_page=100" \
  --jq '[.files[].filename | split("/")[0]] | group_by(.) | map({dir: .[0], n: length}) | sort_by(-.n) | .[0:5]'
```

For *what we add*, prefer `git cherry` over `git log`: it compares by **patch-id**,
so a change of yours that upstream already carries under a different SHA is
correctly reported as already-there. `git log upstream/main..origin/main` counts it
as yours and overstates the delta.

```bash
git cherry -v upstream/main origin/main | grep -c '^+'   # genuinely ours
git cherry -v upstream/main origin/main | grep '^-'      # already upstream, other SHA
```

This is not hypothetical: on the fork below, `git log` reported 27 commits while
`git cherry` reported 26 — the difference being the fork's own **re-authored port**
of an upstream fix, which `git cherry` matched to the upstream original despite a
different SHA, author, *and* commit message.

If the valuable delta is a handful of commits — or one typo fix — a merge of the
full history buys you every conflict and every unsigned commit in that history to
deliver it. Cherry-pick the delta instead; the SHA-preservation constraint is met
either way.

**Real case:** a fork 22 ahead / 11 behind an **archived** upstream. The merge
produced 548 conflicts and 11 DCO-breaking commits; the entire net gain was a
two-line typo fix (the other 10 commits were vendor churn, the upstream's own
release CI, and dependency bumps the fork had already surpassed). The delta had
been measured *before* the merge and the merge was run anyway. The maintainer's
correction — *"if the typo is the only change, pull in the typo, nothing more"* —
was the whole job.

**Tell:** you are resolving conflicts in files your fork deliberately diverged on
(vendor trees, CI, templates) to obtain something you could name in one sentence.

### Resolve the repo's allowed merge methods *before* authoring a merge commit

A repository that permits **only rebase-merge** cannot land a merge commit: `--rebase`
replays the branch and **flattens the merge**, rewriting exactly the SHAs the merge
existed to preserve. Discovering this at merge time means the work was mis-shaped from
the start.

```bash
gh api "repos/$OWNER/$REPO" --jq '{allow_merge_commit, allow_rebase_merge, allow_squash_merge, merge_commit_title}'
```

Read the settings, never the history. A `(#N)` suffix on a subject on `main`
does not mean the repo squashes: with `merge_commit_title: PR_TITLE` a plain
merge commit is titled `<PR title> (#N)`, with `MERGE_MESSAGE` it is
`Merge pull request #N from …`. On `netresearch/typo3-testing-skill`
(`allow_squash_merge: false`) every `chore(release): vX.Y.Z (#N)` subject is a
two-parent merge commit. The parent count (`git log --merges`) is what tells a
merge from a squash, not the subject.

Run it **before** you build the merge, not at step "merge". If merge commits are
disabled but a true merge is required, the options are: enable `allow_merge_commit`
(a repo-policy change affecting every future PR), a local fast-forward push (see
*Signed Commits with Rebase Merge* — `main` can fast-forward to the merge commit
when its first parent is `main`'s head), or a different mechanism entirely.

### Conflicts are not the whole merge — check clean ADDs under a deleted path

`git merge` only reports conflicts for paths **both sides touched**. Files the other
side **added** that your side never had merge **silently, with no conflict** — so if
your fork *deleted* a directory upstream still maintains, resolving every conflict
still leaves you re-importing it.

```bash
# 545 conflicts resolved... and 252 files quietly staged as clean additions
git status --porcelain | grep '^A' | grep ' vendor/' | wc -l
git diff --cached --name-only -- vendor | wc -l
```

**Real case:** a fork that had run `chore: unvendor` merged an upstream that still
vendors. 545 paths conflicted `DU` (deleted by us / modified by them) — and **252
more merged cleanly as additions**, because upstream's vendor upgrade had *added*
files the fork never carried. Resolving the conflicts alone would have silently
re-vendored the project and reverted the unvendoring, with a green merge.

After any merge involving a path one side removed:

```bash
git rm -rfq --ignore-unmatch -- <path>   # plain `git rm` refuses when the index has staged changes
git ls-files -- <path> | wc -l           # must be 0
```

### A clean auto-merge can drop lines neither side deleted

The previous section is about files. The same silence applies *inside* a file: where
both sides rewrote overlapping regions, git may resolve the hunk in one side's favour
and report nothing. Entries the other side had are then simply gone, with no conflict
marker to notice.

```bash
# After every merge, read what came out of the files both sides touched
git diff --numstat HEAD -- composer.json package.json   # unexpected churn?
git show HEAD:composer.json | jq -S '.["require-dev"]' > /tmp/before.json
jq -S '.["require-dev"]' composer.json | diff /tmp/before.json -
```

**Real case:** a merge of an 82-commit `develop` into a long-lived branch resolved
`composer.json` without conflict — and dropped two `require-dev` entries the branch had
added. One of them registered a PHPStan extension, so the analysis would have run
against a baseline generated *with* that extension while no longer loading it. Nothing
in the merge output mentioned either package.

### Choosing a side resolves the signature, not the body

When several conflicts share a shape, it is tempting to resolve them with one rule —
"their change is a subset of ours, take ours". The rule is about the *conflicting lines*;
whether it holds depends on code that is **not** in the conflict.

The recurring trap is a parameter whose nullability changed:

```php
// theirs — a minimal deprecation fix
public function f(?int $max = null)
// ours — went further, and looks like a superset
public function f(int $max = 0)

// …but the body, untouched and outside the conflict:
$max = (int)($max ?? end($allLtsVersions) ?: 0);   // ?? is now dead, $max stays 0
```

**Real case:** six conflicts of exactly this shape, resolved with one rule. Four were
right. In the other two the branch had tightened `?Type $x = null` to a non-null
default while the body still tested for null — one silently returned an empty version
range, the other resolved a path to `/` instead of the repository root. Both had been
failing for months; the merge preserved them.

After resolving by side-selection, read the body of every function whose signature you
just decided on, and check the callers of any method whose parameters were reordered —
positional call sites do not conflict and do not warn.

### DCO and third-party history are structurally incompatible

A DCO check requires every commit to carry a `Signed-off-by` **matching its author**.
Upstream's commits carry none, and **you cannot sign off on someone else's authorship**
— sign-off is a declaration about work you have the right to submit. So *any* fork
merging *any* third-party history fails DCO by construction. This is not a mistake to
fix; it is a property of the operation.

Do **not** follow the DCO bot's own advice here. It suggests `git rebase HEAD~N --signoff`,
which rewrites the upstream commits and flattens the merge — destroying the ancestry the
merge existed to record, and forging sign-offs on other people's commits.

Real options, in order:

1. **Don't merge the history — port the change.** Cherry-pick, then re-author under your
   own sign-off, crediting the original in the message. `git cherry-pick -x` keeps the
   original author and therefore still fails DCO; `git commit --amend --reset-author -S --signoff`
   makes it your commit, which is honest for a two-line port and passes the gate:

   ```bash
   git cherry-pick -x <upstream-sha>
   git commit --amend --reset-author -S --signoff   # message credits upstream <sha> + author
   ```
2. **Check whether DCO is actually required** before treating it as a blocker —
   `gh api repos/$R/branches/$BASE/protection --jq '.required_status_checks.contexts'`.
   A red-but-not-required DCO is a policy call, not a gate.
3. **Third-party remediation** via `.github/dco.yml` (`allowRemediationCommits: {thirdParty: true}`)
   — a legal declaration on someone else's work. A human decides that, never an agent.

## Automated Checks

### GitHub Actions for PRs

```yaml
# .github/workflows/pr-checks.yml
name: PR Checks

on:
  pull_request:
    branches: [main, develop]

jobs:
  lint:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-node@v4
        with:
          node-version: '20'
      - run: npm ci
      - run: npm run lint

  test:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-node@v4
        with:
          node-version: '20'
      - run: npm ci
      - run: npm test -- --coverage

  build:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-node@v4
        with:
          node-version: '20'
      - run: npm ci
      - run: npm run build

  pr-size:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0
      - name: Check PR size
        run: |
          ADDITIONS=$(gh pr view ${{ github.event.pull_request.number }} --json additions -q '.additions')
          if [ "$ADDITIONS" -gt 1000 ]; then
            echo "::warning::Large PR detected ($ADDITIONS lines). Consider splitting."
          fi
        env:
          GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}
```

### Required Status Checks

```yaml
# Branch protection settings
required_status_checks:
  strict: true
  contexts:
    - lint
    - test
    - build
    - security-scan
```

### CODEOWNERS

```bash
# .github/CODEOWNERS

# Default owners for everything
* @default-team

# Frontend owners
/src/components/ @frontend-team
/src/styles/ @frontend-team @design-team

# Backend owners
/src/api/ @backend-team
/src/database/ @backend-team @dba-team

# DevOps owners
/.github/ @devops-team
/docker/ @devops-team
/terraform/ @devops-team

# Documentation
/docs/ @docs-team
*.md @docs-team

# Security-sensitive files
/src/auth/ @security-team @backend-team
/src/crypto/ @security-team
```

## Contributing to a Repo You Do Not Own

Before opening the PR, run the target repo's own contribution gate — all of it, from its `CONTRIBUTING.md`, not the subset that resembles your usual one. Their checklist is the review contract, and the items that look like boilerplate are the ones that fail.

```bash
gh api repos/OWNER/REPO/contents/CONTRIBUTING.md --jq '.content' | base64 -d
```

Then actually run each item. Two that are routinely skipped and routinely red:

- **The whole-tree analyzer, not the package you touched.** `staticcheck ./...`, `go vet ./...`, `phpstan analyse` at the configured level — scoping it to your directory hides failures your change caused elsewhere.
- **The spell checker.** Repos running cspell in CI usually set `incremental_files_only: true`, so it checks exactly the files your PR touched — a domain term absent from the project dictionary fails the build on a doc-only change. Run it before pushing, and add the word to the project word list using the repo's own tooling rather than rewording to dodge it.

Check `SECURITY.md` before filing anything security-flavoured as a public issue. Many projects route vulnerabilities to a private address, so a public issue is both wrong and unwelcome — and this applies to a finding you were going to *mention* in a PR body too.

Match the repo's commit conventions exactly: Conventional Commits type and scope, sign-off, signature, and any attribution trailer their `CONTRIBUTING.md` requires. A commit-message linter is a pre-commit hook in many repos and will reject the message locally before CI ever sees it.

## PR Lifecycle

### States

```
Draft → Ready for Review → Changes Requested → Approved → Merged
  ↑______________|↑_____________________|
```

**Draft is a state the PR returns to, not one it only starts in.** Opening every PR with `--draft` is the well-known half. The half that gets missed: when work resumes on a PR that is already "ready for review" — a rebase, a round of review fixes, another commit of any kind — convert it back *before the first push*, with `gh pr ready --undo <n>` (`glab mr update <iid> --draft`). Mark it ready again as a separate step, once the checks are green and the user has asked for it. Watching the parked PR is compatible with this: `pr-status.sh --watch` holds through the draft while checks run and returns on the first real event — a red check, an open thread — or with `NEXT: ready` once nothing is running any more (with `--ignore-action ready` that same-poll return is labelled `SETTLED` instead); it does not need the PR to leave draft first (#228).

The reason is what "ready for review" tells everyone else. It is a standing request for a maintainer's time against a specific head, and mid-work heads do not deserve it: between the first fix commit and the last one, the PR advertises for review a state you already know is incomplete — sometimes one you know is broken, when the work is a response to a reviewer's finding. Reviewers who look during that window spend attention on a diff that is about to change, and a green CI run on an intermediate head reads as an endorsement of work that is not finished. The round-trip is two commands.

The tell that this was skipped is a PR whose recent commits are labelled as review fixes while it stayed out of draft throughout. Check before you start, not after — note that `gh pr view --json` spells the field `isDraft`, while the REST payload and `gh api` call it `draft`:

```bash
gh pr view "$PR" --json isDraft,headRefName,state --jq '{isDraft,headRefName,state}'
```

**That state can change from outside your session, and `isDraft` does not say who changed it.** The rule above tells you to convert a ready PR back to draft before your first push — apply it to work *you* resumed, not to a state somebody else just set deliberately. On a shared account the two are indistinguishable in `gh pr view`: the field reads `false` either way, and the account name on the event is yours in both cases. The timeline separates them, and it also dates the change against your own pushes:

```bash
gh api "repos/$OWNER/$REPO/issues/$PR/timeline" --jq \
  '.[] | select(.event|test("ready_for_review|convert_to_draft|head_ref_force_pushed"))
       | "\(.created_at)  \(.event)  \(.actor.login // "-")"'
```

A `ready_for_review` that is *newer* than your last push, or that sits beside a comment you did not write, was a person's decision. Report it and ask; converting it back silently undoes a deliberate act, and the PR author is the one who will be asked why their PR went back into draft. Observed 2026-09-18 on phpDocumentor/guides#1397: the human marked it ready and commented on it at 15:13–15:14Z, a rebase then force-pushed at 15:18Z and 15:20Z, and the agent noticed the state only when an unrelated `gh pr view` printed `isDraft: false`.

**The Draft → Ready edge only exists if the workflow listens for it.** `ready_for_review` is not in the `pull_request` default type set (`opened`, `synchronize`, `reopened`). A workflow declaring a bare `pull_request:` therefore never runs on that transition. Where such a workflow carries the auto-approval — typically a `pr-quality` job gated on `github.event.pull_request.draft == false` — the job skips while the PR is a draft and **nothing re-runs it when the draft is lifted**. The PR then sits at `reviewDecision: REVIEW_REQUIRED` with nothing red and no pending job, which reads as "waiting for a human" and is really "waiting for an event that will never come".

```yaml
on:
  pull_request:
    types: [opened, synchronize, reopened, ready_for_review]
```

**Diagnose it by absence, not by the red.** There is no failing check to find. Compare the auto-approve job's runs against the PR's events: if it ran once at `opened` and skipped, and no run exists for the ready transition, this is the cause — not the Copilot review quota, which is usually also true at that moment and is not why the PR is stuck.

**The opposite face: a workflow that does fire on `ready_for_review` but skips a job there.** The transition then starts a *second* run of the same workflow on the same head, and a required context produced by a job that run skips is reported only by the older run. GitHub shows it as "Expected — Waiting for status to be reported" and keeps the PR `BLOCKED`, although a green check run of that name sits on the commit. Observed on netresearch/t3x-nr-image-optimize#207: `Checks` ran as #212 (with `security / Composer Audit`) and as #213 for `ready_for_review`, where the calling job had `if: github.event.action != 'ready_for_review'`. Re-running the job inside #212 did not clear the block; removing the context from the ruleset did. That GitHub evaluates the newest run of the workflow is an inference from this, not documented behaviour. `pr-status.sh` reports the state as `fix-required-context` and names both runs. Require a check every run of the workflow reports (an aggregate gate job) instead of a job that is skipped on some events.

**The PR that adds the trigger does not deadlock itself.** It is tempting to conclude that opening such a fix as a draft is a trap, since lifting the draft would need the trigger the PR is still adding. For `pull_request` it is not: GitHub reads the workflow file from the **PR's merge ref**, so the `on:` block — `types:` included — comes from the branch under review and is already in force on that PR. Verified on two PRs that *introduced* their own workflow (`netresearch/ofelia#442`, `netresearch/git-workflow-skill#156`): both show a run of the new workflow at their own head SHA with `event=pull_request`.

The trap is real only for `pull_request_target`, which deliberately loads the workflow from the base branch — there the new trigger takes effect for the *next* PR, not this one. Check which of the two the workflow uses before deciding the draft convention has to be set aside.

### Commands

```bash
# Check PR status
gh pr status
gh pr view 123

# Request review
gh pr edit 123 --add-reviewer "@reviewer1,@reviewer2"

# Mark ready for review
gh pr ready 123

# Convert to draft — also the first step whenever work resumes on a ready PR
gh pr ready 123 --undo

# Approve PR
gh pr review 123 --approve

# Request changes
gh pr review 123 --request-changes --body "Please fix X"

# Merge PR
gh pr merge 123 --squash --delete-branch

# Close without merging
gh pr close 123
```

### A stacked PR loses its approvals the moment its base merges

Stacking — PR B opened against PR A's branch so B can build on text or code that exists only there — is the right shape when B has no anchor without A. In such a hand-built stack (GitHub-native stacks behave differently, see [GitHub-native stacked PRs](#github-native-stacked-prs-merge-the-tip-not-each-pr-in-turn)), merging A does not retarget B: GitHub retargets B to `main` only when A's **branch is deleted** — by the repository's `delete_branch_on_merge` setting (`gh api graphql -f query='{ repository(owner:"OWNER", name:"REPO") { deleteBranchOnMerge } }'`; the REST field is `null` without admin rights) or by hand — and even then the child can be closed instead (see [Stacked PRs: retarget before you merge](#stacked-prs-retarget-before-you-merge---delete-branch-only-at-the-end)). With the setting off, B stays on A's stale branch until you rebase it onto `main` and run `gh pr edit B --base main` yourself; say that in B's body rather than promising automation. Whichever way the retarget happens, it also **dismisses every review on B**, because the base changed:

```
reviews : github-actions=DISMISSED   decision=REVIEW_REQUIRED
```

Nothing about B changed. Its head SHA is the same, its checks are still green, no file moved. But `REVIEW_REQUIRED` is a host gate, not advice, so B cannot merge until an approval lands on that head again — and an automated approver only reruns on a new head. The recovery is to give it one, with the plain (merging) form of the command in [Updating a PR branch without a local clone](#updating-a-pr-branch-without-a-local-clone--gh-pr-update-branch---rebase):

```bash
gh pr update-branch $PR --repo $OWNER/$REPO
```

That merges the now-advanced base into B, which re-triggers CI **and** the approval workflow. Budget the full check matrix again, not a re-check.

**There is a cheaper recovery, and it is the usual case.** `update-branch` is the right tool when B's *tree* has to catch up — the base advanced and B needs its content, or the two conflict. When nothing about B is stale and only the approval was dismissed by the retarget, **re-running the workflow that produced the approval restores it without a new head and without a second matrix**:

```bash
RUN=$(gh api --paginate "repos/$OWNER/$REPO/actions/runs?branch=$BRANCH&per_page=100" \
      --jq '[.workflow_runs[]|select(.name=="<the approving workflow>")]|sort_by(.created_at)|last|.id')
gh api "repos/$OWNER/$REPO/actions/runs/$RUN/rerun" -X POST
```

The head SHA never changes, so nothing else is dismissed and the existing green checks still count. Find the workflow name from the check-run that carries the approval (`gh api repos/$OWNER/$REPO/commits/$SHA/check-runs`), not from the review's author — the review is submitted by `github-actions[bot]` whatever produced it.

Observed 2026-08-21 on netresearch/t3x-nr-llm#871: `update-branch` would have re-run 93 checks to recover one dismissed approval on a two-file documentation PR whose tree was already correct.

**The cheap recovery does not hold when the dismissal message is "The merge-base changed after approval."** The cause is that the merge base changed after the approval — in a merge-queue repository typically because a sibling PR merged into the base — and the branch still forks from the older base. Every later approval on that fork is dismissed again with the same message — also one on a new head pushed without a rebase — so rebase the branch onto the current base (or run `gh pr update-branch`) instead of re-running the approver. Observed once, 2026-10-28 on netresearch/t3x-nr-vault#480: after #479 merged, the approvals on three new heads pushed within eleven minutes were each dismissed with that message, and the first approval after the rebase held.

**A trap in the diagnosis, not the fix.** `pr-merge.sh` reports the gate it knows how to name, and a dismissed approval is not one of them — on #871 it answered "Copilot is OUT OF REVIEW QUOTA" and asked for a self-review attestation that was already posted, correctly, for the current head. Both statements were true and neither was the cause. The cause is only visible in the timeline:

```bash
gh api --paginate "repos/$OWNER/$REPO/issues/$PR/timeline?per_page=100" \
  --jq '.[]|select(.event|test("review_dismissed|reviewed|head_ref_force_pushed"))
        |"\(.created_at)  \(.event)  \(.dismissed_review.dismissal_message // "")"'
```

```
08:22:33  review_dismissed        approved
08:23:10  reviewed
10:53:59  review_dismissed        The base branch was changed.
```

Read `reviewDecision` before believing a merge tool's `NEXT:` line. `REVIEW_REQUIRED` on a PR whose checks are green and whose threads are resolved means an approval was dismissed, and the message naming a review *path* is describing the door it checked, not the one that is shut.

Note the difference in *why* you reach for it. That section's caution is that `--rebase` force-updates and *can* reset approvals; here the approvals are **already** gone before you touch anything, dismissed by the retarget itself, and the update is what restores them.

Two things follow when you plan a stack:

- **Expect the second CI run.** The stack saves you a conflict, not a pipeline. If B's diff would conflict only trivially with A, opening B against `main` and resolving once may be cheaper than a retarget plus a full rerun.
- **Merging the base advances `main`, so the child may now conflict.** The retarget makes B's *diff* correct, not its *tree*: anything both PRs touched — a shared `CHANGELOG.md` "Unreleased" section is the usual one — conflicts on the update-branch. Resolve it there; do not merge the base into the child while the child is queued.

Observed 2026-08-13 on netresearch/t3x-nr-llm#759, stacked on #758 for a documentation anchor that existed only on that branch.

**The same cost without a stack: sibling PRs that all edit `CHANGELOG.md`.** Splitting one plan into N independent PRs against `main` avoids retargeting, but if each PR adds its own entry under `[Unreleased]` and the base branch requires branches to be up to date before merging (`strict_required_status_checks_policy: true`, visible in `gh api repos/OWNER/REPO/rules/branches/main`), the merges serialize: every merge moves `main`, every remaining PR is now `DIRTY` on the changelog, and each needs a rebase, a conflict resolution and a **full CI run** before it can merge. N PRs cost N−1 extra pipelines, one after another — five PRs in one repository took four such rounds at roughly an hour each while runners were scarce. Decide this when you split the work, not when the second merge lands:

- **Keep the changelog out of the siblings.** Add all entries in one final PR (or in the release PR, where the repository allows it), so the feature PRs touch disjoint files and stay mergeable in any order. Where the repository has `changelog.d/`, each sibling adds its own fragment instead, named and formatted as that directory's `README.md` specifies (for example `<branch-slug>.<section>.md`), and never edits `CHANGELOG.md`. The fragments are separate files, so the siblings do not conflict on the changelog; under the strict up-to-date rule above, each sibling still has to update its branch and rerun the required checks after every earlier merge.
- **The same holds for any file every sibling appends to,** such as a shared `benchmark_test.go`: two PRs that each add a function at the end of one file conflict like two changelog entries. Put each PR's new tests and benchmarks in a file of their own (`bench_<topic>_test.go`, `<topic>_test.go`), so the queue can merge them in any order. Observed 2026-11-22 on netresearch/go-cron#497–#499: all three appended benchmarks to `benchmark_test.go`, and the second and third each needed a rebase, a re-signing and a full CI run.
- **Or accept the serial cost deliberately** and fix the merge order up front, so each rebase happens once, against the PR merged just before it — rebasing all of them after every merge only multiplies the pipelines.
- **Resolve by keeping every entry,** in Keep a Changelog order (Added, Changed, Deprecated, Removed, Fixed, Security), and check the result by listing the section's headings and entry titles: each entry exactly once.
- **Re-run the local checks after each rebase.** The branch now contains every earlier merge; a conflict elsewhere (a shared `Services.yaml` exclude list, for example) is a semantic merge, not a formality.

Observed 2026-09-14 on netresearch/t3x-nr-vault#345–#349.

### Handling Stale PRs

```yaml
# .github/workflows/stale.yml
name: Mark Stale PRs

on:
  schedule:
    - cron: '0 0 * * *'  # Daily

jobs:
  stale:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/stale@v9
        with:
          repo-token: ${{ secrets.GITHUB_TOKEN }}
          stale-pr-message: 'This PR has been inactive for 14 days. Please update or close.'
          days-before-stale: 14
          days-before-close: 7
          stale-pr-label: 'stale'
```

## Conflict Resolution

### Two independent PRs needing the same hunk — make it byte-identical

When two PRs split out of one piece of work both need the same addition (a
`catch` block both paths now reach, an enum case both use, the same import),
there are three options and only one of them is good:

| Approach | Cost |
|---|---|
| Stack the second PR on the first | Second PR can no longer merge on its own |
| Put the hunk in one PR only | The other PR is broken until that one lands — a merge-order trap |
| **Put the identical hunk in both** | **Git merges it once, in any order** |

Git treats the same change at the same place as *one* change, so both PRs merge
cleanly and the hunk appears exactly once in the result. That removes the
ordering constraint entirely, which matters because maintainers merge in
whatever order they review.

It only works if the text matches **byte for byte** — same wording, same
indentation, same position, and the same import placement (run the project's
formatter in both branches, or the import sorter will reorder one of them). Copy
it mechanically rather than retyping, and compare the two extracts. `<first-line>`
and `<last-line>` are the first and last lines of the hunk, used as `sed`
address patterns:

```bash
git show <other-branch>:<path> | sed -n '/<first-line>/,/<last-line>/p' > /tmp/hunk
diff <(sed -n '/<first-line>/,/<last-line>/p' <path>) /tmp/hunk && echo identical
```

Then prove the property instead of assuming it — merge every order in a
throwaway clone and check the result. Abort the run on the first conflict:
continuing would leave the repo mid-merge and every later result meaningless.

```bash
git clone -q --shared <bare-repo> /tmp/mergetest && cd /tmp/mergetest
for order in "<branch-A> <branch-B>" "<branch-B> <branch-A>"; do
  git reset -q --hard <base>
  for b in $order; do
    git merge -q --no-edit "$b" || { echo "CONFLICT: $b in order [$order]"; git merge --abort; exit 1; }
  done
done
# counts matching LINES, so use one distinctive line of the hunk, not the hunk
grep -cF '<one distinctive line of the hunk>' <path>   # must be 1, not 2
```

State in both PR bodies that the hunk is identical and why, so a reviewer does
not "clean up" the duplicate in one of them.

### Before Merging

```bash
# Update feature branch with latest main
git checkout feature/my-feature
git fetch origin
git rebase origin/main

# If conflicts occur
# 1. Edit conflicting files
# 2. Stage resolved files
git add <resolved-file>
# 3. Continue rebase
git rebase --continue

# Force push (only on feature branches!)
git push --force-with-lease
```

### Merge Conflicts in PR

```bash
# Option 1: Rebase (preferred for clean history)
git checkout feature/my-feature
git fetch origin
git rebase origin/main
# Resolve conflicts
git push --force-with-lease

# Option 2: Merge main into feature
git checkout feature/my-feature
git merge origin/main
# Resolve conflicts
git commit
git push
```

### A series of sibling branches: rebuild append-only sections, don't merge them

When several of your own branches wait on one another, each needs `main` merged
in again after the previous one lands. For an **append-only** section — a
CHANGELOG's `[Unreleased]`, a toctree, an index — the second and later merges of
that series behave differently from the first, and a resolver that works on the
first silently corrupts the rest.

The trap is any resolver whose premise is *"ours holds only my additions"* —
fold-ours-into-theirs, `git checkout --ours` on a hunk, a script that appends one
side to the other. That premise holds for the first merge only. Afterwards
"ours" already contains everything the previous merge brought in, so each round
appends `main`'s entries **again**. There are no conflict markers, the diff looks
plausible, and the damage is visible only by counting: five branches merged in
sequence produced ten `[Unreleased]` bullets standing three and four times over,
and two of the PRs carried it to `main` before anyone noticed.

Rebuild instead of merging. Take *theirs* (current `main`) verbatim, lift your
own block out of *ours* by a distinctive first line, and insert it under the
existing heading:

```bash
git show :3:CHANGELOG.md > /tmp/theirs.md   # current main
git show :2:CHANGELOG.md > /tmp/ours.md     # your branch
# extract your block from ours, insert into theirs under the matching heading
```

Then assert before committing — the three checks that catch every variant of
this failure:

- the heading count is unchanged (no second `### Added`),
- your block appears exactly once, above the newest released section,
- no top-level bullet's first line occurs twice in the section.

The same three assertions find it after the fact, which is how the duplication
above was eventually caught.

### Updating a PR branch without a local clone — `gh pr update-branch --rebase`

To bring a **conflict-free** PR up to date with its base without checking it out, rebase its head branch remotely:

```bash
gh pr update-branch <number> --repo <owner>/<repo> --rebase
```

Unlike the plain `gh pr update-branch` (which *merges* base into the branch and leaves a merge commit), `--rebase` keeps linear history — compatible with rebase-only repos. It only succeeds cleanly when the PR has no conflicts (`mergeable: MERGEABLE`); on conflicts, fall back to a local rebase. It **force-updates** the branch, so it re-triggers CI and can reset review approvals — only worth it when staleness actually blocks the merge. Works well for a bulk "rebase all my open PRs that need it" sweep (`gh search prs --author=@me --state=open` → loop).

**Not in a repository that requires signed commits.** GitHub writes the new commits server-side and signs none of them, so every PR it touches is then `BLOCKED` on the missing signature — see [`gh pr update-branch` re-writes the head UNSIGNED](#gh-pr-update-branch-re-writes-the-head-unsigned) for the local rebase that re-signs. A Renovate pull request is the case where that local rebase is wrong too — not for the signature, which a maintainer rebase replaces as expected (see the contributor-PR section above), but because Renovate stops updating a branch somebody else pushed to, and the shared auto-merge workflow acts only on events whose actor is the bot: ask Renovate to rebase instead, with the `rebase` label or the rebase checkbox in the PR body (github-project skill, `references/dependency-management.md`). Check the PR's labels before that: a PR labelled `deps-no-automerge` or `deps-major` is skipped by the shared auto-merge workflow and waits for a human review after the rebase, so the rebase alone does not merge it. Observed 2026-10-23 on netresearch/typo3_http_guard#21, #23 and #24: three Renovate PRs rebased with `--rebase` went `BLOCKED` on unsigned heads until the rebase checkbox had Renovate push signed commits.

**Judge "behind" correctly — don't trust `mergeStateStatus` alone.** GitHub only reports `mergeStateStatus: BEHIND` when the base enforces *"require branches to be up to date before merging."* Without that rule a PR many commits behind base still shows `CLEAN`/`BLOCKED`, never `BEHIND`. To know how far behind a PR actually is, ask the compare API:

```bash
gh api "repos/<owner>/<repo>/compare/<base>...<headSha>" --jq '{behind: .behind_by, ahead: .ahead_by}'
```

A conflict-free PR that is merely behind (no `BEHIND` flag, `mergeable: MERGEABLE`) does **not** need a rebase to merge — rebasing it is optional churn that re-runs CI. Reserve it for PRs the base blocks on staleness, or ones so far behind they should be re-validated against current base.

### Commit Before Rebase — Correct Push Ordering

When you have uncommitted local changes that need to be pushed, the order matters:

```bash
# ✅ Correct — commit first, then sync, then push
git add <files>
git commit -m "message"
git fetch origin
git rebase origin/<branch>
git push

# ❌ Wrong — rebase aborts with "please commit your changes or stash them"
git fetch origin
git rebase origin/<branch>   # aborts with error if working tree is dirty
git add <files>
git commit -m "message"
git push                     # rejected as non-fast-forward
```

The "fetch+rebase before push" rule means **before pushing**, not before committing. `git rebase` requires a clean working tree — it aborts with an error when uncommitted changes are present, leaving the branch behind the remote. The subsequent push is then rejected as non-fast-forward, requiring an extra fix cycle.

### Verify a push actually landed (never grep push output)

A push can silently fail to land while a piped command swallows the signal — `git push … | grep 'new branch'` or `… | tail` can hide a non-zero exit (wrong remote/auth, or an *empty* commit because a path was silently excluded by `.gitignore`). Confirm the remote ref moved, by SHA — don't infer success from push output:

```bash
git push -u origin "$BR"
REMOTE_SHA=$(git ls-remote origin refs/heads/"$BR" | cut -f1)   # no fetch, no fatal if branch absent
[ "$(git rev-parse HEAD)" = "$REMOTE_SHA" ] && echo "landed" || echo "DID NOT LAND"
```

Likewise verify staging of any path that might be gitignored with `git status --short` before committing — an empty commit pushes "successfully" yet changes nothing.

The same trap applies to **every command whose exit code gates the next step**, not
just `git push`: in POSIX shells a pipeline's status is that of its **last** command
(`tail`, `grep`) unless `set -o pipefail` is active — and even with pipefail, a
trailing `grep` that matches nothing fails a *green* build. Real case:
`docker build … 2>&1 | tail -2 && echo OK` printed `OK` for a **failed** build, and
the broken branch was pushed before anyone noticed. Gate on the command's own exit
code; keep log inspection out of the gate:

```bash
docker build . > build.log 2>&1
rc=$?
tail -20 build.log            # inspection only — never part of the gate
[ "$rc" -eq 0 ] || exit 1
```

### `--force-with-lease` Rejected with "stale info"

Three different causes produce this message: the tracking ref moved (below), there is no tracking ref at all (the subsection after it), or the remote branch is gone because the PR already merged (the subsection after that). None of them is a reason to escalate to plain `--force`.

On PRs that bots touch (auto-approve, Renovate/Dependabot, a CI step that pushes), `git push --force-with-lease` can be rejected with `stale info` even when your local work is correct: a bot updated the remote branch since your last fetch, so the lease's expected ref (your `origin/<branch>` tracking ref) no longer matches and the push aborts. This is the safety check working — don't escalate to plain `--force`.

Fetch, see what arrived, then push — the lease now matches the ref you just fetched:

```bash
BR=feature/my-feature
git fetch origin "$BR"
git log HEAD..origin/"$BR"               # what the bot pushed — safe to discard?
git push --force-with-lease origin "$BR" # lease compares against the fetched tracking ref
```

If a bot keeps pushing inside the fetch→push window so the plain lease never matches, pin it to the head you just inspected. This pins, not skips, the check — it accepts exactly that SHA, so only run it right after the `git log` above confirms those commits are safe to discard:

```bash
git push --force-with-lease="$BR:$(git rev-parse origin/"$BR")" origin "$BR"
```

#### When the push target is a URL, not a remote

Fetching does not help — and cannot — if the push names a URL:

```bash
git push --force-with-lease git@github.com:me/repo.git HEAD:my-branch
# ! [rejected]  HEAD -> my-branch (stale info)
```

A URL has no remote-tracking ref, so the lease has nothing to compare against and the push is rejected every time, however recently you fetched. This is not the safety check catching a real race; it is the check with no input. Typically hit when pushing to a fork that was never added as a remote — `gh repo fork --clone=false` creates the fork on the server but adds nothing locally.

Add the remote once, fetch it, then push to it by name:

```bash
git remote add fork git@github.com:me/repo.git
git fetch fork
git push --force-with-lease fork HEAD:my-branch
```

`git remote -v` before force-pushing is the cheap check: if the target is not listed there, the lease cannot work. Do not reach for plain `--force` — that discards the protection instead of supplying it.

#### When the branch is gone because the PR already merged

The same `stale info` appears when there is nothing left to push to: auto-merge took the PR while you were preparing the amend, and the merge deleted the branch. The lease has no remote ref to compare against, so it refuses — identically to the two cases above, and the documented remedy for the first one does not help.

The tell is in the fetch, not the push, and it is easy to miss because the fetch is usually run with its output discarded:

```bash
git fetch origin "$BR:refs/remotes/origin/$BR"
# fatal: couldn't find remote ref release/v1.8.2   ← the answer is HERE
git push --force-with-lease
# ! [rejected]  (stale info)                       ← same message, different world
```

The local `origin/<branch>` usually still exists — your own earlier push created it — so the tracking ref looks healthy and only the fetch knows the truth. Do not pin the lease to it as a workaround: `--force-with-lease="$BR:$(git rev-parse origin/"$BR")"` is the documented remedy for the *first* cause, and here `git rev-parse` may fail outright, leaving the substitution empty and the expectation meaningless.

So when a lease refresh does not fix `stale info`, read the fetch's own output before pinning the lease harder, and check the PR rather than the ref: `gh pr view <n> --json state,mergedAt`. If it says `MERGED`, the PR's changes are on its base branch — under squash or rebase merges as new commits, so the original head SHA need not be there at all — and a local `git commit --amend` cannot change the merged result. Do not recreate or rewrite the branch only to change a commit message. Observed on a fleet release sweep where four bump PRs auto-merged between the commit and the amend; two rounds went into the lease before the `couldn't find remote ref` line was read.

### Complex Conflicts

```bash
# Use a merge tool
git mergetool

# Or use specific tool
git mergetool --tool=vscode
git mergetool --tool=meld

# Configure default tool
git config --global merge.tool vscode
git config --global mergetool.vscode.cmd 'code --wait $MERGED'
```

## PR Analytics

### Metrics to Track

1. **PR Size**: Average lines changed
2. **Review Time**: Time from creation to first review
3. **Time to Merge**: Creation to merge
4. **Review Rounds**: Number of change requests
5. **Throughput**: PRs merged per week

### GitHub Insights

```bash
# List PR stats
gh pr list --state merged --json number,title,createdAt,mergedAt,additions,deletions

# PR age analysis
gh pr list --state open --json number,createdAt | jq 'map({number, age: (now - (.createdAt | fromdateiso8601)) / 86400})'
```

## Review Thread Management

### Replying to Review Threads

When addressing review feedback, reply directly to the thread (not a new comment):

```bash
# Find the thread ID for a comment
gh api repos/OWNER/REPO/pulls/NUMBER/comments \
  --jq '.[] | {id, node_id, body}'

# Reply to a review thread via GraphQL
gh api graphql -f query='
  mutation($body: String!, $threadId: ID!) {
    addPullRequestReviewThreadReply(input: {
      body: $body,
      pullRequestReviewThreadId: $threadId
    }) {
      comment { id }
    }
  }' \
  -f body="Fixed in commit abc123" \
  -f threadId="PRRT_xxxxx"
```

### Resolving Review Threads

After addressing feedback and pushing fixes:

```bash
# Resolve a review thread
gh api graphql -f query='
  mutation($threadId: ID!) {
    resolveReviewThread(input: {threadId: $threadId}) {
      thread { isResolved }
    }
  }' \
  -f threadId="PRRT_xxxxx"

# List unresolved threads
gh api graphql -f query='
  query($owner: String!, $repo: String!, $pr: Int!) {
    repository(owner: $owner, name: $repo) {
      pullRequest(number: $pr) {
        reviewThreads(first: 50) {
          nodes {
            id
            isResolved
            comments(first: 1) {
              nodes { body }
            }
          }
        }
      }
    }
  }' -f owner=OWNER -f repo=REPO -F pr=NUMBER
```

### Handling Many Review Threads (Pagination)

**Critical:** GitHub GraphQL API has a limit of 100 items per page. For PRs with many
review comments (e.g., 127+ threads from automated reviewers), you MUST use pagination:

```bash
# Fetch ONE page of up to 100 threads; repeat with the returned endCursor
# until hasNextPage is false to cover all threads
gh api graphql -f query='
  query($owner: String!, $repo: String!, $pr: Int!, $cursor: String) {
    repository(owner: $owner, name: $repo) {
      pullRequest(number: $pr) {
        reviewThreads(first: 100, after: $cursor) {
          pageInfo {
            hasNextPage
            endCursor
          }
          nodes {
            id
            isResolved
            comments(first: 1) {
              nodes { body path }
            }
          }
        }
      }
    }
  }' -f owner=OWNER -f repo=REPO -F pr=NUMBER

# Loop until pageInfo.hasNextPage is false, passing each endCursor:
# -f cursor="Y3Vyc29yOnYyOpHOABCD..."
```

**Real-world lesson (PR #575):** Automated reviewers can generate 100+ comment threads.
Without pagination, only the first 100 threads are returned, leaving others unaddressed.

## A Green Job Is Not a Green Test Run

Job status answers "did the command exit 0". It does not answer "did the tests pass".
Where a pipeline publishes a test report, read it — the two disagree more often than
they should, and the report is the stronger statement.

```bash
# Same placeholders as the GitLab section below: GITLAB_HOST, $P the URL-encoded
# project path or numeric id, $TOKEN a PRIVATE-TOKEN.
export GITLAB_HOST=git.example.com

# GitLab: the report, not just the job list
curl -s -H "PRIVATE-TOKEN: $TOKEN" "https://$GITLAB_HOST/api/v4/projects/$P/pipelines/$PIPELINE/test_report" \
  | jq '{total_count, failed_count, suites: [.test_suites[] | {name, failed_count, total_count}]}'

# GitHub: the rollup hides startup failures entirely — see the section below
gh run list --repo "$R" --commit "$SHA" --json name,status,conclusion
```

Two ways a check stops being a gate without anyone noticing:

- **The command mutates instead of checking.** A job running `php-cs-fixer fix`
  (rather than `fix --dry-run`) repairs the files in the container, throws them away
  with it, and exits 0. Every repaired file is recorded as a failed case in the JUnit
  report while the job is green. One project had run that way for three and a half
  years — 30 standing violations, a permanently green gate, and the evidence expiring
  with the artifact about an hour after each run.
- **Nothing is enforced because nothing fails.** `allow_failure: true` (GitLab) and
  non-required checks (GitHub) are legitimate, but they make the pipeline's colour a
  poor summary. Before reading a pipeline as approval, list which jobs can actually
  block:

```bash
curl -s -H "PRIVATE-TOKEN: $TOKEN" "https://$GITLAB_HOST/api/v4/projects/$P/pipelines/$PIPELINE/jobs" \
  | jq -r '.[] | select(.allow_failure == false) | "\(.status)  \(.name)"'
```

When a report's numbers look implausible — everything failing, or nothing at all —
check the artifact before believing it. An expired or never-collected JUnit artifact
reports `total_count: 0`, which reads like "no failures" and means "no data".

## Diagnosing CI Failures (Annotations First)

> Failure first-step, not pre-merge gate. The Merge Gate below uses `annotations_count` as a *warnings present?* signal after success. This section is the inverse: when a workflow has *failed* and you don't yet know why, read the annotation text **first**, before any other diagnostic action.

### Anti-pattern

When a GitHub Actions run fails — especially with `startup_failure`, "no jobs ran", "config invalid", or any failure where the PR summary view shows just a red X with no detail — do **not**:

- Speculate about transient infra issues
- Blame upstream commits or reusable-workflow regressions
- Diff the workflow YAML against the last known good revision
- Re-run the workflow hoping it passes

…before reading the check-runs annotations. The literal validator error is almost always sitting there in one line. Annotations are **invisible in the PR summary view** — they're only rendered in the Actions UI under each job's "Annotations" panel, easy to miss.

### Recipe

```bash
SHA=$(git rev-parse HEAD)  # or the failing commit SHA

# 1. Find every check run on that commit that has annotations
#    {owner}/{repo} are gh api placeholders — auto-resolved from cwd or $GH_REPO
gh api "repos/{owner}/{repo}/commits/$SHA/check-runs" --paginate \
  --jq '.check_runs[] | select(.output?.annotations_count? // 0 > 0) | "\(.id)\t\(.name)"' |
while IFS=$'\t' read -r run_id name; do
  echo "=== $name ==="
  # 2. Print the annotation text (level, file, line, message).
  #    --paginate guards against runs with > 100 annotations (rare for startup
  #    failures, common for linters like reviewdog).
  gh api "repos/{owner}/{repo}/check-runs/$run_id/annotations" --paginate \
    --jq '.[] | "[\(.annotation_level)] \(.path):\(.start_line) \(.message)"'
  echo ""
done
```

Drop this into the troubleshooting flow as **step 0**. If the annotations are empty, *then* fall back to logs (`gh run view RUN_ID --log-failed`) and YAML diffs.

### Real-world example

A reusable-workflow caller failed with `startup_failure` and zero jobs. Multiple turns were spent blaming upstream `netresearch/typo3-ci-workflows@main` commits and even pinning to a known-good SHA as a workaround. The annotation said the actual cause in one line:

> Error calling workflow '...'. The nested job 'preflight' is requesting 'actions: read', but is only allowed 'actions: none'.

Fix: one-line `actions: read` add to the caller's `permissions:` block ([t3x-nr-passkeys-be@0533835](https://github.com/lufox-digital/t3x-nr-passkeys-be/commit/0533835)). Reading the annotations first would have collapsed a 6-step diagnostic loop into a 2-step fix.

### Fixing the failure: reproduce the *exact* job, gate the push on a read verify

Three traps when fixing a red CI job:

- **Reproduce the exact failing step, not a proxy.** A passing *local* `make test` / `phpunit` does not prove the failing CI job is fixed — the job may fail on a different step or matrix cell (e.g. a `php -l` lint sweep over `vendor/` on PHP 8.4/8.5, or a stricter runner version) that your proxy never runs. Read which job + step failed and run *that* command, on that version, before claiming the fix.
- **Make the push a separate step, gated on a verify you actually read.** Bundling verify-and-push in one `&&` block force-pushes before the result is seen — a run that printed `FAIL` still gets pushed. Capture the verify to a file, read it, and push only on a confirmed-clean result:

```bash
run_tests > /tmp/verify.log 2>&1; RC=$?
cat /tmp/verify.log; echo "rc=$RC"   # read the log + exit code first
[ "$RC" -eq 0 ] && git push || echo "STOP — tests failed, do not push"
```

- **Cap memory when the fix activates or relies on a loop.** A bug-fix can make previously-dead code *live* — and if the now-live path paginates or loops over an external (or mocked) response, an **unbounded** loop can exhaust RAM and OOM-crash the whole machine when you reproduce the test locally. (Real case: restoring a deleted variable unblocked a code path whose `while True` pagination loop then grew a MagicMock to >20 GB RSS and took down the VM.) Two defenses, apply both:
  - **Run the repro under a memory cap** so a runaway loop fails fast instead of freezing the box: `( ulimit -v 6000000; pytest tests/… )` (≈6 GB virtual). Do this whenever a loop's termination depends on code you just changed. `ulimit -v` is a Linux mechanism — it is ignored on macOS/Darwin, so there run the repro inside a container instead (`docker run --memory=6g …`) or use another runtime-level cap.
  - **Bound the loop itself** — `for _ in range(MAX_PAGES): … else: raise RuntimeError(...)` — rather than trusting the response's metadata (or a test mock) to signal the last page; and give the test a finite mock (`side_effect=[page1, page2]`), never a bare mock whose `.get()` is truthy forever.

### Relationship to the Merge Gate annotations check

| Stage | Question | Endpoint |
|-------|----------|----------|
| Failure diagnosis (this section) | "Why did the run fail?" | `/check-runs/{id}/annotations` (read messages) |
| Pre-merge gate (below) | "Are there warnings to clear before merging green CI?" | `/commits/{sha}/check-runs` (count > 0) |

Same endpoint family, different question — read the annotation text on failure, count it on success.

## Merge Gate

Before merging any PR, run this gate. If any check fails, stop and fix the underlying issue rather than overriding.

### Pre-Merge Checklist

- [ ] **All review threads resolved** — no unresolved conversations
- [ ] **No ongoing review, and the bot's latest review is on the head commit** (if assigned) — a `copilot_code_review` ruleset can re-block when the head changes; see "Rulesets" below
- [ ] **Rulesets checked** — `gh api repos/{owner}/{repo}/rules/branches/BASE`, not just classic branch protection
- [ ] **Branch rebased on target** — no stray merge commits in PR branch
- [ ] **All CI checks pass** — green status on every required check
- [ ] **No CI annotations** — check job annotations, not just pass/fail (see below)
- [ ] **Signed commits** — every commit in the PR is signed (see "Signing and DCO Failures" below if blocked)
- [ ] **DCO sign-off** — every commit has a `Signed-off-by:` trailer matching `git config user.{name,email}` (required when the `probot/dco` check is enabled)
- [ ] **No intermediate planning artifacts** — `bash skills/git-workflow/scripts/spec-cleanup-guard.sh` exits 0; superpowers specs/plans (`docs/superpowers/**`) and other scratch planning files must not reach the base branch (see "Spec-Cleanup Guard" below and `references/spec-cleanup.md`)

### PR-green is not main-green — jobs gated on `push`/`merge_group` don't run on the PR

A PR's checks are only the workflows that trigger on `pull_request`. A job gated on `push: [main]` (or the `merge_group` event) never runs on the PR, so a green PR does **not** clear it — the job fires *after* merge and can turn `main` red on a change the PR "passed". Before merging, diff each workflow's trigger against what actually ran on the PR; for any `push`/`merge_group`-only job (a deploy, a boot/smoke test, a container-compile), reproduce it locally on the merge result first.

This bites hardest on dependency bumps. A resolver succeeding (`composer update` / `npm install` resolves cleanly) is **necessary but not sufficient**: a loose constraint can select a *released* sibling whose code predates compatibility with the new dependency, so it installs but fails at runtime.

- Real case: a project bumped `nr-llm ^0.12 → ^0.22`. Every `pull_request` check passed. The `validate` job — gated on `push: main`, so absent from the PR — boots the app and compiles the DI container; post-merge it failed because a *released* sibling (`t3-cowriter v3.1.1`, constraint `nr-llm >=0.3 <1.0`) referenced a class the new `nr-llm` had removed. Resolution was green; the runtime compile was not. Recovery cost a sibling release plus a follow-up PR.
- Verify the runtime path, not just resolution: run the actual boot/compile (or the exact `push:main`-only job) against the resolved tree locally before merging. For the class-not-found family, a fast proxy is to confirm every referenced upstream symbol still exists at the *resolved* version.

### A parallel-merged config PR turns your green check red on main

The second way PR-green diverges from main-green needs no `push:`-gated job: a PR's lint/analysis runs are pinned to the **config on the PR branch**, and a sibling PR that adopts a stricter shared config (rector/eslint/phpstan rule sets) can merge between your last CI run and your merge. Both PRs are green in isolation; the merge result on `main` fails the very check both passed. Nothing lied — the config changed under you.

- Real case (2026-08-04, t3x-nr-vault): PR A was rebased and merged in parallel with PR B ("adopt the shared org rector config", which added `NewlineAfterStatementRector`). PR A's green Rector run predated that config; `ci / Rector` went red on `main` over one missing blank line. Recovery was a one-line fix-forward PR.
- Rebasing before merge does **not** close the window — the config PR can land after your rebase. Only a merge queue or a "require branches to be up to date" rule makes it structurally impossible; where neither is on, expect this occasionally on active repos.
- Consequence: watching the post-merge run on `main` is part of the merge, because this failure class is visible nowhere else. When it fires, diff `main`'s history for config-touching merges since your branch's last CI run and fix forward against the new config — it is mechanical, not an investigation into which check was wrong.

Two checks shrink the window before either PR merges. Neither closes it; only the queue or the up-to-date rule does.

- **A sibling PR adds or tightens a check: run its checker against your tree.** Whichever of the two merges second turns the base red, and neither PR's pipeline can show it, because each runs only its own copy of the check. When the check is a self-contained script, take it from the sibling's head and run it in your worktree. `refs/pull/<N>/head` exists for every PR, from a fork or not, but only in the repository the PR targets; in a fork checkout `origin` is your fork, so fetch from the remote that names the target repository (`git remote -v` says which):

  ```bash
  UPSTREAM=origin      # the remote whose URL is the repository the PRs target
  git fetch "$UPSTREAM" "refs/pull/<N>/head"
  G=$(mktemp)
  git show "FETCH_HEAD:<path/to/guard>" > "$G" \
    && bash "$G"       # run it the way the sibling's workflow runs it, from your worktree root
  ```

  The `&&` matters: when the path is wrong, `git show` fails and leaves `$G` empty, and running an empty file exits 0 — a pass for a check that never ran.

  A finding there is yours to fix now, or a conflict to settle with the sibling's author before either merges. When the check is a shared config (rule set, linter preset) instead of a script, check out the sibling's config files into a scratch worktree of your branch and run the linter there.
- **A sibling PR changes rendered output: rebase and run the suite before marking ready.** Fixtures pin what the code emits, so a merged change to a string, a template or a class name leaves every other branch's expected output stale, and the last green run on your branch predates it. Before taking a PR out of draft or asking for the final review, fetch the base from the target repository (`git fetch "$UPSTREAM" <base>`, the same remote as above; in a fork checkout `origin/<base>` is your fork's copy and can lag), compare `git merge-base HEAD FETCH_HEAD` with `FETCH_HEAD`, and when the base moved, rebase onto it and run the full test suite rather than trusting the earlier run.

### A stack needs push access to the repository the PRs target

A pull request's base must be a branch **in the repository the PR is opened
against**. Stacking PR2 on PR1's branch therefore requires that branch to exist
there — which it does when you push branches to the target repo, and does not
when you contribute from a fork. Upstream has no `feature/x`; it lives in your
fork, and `gh pr create --base feature/x` answers with four clauses, of which
only the last is the cause:

```
pull request create failed: GraphQL: Head sha can't be blank, Base sha can't be
blank, No commits between upstream:feature/x and myfork:follow-up, Base ref must
be a branch (createPullRequest)
```

`No commits between` is the misleading one — the branches differ, and diffing
them to find out why wastes the time this note exists to save.

Check before you plan around a stack, not after you have built it:

```bash
gh api "repos/$UPSTREAM" --jq '.permissions.push'   # false → no stack there
```

With `push: false` there are three options:

- a single PR;
- a second PR that waits for the first to merge and then targets the branch
  the first one merged into;
- a second PR opened now against that same branch, carrying the first PR's
  commits. Its first paragraph names the prerequisite, and it stays
  unmergeable until the prerequisite lands (Draft or a required check, see
  `references/merge-dependencies.md`). Confirm that a CI run on its head, the
  combined commits, succeeded: a fork push runs nothing when Actions are off
  on the fork. Once the first PR has merged, fetch the target from the
  upstream remote (`origin` is the fork and can lag behind), check that it
  contains the merge (`gh pr view <first> --json mergeCommit`, then
  `git merge-base --is-ancestor <sha> upstream/<target>`), and rebase onto
  it. After a merge commit the duplicated commits drop out; after a squash,
  replay only the own commits with
  `git rebase --onto upstream/<target> <last commit of the first PR>`. Seen on
  sebastianfeldmann/phpbu#406, which carried the commits of
  sebastianfeldmann/phpbu#405.

Opening the follow-up in
your own fork keeps it reviewable and off the upstream's list, but it is not a
stack: the maintainers cannot see it in the queue.

This bites hardest when a review suggests splitting one PR into two, since the
split is proposed in the same breath as the stack that would deliver it. On a
fork, "I'll split this into a base PR and a follow-up" is a promise about the
merge order, not about what can be opened today — say which one you mean.

### Before splitting a PR, run each half without the other

A split is only real if both halves stand on their own. The half that carries a
test and the half that makes CI accept it are the common trap: they read like
"the change" and "the infrastructure for the change", and they are one commit's
worth of coupling. Check it the cheap way — build each half and run the gates on
it — before proposing the split, because a proposal is what the reviewer will
plan around.

The tell that they cannot be separated is usually already in front of you: if
you diagnosed a CI failure that one half causes and the other half fixes, the
question is settled and the split is a promise you cannot keep. Reviewing your
own diagnosis before proposing is faster than reversing a split after the branch,
the PR and the description have been rebuilt around it.

### A closed PR's branch: read the closing note before deleting it

A branch left behind by a PR that was closed rather than merged looks like the
cleanest possible cleanup target — no merge, no history on the base, nothing
referencing it. Sometimes it is. Sometimes the closing comment is the record of
a decision to keep it, and deleting it discards work nobody wrote down anywhere
else.

Two branches from closed PRs in one repository, both stale by every mechanical
test, opposite answers:

```
ci/e2e-playwright                  PR #352 closed — "everything here is already
                                   on main, in a later form" → dead
security/fix-globals-and-makeinstance  PR #338 closed — "The branch is kept.
                                   Nothing here is lost — the five commits
                                   stand. Reopen this PR, or branch from that
                                   ref, when the work is picked up again."
```

The second was closed for being red, not for being wrong, and the branch is the
whole of the unfinished work. `git log`, `rev-list --count` and "no open PR" say
the same thing about both.

So before deleting a branch whose PR is closed:

```bash
gh pr list --repo OWNER/REPO --state all --head <branch> --json number,state
gh pr view <n> --repo OWNER/REPO --json comments --jq '.comments[-1].body'
```

Read the last comment. If it does not say what should happen to the branch,
that is a gap worth filling when you close a PR: say in the closing comment
whether the branch is kept and why, because the next person doing a cleanup
sweep has no other source.

### Stacked PRs: retarget before you merge, `--delete-branch` only at the end

A stacked chain (PR2 based on PR1's branch, PR3 on PR2's, …) merges
bottom-up — but two GitHub behaviours break the naive loop:

1. **`gh pr merge --delete-branch` on a stacked base CLOSES the child PR.**
   GitHub documents retargeting dependent PRs to the merged PR's base when a
   head branch is deleted, but it is unreliable: the child can be closed
   instead, its base still pointing at the deleted branch (observed 2026-08-01
   mid-stack, and again 2026-09-19 on
   `netresearch/ldap-selfservice-password-changer#685`, the child of a
   two-PR stack).

   `pr-merge.sh` prevents it — it withholds `--delete-branch` when
   `gh pr list --base <head-branch> --state open` returns anything. The
   recovery below is for a merge made by hand or by an older copy of the
   script.

   Withholding the flag is not enough when the repository deletes head
   branches itself. With `delete_branch_on_merge: true` GitHub deletes the
   merged branch whether or not `--delete-branch` was passed. `pr-merge.sh`
   reads that setting when open pull requests are based on the head branch:
   it refuses the merge (exit 2) and prints one `gh pr edit <n> --base <base>`
   per child, or with `--retarget-stacked` retargets them to the merged pull
   request's base, reads each base back, and then merges. A merge through a
   merge queue is checked the same way, because whether the queue deletes the
   branch is not documented. A head branch whose deletion is restricted (a
   ruleset `deletion` rule, or classic protection with deletions off, as for a
   `develop` merged into `main`) is not deleted, so its children are left alone;
   when the head is protected but that cannot be read without admin rights,
   nothing is merged or retargeted. For a merge by hand, read the setting before the
   first merge of a stack:

   ```bash
   # GraphQL: the REST field repos/OWNER/REPO .delete_branch_on_merge is
   # null for a caller without admin rights, which reads like "off".
   gh api graphql -f query='{ repository(owner:"OWNER", name:"REPO") { deleteBranchOnMerge } }' --jq .data.repository.deleteBranchOnMerge
   ```

   When it is `true`, retarget every open child to the parent's base
   (`gh pr edit <CHILD> --base main`) before merging the parent, so no open
   PR is based on the branch that is about to disappear. Until the parent
   lands, the child's diff also shows the parent's commits.

   The two obvious repairs block each other, so only one order moves:

   ```bash
   # The branch has to come back in the repository the pull requests live in.
   # `origin` is a local alias and points at the fork in a fork-based checkout,
   # where recreating the branch would leave the child's base still missing.
   # `git remote -v` says which remote is owner/repo.
   BASE=origin

   # 1. restore the base branch BY SHA — `--delete-branch` deletes the local
   #    branch too, so a name-based refspec fails with "src refspec does not
   #    match any" in exactly the situation this is written for. The push needs
   #    the object locally, which it is not after a squash or rebase merge, or
   #    in a shallow clone. refs/pull/<N>/head survives both the merge and the
   #    branch deletion, and fetching it is idempotent, so just do it.
   SHA=$(gh pr view <MERGED_PR> -R owner/repo --json headRefOid --jq .headRefOid)
   git fetch "$BASE" "refs/pull/<MERGED_PR>/head"
   git push "$BASE" "$SHA:refs/heads/<merged-branch>"

   # 2. reopen — refused while the base branch is missing
   #    ("Could not open the pull request")
   gh pr reopen <CHILD_NUMBER> -R owner/repo

   # 3. retarget — refused while the PR is closed
   #    ("Cannot change the base branch of a closed pull request")
   gh pr edit <CHILD_NUMBER> -R owner/repo --base main

   # 4. now the branch can go
   git push "$BASE" --delete <merged-branch>
   ```

   Merging the child first, then its base, avoids the situation entirely and
   is worth preferring when the review order allows it.
2. **`mergeStateStatus` needs time and only `CLEAN` is trustworthy.** After a
   retarget it cycles through `UNKNOWN`/`BLOCKED`/`UNSTABLE` before settling.
   `UNSTABLE` means a **non-required** check is failing — decide explicitly
   whether that is acceptable; a merge gate that requires `CLEAN` treats it
   as blocked.

The robust bottom-up sequence for each child after its parent merged:

```bash
gh pr edit <CHILD_NUMBER> --base main    # retarget FIRST, while everything is open
# wait until mergeStateStatus == CLEAN   # separate step — state recomputes async
gh pr merge <CHILD_NUMBER> --merge       # NO --delete-branch mid-stack
# verify: git ls-remote origin main  ==  the PR's mergeCommit.oid
```

Delete all stack branches in one pass **after the last PR merged** (a repo
with "automatically delete head branches" does it for you, which is why its
children must be retargeted before each merge, not after).

#### GitHub-native stacked PRs: merge the tip, not each PR in turn

The sequence above is for a **hand-built** chain. GitHub's native Stacked PRs
feature (public preview, `gh stack`) behaves differently and the difference is
the whole point of using it: **merging the top PR merges every PR beneath it in
one operation.** Walking the stack bottom-up there is not merely slower — on a
merge-queue repo it is actively worse, because each PR costs its own queue cycle
and the queue's merge-correctness validation rejects two chained entries that are
in flight at the same time ("invalid changes in the merge commit").

```bash
gh pr merge <TIP_NUMBER> --merge --auto     # the whole stack lands
```

Verify containment before assuming a lower PR is covered, rather than reading it
off the UI:

```bash
git merge-base --is-ancestor "$(gh pr view <LOWER> --json headRefOid --jq .headRefOid)" \
                             "$(gh pr view <TIP>   --json headRefOid --jq .headRefOid)" \
  && echo "LOWER is contained in TIP"
```

Observed 2026-08-09 (netresearch/t3x-nr-llm): merging only #665 landed #663, #664 and #665 together; the preceding attempt to queue all three separately was rejected by the queue three times. The PRs that were merged this way close as
`MERGED`; PRs whose commits reach `main` through a *different* PR (see batching,
below) close as `CLOSED` and need their issues closed by hand.

One preview-era caveat worth knowing before relying on it: deleting a lower
branch can **close** the PR above it rather than retarget it, and reopening it
was refused. The base branch was not restored in that case, so whether the
restore-first sequence in point 1 would have reopened it is unmeasured. Leave
`--delete-branch` off until the stack is fully merged; if it happens anyway,
try the restore-first sequence before concluding the PR is lost.

Related: a workflow **rerun executes the frozen merge commit** — it does not
re-resolve `refs/pull/N/merge` against the moved base. A check that depends
on base state (template drift, conflict detection) stays wrong after main
moved; push a base-merge into the PR branch instead of rerunning.

### Many independent PRs, one queue: batch them into an integration branch

A merge queue serializes by design, so N ready PRs cost N queue cycles — and if
they all touch one accumulating file (`CHANGELOG.md`, a docs index), each merge
also invalidates the next one's merge commit, so every PR needs a forward-merge
before its turn. Thirteen PRs took several hours this way and merged one per
hour at best.

When the PRs are genuinely independent, merge them locally into one integration
branch and send that through the queue instead. Two cycles replaced thirteen
(netresearch/t3x-nr-llm#685 with ten PRs, #686 with three chain tips, both
2026-08-09).

```bash
git -C .bare worktree add ../integration -b integration/batch-$(date +%F) origin/main
cd ../integration
for pr in 648 653 676 677; do
  git merge --no-edit "$(gh pr view $pr --json headRefOid --jq .headRefOid)"
done
```

Four things decide whether this pays off, and skipping any of them costs more
than the batching saved:

- **Resolve the accumulator files once, deliberately.** The conflicts are almost
  always confined to append-only files. Auto-resolving them by keeping *both*
  sides works for the content but **duplicates entries and flattens section
  assignment** when the same entry was reworded on both sides — verify the
  merged file afterwards (count entries, check for duplicates) instead of
  trusting the resolver. Anything outside that known set is a real conflict:
  stop and resolve it by hand.
- **Run the full gate on the integration branch, not on the individual PRs.**
  Combination breaks exist that no single PR can show: a constructor argument
  another PR makes mandatory, two PRs extending the same factory differently.
  Three such breaks appeared across two batches here — all invisible per-PR,
  all caught by the batch gate.
- **Prove containment before closing anything.** `git merge-base --is-ancestor
  <pr-head> origin/main` per PR, after the batch merges. This is the only
  evidence that a PR's work actually landed.
- **The batched PRs close as `CLOSED`, not `MERGED`,** so GitHub does not run
  their `Closes #N` keywords. Close those issues explicitly and say which PR
  carried them, or the backlog silently keeps them open.

Do not batch PRs that are chained (a stack) — merge the tip instead, see above.

### Follow-up pushes to an armed PR branch: confirm the PR is still OPEN

Once auto-merge (or a queue) is armed, a fast merge plus branch auto-delete can
land the PR before your follow-up commit does. `git push` to the deleted branch
then silently **re-creates it** — off a now-stale base, with your commit
dangling and no PR attached; nothing errors and nothing merges.

Before pushing any follow-up to an armed branch, confirm the PR is still open:

```bash
gh pr view NUMBER --json state --jq '.state'   # must print OPEN
```

Any other state (`MERGED`, `CLOSED`) is a stop signal: put the follow-up on a
fresh branch off updated main and open a new PR. If a dangling re-created
branch already exists, delete it and rescue the commit via cherry-pick.

### Auto-Merge / Merge-Queue Arming Gate

`gh pr merge --auto` is a **deferred merge with no human in the loop** — and a
merge queue only re-runs *required checks*; it does **not** wait for review
threads, bot reviews in flight, or Sonar-style informational checks. Arming at
PR creation therefore merges over unaddressed review feedback the moment CI is
green.

Arm auto-merge / enqueue **only when all four hold**:

1. **Zero unresolved review threads** (GraphQL `reviewThreads`, not the UI).
2. **All checks green** — including non-required ones you intend to honor.
3. **No pending review request** (`gh pr view --json reviewRequests` is `[]`)
   — a re-requested bot review that has not landed yet counts as pending.
4. **A quiet runner pool** — see below.

**Do not enqueue into a busy runner pool.** A merge queue drops an entry whose
required checks do not report within `check_response_timeout_minutes`. The REST
docs state no default for that parameter — read the configured value from the
ruleset (the query below shows it; the two netresearch repos checked run 30
and 60 minutes).
That clock starts at enqueue and covers the wait for a *runner*, not just
the run: with the pool saturated, the jobs sit in `queued` with no runner and
the entry is discarded having executed nothing.

Retrying makes it worse. Each attempt spawns a full set of runs on a
`gh-readonly-queue/*` branch, and a dropped entry **does not cancel them** — so
every retry leaves more runs holding slots and slows the next attempt. In
netresearch/ofelia this piled up 18 unfinished runs and turned a four-attempt
loop into a guaranteed failure, while the same required checks concluded in
**2.0 minutes** in PR context, well inside the window.

**Tell a busy pool from a slow one before deciding.** `queued` and
`in_progress` are different states and the API reports them separately;
collapsing both into "pending" reads as "CI is running" when in truth no runner
has picked anything up. `pr-status.sh` keeps them apart — the checks line shows
`N pending (X running, Y queued)` — and answers `await-capacity` instead of
`wait` when a *required* check is queued while nothing at all is running. That
is the precondition for the paragraph above: enqueueing in that state is what
gets the entry dropped.

The concurrency limit itself is not readable. `GET /orgs/{org}/actions/hosted-runners/limits`
answers `404 "GitHub hosted runners are not supported for this organization"`
outside the larger-runner product, and the per-plan ceiling for standard runners
exists only in the documentation. So do not try to compare against a number —
observe the state instead: required checks queued with zero running is
sufficient on its own, and needs no knowledge of the plan.

Gate on it instead: enqueue when the repo has at most ~2 unfinished runs.

```bash
gh run list --repo "$R" --limit 25 --json status \
  --jq '[.[]|select(.status!="completed")]|length'
```

Done that way, three consecutive PRs merged on the first attempt after one had
been thrown out four times from a loaded pool. If an entry still drops on a
quiet pool, the timeout is genuinely too short — read it rather than retrying:

```bash
gh api "repos/$R/rules/branches/main" \
  --jq '.[]|select(.type=="merge_queue")|.parameters'
```

Before that one retry, cancel your own orphaned queue runs — only your PR's,
since other PRs thrash the same way and their runs are not yours to kill:

```bash
gh run list --repo "$R" --limit 40 --json databaseId,status,headBranch \
  | jq -r --arg p "gh-readonly-queue/main/pr-$PR-" \
      '.[] | select(.status != "completed")
           | select(.headBranch | startswith($p)) | .databaseId' \
  | xargs -r -n1 gh run cancel --repo "$R"
```

**A sweep across many repositories shares one pool.** The count above looks at
one repository, but the concurrency limit for GitHub-hosted runners belongs to
the account's plan, not to a repository: 20 concurrent standard jobs on Free,
60 on Team (<https://docs.github.com/en/actions/reference/limits>; read the plan
with `gh api orgs/<org> --jq .plan.name`). Jobs above the limit queue. One
pull request in a repository with 58 check contexts already exceeds 20, so
pushing a change to 27 such repositories at once (2026-10-07) queued jobs for
more than 50 minutes, and merge-queue entries of three pull requests were
dropped four times with `checks_timed_out` (the PR timeline's
`removed_from_merge_queue` events; `check_response_timeout_minutes` is 60 in
all three repositories). Two of the four drops lie outside the incident
below: netresearch/t3x-nr-llm#1013 (queued 11:34, dropped 13:15 UTC) and
the second drop of netresearch/t3x-nr-wellknown#21 (re-queued 18:24,
dropped 19:24, exactly the 60-minute timeout). Its first drop and the one
of netresearch/t3x-rte_ckeditor_image#915 spanned the incident. Push a
sweep in small groups and start the next group once the previous group's
runs have finished; count the unfinished runs across every repository of
the sweep, not only the one you are about to enqueue. The jobs that failed
outright during that sweep did so inside a GitHub incident (see
`merge-gate-watcher.md`, "Jobs that never started") and are not attributed
to the sweep.

**Ejection with ZERO dispatched runs is a third failure mode** — not a busy
pool (runs would exist as `queued`) and not a short timeout (runs would exist
and be running). Here the `merge_group` events never reach Actions at all:

```bash
gh run list --repo "$R" --event merge_group --limit 5 \
  --json createdAt,headBranch   # newest run predates your enqueue → no dispatch
```

The tell: every queue entry drops **at the same instant** when the oldest
entry's response timeout expires, timeline events show
`removed_from_merge_queue` with no reason, and `gh run list` has no
`gh-readonly-queue/*` runs for any of them — while `pull_request`/`push`
workflows on the same repo dispatch normally. That is a transient GitHub-side
dispatch outage, not a workflow or ruleset problem (verify the required
contexts' workflows do carry the `merge_group:` trigger before concluding
this). Requeue once later and watch for the first `merge_group` run within a
few minutes — it decides between outage-over and genuinely-broken. (Observed
2026-08-25, netresearch/ldap-manager — its `check_response_timeout_minutes`
is 60, hence the hour: two entries starved ~60 min with zero runs and dropped
together at 23:59; the same PR requeued 40 min later dispatched immediately
and merged.)

Bot reviews (Copilot, Gemini) land 2–5 minutes after each push — wait that
window out before concluding "no threads".

**A cancelled run leaves rows behind, and they are not failures.** When a push
supersedes a run, its jobs conclude `CANCELLED` and those check-runs stay on the
*earlier* commit forever. Where a workflow's `name:` is an unevaluated
expression they are doubly confusing, showing up as rows literally called
`e2e / matrix.typo3 != '' && …`. `pr-status.sh` splits them: a cancelled context
that later reported under the same name is counted as **stale** and dropped from
the numbers, while one that never reported again still shuts the gate and is
listed under `cancelled — re-run, do not debug` with its run id — unless a
newer run of its workflow on the same head has not finished, which lists it
under `superseded` and waits (#439, see merge-gate-watcher.md). Before this split, two stale
e2e rows read as `2 fail` with `NEXT: fix-ci` on a pull request GitHub itself
called `CLEAN`, which cost an hour of log archaeology on a run that had been
cancelled on purpose.

**Review on an earlier head + `CLEAN`: decide via the timeline, not the
review list.** After a follow-up push (docs-only changes often do not
re-trigger Copilot), the only review on record may sit on a previous commit
while `mergeStateStatus` reports `CLEAN` off it. Whether that is mergeable
depends on one question: was any review (re)announced *after* the latest
push? The reviews list cannot answer it — query the timeline events:

```bash
R=<owner/repo>; PR=<number>
gh api repos/$R/issues/$PR/timeline --jq \
  '[.[] | select(.event=="review_requested" or .event=="reviewed")
        | {event, actor: (.actor.login // .user.login), at: (.created_at // .submitted_at)}]'
```

- Last `review_requested` is **before** the latest push and a matching
  `reviewed` followed it, no newer request → no review is in flight; the
  old-head review + `CLEAN` is mergeable.
- A `review_requested` **after** the latest push with no `reviewed` yet →
  a review is in flight; wait (see *Never merge over an announced review*).

**Recovery when armed too early:**

```bash
# A PR already picked up by the queue rejects --disable-auto AND branch pushes
# ("Pull request is already queued to merge"). Dequeue it via GraphQL:
PRID=$(gh api graphql -F owner=OWNER -F repo=REPO -F pr=NUMBER \
  -f query='query($owner:String!,$repo:String!,$pr:Int!){repository(owner:$owner,name:$repo){pullRequest(number:$pr){id}}}' \
  --jq .data.repository.pullRequest.id)
gh api graphql -F id="$PRID" \
  -f query='mutation($id:ID!){ dequeuePullRequest(input:{id:$id}) { mergeQueueEntry { id } } }'
# Branch is pushable again; fix threads, then re-arm through this gate.
```

The push rejection is a **protected-branch hook**, not a permissions problem:

```
remote: error: GH006: Protected branch update failed for refs/heads/<branch>.
remote: - A pull request for this branch has been added to a merge queue.
remote:   Branches that are queued for merging cannot be updated.
```

Note the mutation input field is `id:`, not `pullRequestId:` — the latter fails
with `InputObject 'DequeuePullRequestInput' doesn't accept argument`.

**An enqueued PR still reads as `CLEAN`, so "clean, go merge" is the wrong
verdict.** `mergeStateStatus` describes the branch, not the queue: a PR sitting
in the queue keeps answering `CLEAN` with every check green and no open thread,
which is exactly what a merge-readiness check looks for. Ask the PR itself
whether it is already in line:

```bash
gh api graphql -f query='{repository(owner:"OWNER",name:"REPO"){
  pullRequest(number:NNN){ mergeQueueEntry{ state position estimatedTimeToMerge } }}}'
```

`mergeQueueEntry` is null unless this PR holds an entry; when it does, it
carries `position`, `state` (`QUEUED`, `AWAITING_CHECKS`, `MERGEABLE`,
`UNMERGEABLE`, `LOCKED`) and an ETA in seconds. The repo-level signal — a
`merge_queue` ruleset exists — answers a different question and cannot stand in
for it. `pr-status.sh` reports both, as `queue=` and an `in queue` line, and
answers `wait` rather than `merge` while an entry is held; `pr-merge.sh`
refuses on that same verdict, or with `--wait` waits for the entry without
enqueueing it again. Enqueueing an entry that already exists only
restarts its checks and pushes the merge further out.
The exception is an entry that stays `AWAITING_CHECKS` after every queue run
finished green and nothing is in flight, and every required context reported
green on the queue commit: there one dequeue + enqueue is the documented
recovery, and `pr-status.sh` names it `stuck-queue-entry`. A required context
with neither a check run from its app nor a commit status means a producer
never reported — fix that producer and do not re-enqueue. See
`merge-gate-watcher.md`, "An entry stuck in AWAITING_CHECKS after its queue
runs finished green".

**`--delete-branch` is rejected while a merge queue is enabled.** `gh pr merge`
fails outright with:

```
Cannot use -d or --delete-branch when merge queue enabled
```

This is a hard error, not a warning: the merge does not happen. In a batch
merge loop the flag silently costs a full round per PR — four rounds were burned
on it in one rollout before the message was read. Drop `--delete-branch` from
any script that merges across repos where some enable a queue, and let the
repo's own "automatically delete head branches" setting handle cleanup. Passing
a merge-method flag (`--merge` / `--rebase`) is likewise pointless once a queue
owns the branch; it responds with `The merge strategy for main is set by the
merge queue`.

**Verify a "dropped" queue entry via the issue timeline before re-arming.**
Right after a queue merge, `gh pr view --json state` can report `OPEN` and the
queue listing can show the entry gone for several minutes — the exact signature
of a silent drop, except the PR already merged. Re-arming (or re-diagnosing) on
that stale read wastes a round-trip. The issue **timeline** is authoritative:

```bash
gh api repos/{owner}/{repo}/issues/NUMBER/timeline --paginate \
  --jq '.[]? | select(.event | IN("added_to_merge_queue", "removed_from_merge_queue",
                                  "merged", "closed")) | "\(.created_at) \(.event)"'
# removed_from_merge_queue immediately followed by merged  -> it landed; do nothing.
# removed_from_merge_queue is the LATEST queue event
#   (no added_to_merge_queue or merged after it)             -> real silent drop; re-arm.
```

### "Never merge Dependabot/Renovate by hand" presumes a deps workflow exists

Leaving bot PRs alone is right *because* an auto-merge workflow lands them once
they are green. Where no such workflow is installed, the rule has no mechanism
behind it and simply strands the PRs. One repo in a sweep carried **12 open bot
PRs** — including a `tar` security update sitting `CLEAN` and untouched for five
weeks — because its `.github/workflows/` held only `ci.yml` and a publish
workflow.

Check for the mechanism before deferring to it:

```bash
gh api "repos/$R/contents/.github/workflows" --jq '.[].name'
```

- **A deps auto-merge workflow exists** → the rule applies. Do not merge by
  hand; bring the PR green and let the workflow land it. If it is green and
  still open, the workflow ran before the checks passed — re-run it rather than
  merging (`gh run rerun <id>` on that workflow's run for the PR's head SHA).
- **No such workflow** → the rule does not apply. Merging bot PRs by hand is not
  forbidden, it is simply unautomated: report the stranded PRs and the missing
  automation instead of leaving them to rot. Flag security updates and majors
  separately — a `tar` advisory fix and a `jest` v30 major do not carry the same
  risk and should not be swept together.

Also note: queue membership is GraphQL-only — `isInMergeQueue` /
`mergeQueueEntry` are **not** `gh pr view --json` fields (the call errors);
query `pullRequest { mergeQueueEntry { state position } }` via `gh api graphql`.

**`autoMergeRequest: null` does NOT mean "not armed" on a merge-queue repo.**
When you arm a queue PR, `gh pr merge --auto` prints *"merge strategy set by the
merge queue"* and returns immediately — and `gh pr view --json autoMergeRequest`
then reports `null`, because the queue owns the merge, not GitHub's auto-merge
feature. Reading that `null` as "arming failed" and re-running `--auto` is a
wasted round-trip (and can error "already queued"). Confirm the PR is enqueued
via the GraphQL `mergeQueueEntry { state position }` or the timeline
`added_to_merge_queue` event — never via `autoMergeRequest`.

**A pending auto-merge request silently swallows the enqueue.** The converse of
the note above, and the more expensive one: when an auto-merge request *is*
attached to the PR, `gh pr merge <n> --repo <r> --merge` on a merge-queue
repository prints its usual success line and **exits 0 while adding nothing to
the queue**. Measured on one PR: immediately after the call `isInMergeQueue` was
`false` and the queue was empty; after `gh pr merge <n> --repo <r>
--disable-auto` the identical call put it at position 1. Nothing shows the
failure — `gh pr checks` is green, `mergeStateStatus` stays `CLEAN`, no timeline
event is written, and the shell sees a zero exit — so a driver that trusts the
exit status reports "queued" for a PR that will never merge. This cost several
hours of misdiagnosis before the queue was read back. Two habits follow: never
report an enqueue you have not read back, and check `autoMergeRequest` first
when a queue entry fails to appear.

```bash
gh api graphql -f query='{repository(owner:"OWNER",name:"REPO"){
  pullRequest(number:NNN){ state isInMergeQueue
                           autoMergeRequest{ enabledBy{ login } } }}}'
# state MERGED                        -> it landed.
# isInMergeQueue true                 -> really queued.
# neither, autoMergeRequest non-null  -> the request swallowed it: --disable-auto, then retry.
```

`pr-merge.sh` does exactly this after every merge call, polls a few seconds for
the entry to register, and exits 2 with the `--disable-auto` remedy rather than
claiming an enqueue that did not happen. It reports only — clearing someone
else's auto-merge request is a caller decision, not a side effect of asking to
merge.

### Signing Readiness (Preflight — Before Committing)

Two failures hide behind "signing is broken", and they surface at opposite ends of the run. A **local** signing failure surfaces immediately: `git commit -S` aborts and the branch does not move. A **host** verification failure — the key signs fine but GitHub does not recognise it — surfaces only at the *merge gate* (BLOCKED on DCO / "verified signatures"), i.e. **after** all the work is committed and pushed, forcing a full re-sign cycle. Preflight both before a commit-heavy run (e.g. `/pr-finish`): confirm a signing key is actually available and that `git commit -S` will sign, rather than assuming it.

```bash
scripts/signing-preflight.sh     # exit 0 READY · 1 NOT READY · 2 could not probe
```

`signing-preflight.sh` is the mechanical form of everything below: it probes on a throwaway branch through a temporary index (so a staged change is never swept into the probe commit), asserts on the commit object, retries once with `--no-verify` to tell a hook rejection apart from a signing failure, and removes the branch either way. `--check-commit <rev>` answers the same question for an existing commit, `--config-only` reports the config without committing. Its regression suite is `tests/test_signing_preflight.sh`; checkpoint GW-17 applies the same rule to a repository being assessed.

By hand, where the script is not available:

```bash
# SSH-signing setups: is a key the agent can sign with actually loaded?
ssh-add -l        # "no identities" → signing (and any SSH git auth) will fail until re-added
# Definitive probe: a throwaway signed commit carries a signature, then drop it —
# on a throwaway branch, not on `main` (see commit-conventions.md, "Verify signing capability without committing on `main`")
git switch -c tmp/sign-probe
# conventional msg — a commit-msg hook rejecting `probe` aborts the commit and reads as a signing failure
git commit -S --allow-empty -m "chore: signing probe" \
  && (git cat-file commit HEAD | sed -n '/^$/q;p' | grep -qE '^gpgsig(-sha256)? ' && echo "SIGNING READY" || echo "SIGNING NOT READY") \
  || echo "SIGNING NOT READY — commit failed"
git switch - && git branch -D tmp/sign-probe
```

**Assert on the commit object, not on local verification.** `git log --show-signature` / `%G?` answer the narrower question "can *this machine* verify the signature", and report failure on setups that sign perfectly well. With `gpg.format=ssh` and no `gpg.ssh.allowedSignersFile`, `git log --show-signature -1` prints `error: gpg.ssh.allowedSignersFile needs to be configured and exist for SSH signature verification` and then `No signature`, and `%G?` returns `N` — on a commit that carries a valid signature and that the host reports as `verified: true` once the key is registered as a signing key. The command still **exits 0** while printing that error, so a driver reading `$?` sees success too.

`N` is indistinguishable from genuinely unsigned, which makes it more dangerous than the `E` case in *Signature verification: the GitHub API is the source of truth, not your keyring* above — `E` at least reads as "could not check here". Setting `gpg.ssh.allowedSignersFile` flips that same unchanged commit to `Good "git" signature` / `%G? = G` (measured on git 2.54.0), which is the fix if you also want local verification to work.

The `gpgsig` header depends on no verification config and is written by both backends (`-----BEGIN SSH SIGNATURE-----` under `gpg.format=ssh`, `-----BEGIN PGP SIGNATURE-----` under GPG), so it answers exactly what the preflight asks: did `git commit -S` produce a signature. Cut the header at the first blank line (`sed -n '/^$/q;p'`) — matching `^gpgsig` against the whole object also matches a message *body* line starting with `gpgsig`, and reports an unsigned commit as signed.

**Do not assert on `Good` either.** Unanchored, it matches the `Author:` line, so an unsigned commit by an author named e.g. "Goodwin" reports `SIGNING READY`. And a local `Good` only proves your own allowed-signers file accepts your key, never that GitHub does — that is the `unknown_key` API check under *Signing and DCO Failures* below. **Keep the commit chained to the check with `&&`.** `git commit -S` cannot silently produce an unsigned commit: with a key it cannot load it aborts (`fatal: failed to write commit object`, exit 128, HEAD unmoved). But an unchained check then reads the *parent* commit, which in signed history carries its own `gpgsig` header — so it prints `SIGNING READY` for a probe that never happened.

If the probe fails (no askpass, a locked/dropped key, or an unloadable `user.signingkey`), resolve it **before** doing the work — the mid-run remedy is the same `rebase --exec` re-sign as a reactive failure, but you avoid discovering it at the gate. `commit failed` is not by itself a signing verdict: a `commit-msg` hook rejecting the probe message aborts the commit exactly the same way, so read the commit output before chasing keys. See *Signing and DCO Failures* below for that remedy.

### Signing and DCO Failures

When `mergeStateStatus: BLOCKED` and the blocking check is `dco` or a "Commits must have verified signatures" branch-protection rule, act on these in order:

> If the unsigned commits are **someone else's** — e.g. a fork merging upstream history —
> none of the steps below apply: you cannot sign off on another author's work, and the
> rebase in Step 2 would forge it. See
> [Merging Divergent Upstream History (Forks)](#dco-and-third-party-history-are-structurally-incompatible).
> If they already carry their author's own `Signed-off-by` and lack only the cryptographic
> signature, see [Re-signing a contributor's unsigned commits](#re-signing-a-contributors-unsigned-commits).

**Step 1 — Verify git identity is correct (not swapped).**
A swapped name/email pair silently produces a malformed `Signed-off-by:` trailer that the DCO bot rejects:

```bash
git config user.name   # must look like "Firstname Lastname", NOT an email address
git config user.email  # must contain "@", NOT a plain name

# Fix if swapped:
git config --global user.name "Firstname Lastname"
git config --global user.email "you@example.com"
```

**Step 2 — Add missing sign-offs to all commits in the branch.**
Rebase with `--exec` to amend every commit at once. Use `--signoff` for DCO, `-S` for signature, or both:

```bash
# Both DCO sign-off and GPG/SSH signature in one pass:
git rebase origin/main --exec 'git commit --amend --no-edit --signoff -S'
git push --force-with-lease
```

If some commits in the range already carry a sign-off followed by other trailers, `--signoff` adds a second one to each of them; the guarded form that skips those commits, and the check that counts sign-offs afterwards, are in `advanced-git.md` § *Driving `rebase -i` Without an Editor*.

**Step 3 — If signatures still show `reason: unknown_key`, the SSH key is not registered as a *Signing Key* on GitHub.**
Auth keys and signing keys are separate registrations. An authentication key cannot verify commits:

```bash
# Check commit verification after pushing:
gh api /repos/{owner}/{repo}/commits/HEAD --jq '.commit.verification | {verified, reason}'
# "reason":"valid"        → OK
# "reason":"unknown_key"  → key is not registered as a signing key
# "reason":"unsigned"     → -S flag was not used or signing config is missing
```

If `unknown_key`: go to *github.com → Settings → SSH and GPG keys*, find your key, and add it again under *New signing key* (same public key, different "Key type"). After adding, re-verify with the API call above.

#### A rebase signs only when signing is on as it starts

`git rebase` decides once, when it starts, whether the commits it replays get a signature, and keeps that decision until it ends. The decision comes from `-S` or `--no-gpg-sign` on the starting command, otherwise from `commit.gpgsign` in the effective config, where a repository-local `false` beats the global `true`. A `git -c commit.gpgsign=true rebase --continue` after a conflict changes nothing: every replayed commit, the conflicted one included, comes out unsigned, and the push succeeds. The required-signatures rule blocks the merge only later, after a full CI run.

```bash
git config --show-origin --get-all commit.gpgsign    # a local "false" wins over the global "true"
git rebase -S origin/main                             # decide at the start; add --force-rebase
                                                      # when the branch already sits on the base
for c in $(git rev-list origin/main..HEAD); do        # the header, not %G? (see above)
  git cat-file commit "$c" | awk '/^$/ {exit} /^gpgsig(-sha256)? / {s=1} END {exit !s}' \
    || echo "unsigned: $(git log -1 --format='%h %s' "$c")"
done
```

Commits that came out unsigned get the `--exec` re-sign from Step 2 above before the push. Observed 2026-11-22 on netresearch/go-cron#497 and #498, where the repository set `commit.gpgsign false` and the conflicted rebase was continued with `-c commit.gpgsign=true`; a scratch repository with the same setting reproduced it: `-c` on `--continue` left both commits unsigned, `-c` or `-S` on the starting `git rebase` signed both.

#### Re-signing a contributor's unsigned commits

The case: a contributor's commits satisfy DCO — each carries their own `Signed-off-by` — but have no cryptographic signature, and branch protection requires verified signatures. A linear `git rebase -S <base>` fails when the branch contains merges from the base that resolved conflicts: each replayed commit conflicts again.

Re-create every commit above the merge base instead, with `git commit-tree -S` on its exact tree, message and author. Parents inside the range are remapped to their new copies; parents outside the range are kept, so merges stay merges. Assert the tree per commit and for the head:

```bash
base=$(git merge-base HEAD origin/main)
old_head=$(git rev-parse HEAD)
declare -A new
for c in $(git rev-list --reverse --topo-order "$base..HEAD"); do
  parents=()
  for p in $(git rev-list --parents -n 1 "$c" | cut -d' ' -f2-); do
    parents+=(-p "${new[$p]:-$p}")      # inside the range: the new copy; outside: unchanged
  done
  new[$c]=$(git cat-file commit "$c" | sed '1,/^$/d' |
    GIT_AUTHOR_NAME="$(git show -s --format=%an "$c")" \
    GIT_AUTHOR_EMAIL="$(git show -s --format=%ae "$c")" \
    GIT_AUTHOR_DATE="$(git show -s --format=%ad --date=raw "$c")" \
    git commit-tree -S "${parents[@]}" "$c^{tree}")
  [ "$(git rev-parse "${new[$c]}^{tree}")" = "$(git rev-parse "$c^{tree}")" ] || { echo "tree differs: $c"; exit 1; }
done
[ "$(git rev-parse "${new[$old_head]}^{tree}")" = "$(git rev-parse "$old_head^{tree}")" ]
git update-ref "refs/heads/$(git branch --show-current)" "${new[$old_head]}" "$old_head"
```

If the branch is out of date, merge the current base in with one signed merge (`git merge -S --signoff origin/main`; the merge is your own commit, so the sign-off is yours) rather than rebasing.

This adds the pusher's committer signature. It does not add or forge a `Signed-off-by` — the message is copied byte for byte — so the warning above about signing off on another author's work does not apply. The contributor stays the author.

When the pull request allows maintainer edits, push to the contributor's branch with a lease on the head you rewrote: `git push --force-with-lease=<branch>:<old head> <fork-remote> HEAD:<branch>`.

### Merge-Gate Command

```bash
# The gate is TWO queries. `reviewThreads` is NOT a valid `gh pr view --json`
# field — gh errors "Unknown JSON field: reviewThreads" (its whitelist has
# reviews / reviewRequests / reviewDecision, not reviewThreads), and passing it
# fails the WHOLE call. Thread resolution is only available via GraphQL.
#
# (1) PR-level fields via gh pr view (--json takes a no-spaces comma list):
gh pr view NUMBER --json reviewDecision,mergeStateStatus,mergeable,statusCheckRollup

# (2) unresolved-thread count via GraphQL (must be 0):
gh api graphql -f query='{repository(owner:"OWNER",name:"REPO"){pullRequest(number:NUMBER){
  reviewThreads(first:100){nodes{isResolved}}}}}' \
  --jq '[.data.repository.pullRequest?.reviewThreads?.nodes[]? | select(.isResolved==false)] | length'

# Merge-ready requires ALL of:
#   reviewDecision                            == "APPROVED" OR "" (empty = no
#                                                human-approval rule; CLEAN then
#                                                already encodes the gate — do
#                                                NOT treat "" as a blocker)
#   mergeStateStatus                          == "CLEAN"
#   mergeable                                 == "MERGEABLE"
#   every statusCheckRollup[].conclusion      == "SUCCESS"
#   unresolved-thread count (query 2)         == 0
```

**The gate and the merge are two separate invocations.** Run the gate query,
read its output, and only then issue `gh pr merge` as a new command. Never
chain them (`gate-query && gh pr merge`, or query-then-merge in one
heredoc/compound command): shell chaining decides on **exit codes**, not on
the gate's content — `gh pr view` exits 0 whether it reports zero unresolved
threads or three, so the merge fires before anyone has read the gate's
output. And `mergeStateStatus: CLEAN` does **not** imply zero unresolved
threads — GitHub only couples the two when the "require conversation
resolution" branch-protection rule is enabled, which most repos don't turn on.

```bash
# ❌ Wrong — merge already executed by the time the gate output is visible
gh pr view 42 --json mergeStateStatus && gh pr merge 42 --merge

# ✅ Right — run the gate queries, READ the output, then merge as a new command
gh pr view 42 --json reviewDecision,mergeStateStatus,mergeable,statusCheckRollup
gh api graphql -f query='{repository(owner:"OWNER",name:"REPO"){pullRequest(number:42){reviewThreads(first:100){nodes{isResolved}}}}}' --jq '[.data.repository.pullRequest?.reviewThreads?.nodes[]?|select(.isResolved==false)]|length'
# READ both: all threads resolved (count 0)? all checks green? Only then:
gh pr merge 42 --merge
```

#### Diagnosing `mergeStateStatus: BLOCKED`

`BLOCKED` tells you the PR is not mergeable; it never tells you **why**. Derive the cause from the gate fields above — not from the branch-protection / ruleset inventory (`gh api repos/{repo}/rules/branches/{branch}` or `…/branches/{branch}/protection`). That inventory lists which rules *exist*, not which one is *currently failing*; reading "copilot_code_review is configured" and concluding "Copilot is blocking" is a classic false attribution. Walk the decisive evidence in this order:

| Symptom in the gate output | Actual blocker |
|---|---|
| `reviewDecision: "REVIEW_REQUIRED"` | a required approving review is missing — request/await it |
| `reviewDecision: ""` **and** still BLOCKED | **not** a review-approval block — keep looking (this is the field that disproves "a reviewer is blocking it") |
| any `statusCheckRollup[].conclusion != "SUCCESS"` (incl. pending) | a required check — name *that* check, not a rule |
| `reviewThreads[].isResolved == false` exists | unresolved conversations + the repo's `required_conversation_resolution` toggle — resolve the threads |
| all the above clean, still BLOCKED | branch behind base (needs update), or merge-queue / required-deployment gate |

When unsure which protection toggle couples to the symptom, read it directly: `gh api repos/{repo}/branches/{branch}/protection --jq '{conversation: .required_conversation_resolution, reviews: .required_pull_request_reviews, checks: .required_status_checks.contexts, strict: .required_status_checks.strict}'`. State the cause only once you can point at the field that proves it.

The PR-level gate above covers review decision, merge state, required checks, and thread resolution in one response. A second check is needed for CI annotations (warnings — reviewdog / actionlint / CodeQL deprecations — that don't fail their check but still need addressing). These are a commit-level property, not a PR-level one:

```bash
gh api "repos/{owner}/{repo}/commits/SHA/check-runs" \
  --jq '.check_runs[] | select(.output.annotations_count > 0) | {name: .name, annotations: .output.annotations_count}'
```

> **Important:** CI annotations are invisible in the PR summary view but visible in the job detail "Annotations" section on the Files Changed tab. Always check for annotations before declaring a PR clean.

For automated enforcement at tool-invocation time, see the `merge-gate.sh` hook recipe in `references/claude-code-hooks.md`. The hook enforces the **runtime-checkable subset** — `mergeStateStatus` and unresolved thread count — which covers the most common block reasons. It deliberately does not gate on `reviewDecision`: repos without a required-approval rule report `reviewDecision` "" and merge legitimately when CLEAN, so that gate would false-positive-block them; `mergeStateStatus == CLEAN` already encodes any required-approval rule. Signed-commits and CI-annotations checks are not enforced by the hook (annotations in particular require the commit-level API call above); rely on the repo's branch-protection rules and local pre-commit hook for those.

> **Important:** CI checks can PASS while emitting warning annotations (e.g., actionlint/shellcheck via reviewdog, CodeQL deprecation notices). These are invisible in the PR summary view but visible in the job detail "Annotations" section. Always check for annotations before declaring a PR clean.

### Spec-Cleanup Guard

Intermediate planning artifacts (superpowers specs/plans, ad-hoc `PLAN.md`,
planning-tool output) must not ride into the base branch. The guard is
deterministic and **read-only** — it detects and reports, never deletes.

```bash
# Exit 0 = clean; exit 1 = artifacts found (resolve before merge); exit 2 = config error.
bash skills/git-workflow/scripts/spec-cleanup-guard.sh
```

If it exits 1, resolve via the `/pr-finish` spec-cleanup step (convert to an ADR /
remove / acknowledge) so the branch is clean, then re-run. Full capability —
config, three-state detection, Capture flow — is in `references/spec-cleanup.md`.

### Rulesets: the gate `gh pr view` doesn't show

`mergeStateStatus: BLOCKED` with `reviewDecision: ""`, every check green, and
every thread resolved almost always means a **repository ruleset** — rulesets
are evaluated for merge but are invisible to both the merge-gate `gh pr view`
and the classic `branches/{branch}/protection` API. Don't discover this by
trial-and-error; fetch the *effective* rules as part of the gate:

```bash
# gh resolves {owner}/{repo} from git context but NOT the branch — fill in BASE,
# the branch you merge INTO (e.g. main / develop), not the feature branch.
# The endpoint returns an array of rule objects, so group_by(.type) works:
gh api repos/{owner}/{repo}/rules/branches/BASE \
  --jq 'group_by(.type)[] | {type: .[0].type, n: length}'
```

The common culprit is a `copilot_code_review` rule: it requires a Copilot
review on the **latest commit**. A push *may* trigger a fresh review, but not
always, and Copilot is not reliably re-requested automatically — so never
assume the review state tracks your latest commit. If the gate is blocked and
the bot's latest review is on a commit that predates the head, re-request
explicitly, then re-poll the gate:

```bash
gh api repos/{owner}/{repo}/pulls/NUMBER/requested_reviewers \
  -X POST -f 'reviewers[]=copilot-pull-request-reviewer[bot]'
```

(`gh pr edit --add-reviewer` rejects the bot login with "Could not resolve
user"; the REST `requested_reviewers` endpoint is the working path.)

#### Is that red check actually blocking? `isRequired` is the only answer

A failing check is not automatically a blocker, and neither `gh pr checks` nor
`statusCheckRollup` says which ones the base branch requires — so a red
non-required check gets chased for nothing while the real blocker stays
invisible. `isRequired(pullRequestNumber:)` on the rollup contexts answers it
directly, and unlike `repos/{owner}/{repo}/rules/branches/BASE` it does not need
permissions that a token may lack:

```bash
gh api graphql -f query='
{ repository(owner:"OWNER", name:"REPO") {
    pullRequest(number:NUMBER) {
      mergeable mergeStateStatus
      commits(last:1){nodes{commit{statusCheckRollup{contexts(last:100){nodes{
        ...on CheckRun{name conclusion isRequired(pullRequestNumber:NUMBER)}
        ...on StatusContext{context state isRequired(pullRequestNumber:NUMBER)}}}}}}}
    } } }' --jq '
  [.data.repository.pullRequest.commits.nodes[0].commit.statusCheckRollup.contexts.nodes[]
   | select(.isRequired==true) | "\(.name // .context) = \(.conclusion // .state)"] | .[]'
```

A `null` in that output is a required check still running — that, not the red
one, is what `BLOCKED` is waiting on. Observed 2026-08-09
(netresearch/t3x-nr-llm#687): `copilot-pull-request-reviewer` was red for the
whole run and never appeared in the required list; the PR merged on it. Note the
number is passed twice — once to `pullRequest(number:)` and once to each
`isRequired(pullRequestNumber:)`; omitting the second yields a schema error, not
a default.

**Always check for an ongoing review before merging — don't merge on a
transient `CLEAN`.** A bot review can be *in progress* (after a re-request, and
sometimes after a push): `mergeStateStatus` can read `CLEAN` for a few seconds
before the bot posts its comments, and merging then strands fresh review
threads on a closed PR. A **pending review request is the in-progress signal** —
treat the PR as not ready while it persists. Poll until the request clears
*and* the bot's latest review matches the head commit `oid`:

```bash
gh api graphql -f query='{repository(owner:"OWNER",name:"REPO"){pullRequest(number:NUMBER){
  headRefOid
  reviewRequests(first:10){nodes{requestedReviewer{... on Bot{login} ... on User{login}}}}
  reviews(last:20){nodes{author{login} state commit{oid}}}}}}'  # last:N must exceed the review count
# Ready only when: no pending reviewRequests AND the bot's latest review.commit.oid == headRefOid.
```

Other ruleset rules to expect: `required_approving_review_count`, `required_review_thread_resolution`, `non_fast_forward`.

> **Front-load the whole picture.** Gather merge state, checks, rulesets,
> requested reviewers, and thread IDs in one mechanical block before reasoning
> about merge-readiness — see the Merge-Gate Command above plus this ruleset
> call. Discovering gates one round-trip at a time is the anti-pattern.

## Self-Authored PR Merge (Permission Classifier)

When you drive your own PR to merge (e.g. via `/pr-finish`), the auto-mode
permission classifier blocks self-merges and admin self-bypass — a self-authored
merge is treated as requiring a human. Do **not** attempt the merge twice and
then bounce to the human; two denials read as stalling.

- Recognize up front that finishing a self-authored PR will hit the classifier,
  and settle the merge path **before** starting.
- For archive/cleanup tasks, take the local-clone + signed-commit + PR path from
  the start — not a Contents-API commit or an admin bypass the classifier will
  reject.
- If a human merge is genuinely required, ask **one** structured question up
  front rather than discovering the block via two denials.

## Shared-Account and Parallel-Job PR Races

When several agent jobs run under the **same** git/GitHub identity (a shared
bot/CI account), a PR can be force-pushed or merged out from under your review or
take-over by a parallel job — and you cannot prove your own job didn't do it.
Defend:

1. **Snapshot head + merge state** at the start of any review/take-over, and
   re-check immediately before acting; abort or rebase if it moved:

   ```bash
   gh pr view <NUMBER> --json headRefOid,state,mergeStateStatus
   ```

2. **Never trust a pre-existing shared worktree** for review/fix — a parallel job
   may churn or delete it mid-task. Create your own isolated worktree for the PR
   branch (or off a freshly-fetched `origin/main` if starting a new branch).
3. **`gh pr diff` vs the file you `Read` disagree?** The branch was force-pushed
   between calls — re-fetch and re-derive from the committed state on origin.

### Contributing into a parallel session's open PR: prove it is idle first

When another session already has an open PR for the same work, adding to its
branch is usually better than opening a competing PR. It is only safe when
that session is not working on the branch right now — rule 2 above still
holds, so measure instead of trusting the worktree. Run these from outside
that worktree (Linux; the `/proc` scan is what catches a shell or test runner
sitting in it, which an argv search for the path misses and which also matches
the shell running the search):

```bash
WT=/path/to/their/worktree
git -C "$WT" status --porcelain --untracked-files=all   # must print nothing
git -C "$WT" log --oneline @{u}..   # must print nothing; an error counts as "not idle"
# processes whose cwd is inside the worktree, except this shell
for p in /proc/[0-9]*; do
  case "$(readlink "$p/cwd" 2>/dev/null)" in
    "$WT" | "$WT"/*) [ "${p#/proc/}" != "$$" ] && echo "${p#/proc/}" ;;
  esac
done                                # must print nothing
```

All three empty means the other session has finished or paused there. Git
will not check out a branch that another worktree holds, so work in a
detached worktree at the fetched head, and push without force, so a push the
other session made in the meantime rejects yours instead of being overwritten:

```bash
git -C <repo> fetch origin <branch>
git -C <repo> ls-remote origin refs/heads/<branch>   # must equal: git -C "$WT" rev-parse HEAD
git -C <repo> worktree add --detach /path/to/mine origin/<branch>
# ... edit, then commit in /path/to/mine ...
git -C /path/to/mine push origin HEAD:refs/heads/<branch>
```

The checks show a moment, not a reservation: the session can resume right
after them, the scan misses a process that works on the worktree from another
directory, and a push without force protects only what that session had
already pushed. So say in a PR comment that you are committing into their
branch, and why, before you start, and keep the addition small.
The PR stays theirs, and so do its premises: extending a draft does not verify
what it already assumed. If any check prints something, comment on the PR
instead of committing.

## Before Editing Shared Config, List Your Own Open PRs

The section below assumes you know the sibling PR exists. Often you do not — and
the one you are most likely to miss is **your own**, opened weeks earlier and
forgotten.

Shared config is the collision surface: a CI workflow, `composer.json` /
`package.json`, a linter or static-analysis config, a Renovate or Dependabot
file. Two open PRs editing the same few lines conflict whichever merges second,
and **neither pipeline can show it** — each only ever runs its own copy of the
file. Nothing goes red until a maintainer hits the conflict, or worse, until the
second merge quietly reverts the first.

One call, before the edit:

```bash
# Every PR you have open on this repo, and what each one touches.
gh pr list --repo OWNER/REPO --author @me --state open \
    --json number,title,files \
    --jq '.[] | "#\(.number) \(.title)\n  " + ([.files[].path] | join("\n  "))'
```

If a file you are about to edit appears there, pick one of three deliberately:

1. **Drop the edit** and let the existing PR carry it — usually right when the
   other PR does the same thing for its own reasons.
2. **Rebase onto it** if it is about to merge, making yours depend on it.
3. **Keep both** if both edits must stand — then simulate the merged tree
   (`git merge-tree --write-tree`, see the section below) and say in both PRs
   whether the order matters.

Whichever you pick, say so in the PR body: a conflict a maintainer discovers is
a round trip, one you flagged is a decision. Where the answer changes what the
other PR should do, it is theirs to make, not yours to assume.

The same check belongs in the post-merge sweep. After a sibling merges, rebase
and re-run the gates rather than trusting the last green run: your branch was
green against the *old* base, and a redundant hunk of yours may now conflict
with, or silently duplicate, what landed.

### Before fixing a fresh red check, list everyone's open PRs

The `--author @me` list above finds your own forgotten PRs. A check that went
red today is visible to everyone working in the repository, so the fix is often
already open by somebody else — sometimes on the very branch name you were
about to pick, which you then learn from a rejected non-fast-forward push.
List all open PRs before designing the fix, not before pushing it:

```bash
gh api --paginate "repos/OWNER/REPO/pulls?state=open&per_page=100" \
  --jq '.[] | "#\(.number) \(.head.ref) \(.title)"'
# GitLab
glab api --paginate "projects/<url-encoded-path>/merge_requests?state=opened&per_page=100"
```

If one already fixes the same cause, take it and re-baseline; add yours only if
it removes a fragility theirs leaves, and say which. Read the open PRs of every
repository the change touches — the prior art is often split across them.

For a campaign across many repositories, run this per repository. `gh search
prs` is not a substitute: its index has been observed to lag behind by minutes
to hours, and one sweep that relied on it found no open PRs where a parallel
session had already opened one per repository, producing twenty duplicates that
all had to be closed.

## A New Gate Retroactively Raises the Bar for Sibling PRs

When one PR in a related set introduces a new check — a linter, a security scan
(zizmor/trivy), a conformance script — that check applies to the **whole repo on
every push and PR**, not just the PR that added it. Two failure modes follow, and
both surface only after a merge:

1. **Sibling PRs that predate the gate.** A second open PR adding a new file
   (e.g. a new reusable workflow) was written before the gate existed. The moment
   the gate PR merges, `main` — and that sibling PR's own CI — goes red, because
   the new file was never hardened to pass a check that didn't exist when it was
   written. Harden every sibling artifact to the new gate **before** either PR
   merges.

2. **"Validated earlier" was validated against the *old* criteria.** If you ran
   `actionlint + yamllint` on an artifact last week and then added `zizmor` to the
   gate this week, the artifact was never checked by zizmor. Passing the *previous*
   gate is not passing the *current* one — re-run the **full current** gate over
   anything you're about to merge, not the subset that existed when you first
   validated it.

**Catch it before merging, in any order.** Simulate the merged tree of the whole
PR-set and run the complete gate over it — don't reason about it:

```bash
# Three-way merge of two branches without touching either working tree.
# `--write-tree` exits non-zero on conflict; check that status with `if` rather
# than masking it through a pipe — `... | head -1` would swallow the conflict
# exit code and hand you a tree with conflict markers to lint.
git -C .bare fetch origin
if MERGE_OUT=$(git merge-tree --write-tree origin/pr-a-branch origin/pr-b-branch); then
    TREE=$(printf '%s' "$MERGE_OUT" | head -1)   # first line is the merged tree OID
    # Materialize $TREE and run every gate check (lint, security, conformance),
    # or just run the checks in each PR's branch after rebasing it on the other.
else
    echo "PRs conflict on merge — resolve the conflict before checking the gate"
fi
```

If the gate is green on both PRs individually **and** on their merged tree, they
are safe to merge in any order. If only the individuals are green, the first
merge will break the second.

## Signed Commits with Rebase Merge

### The Problem

When a repository requires:
1. Signed commits AND
2. Only rebase merge (no merge commits, no squash)

GitHub **cannot** sign rebased commits automatically:

```bash
gh pr merge 123 --rebase
# Error: Base branch requires signed commits.
# Rebase merges cannot be automatically signed by GitHub.
```

### The Solution: Local Fast-Forward Merge

Since commits are already signed locally, merge locally and push:

```bash
# 1. Ensure local main is up to date
git checkout main
git pull origin main

# 2. Verify feature branch is rebased (should be fast-forward)
git log --oneline main..feature-branch

# 3. Fast-forward merge (preserves original signatures)
git merge feature-branch --ff-only

# 4. Push to main
git push origin main

# 5. Close the PR (it will auto-close if commits match)
# Or manually: gh pr close NUMBER
```

### Why This Works

- Original commits retain their GPG/SSH signatures
- Fast-forward merge doesn't create new commits
- GitHub recognizes the commits and auto-closes the PR

### When to Use

| Scenario | Solution |
|----------|----------|
| Signed commits required + squash allowed | `gh pr merge --squash` (GitHub signs) |
| Signed commits required + merge commit allowed | `gh pr merge --merge` (GitHub signs merge commit) |
| Signed commits required + rebase only | Local fast-forward merge (this solution) |

### Automation Option

```bash
#!/bin/bash
# merge-signed-pr.sh - Merge PR with signed commits via fast-forward

PR_NUMBER=$1
BRANCH=$(gh pr view $PR_NUMBER --json headRefName -q '.headRefName')

git fetch origin
git checkout main
git pull origin main

# Verify it's a fast-forward
if ! git merge-base --is-ancestor main origin/$BRANCH; then
    echo "Error: Branch needs rebase first"
    exit 1
fi

git merge origin/$BRANCH --ff-only
git push origin main

echo "PR #$PR_NUMBER merged via fast-forward"
```

## GitLab: the same gate with `glab` (merge requests)

Everything above assumes GitHub. GitLab has the same concepts under different
field names, a different CLI and a different thread model — translate it, don't
improvise mid-run. Export `GITLAB_HOST` (or pass `--hostname`) for self-managed
instances.

### "Can I contribute here?" is a flag lookup, not an inference

Before concluding that a project takes issues, forks or merge requests only from
members, read the project's own capability flags:

```bash
curl -s -L -H "PRIVATE-TOKEN: $TOKEN" "https://$GITLAB_HOST/api/v4/projects/$P" \
  | jq '{issues_enabled, merge_requests_enabled, forking_access_level, permissions}'
```

Two traps sit on that call:

- **Anonymous requests null the flags.** Without a token the same fields come
  back `null`, which reads like "disabled" and means "not visible to you". Only
  an authenticated answer distinguishes the two.
- **Follow redirects.** Instances reachable under two hostnames answer the API
  on one of them; without `-L` you get a `307`/`404` and may conclude the project
  or its API does not exist.

Do not substitute observation for the flags. "The last 20 MRs all came from
in-repo branches" is consistent with forks being forbidden *and* with nobody
having needed one — a project whose `forking_access_level` is `enabled` will
show exactly the same history if all its contributors are members. Likewise, an
`open_issues_count` you cannot read is not an absent tracker.

The flags also separate two failure modes that look identical from outside: a
project that refuses outside contributions, and an account that may not create
projects (`Limit reached — You cannot create projects in your personal
namespace`). The first is a policy to respect; the second is a permission to
request, and saying which one blocks you is the difference between a useful
report and a shrug.

### One-block preflight

The GitLab analogue of the `gh pr view` + rulesets + `reviewThreads` block.
Run it once, up front, and re-run only after a state-changing push. Note that
`glab api` has no `--jq` flag (verified on glab 1.95.0) — unlike `gh api`, pipe
its output to `jq`:

```bash
export GITLAB_HOST=git.example.com
P=<group>%2F<project>          # URL-encoded path, or the numeric project id
M=<mr_iid>

# (1) MR state and WHY it is blocked. detailed_merge_status names the blocker;
#     merge_status alone does not.
glab api "projects/$P/merge_requests/$M" \
  | jq '{state,draft,merge_status,detailed_merge_status,has_conflicts,
         blocking_discussions_resolved,user_notes_count,sha,target_branch,title}'

# (2) approval rule and who approved (approvals_required null = no rule)
glab api "projects/$P/merge_requests/$M/approvals" \
  | jq '{approvals_required,approved_by:[.approved_by[].user.username]}'

# (3) threads. individual_note==true is a plain comment, not a thread.
glab api "projects/$P/merge_requests/$M/discussions" \
  | jq '[.[] | select(.individual_note|not)
         | {id, resolved: .notes[0].resolved, author: .notes[0].author.username}]'

# (4) what protects the target branch (GitLab's answer to rulesets).
#     Use the target_branch from (1) — it is not always the default branch.
glab api "projects/$P/protected_branches/<target-branch>"

# (5) pipeline on the MR head SHA
glab ci status --branch <source-branch>

# (6) how this project merges — so you do not squash by accident
glab api "projects/$P" | jq '{merge_method,squash_option,
  only_allow_merge_if_pipeline_succeeds,remove_source_branch_after_merge}'
```

### Field mapping

| GitHub | GitLab |
|---|---|
| `mergeStateStatus` (`BLOCKED` / `CLEAN`) | `detailed_merge_status` (`draft_status`, `not_approved`, `discussions_not_resolved`, `ci_must_pass`, `mergeable`, …) |
| `mergeable` | `merge_status` + `has_conflicts` |
| `reviewDecision` | `approvals_required` + `approved_by` (`/approvals`) |
| GraphQL `reviewThreads[].isResolved` | `/discussions` → `notes[0].resolved`; aggregate flag `blocking_discussions_resolved` |
| `resolveReviewThread` mutation | `PUT /merge_requests/:iid/discussions/:id?resolved=true` |
| Rulesets (`/rules/branches/main`) | `/protected_branches/:name` + approval rules |
| `statusCheckRollup` | `glab ci status` / `/pipelines` |
| Draft PR | `draft: true` → `glab mr update <iid> --ready` |

`detailed_merge_status: draft_status` reports the draft blocker, not proof
that it is the **only** blocker. Inspect the remaining gates independently. That is the most common "the MR refuses to merge and nothing looks wrong"
case — check it before hunting for approvals or failing jobs.

`detailed_merge_status` is recomputed asynchronously after every push and
server-side rebase. Read right after one, it can say `unchecked`, or even
`conflict` while `has_conflicts` is `false`: one force-pushed MR showed exactly
that pair while its new pipeline ran, and `mergeable` once the pipeline had
finished. A status read in that window is not a finding. Re-read it after the
head pipeline for the new SHA has finished, and take `has_conflicts` as the
cross-check before rebasing anything.

### Replying to and resolving a thread

Reply *into* the thread, never as a new top-level comment, then resolve and
verify — the same discipline as the GitHub GraphQL flow:

```bash
glab api -X POST "projects/$P/merge_requests/$M/discussions/<discussion_id>/notes" \
  -f body="Fixed in <sha>. <what changed and why>"

glab api -X PUT "projects/$P/merge_requests/$M/discussions/<discussion_id>?resolved=true"

# verify — the aggregate flag must be true before merging
glab api "projects/$P/merge_requests/$M" | jq .blocking_discussions_resolved
```

### Merge

```bash
# Check merge_method FIRST (preflight 6): "merge" -> merge commit,
# "ff" -> fast-forward only, "rebase_merge" -> semi-linear.
# Never pass --squash unless the user asked for it.
glab mr merge "$M" --remove-source-branch --yes
```

`glab mr merge` waits for the pipeline and refuses while it is still running, so
a green pipeline is a precondition of the command rather than something to
re-check afterwards.

**The merge itself is asynchronous** — the command returns before the target
branch has moved. A `git pull` fired right after races the server-side merge
and can deliver the *pre-merge* tip while the MR already reports
`state=merged`; anything derived from that checkout (a release tag, a branch
cut from "main") then pins the old commit. One session tagged `v1.1.0` on the
pre-merge tip this way and the tag pipeline published an image without the
feature. Before tagging or branching off a freshly merged target:

```bash
# the remote target must equal the MR's merge commit
test "$(git ls-remote origin "$TARGET" | cut -f1)" \
   = "$(glab api "projects/$P/merge_requests/$M" | jq -r .merge_commit_sha)"
```

And never swallow the pull's outcome (`git pull --ff-only 2>&1 | tail -1`
hides a refused fast-forward) — confirm with `git rev-parse HEAD` that the
checkout actually sits on the expected commit.

### Rebase when the MR is behind

On projects with `merge_method: rebase_merge` (semi-linear history) a behind
branch IS a blocker: `glab mr merge` fails with a bare
`{message: 405 Method Not Allowed}` and the MR shows
`detailed_merge_status: need_rebase`. The light path is a server-side rebase —
no local fetch dance needed:

```bash
glab mr rebase <MR>
# poll until the status leaves need_rebase (it passes through "checking")
glab mr view <MR> --output json | jq -r '.detailed_merge_status'
```

The rebase creates a new head SHA, so wait for the freshly triggered pipeline
before retrying the merge.

On plain merge-commit projects GitLab will happily report `mergeable` while
the branch is behind the target — being behind is not a blocker there, unlike
a GitHub merge queue. If the
procedure calls for a rebase, drive it locally and fetch the base explicitly
(bare-repo worktrees often lack `remote.origin.fetch`, and `--force-with-lease`
then fails with "stale info"):

```bash
git fetch origin <target-branch>:refs/remotes/origin/<target-branch>
git rebase origin/<target-branch>
git push --force-with-lease origin <source-branch>
```

Re-run the preflight afterwards: the rebase produces a new head SHA, so the
pipeline result you looked at no longer applies.

### Stacked MRs: retarget the child first

An MR that targets another MR's source branch is a stack, and
`remove_source_branch_after_merge: true` (a common project default) deletes
that branch when the parent merges. GitLab documents that it then retargets up
to four open MRs to the branch the parent merged into, but only when the source
branch is deleted as part of the merge; a branch deleted afterwards leaves the
children pointing at nothing. The order below does not depend on either case,
and it is the GitLab form of [Stacked PRs: retarget before you merge](#stacked-prs-retarget-before-you-merge---delete-branch-only-at-the-end):

```bash
glab mr update <child> --target-branch main   # 1. child off the parent's branch
glab mr merge  <parent> --yes                 # 2. parent lands
glab mr rebase <child>                        # 3. child onto the new main
```

After step 1 the child's diff temporarily includes the parent's commits. The
rebase in step 3 drops them again, because the parent's patches are already on
`main`. Check that `changes_count` and the commit list show only the child's
own work, then wait for the new pipeline before merging. Observed on a two-MR
stack in a `rebase_merge` project: after step 3 the child's diff held only its
own commit.

## Upstream and Community PRs: the Maintainer Is Watching Every Push

In your own repository, churn is private until someone looks. In a foreign
repository it is the contribution. A maintainer sees each force-push, each body
rewrite and each comment as it happens, and a PR that changes shape three times
costs them the attention they were going to spend reviewing it.

### A maintainer's question is a question

The single most expensive mistake in this shape: a maintainer asks whether
something *should* also happen, and you build it.

> *"`SKIP_LINKS` affects every `listContents()` call, not just the index lookup.
> Should `FileCollector` also check `listSkippedLinks()` and warn when
> non-empty?"*

That was read as an instruction. The answer produced roughly 250 lines of
diagnostics, a logger threaded into a collector, a path-traversal guard and a
second directory walk — all of which were deleted two hours later when the
right answer turned out to be "remove the half-wired diagnostic instead of
wiring it everywhere". The maintainer had spotted an inconsistency, not
specified a feature.

Answer the question first, in a comment, with the evidence. Build only what the
answer turns out to require. If a proposal is worth building, say what it would
involve and let the maintainer choose — the reply costs one comment, the build
costs a review cycle for both of you.

### Land the minimal fix, propose the rest separately

The fix that closes the reported bug and the improvement you noticed while
reading the code are two contributions. Shipping them together means the bug
fix waits for agreement on the improvement.

The same branch above finished as two changed lines and one regression test.
Everything else became its own issue and its own pull request, and each could
then be accepted or rejected on its own merits. Split at the point where a
maintainer could plausibly say "yes to this, no to that".

### Batch the noise

Three consecutive comments answering one review are three notifications and one
readable answer. A body rewritten after every push is a diff nobody can follow.

- Answer a review in **one** comment, after the work, not as you go.
- Rewrite the body **once**, when the branch has its final shape.
- Prefer one force-push over four: finish the local sequence, verify it, then push.
- When you do rewrite history on a PR under review, say in a comment what
  changed and why the previous discussion still applies — or no longer does.

### Do not repeat in the PR what the issue already says

If a PR references an issue that catalogues everything out of scope, the PR
body does not need that catalogue. It needs what this diff does, why it is
safe, how it was verified, and one line pointing at the issue. Restating the
issue is filler that pushes the reviewable part below the fold.

### Read the repository before the first artifact

The README **and** the parts that encode rules no prose mentions. Reading only the second half is a trap of its own: a small repository often has no `CONTRIBUTING` at all and states the entire contract in the README — target branch, sign-off, the one command CI runs, whether issues are wanted before PRs. A preflight that skips it reports "no contribution docs" about a repository that documented everything.

`scripts/repo-contribution-preflight.sh` returns all of it in one call: contribution and community-health docs (`CONTRIBUTING`, `CODE_OF_CONDUCT`, `SUPPORT`, `GOVERNANCE`, `SECURITY`, found case-insensitively under the root, `.github/` and `docs/`) with the pages they link, the README headings that carry rules, issue and PR templates including the `PULL_REQUEST_TEMPLATE/` directory form, the CI matrix that actually runs, `.gitattributes` export rules, and the pinned tool versions the pipeline uses.

Two things it deliberately does not do. It never answers "there are no rules": when a repository has no contribution docs of its own, GitHub serves the owner's `.github` repository defaults instead, and those bind identically — so the script prints the query for that fallback rather than an absence it did not check. And it does not treat a missing heading as a missing rule: a three-line README can require a sign-off in running prose.

Discovering `CONTRIBUTING.rst` after three artifacts are already public means retrofitting them in view of the people you are contributing to.

## Full PR Lifecycle Checklist

Complete end-to-end workflow for merging a PR, from CI verification through post-merge cleanup.

### 1. Verify CI Status

```bash
# Check all checks
gh pr checks <NUMBER>

# If failing, get detailed error logs
gh run view <RUN_ID> --log-failed 2>&1 | grep "There were"

# Check annotations (warnings that don't block but should be fixed)
gh api "repos/OWNER/REPO/commits/SHA/check-runs" \
  --jq '.check_runs[] | select(.output.annotations_count > 0) | {name, annotations: .output.annotations_count}'
```

### 2. Resolve Review Comments

**Work threads the moment they land — decoupled from CI.** Review comments
are workable input 2–5 minutes after a push; there is no reason to wait for
the full check matrix before starting on them. Poll `reviewThreads`
independently of `gh pr checks` (a watcher that gates thread reporting on
"all checks settled" hides actionable feedback for the length of the longest
job). Bot reviews also race your pushes: a thread may flag code a commit you
just pushed already fixed — answer it with the fixing SHA and resolve; no
churn needed.

```bash
# List unresolved threads
gh api graphql -f query='query {
  repository(owner: "OWNER", name: "REPO") {
    pullRequest(number: NUMBER) {
      reviewThreads(first: 30) {
        nodes {
          id
          isResolved
          comments(first: 1) {
            nodes { body author { login } }
          }
        }
      }
    }
  }
}' --jq '.data.repository.pullRequest.reviewThreads.nodes[] | select(.isResolved == false) | {id, author: .comments.nodes[0].author.login, comment: .comments.nodes[0].body[:100]}'

# Reply to a thread
gh api graphql -f query='mutation($body: String!, $id: ID!) {
  addPullRequestReviewThreadReply(input: {body: $body, pullRequestReviewThreadId: $id}) {
    comment { id }
  }
}' -f body="Fixed in latest commit." -f id="PRRT_xxx"

# Resolve a thread
gh api graphql -f query='mutation { resolveReviewThread(input: {threadId: "PRRT_xxx"}) { thread { isResolved } } }'
```

### 3. Merge

```bash
# Auto-detect merge strategy and queue.
# Prefer atomic-history methods; NEVER auto-pick squash (see "Never squash
# unless the user asks" above). Squash is selected only if it is the sole
# method the repo allows — and then warn, because it rewrites history.
STRATEGY=$(gh api "repos/OWNER/REPO" --jq '
  if .allow_merge_commit then "--merge"
  elif .allow_rebase_merge then "--rebase"
  elif .allow_squash_merge then "--squash"
  else "" end') || { echo "ERROR: could not query repo merge methods" >&2; exit 1; }
# Fail fast rather than fall through to gh's default method (which may be squash).
[ -z "$STRATEGY" ] && { echo "ERROR: no merge method enabled on this repo" >&2; exit 1; }
[ "$STRATEGY" = "--squash" ] && echo "WARNING: only squash is enabled — this rewrites history and drops signatures" >&2
gh pr merge <NUMBER> --auto "$STRATEGY"

# For repos with merge queue, queue it — but ONLY after passing the
# "Auto-Merge / Merge-Queue Arming Gate" above (the queue ignores
# unresolved review threads and in-flight bot reviews).
gh pr merge <NUMBER> --auto
```

### 4. Post-Merge Cleanup

```bash
# Switch to main and pull
git checkout main && git pull

# Delete local feature branch
git branch -d <branch-name>

# Remote branch is auto-deleted if repo setting enabled, otherwise:
git push origin --delete <branch-name>
```

### Common Blockers

| Blocker | Diagnosis | Fix |
|---------|-----------|-----|
| `REVIEW_REQUIRED` but no pending reviewers | Auto-approve raced with Copilot review | Re-run PR Quality Gates workflow |
| `BLOCKED` with all checks green | Unresolved review threads (even from old commits) | Resolve all threads via GraphQL |
| Auto-merge dropped after push | New commits nullify `autoMergeRequest` | Re-queue with `gh pr merge --auto` |
| CI annotations but status green | Reviewdog warnings don't block by default | Fix annotations or set `fail_level: error` |
| `startup_failure` / "no jobs ran" / config invalid | Workflow validator rejected the run before any job started | Read annotations first (see [Diagnosing CI Failures (Annotations First)](#diagnosing-ci-failures-annotations-first) above) — the literal validator error is in one line |
