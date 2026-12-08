# Phase 4: Approved items become pull requests

When you move a Plane work item to **Approved**, the PC worker has Claude Code
make the change in that system's repo and opens a pull request. It merges only
when you move the item to **Merge** after reviewing it; you deploy. Phase 5
(`docs/PHASE5.md`) adds new systems built from a roadmap, a build's optional
`auto-merge`, and a daily planner that can start items by itself.

## How a coding job runs

n8n queues a `plane-item` job (`docs/PHASE2.md`); `pc/worker.ps1` takes it and
runs it in **three short containers** from the `vault-loop-agent` image
(`agent/Dockerfile`), sharing one Docker volume. No step holds both keys:

| Step | Holds | Does |
|---|---|---|
| **fetch** | GitHub token | clones the system's repo, makes a branch `loop/<item>-<slug>` |
| **code** | Claude token, **no GitHub token** | `claude -p` with the item, the repo's `CLAUDE.md` and handover docs, and the system's vault mounted at `/vault`: makes the change, runs the tests it can, commits locally, writes a summary. 90 minutes at most |
| **publish** | GitHub token | pushes the branch and opens the PR with that summary |

Because the code step has no GitHub token, it runs without per-command prompts
(`--dangerously-skip-permissions`, allowed as the non-root `node` user) and still
cannot push, merge or reach another repo. The containers are removed after each
step and the volume after the job.

Then the worker links the PR on the Plane item, moves it to **In review**,
comments with the PR and the Claude Code session id, and updates the ticket
note (`status: in-review`, `pr: [...]`, a `## Loop` line).

