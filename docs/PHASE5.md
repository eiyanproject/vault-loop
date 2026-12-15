# Phase 5: new systems with a roadmap, and the daily planner

Two features, built and tested together (design:
`docs/superpowers/specs/2026-11-30-p5-builds-and-planner-design.md`).

1. **Builds.** An idea note for a system that does not exist yet becomes a Plane
   project with a roadmap, a repo, and a chain of work items coded one PR at a
   time.
2. **The planner.** Once a day Claude ranks all open work, dates it on Plane's
   timeline, and the worker starts the top items by itself, within the daily cap.

Nothing here deploys anything, and nothing here merges without you, except a
build you approved with `auto-merge` (below). Everything is in `pc/worker.ps1`
and the files it loads: `pc/builds.ps1` (builds), `pc/planner.ps1` (planner and
dispatcher), `pc/standards.ps1` (the standards vault).

## Starting a build

Write an idea note in the inbox vault (`docs/PHASE1.md`):

- `type: idea`, `systems:` naming **one** system that is **not** in the registry
- `status: ready`
- optional: `priority:` (`urgent`, `core`, `should`, `nice`): the Build plan's
  priority, which every item of the build then takes (else Medium)
- optional: `plan: <folder>` (a plan vault next to the inbox vault; its
  `Roadmap.md` is read first), `repo: owner/name` (else the loop's GitHub owner
  plus the system id), `visibility: public` or `private` (else private)

**A planned system** (a registry row whose Repo is `-`, with its Plane project
already made and still holding no Build plan) is started the same way: name it in
`systems:`. The plan goes into that project: its identifier is kept, no second
project or registry row is made, and `plan:` defaults to the row's Vault. Once
the project has a Build plan, an idea naming that system is an ordinary ticket,
unless a plan for it stopped part-way (`builds\<system>.json` is still there):
then setting the note ready again continues that plan.

Triage queues a **plan** run instead of setting the note back to `idea`. It is a
coding job: the daily cap, a usage-limit pause and one per run apply, and a
plan that has to wait leaves the note `ready` so the next scan retries it.

| Step | Holds | Does |
|---|---|---|
| **plan** | Claude token only, no GitHub or Plane token | reads the idea note, the plan vault and the standards vault (read-only), writes `roadmap.json` |
| the worker | the bot's Plane token | checks `roadmap.json`, then creates the project, its states and labels, one (empty) Module per phase, the **Build plan** item, one item per decision (in **Needs you**), the **Deploy + Release gate** item (in **Needs you**, label `release-gate`), and a registry row; writes the roadmap's items into the note as unticked lines under `## Tickets` |

The note becomes `queued` with `plane: [<key>]` (the Build plan item), and the
phone gets **Plan ready: `<name>`**.

**The roadmap is a ticket list in the note.** The items are not put in Plane
yet. The note gets:

```markdown
## Tickets

### Module 1: Phase 1 - one keyword

- [ ] Fetch one source %%m1/i1%%
- [ ] Show the page %%m1/i2%%
```

(`%%m1/i1%%` is an Obsidian comment, hidden in reading view: which roadmap item
the line is.) Tick the lines you want: each becomes a **Proposed** item in its
Module, with the roadmap's description, acceptance checks and requirement IDs,
and the line gets its link (`docs/PHASE3.md`, Ticket lists). Tick more any time;
the rest never reach Plane. The chain follows roadmap order, not the order you
ticked in. The roadmap stays in `~\.vault-loop\builds\<system>.roadmap.json`
for this (do not delete it while the build is open).

A roadmap is refused (note back to `open`,
the reason in its `## Loop` line) if it has no modules, more than 60 items, a bad
identifier or repo, an identifier Plane already uses, or a name with `|`, a line
break or more than 80 characters (it goes into the registry table). An idea that
names no system, or several unknown ones, is **Needs you**: no system id, no
build. So is a new system id with anything but letters, digits, `.`, `_` and `-`.

