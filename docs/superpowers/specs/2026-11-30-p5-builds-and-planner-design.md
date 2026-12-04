# P5 builds and the AI planner - design

Date: 2026-11-30. Status: draft for the owner's approval.

Two features, designed and built together and tested together:

1. **P5 - new systems with their own roadmap ("builds").** An idea for a system
   that doesn't exist yet becomes a Plane project with a roadmap, a repo, and a
   chain of work items that are coded one PR at a time.
2. **The AI planner.** Once a day Claude ranks all open work across every
   system, puts it on Plane's timeline, and the worker starts the top items by
   itself as the daily cap allows.

## Why

The loop exists so work happens without the owner sitting in a Claude chat.
Decisions are made in Plane or an Obsidian note, from the phone, with little
typing; the owner hears about things through ntfy. The goal for these two
features, in the owner's words: if they forget to open Claude for a week, the
subscription and their time should not go to waste - the loop should keep
working through what matters, in the right order, on its own.

## Goals

- A ready idea note (for a system not in the registry) produces a Plane project
  with Modules (roadmap phases) and work items, plus a **Build plan** item and
  **decision items** for open questions, and alerts the owner.
- The owner approves the build once (Build plan → Approved). A comment
  containing `auto-merge` on that approval lets every PR of the build merge
  itself once its checks pass.
- After approval: the repo is created, then the items are coded **in roadmap
  order, one at a time**, as fast as the daily cap allows.
- Each item's run gets **exactly that item plus its Module's goal**. Ideas
  outside the item become new items in **Proposed**, never extra work in the PR.
- Decision items are answered by the owner as a **comment**, then moved to
  Approved; the answer becomes input for every later item of that build.
- The finished system has a row in the registry, so later requests take the
  normal change route.
- The planner ranks all open work daily, sets dates on Plane's timeline, and
  the worker **auto-approves** the top items it allows, within the daily cap.
- **Needs you stops everything it touches**: an item moved to Needs you is
  never started again by the loop, a running one is stopped, and a build with
  any item in Needs you does not advance.

## Non-goals

- Deploying anything. Each system deploys under its own rules; the owner does it.
- Running somewhere other than the PC worker (the server-only worker is a later idea).
- Phase 6 (lessons, recall), the automatic Inbox, more than one worker.
- Strict deadlines: Plane dates are a forecast, not a promise.
- Notes that are not `status: ready`: the planner works on Plane items, so a
  note still enters the loop by the owner setting it ready.

## Anti-goals (would be a failure even if it works)

- The loop starting or continuing work on an item, or a build, that the owner
  has put in **Needs you**.
- A PR that touches work outside its item.
- Urgent work waiting while the cap is spent on `nice` items.
- Any container holding both the Claude token and a GitHub token (existing rule).
- The planner's output being trusted blindly: the worker enforces every rule
  (eligibility, Needs you, cap), the AI only proposes an order.

## Constraints (unchanged from Phases 0-4)

- Claude only through the subscription (`claude -p` in the `vault-loop-agent`
  image); no API key, no GitHub Action.
- Key split: steps with Claude get no GitHub token; steps with the GitHub token
  run no AI. The planner and plan steps get **no Plane token either**: they
  read a snapshot and write a JSON file; the worker applies it.
- Secrets only as `-e NAME` valued from the environment; never on a command
  line or in a log.
- No private repo names or other systems' LAN addresses in this public repo.
- Plan first / apply for every script; tests run against fakes only.
- Every new address, key or webhook goes in `docs/ENDPOINTS.md`.

## Approaches considered

| | Approach | Trade-off |
|---|---|---|
| **A (chosen)** | Build it into `pc/worker.ps1` as new job kinds plus a small dispatcher; build state lives in Plane | Reuses the key split, cap, alerts, note updates and test fakes. One place decides what starts |
| B | Put the chain and the auto-approval in the n8n workflow | Approvals from two places; logic split between n8n and the worker; n8n's generated code is the harder one to test |
| C | One long Claude run per roadmap phase | Fewer runs, but loses one item = one PR, can't stop a single item, one run can use a day's cap |