| Outcome | Plane item | Job |
|---|---|---|
| PR opened | **In review**, PR linked | done |
| Agent asks a question (`NEEDS YOU:` in its summary) | **Needs you**, question as a comment | done |
| No commits | **Needs you** | done |
| Claude error | **Needs you**, error as a comment | failed |
| A step fails (clone, push, opening the PR) | **Needs you**, error as a comment; note back to `queued` | failed |
| Usage limit hit | back to **Approved** (Plane's webhook re-queues it), comment | failed; coding paused until the reset time Claude gave |
| System has no repo, or several | **Needs you**, asks which | done, no containers |
| Item not Approved | unchanged | done, skipped |

## Merging from Plane

Review the PR (the item's **Pull request** link opens it), then move the item
to **Merge**. n8n queues a `plane-merge` job, and the worker runs one short
**merge** container (GitHub token only, no Claude) that:

1. checks the PR: still open, no conflicts, no failed or still-running checks.
   Right after another merge GitHub may not know yet whether the PR can merge
   (`UNKNOWN`): it asks again for up to 30 seconds, then the merge waits and is
   retried (exit 9)
2. squash-merges it (one commit on the base branch, titled `<item> <name> (#n)`)
3. deletes its `loop/` branch (only branches starting with `loop/`)

Then the item goes to **Done**, a comment says what happened, the ticket note
gets `status: done` (`fixed` for an error ticket) and a `## Loop` line, and the
phone gets **Merged: `<item>`**. Merging needs no Claude, so it isn't held by
the daily cap or a usage-limit pause.

| Outcome | Plane item | Job |
|---|---|---|
| Merged (or you had already merged it on GitHub) | **Done**, note done | done |
| Conflicts (another PR merged first) | PR updated from its base (below), stays in **Merge**, merged once its checks have run | done |
| Failed or running checks, PR closed | **Needs you**, reason as a comment | done |
| Auto-merge of a build item, checks still running | stays in **Merge**, retried later (`docs/PHASE5.md`) | done |
| No PR linked, and the PC's checkout has unpushed commits | pushed to GitHub (below), **Done**, note done | done |
| No PR and nothing to push, several PRs, or one outside the system's repos | **Needs you**, nothing merged | done |
| The merge step fails (GitHub error) | **Needs you**, error as a comment | failed |
| Item not in Merge any more | unchanged | done, skipped |

The merge container's exit codes: 0 merged (or already merged), 5 conflicts,
6 a check failed, 7 the PR was closed without merging, 8 checks still running,
9 GitHub has not worked out yet whether the PR can merge. A merge that GitHub
refuses because "the merge commit cannot be cleanly created" counts as 5.
From **Needs you**, fix the cause and move the item to **Merge** again. Merging
on GitHub yourself still works: move the item to Done afterwards, or to Merge,
which notices it is merged and only tidies up.

**Conflicts: the loop updates the PR.** Two tickets coded side by side off the
same base often touch the same file (`HANDOVER.md` almost always), so the second
PR conflicts once the first is merged. The loop brings it up to date itself, in
three containers with the keys split as in a coding run:

1. **update-fetch** (GitHub token only): clones the repo, checks out the PR's
   `loop/` branch and merges the base branch into it. If git combines the files
   on its own, that is the whole fix, and Claude is not used.
2. **update-code** (Claude token only, only when git can't): Claude resolves the
   conflicted files so both changes survive, makes no other change, runs the
   tests it can, and commits the merge. If it can't resolve without guessing, it
   commits nothing and asks a question (`NEEDS YOU:`).
3. **update-push** (GitHub token only): refuses unless nothing is left unmerged,
   no conflict markers are left, and the base really is merged in; then pushes
   the branch, a normal push, never forced.

The item stays in **Merge**, a comment says what was done (which files, the
Claude session), the phone gets **PR updated: `<item>`**, and the merge is
retried after the new push's checks have run (as an auto-merge waits, at most
`autoMergeWaitSeconds`). A merge you moved to Merge stays yours while it waits:
it never needs the build's `auto-merge` comment. **Needs you** only when: the
PR is not on a `loop/` branch of the same repo, Claude asks a question or the
fix is not clean (nothing is pushed then), or the conflict is back after 2
updates. A conflict fix is not counted in the daily cap.

**Merge with no PR pushes what is on the PC.** A ticket's work may be commits
made on this PC and never pushed (by you, or an earlier session); a coding run
can't see those, since it clones from GitHub. Moving such an item to **Merge**
makes the worker (on the PC, no container, no Claude):

1. find the system's local checkout: a top-level folder under `checkoutsRoot`
   (`config.json`; default the folder holding the vault-loop checkout,
   `Documents\Claudecode`) whose `origin` is the registry repo. None, or more than
   one: **Needs you**
2. `git fetch`, then check that the default branch (`origin/HEAD`, else `main`)
   has commits GitHub doesn't, and that GitHub's branch is an ancestor of it
3. `git push origin <branch>`: a fast-forward, **never a force push**. A diverged
   branch goes to **Needs you** ("pull and resolve it there"); nothing to push
   goes to **Needs you** too
4. the item goes to **Done** with a comment listing the pushed commits, the note
   to `done`, and the phone gets **Pushed: `<item>`**

It uses the same GitHub token as the merge step (`github-token`, else `gh auth
token`), passed to git as an HTTP header in the environment, never on the
command line. Only your own move to Merge does this; an auto-merge always has its
PR. Nothing is deployed: that stays yours.

The registry (`docs/PHASE1.md` section 3) needs a `Repo` column with at least one
backticked `owner/name` per system that takes coding jobs, and may have a
`Vault` column naming the system's own vault folder next to the inbox vault.

**A system with several repos** (catalog: `catalog-api`, `catalog-ui`). The item
must say which one, and the worker reads the answer instead of asking again:

1. a line `Repo: owner/name` in the item's description, else
2. your newest comment on the item that answers: naming exactly one of the repos
   (full or short name, e.g. `catalog-ui`) codes it there; `split` creates one
   sub-item per repo (`<name> (<repo>)`, Approved, with its `Repo:` line), each
   coded and reviewed on its own. The parent waits in **Agent working** and goes
   to **Done** when the last sub-item is merged. Splitting again never
   duplicates a sub-item.

With no answer it goes to Needs you with the question. Before this, the item went
back to Needs you on every approval and the comment was never read.

## Limits

- **One coding job per worker run**, and at most `maxCodingPerDay` a day
  (`~\.vault-loop\config.json`, default 3).
- **Usage limit:** Claude Code reports the subscription's usage percentage only
  to a terminal status line, which the desktop app doesn't run, so there is no
  "stop at 70 %". Instead, when a run hits the limit, coding pauses until the
  reset time in Claude's message (an hour if it can't be read).
- While capped or paused, coding jobs **wait in the queue** (the worker asks n8n
  for other kinds only); triage keeps running.

## Setup

1. Build the image (once, and after changing `agent/Dockerfile`):
   ```powershell
   docker build -t vault-loop-agent agent
   ```
2. Get a one-year Claude subscription token. This is the only sign-in:
   ```powershell
   docker run -it --rm vault-loop-agent claude setup-token
   ```
   Open the link it prints, sign in, approve, and copy the token it prints.
3. Re-run the worker install (`docs/PHASE3.md`); it keeps the tokens and
   settings it has and asks for `claude-token` at a hidden prompt. The task's
   time limit becomes 2 hours so a coding run can finish. Add the optional
   usage push and phone alerts (below) on the same command:
   `-MetricsUrl http://<store-a>:8428,http://<store-b>:8428 -NtfyUrl https://<ntfy-host>/<topic>`
   (it then asks for the ntfy token too).
4. GitHub: the worker uses `gh auth token` from the PC's own `gh` login, or
   `~\.vault-loop\github-token` if that file exists.

Renew the Claude token before it expires: the worker logs a warning in the last
30 days (`credential_expires_at`); how to renew it is under Troubleshooting.

## Usage dashboard and phone alerts

Both optional, both set by the worker install (`docs/PHASE3.md`), and neither
can fail a job: a send that fails is only logged.

**Usage in VictoriaMetrics.** After every coding job the worker posts that
run's figures once to each store (`-MetricsUrl http://<store-a>:8428,http://<store-b>:8428`,
one comma list), as `job="vault-loop-worker"`:

| Metric | Labels | Value |
|---|---|---|
| `vault_loop_coding_runs` | `outcome`: pr, needs-you, no-change, error, limit | 1 per run |
| `vault_loop_coding_tokens` | `type`: input, output, cache_read, cache_write; `model` | tokens, per model (subagents included) |
| `vault_loop_coding_duration_seconds` | `outcome` | wall time of the run |
| `vault_loop_coding_turns` | `outcome` | Claude Code's turns |

Each is one sample per run, so totals are `sum_over_time(...[24h])`. The
homelab-monitoring repo's `vault-loop` dashboard shows them: runs against the
daily cap, PRs, Needs you, limit hits, tokens per day by type and model. It
counts **the loop's** usage only, not your own Claude Code sessions.

**Phone alerts through ntfy** (`-NtfyUrl https://<ntfy-host>/<topic>`, plus an
ntfy token that may publish to that topic, asked for at a hidden prompt):

| When | Title | Priority |
|---|---|---|
| A PR was opened | PR ready: `<item>` (opens the PR) | default |
| A PR was merged from Plane | Merged: `<item>` (opens the PR) | default |
| Merge with no PR pushed the PC's local commits | Pushed: `<item>` (opens the item) | default |
| A conflicting PR was updated from its base | PR updated: `<item>` (opens the PR) | low |
| A merge was refused or failed | Needs you: `<item>` (opens the item) | high |
| An item went to Needs you (question, no change, several repos) | Needs you: `<item>` (opens the item) | high |
| A ready note has no or an unknown system | Needs you: `<note>` | high |
| A coding run failed | Coding failed: `<item>` | high |
| The usage limit was hit | Coding paused: usage limit | default |
| The Claude token has under 30 days left | Renew the Claude token (once a day) | default |

The title goes in the query string, so item names in any language are fine. A
send gets two tries of 20 seconds; if both fail, the log says `alert failed after 2 tries`.

## Troubleshooting

**An item is in Needs you.** The worker moved it there and left a comment on the
item (and a high-priority phone alert if ntfy is set up). Read the comment: it
is one of
- a question from the agent (`vault-loop needs you: ...`),
- "finished without committing a change", with the agent's notes,
- "the coding run failed: ...", with the Claude Code session id,
- "which repo?" (the system has no `Repo` in the registry, or several and no
  answer yet: comment the repo name or `split`, see the registry note above).

Answer it, fix the cause (the item text, the registry's `Repo` column, or the
error), then move the item back to **Approved**: Plane's webhook queues it again.
The transcript of a run is in `~\.vault-loop\sessions\<item>-job<n>\` for 30
days. The ticket note stays `status: queued` with a `## Loop` line saying why.