**If loop-bot cannot create projects (HTTP 403):** the note goes to `open` and
says so. In Plane, make loop-bot a workspace **Admin** (*Workspace settings →
Members*), then set the note `ready` again. Give it Admin once, ahead of your
first idea, and this never comes up. Do not run `setup-plane` for it: a
registry row would turn the retry into an ordinary item.

**If Plane stops part-way** while the plan is being created, what was made is
kept. The note goes to `open` with "creating `<ID>` in Plane stopped while
<step>; what was made is kept - set this note to ready to continue where it
stopped", the error, and the phone gets **Plan stopped**. Fix the cause, then set
the note `ready`: the worker continues with the **same roadmap** (no second Claude
run, no use of the daily cap) and adds only what is missing. It finds what exists
by the items' external ids (source `vault-loop-build`) and the Modules' names,
and never writes the roadmap lines into the note twice.

The roadmap waits in `~\.vault-loop\builds\<system>.json` from the moment it is
checked until the plan is complete (a 403 keeps it too). Delete that file to
plan the idea from scratch instead; if the identifier was taken by someone else
meanwhile, the file is dropped and the next try plans again.

## Approving a build

Review the Build plan item (its description lists the repo, the order and what
the roadmap does not cover). Answer the decision items (below). Then move the
**Build plan to Approved**.

- Comment `auto-merge` on the Build plan (as yourself, not the bot) to let every
  PR of this build merge itself once its checks pass. Only a comment that is
  exactly `auto-merge` (any case), or has a line that is only `auto-merge`,
  counts: "no auto-merge" or a sentence that mentions it does not. The comment is
  read again at every step, also just before an auto-merge, so deleting it turns
  auto-merge off: a PR waiting in Merge then goes back to **In review** with the
  comment "auto-merge is off for this build".
- The worker creates the repo (GitHub token, no Claude), marks the registry row
  real, moves the Build plan to **In review**, comments the repo link and sends
  **Build started**. If the repo already exists and this build did not create it,
  nothing is created: the Build plan goes to **Needs you** (pick another name or
  delete the old repo; a build never starts on top of existing code).

## The chain

The dispatcher (after every worker run, no AI; the full scan of builds and items only
after a run that handled a job, or every `dispatchEveryMinutes`) starts a build's **next item**: the first
item in its Modules that is not Done. It starts only when

- the Build plan is Approved or In review, and **no item of the build is in Needs
  you** (answered or not-yet-blocking decision items excepted)
- every decision item that blocks its Module is Done
- the previous item is Done (merged)