Owner picked A (30 Nov). On autonomy the owner chose **"B: the planner may start
anything it rates urgent enough, as long as Needs you stops it"** over "only what
I approved" and "only nudge me". This reverses the 29 Nov rule "nothing codes
without the owner's approval" for planner-started items; merging still needs
the owner's Merge, or `auto-merge` on a build the owner approved.

## Design

### Plane states and labels

States stay the seven from Phase 4 (Proposed, Approved, Agent working, In
review, Merge, Done, Needs you). New labels, added by `setup-plane.ps1`:
`build-plan`, `decision`, `planner` (on items the planner started, so the owner
can tell them apart), `release-gate` (the Deploy + Release gate item). New projects made by a build get the states and labels
too.

### 1. The plan step (new job kind `plan-build`)

**Start:** triage of a ready note with `type: idea` whose `systems:` names one
system not in the registry (today it is set back to `idea`, "waits for Phase 5").
Optional frontmatter:

- `plan: <folder>` - a plan vault next to the inbox vault (e.g. `News Bulletin`)
  whose notes, `Roadmap.md` first, are the source of the roadmap
- `repo: owner/name` - else `<github owner of the loop>/<system id>`
- `visibility: public|private` - else private, unless the plan vault says public

Triage queues `plan-build` for the note instead of setting it back to `idea`.
A plan-build counts as a coding job against the daily cap.

**Run:** one container with the Claude token only. Mounts: the idea note and the
plan vault read-only at `/vault`, `/job`. The prompt: read the plan, write
`/job/roadmap.json`:

```json
{ "name": "News Bulletin", "identifier": "NB",
  "summary": "...", "repo": "eiyanproject/news-bulletin", "visibility": "public",
  "modules": [ { "name": "Phase 1 - one keyword, one source", "goal": "...",
                 "items": [ { "name": "...", "description": "...", "acceptance": ["..."] } ] } ],
  "decisions": [ { "name": "Pick the name", "question": "...", "options": ["..."], "blocks_module": 1 } ] }
```

The worker validates it (schema, at most 60 items, identifier free in Plane),
then with the bot's Plane token:

1. creates the project and its states and labels
2. one Module per roadmap phase, in order, empty. The roadmap's items go into the
   note as unticked lines under `## Tickets` (`### Module n` headings, each line
   ending `%%m<n>/i<n>%%`); a line becomes a **Proposed** item in its Module, with
   its acceptance criteria in the description, only when the owner ticks it
   (owner's rule, 5 Dec: they pick what is built). The roadmap is kept in
   `~\.vault-loop\builds\<system>.roadmap.json` for that
3. a **Build plan** item (label `build-plan`) whose description is the summary,
   the repo, the order, and how to approve: "move to Approved; comment
   `auto-merge` to let PRs merge themselves"
4. each decision as an item (label `decision`) in **Needs you**, with the question
4a. a **Deploy + Release gate** item (label `release-gate`), last in the last
   Module, in **Needs you**, with the gate checklist; it is never coded
5. adds a registry row: System, Name, Plane project, Repo (marked planned),
   Vault (the `plan:` folder)
6. note: `status: queued`, `plane: [NB-1]` (the Build plan item), a `## Loop` line
7. ntfy: **Plan ready: News Bulletin** (opens the Build plan item)

Creating the project needs loop-bot to be a workspace **Admin** in Plane (a 403
otherwise: the note says so; give Admin once, ahead of the first idea).

**Resume, never restart (owner's rule, 4 Dec).** The checked roadmap is saved
(`~\.vault-loop\builds\<system>.json`) before anything is created. Every step
first looks for what exists (items by external id, Modules by name, Module links
by membership) and adds only what is missing. If Plane stops part-way, what was
made is kept and the note says at which step and why; setting it ready again
continues with the same roadmap: no second Claude run, no use of the cap.

Item order is the Plane sequence order the worker created them in; the worker
keeps no separate list.

### 2. Approving the build

Build plan → **Approved** (the existing webhook queues `plane-item`). The worker
sees the `build-plan` label and, instead of coding:

- reads the comments on the Build plan item; a comment by a non-bot user that
  is, or has a line that is, exactly `auto-merge` (any case) turns auto-merge on
  for the build ("no auto-merge" or a sentence mentioning it does not).
  It is re-read on every later step, so deleting the comment turns it off
- runs a **create-repo** step: GitHub token only, `gh repo create <repo>
  --<visibility> --add-readme`. The repo name it created is recorded on the
  Build plan item, so a retry skips the step. If the repo already exists and
  this build didn't create it, nothing is created: the Build plan goes to
  Needs you asking the owner to pick another name or delete the old repo (a
  build never starts on top of existing code)
- marks the registry row's repo as real, moves Build plan to **In review** while
  the build runs (Done when the last item is Done)
- comments the repo link; ntfy **Build started**

### 3. The chain (dispatcher, no AI)

**Build items** are the items in the build project's Modules. Items with no
Module (scope creep from `proposed.json`, or later triage) are not part of the
chain: they wait in Proposed for the owner, who makes one part of the build by
adding it to a Module. The build is finished when every Module item is Done.

A build's **next item** is the first build item in order that is not Done. It is
**eligible** when:

- the Build plan item is Approved / In review, and **no item of the build is in
  Needs you** except unanswered decision items that don't block it
- every decision item that blocks its Module is Done
- the previous item is Done (merged)

The chain does **not** wait for the planner: every worker run, the dispatcher
(section 5) considers each approved build's eligible next item, whether or not
today's `plan.json` lists it, so a build approved at 10:00 starts the same day
and moves as fast as the cap allows.

With auto-merge on, a build item whose PR opens is moved to **Merge** by the
worker straight away. When checks are **still running**, an auto-merge job does
not go to Needs you: the item stays in Merge and the worker re-queues the merge
on later runs until the checks finish, for at most 2 hours. A **failed** check,
a conflict, or the 2 hours running out goes to Needs you as today, which stops
the build. (The owner's own moves to Merge keep today's behaviour: running
checks → Needs you.)

Each build item's coding prompt adds: the Module's goal, the build's summary,
every answered decision (question + the owner's comment), and the rule: "do
only this item; anything else you think is needed goes in `/job/proposed.json`".
The worker creates those as Proposed items in the build's project after the PR
opens (no AI holds a Plane token).

### 4. Decision items

Created in Needs you. The owner comments the answer and moves the item to
**Approved**. The worker sees the `decision` label, records nothing in git,
moves it to **Done**, and the answer (the owner's latest comment) is passed into
every later item's prompt. A decision that is not needed: the owner moves it
straight to **Done**; it unblocks its Module and nothing of it reaches a prompt. The first item after a decision may correct the plan
vault's notes the answer made wrong (the existing vault rule).

### 5. The planner and the dispatcher

**Planner (new job kind `plan-day`, Claude, once a day):** the worker queues it
itself on its first run after 06:00 local time if today has none (and the Run
now form gets a "Plan now" choice). The worker builds a snapshot of every open
item in the loop's projects - id, project, name, state, priority, labels, age,
build and position, the linked note's first 40 lines - and the day's remaining
cap. A container with the Claude token only reads `/job/snapshot.json` and
writes `/job/plan.json`:

```json
{ "order": [ { "id": "...", "start": true, "reason": "error on a live system" } ],
  "summary": "three lines for the phone" }
```

The worker then, with the bot's token:

- sets Plane `start_date` / `target_date` on the ranked items from the order and
  3 items a day, so Plane's timeline shows the forecast
- saves the order to `~\.vault-loop\plan.json`
- ntfy **Today's plan** with the summary (default priority)

It counts against no cap (one short run a day). If it fails, yesterday's order
is used and the failure is alerted once.

**Dispatcher (every worker run, no AI):** if today's coding cap has room and no
coding job is queued or running, it builds one candidate list: the startable
items of `plan.json` in the planner's order, plus each approved build's
eligible next item (section 3). A build's next item takes its **Build plan
item's priority** (Medium unless the owner changes it in Plane) and goes into
the list after every candidate of higher priority and before those of lower,
so `urgent`/`core` work and errors go first and a long build can't starve them;
raising the Build plan to High lets a build keep pace with core work. It moves
the first candidate to **Approved** (label `planner`, comment
"started by the planner: <reason>"); the existing webhook queues the job.
Startable means all of:

- the planner said `start: true` (build next items don't need this)
- the item is in **Proposed** (or, for build items, eligible per section 3)
- it is **not** in Needs you, and has never been moved to Needs you by the
  owner since the planner last saw it (the worker remembers ids it saw in
  Needs you; only the owner moving it back to Proposed or Approved clears that)
- its project's build, if any, is not stopped
- `autoStart` allows it: by default `error` tickets, `urgent` and `core`
  priority, and items of approved builds (`~\.vault-loop\config.json`, owner can
  widen it to `should`/`nice`)

Items the owner approves themselves still run as today, ahead of nothing:
the queue is first-come, and the dispatcher only adds when the queue is empty,
so the owner's own approvals are never pushed back.

### 5b. Standards: requirements and checklists (owner's request, 30 Nov)

So a system is not built or changed half-way, every Claude step that plans or
codes works against the owner's standards, kept in one vault:

- **Where:** a `standards` folder in `~\.vault-loop\config.json`, set at install
  with `-Standards '<vault>'`. Here: the **Requirements Checklist** vault next to
  the inbox vault. Mounted **read-only** at `/standards` in the plan, code and
  planner containers.
- **What counts:** `Requirements.md` (the requirements, each with an ID,
  priority, when it applies and what counts as evidence), `Systems/<system>.md`
  (that system's last graded check, if any), and **every note tagged
  `checklist`** - today `Release gate.md` and `Test viewpoints.md`; the owner
  adds more checklists simply by tagging them `checklist`.
- **Plan step:** works out which requirements apply to the new system (from
  their "applies when" rules and the plan), and the roadmap must cover every
  applicable **Core** requirement. Each item lists the requirement IDs it
  satisfies (`Requirements: OBS-01, REL-03` in its description). A Core
  requirement no item covers becomes an item, or a decision item when the
  owner must choose (e.g. where backups go). The last Module ends with the
  **Deploy + Release gate** item (below).
  `roadmap.json` gets `"requirements": ["OBS-01", ...]` per item and a
  `"not_covered": [{"id": "...", "why": "..."}]` list, shown on the Build plan.
- **Every coding run** (build items and ordinary changes): the prompt adds the
  item's requirement IDs with their text, the system's graded report, and the
  checklists. Rules: meet the item's requirements with evidence; don't make
  another requirement worse; use the test viewpoints that apply when writing
  tests. The PR summary gets a **Requirements** section: IDs met, IDs touched,
  anything knowingly left (with why).
- **What code can't deliver (owner's decision A, 30 Nov):** some Core
  requirements need the system deployed or a change in another repo (backups
  and a tested restore, monitoring and alerts, the Access hostname, the
  "after deploying" half of the Release gate). The build **prepares** them in
  its own repo (backup script, `/healthz`, deploy scripts in the homelab style,
  runbook). A change another system needs (e.g. registering in
  homelab-monitoring) becomes a normal change item in **that** system's Plane
  project, so it takes the usual PR route. The last build item is **Deploy +
  Release gate**: created in **Needs you** with the gate's checklist, never
  coded. The build counts as finished (Build finished alert, Build plan → Done)
  only when the owner has deployed, ticked the gate and moved that item to
  Done. Nothing reports a build finished while a Core requirement is missing.
  Later, the owner's Command Center project may offer an API to deploy (by the
  loop, or by the owner from the phone); that hook is out of scope now.
- **Planner:** may use a system's graded report as one input to urgency
  (a Core requirement failing on a live system ranks higher).
- **Not in scope:** re-running the `/req-check` grading automatically. That
  skill runs in the owner's own Claude Code; the loop only reads its reports.

### 6. Stopping

- **An item:** move it to **Needs you**. Never auto-started again (above).
- **A running item:** during the code step the worker polls the item's state
  every 60 s; if it is Needs you, it stops the container, discards the branch,
  comments "stopped by you", sets the note back to `queued`, reports the job
  done. The cap count for it stays used.
- **A build:** any item of it in Needs you stops the chain.
- **Everything:** disabling the scheduled task, as today.

### 7. Alerts (ntfy)

New: Plan ready (build), Build started, Today's plan, Build finished, Stopped:
`<item>`. Existing PR ready / Merged / Needs you / Coding failed unchanged.

### 8. Testing

Fakes first, extending `test/fake-plane.py` (project, module, label and date
endpoints), `test/fake-docker.ps1` (plan, create-repo, plan-day steps; a slow
code step for the stop test) and `test/coding.tests.ps1` / a new
`test/planner.tests.ps1`:

- an idea with a plan vault → project, modules, ordered items, build plan,
  decisions in Needs you, registry row, note, alert
- build approval with and without `auto-merge`; repo created once
- chain: item 2 waits for item 1 Done; a blocking decision holds its Module;
  answered decision text reaches the next prompt
- proposed.json → Proposed items
- planner: dates set, dispatcher starts only startable items, honours cap,
  `autoStart`, Needs you memory, never pushes back owner-approved jobs
- stop: Needs you during a run stops the container
- keys: plan and plan-day get Claude only; create-repo GitHub only

Then live: News Bulletin as the first build, with the owner's real Wishlist note.

## Decided by the owner (30 Nov)

- First build: **News Bulletin** (plan vault `AI Things\News Bulletin`)
- Approach A; both features built and tested together
- Approve a build once; `auto-merge` in the approval comment enables self-merge
- Open questions and decisions become Plane items answered by comment + Approved
- Alerts on the phone through ntfy; approval from the phone
- Speed: as fast as the daily cap allows; no time windows
- Planner autonomy B: it may start work by itself; **Needs you stops it**
- Builds **and** changes take the design requirements and the owner's
  checklists as their base, so nothing is built half-way (section 5b)
- Deploy-side requirements: code prepares them, the owner deploys and ticks
  the Release gate; only then is a build finished. Deploying through Command
  Center is a later hook

## Calls made by the designer (owner may change)

- Notes still need `status: ready`; the planner only ranks Plane items
- `autoStart` default: errors, urgent, core, approved builds
- Planner runs once a day after 06:00 plus Run now; not counted in the cap
- Plan-build counts as one coding job
- New repos private unless the plan says public
- Decision items start in Needs you; answering = comment + Approved
- Proposed scope creep comes back as a file the worker turns into items
- Standards live in the Requirements Checklist vault; a new checklist is any
  note there tagged `checklist`; every applicable Core requirement must be
  covered by a build's roadmap, and a Release gate item ends each build
- (after the builder check) Build chains advance without waiting for the
  daily planner; a build's items share the cap at its Build plan's priority
  (Medium by default), so urgent, core and error work goes first
- (after the builder check) Auto-merge waits up to 2 h for running checks
  instead of stopping the build; a failed check still stops it
- (after the builder check) Only items in a build's Modules are part of the
  chain; scope-creep items wait in Proposed until the owner adds them to a Module
- (after the builder check) A build never starts on top of an existing repo it
  didn't create: Needs you instead

## Left to the builder

- Prompt wording for plan, build items and the planner
- Exact snapshot fields and size limits
- How the Plane API sets Modules and dates (check Plane 1.5.0's code)
- Whether the bot account can create projects and states, or setup needs the
  owner's token once per build (if so, the plan step pauses in Needs you with
  the one command to run)