**Coding is paused, or the daily cap is reached.** Approved items stay queued
and nothing is lost; triage keeps running.
- *Usage limit:* the item went back to **Approved** with a comment, the run
  counts as failed, and `state.json` holds `pausedUntil`. The worker retries
  after the reset time Claude gave (an hour if it couldn't be read). Nothing to
  do but wait. To resume sooner, once your limit has reset, delete `pausedUntil`
  from `~\.vault-loop\state.json` (or set it to `0`).
- *Daily cap:* `maxCodingPerDay` coding starts since local midnight (default 3;
  runs that fail count too). Waiting jobs run after midnight, or raise the
  number in `~\.vault-loop\config.json` (read on every run). Raising it lets the
  oldest waiting jobs run first.
- While coding waits, the worker still claims Plane jobs and runs every one that
  needs no Claude: a Build plan start (creating the repo), a decision, the Release
  gate, an item no longer Approved. A job that needs Claude goes back to the queue
  and is skipped until the cap resets (or the pause ends), listed in
  `state.json` `waiting`, so the jobs behind it are reached.
- Looking up a job's item: Plane's item URL needs its project, so `state.json`
  `itemProjects` remembers which project each item was found in and asks that
  one first. Only an item never seen before (or moved) is tried against every
  project, which keeps put-backs under Plane's 60 requests a minute.
- *Start one item now:* Run now → **Start a Plane item**, with its key
  (`HOME-1`). The item must already be **Approved**. Its job goes ahead of every
  other job and runs past the daily cap and one-per-run (it still counts as a
  start); a usage-limit pause still holds it.
- To see which: run `pwsh -File pc\worker.ps1` by hand. With a coding job
  waiting it prints `Coding jobs wait: paused for the usage limit until ...` or
  `daily cap reached (n of m coding jobs today)`. There is no alert for the cap.

**Renew the Claude token before it expires.** The worker logs a warning and
sends one "Renew the Claude token" alert a day once less than 30 days are left
(after a coding run). The token lasts a year. To renew:
1. `docker run -it --rm vault-loop-agent claude setup-token`, open the link,
   approve, copy the new token.
2. Delete `~\.vault-loop\claude-token`. A re-run of the install keeps a token
   that is there, so it must go first.
3. Re-run the worker install (`docs/PHASE3.md`, same parameters, with `-Apply`)
   and paste the token at the hidden prompt.

The worker reads the token for every job, so the next coding job uses it. If the
token already expired, coding runs fail and land in **Needs you** with the error
until you renew it.

## What it keeps

`~\.vault-loop\`: `state.json` (coding starts, any pause), `sessions\<item>-job<n>\`
(the run's Claude Code transcript, prompt and summary; deleted after 30 days),
`jobs\<n>\` while a job runs. The image is about 1.5 GB in Docker's storage.

## Tested

`pwsh -File test\coding.tests.ps1` runs the worker against `test\fake-n8n.py`,
`test\fake-plane.py` and `test\fake-docker.ps1` (which acts out the three steps):
the happy path, which step gets which key and that no secret reaches a command
line or log, needs-you, no commits, errors, a failed clone, merging (merged, already merged,
conflicts, failing checks, no PR, a PR in another repo, a failed merge), two repos, not Approved, one job per
run, the daily cap and the usage-limit pause. `test/run-n8n.sh` checks n8n's
`kinds` filter. **Not covered:** a real Claude run, a real clone/push/PR, and
Plane's real API (checked against Plane 1.5.0's code only). The first live
ticket is that test.

`pwsh -File test\agent-image.tests.ps1` runs the **real** `vault-loop-agent` image
(no Claude, no token) and checks that the shell the worker starts each step with
keeps the step's exit code: `exit 0`, `3`, `5`, `8` and `10` under `set -e`, and that
`claude`, `gh`, `git`, `jq` and `pwsh` resolve. The fake Docker never runs bash, so
only this test can catch a shell that changes exit codes. Until 6 Dec 2026 the steps
ran as `bash -lc`; the login shell's `~/.bash_logout` turned every `exit N` into 1,
so a conflict, running checks or a closed PR all showed as "merge failed (exit 1)"
and went to Needs you. It says SKIP without Docker or the image.