Only ticked lines exist as items, so the chain only ever starts those, and only
when `autoStart` contains `build` (with `autoStart` empty you start each one
yourself by moving it to Approved). It does not wait for the planner: a build approved at 10:00 starts the same day
and moves as fast as the cap allows. A build's next item takes the **Build plan's
priority** (the idea note's `priority:`, else Medium; you can change it in Plane): it goes after every candidate
of higher priority and before lower, so errors and urgent or core work go first.
Raise the Build plan to High to keep pace with core work. Items with no Module
(scope creep, later triage) are not part of the chain: they wait in Proposed
until you add them to a Module.

Each build item's run gets exactly that item, its Module's goal, the build's
summary and every answered decision. Anything else it thinks is needed goes in
`proposed.json`, and the worker creates those as **Proposed** items afterwards.

**Auto-merge.** When an auto-merge build item's PR opens, the worker moves it to
**Merge** itself. Checks still running keep it in Merge and the merge is retried
on later runs for at most `autoMergeWaitSeconds` (7200). So do no checks at all
while the repo has GitHub Actions workflows: CI may not have registered its
checks yet (a repo with no workflows merges at once). Failed checks,
a closed PR or the wait running out go to **Needs you**, which stops the build;
conflicts are fixed by updating the PR from its base (`docs/PHASE4.md`).
The build's item stays in Merge meanwhile. Your own moves to Merge are unchanged: running checks go to Needs you.

An item you move to **Cancelled** (Plane's own state, or any state in the
Cancelled group) is skipped by the chain and counts as done for the end of the
build.

**When it ends.** Every Module item is Done (or Cancelled) and the **Deploy +
Release gate** item is Done. That item is created in **Needs you** with the
gate's checklist and the label `release-gate`, which is how the worker knows it
(renaming it is fine; removing the label makes the build lose its Gate). It is
never coded: you deploy, tick the gate, move it to Done. If it is moved to
Approved by mistake, the worker moves it back to Needs you with a comment and
runs nothing. Then the Build plan goes
to Done, the note to `done`, and the phone gets **Build finished**. Once the
Build plan is Done, the project is an **ordinary system** to the planner: later
requests take the normal change route, and its errors auto-start per
`autoStart`.

## Decision items

Open questions in the roadmap become items with the `decision` label, in
**Needs you**. Answer in a **comment**, then move the item to **Approved**: the
worker records the answer, moves the item to Done, and your latest comment goes
into the prompt of every later item of that build. A decision that turns out not
to be needed: move it straight to **Done**. It unblocks the build, and no comment
on it reaches any prompt. A decision names the Module it blocks; that Module
waits until it is Done. Decision
items and the Gate sit in Needs you by design, so they do not stop the chain.

## Standards: requirements and checklists

`-Standards '<vault>'` on the worker install sets the `standards` folder in
`config.json`: your **Requirements Checklist** vault, mounted **read-only** at
`/standards` in the plan, code and planner containers. It holds `Requirements.md`,
`Systems/<system>.md` (that system's last graded check) and **every note tagged
`checklist`**: inline (`tags: [checklist]`), a block list, or a scalar. Add a
checklist by tagging a note; nothing else to configure. Without `standards`, the
runs still work and the prompts say none is configured.

- The plan step works out which requirements apply to the new system; each item
  lists the IDs it meets (`Requirements: OBS-01, REL-03`), and the Build plan
  lists what the roadmap does **not** cover.
- Every coding run (build items and ordinary changes) gets the item's
  requirement text, the system's last check and the checklist files, and must
  put a **Requirements** section in its PR summary.
- Code cannot deliver what needs a deployment (backups and a tested restore,
  monitoring, the hostname). The build prepares them in its repo; a change another
  system needs becomes a normal item in **that** system's project. The Gate item
  is where you confirm the rest.
- Re-running the `/req-check` grading is not done here; the loop only reads the
  reports.

## The planner and `autoStart`

**Planner.** On the first worker run at or after `planHour` (6, local time) with
no plan yet today, the worker runs one Claude container (Claude token only) over
a snapshot of every open item, and writes `plan.json`: an order, a `start` flag
and a reason per item. It then, with the bot's token, sets `start_date` and
`target_date` on the ranked items (3 a day) so Plane's timeline shows the
forecast, saves the order to `~\.vault-loop\plan.json`, and sends **Today's
plan**. It counts against no cap and waits only for a usage-limit pause. The Run
now form's **Plan now** queues it on demand. If it fails, yesterday's order stays
in use, **Planner failed** is sent once, and it is not retried the same day
(`lastPlanFailDay`); **Plan now** retries.

**Dispatcher.** After the jobs of every run, with no AI, the worker:

1. retries auto-merges whose checks were still running (`pendingMerges`)
2. finishes builds whose items and Gate are all Done
3. remembers items in **Needs you** (`stopped`)
4. starts **at most one** item, only if the daily cap has room, no coding job is
   queued or running, and the item it started last has already been taken (so a
   lost webhook cannot pile up starts). That wait is logged every run, and after
   30 minutes **Planner waiting: `<item>` is still Approved** is sent once for that
   item: move it out of Approved and back to re-send Plane's webhook.

Steps 3 and 4 read Plane only when the cheap checks pass (no coding job this run,
cap and pause, the queue's `jobs/peek`; a peek answer without both counts blocks).
Every read covers only the registry's projects (a build's project gets its row
when its plan is made), and the builds are read once per run.

It moves the item to **Approved** with the label `planner` and a comment "started
by the planner: `<reason>`"; Plane's webhook queues the job. The candidates are
`plan.json`'s `start: true` items in the planner's order plus each build's next
item. An item is startable only if all of these hold:

- it is in **Proposed**, and not a Build plan, decision or Gate item
- it is not in `stopped`, and not in Needs you
- its project is not a build whose Build plan is still open (those items come
  only from the chain)
- `autoStart` allows it

Your own approvals are never pushed back: the dispatcher adds only when the queue
has no coding job.

**`autoStart`** (in `config.json`) lists the kinds that may start by themselves.
Default `["error", "urgent", "core", "build"]`. An incident is `error`; otherwise
the item's priority decides (urgent → `urgent`, high → `core`, medium → `should`,
low → `nice`); `build` means a build's next item. Add `should` or `nice` to widen
it, or set `[]` for the planner to rank and date but never start anything.

## How it shows in Plane

What the loop sets in Plane (1.5.0), so a build reads well there. All of it is display:
the worker and the dispatcher keep their own order and never read it back.

| Plane feature | Set by | What it shows |
|---|---|---|
| Assignee | every create or move into Proposed, Needs you or In review (config `owner`) | what waits on you: **Your work**, or *Assignee: me* |
| Sub-issues | the plan (decisions, gate) and each ticked roadmap line | a build's items under its Build plan |
| Relations (*blocked by*) | each ticked roadmap line | the build order: blocked by the nearest earlier ticked item (and blocking the next one), and by each decision that blocks its Module |
| Module lead, status, dates | the plan (lead, `planned`); the daily plan and every move to Done | lead = owner; `in-progress` once an item started, `completed` when every item is Done and every roadmap line of the Module has its item (the Release gate counts only for completed); start and target = its items' earliest start and latest target |
| Cycles | the daily plan | one cycle a week per project, `Week of <Monday>` (a new one starts no earlier than today), holding the items dated in that week; Cycles are switched on in the project first |
| Start and target dates | the daily plan | 3 items a day from today, in the plan's order (timeline / Gantt) |

Not set, because Plane 1.5.0's API (the bot's API key) has no endpoint for them
(each answers 404): **estimates**, **Pages** and saved **Views**. They exist only in
Plane's web-app API, which needs a browser login; the bot is never given a password.
A saved view is a one-off in the web app (filter *Assignee: me*, *Save view*).

