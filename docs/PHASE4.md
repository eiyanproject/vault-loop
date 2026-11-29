# Phase 4: Approved items become pull requests

When you move a Plane work item to **Approved**, the PC worker has Claude Code
make the change in that system's repo and opens a pull request. It never
merges: you review, merge and deploy.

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
| Usage limit hit | back to **Approved** (Plane's webhook re-queues it), comment | failed; coding paused until the reset time Claude gave |
| System has no repo, or several | **Needs you**, asks which | done, no containers |
| Item not Approved | unchanged | done, skipped |

The registry (`docs/PHASE1.md` section 3) needs a `Repo` column with exactly one
backticked `owner/name` per system that takes coding jobs, and may have a
`Vault` column naming the system's own vault folder next to the inbox vault.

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
3. Re-run the worker install (`docs/PHASE3.md`); it keeps the tokens it has and
   asks for `claude-token` at a hidden prompt. The task's time limit becomes 2
   hours so a coding run can finish.
4. GitHub: the worker uses `gh auth token` from the PC's own `gh` login, or
   `~\.vault-loop\github-token` if that file exists.

Renew the Claude token before it expires: the worker logs a warning in the last
30 days (`credential_expires_at`).

## What it keeps

`~\.vault-loop\`: `state.json` (coding starts, any pause), `sessions\<item>-job<n>\`
(the run's Claude Code transcript, prompt and summary; deleted after 30 days),
`jobs\<n>\` while a job runs. The image is about 1.5 GB in Docker's storage.

## Tested

`pwsh -File test\coding.tests.ps1` runs the worker against `test\fake-n8n.py`,
`test\fake-plane.py` and `test\fake-docker.ps1` (which acts out the three steps):
the happy path, which step gets which key and that no secret reaches a command
line or log, needs-you, no commits, errors, two repos, not Approved, one job per
run, the daily cap and the usage-limit pause. `test/run-n8n.sh` checks n8n's
`kinds` filter. **Not covered:** a real Claude run, a real clone/push/PR, and
Plane's real API (checked against Plane 1.5.0's code only). The first live
ticket is that test.