## Stopping

- **An item:** move it to **Needs you**. It is never started again until you
  move it back to Proposed, Approved or Done.
- **A running item:** the worker checks the item's state every `stopPollSeconds`
  (60) during the code step. If it is Needs you, it stops the container,
  discards the branch, comments "stopped by you", sets the note back to `queued`
  and sends **Stopped: `<item>`**. The cap count for it stays used.
- **A build:** any item of it in Needs you stops the chain.
- **Everything:** disable the scheduled task.

## Config, state and files (`~\.vault-loop\`)

`config.json` keys added here (all optional, edit by hand; `standards` is set
by the install):

| Key | Default | Meaning |
|---|---|---|
| `standards` | none | the requirements vault folder (`worker -Install ... -Standards '<vault>'`) |
| `autoStart` | `error, urgent, core, build` | kinds the dispatcher may start |
| `planHour` | 6 | local hour from which today's plan is made |
| `maxCodingPerDay` | 3 | coding starts a day; plans of new systems and dispatcher starts count |
| `dispatchEveryMinutes` | 10 | how often an idle run does the dispatcher's full scan (builds, items, starts); runs in between only retry pending auto-merges. Plane stores a log row per API request, so this keeps the bot's requests down |
| `stopPollSeconds` | 60 | how often a running item's state is checked |
| `autoMergeWaitSeconds` | 7200 | how long an auto-merge waits for running checks |
| `checkoutsRoot` | the folder holding the vault-loop checkout | where Merge-with-no-PR looks for a system's local checkout (`docs/PHASE4.md`) |
| `owner` | none (nobody assigned) | the owner's Plane display name, email or full name. Every item the loop creates in, or moves to, **Proposed**, **Needs you** or **In review** is assigned to them (others already assigned are kept), and they are made a member of the project first. A failure to assign is logged and never stops the run |

`state.json` keys added here (the worker's own; do not edit unless stuck):

| Key | Meaning |
|---|---|
| `stopped` | ids of items in Needs you that the loop must not start |
| `pendingMerges` | item id → when an auto-merge first found checks running (or the loop updated a conflicting PR) |
| `ownerMerges` | ids of pending merges you moved to Merge yourself: they never need the `auto-merge` comment |
| `conflictFixes` | item id → how often the loop updated its PR from the base (Needs you after 2) |
| `lastPlanDay` / `lastPlanFailDay` | the day the planner last succeeded / failed |
| `lastDispatchScan` | when the dispatcher last did its full scan (unix seconds) |
| `lastDispatch` / `lastDispatchAt` | the item the dispatcher started last, and when (unix seconds) |
| `lastDispatchAlerted` | the last started item a "Planner waiting" alert was sent for |

`plan.json` is today's order from the planner. Plan and planner runs keep their
prompt, Claude output and result under `sessions\plan-...` and `sessions\plan-day-...`
for 30 days.

## Merge exit codes

The merge container's exit codes (also in `docs/PHASE4.md`):

| Code | Meaning | Result |
|---|---|---|
| 0 | merged, or already merged | Done |
| 5 | conflicts with the base branch | the PR is updated from its base and the merge retried (`docs/PHASE4.md`) |
| 6 | a check failed | Needs you |
| 7 | the PR was closed without merging | Needs you |
| 8 | checks still running (for an auto-merge also: no check registered yet while the repo has workflows) | Needs you; for an auto-merge or after a conflict update, stays in Merge and is retried |
| 9 | GitHub has not worked out yet whether the PR can merge | stays in Merge and is retried |

## Alerts

New, on top of `docs/PHASE4.md`'s:

| When | Title | Priority |
|---|---|---|
| A roadmap was created | Plan ready: `<name>` | default |
| Creating a roadmap in Plane stopped part-way | Plan stopped: `<note>` | high |
| The Build plan was approved and the repo made | Build started: `<name>` | default |
| The daily plan is ready | Today's plan | default |
| The planner failed (once a day), also when none of its ids is an open item | Planner failed | default |
| The item the dispatcher started is still Approved after 30 minutes | Planner waiting: `<item>` is still Approved | default |
| You stopped a running item | Stopped: `<item>` | default |
| A build's last item and Gate are Done | Build finished: `<name>` | default |

## Setup and rollout

The branch is not in use until it is merged to `main`. Then, in order:

1. `git pull` on the PC (not needed before the branch is merged to main).
2. **Labels:** `setup-plane.ps1 -Apply` with **your own** Plane token (as in
   `docs/PHASE1.md`): adds `build-plan`, `decision`, `planner` and
   `release-gate` to every project. New build projects get them from the worker.
3. **Worker:** `worker.ps1 -Install ... -Standards '<requirements vault>' -Apply`
   (the other parameters as before; tokens are kept).
4. **n8n:** re-run `setup-n8n.sh` on CT 110 with `SYNCTHING_FOLDER` set to the
   vault's folder ID. It imports the workflow with `jobs/peek`, `plan-day` and
   **Plan now**. Until then nothing starts by itself: the dispatcher needs
   `jobs/peek`, and each worker run logs an error saying so. Everything else
   works.
5. In Plane, make **loop-bot a workspace Admin** so it can create build
   projects.
6. **Live test:** the News Bulletin idea note as the first build.

## Tested

`pwsh -File test\builds.tests.ps1` (the plan step, creating the project,
approving, the chain, decisions, proposed items, the Gate, completing a build)
and `test\planner.tests.ps1` (the plan-day run, dating, the dispatcher: cap,
`autoStart`, Needs you memory, fail-closed on unreadable projects), plus
`test\coding.tests.ps1` (stopping, auto-merge, standards in the prompts, keys
split per step), all against `test\fake-plane.py`, `test\fake-n8n.py` and
`test\fake-docker.ps1`. `test/run-n8n.sh` and `test/run-scripts.sh` cover the
workflow's `jobs/peek` and `plan-day`. **Not covered:** a real Claude plan or
planner run, a real `gh repo create`, Plane's real project, module and date
endpoints (checked against Plane 1.5.0's code only), and a real auto-merge. The
News Bulletin build is that test.
