# P5 builds and the AI planner - Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** New systems are built from one approved Plane roadmap one PR at a time, a daily Claude planner ranks and starts urgent work within the cap, every coding run works against the owner's requirements, and moving anything to Needs you stops it.

**Architecture:** Everything lives in the PC worker (approach A). New code goes in two dot-sourced files beside `pc/worker.ps1` - `pc/builds.ps1` (plan step, build start, decisions, chain) and `pc/planner.ps1` (snapshot, daily plan, dispatcher) - plus small shared helpers in `pc/loop-common.ps1`. Build state lives in Plane (labels, Modules, comments); the worker keeps only `state.json` (stop memory, pending auto-merges, last plan date) and `plan.json`. Claude steps get the Claude token only and write JSON files; the worker applies them.

**Tech Stack:** PowerShell 7, Docker (`vault-loop-agent` image), Plane 1.5.0 REST API, n8n workflow (generated from `n8n/src/workflow.js`), Python fakes for tests.

**Spec:** `docs/superpowers/specs/2026-11-30-p5-builds-and-planner-design.md` (read it first; section numbers below refer to it).

## Global Constraints

- Claude only via `claude -p` in the `vault-loop-agent` image; no API key, no GitHub Action.
- A step with `CLAUDE_CODE_OAUTH_TOKEN` gets no `GH_TOKEN` and no Plane token; a step with `GH_TOKEN` runs no Claude.
- Secrets only as `-e NAME` valued from the environment (`Invoke-Agent`), never on a command line or in a log.
- `/standards` and the plan vault are mounted **read-only** (`:ro`).
- No private repo names or other systems' LAN addresses in this public repo (tests use `o/alpha`-style names).
- Defaults pinned by the spec: daily cap `maxCodingPerDay` 3; planner after **06:00** local; dates forecast at **3 items a day**; auto-merge waits at most **2 hours** for running checks; stop poll every **60 s**; roadmap at most **60** items; `autoStart` default `error`, `urgent`, `core`, build items.
- Comment keyword `auto-merge`, only from a non-bot user, on the Build plan item: the whole comment, or one line of it, is exactly `auto-merge` (any case); "no auto-merge" or a sentence that mentions it does not count.
- New labels: `build-plan`, `decision`, `planner`, `release-gate`. States unchanged (seven).
- Scripts stay plan-first; tests run against fakes only; `bash` scripts from Git Bash; the n8n workflow is edited in `n8n/src/workflow.js` and rebuilt with `bash n8n/build.sh`.
- Every task ends with all suites green: `pwsh -File test\pc.tests.ps1`, `test\worker.tests.ps1`, `test\coding.tests.ps1`, `test\builds.tests.ps1` (from Task 4), `test\planner.tests.ps1` (from Task 9).

## Review Focus

1. **Owner moves an item to Needs you while the dispatcher is about to approve it** (same run): the dispatcher must re-read the item's state from Plane immediately before approving and skip it. Test in Task 11.
2. **roadmap.json is malformed or hostile** (missing fields, 200 items, identifier already taken, names with Plane-forbidden characters): nothing half-created; the note goes back with "needs you" and the reason. Test in Task 5.
3. **The owner deletes the `auto-merge` comment mid-build**: the next PR waits for the owner's Merge. Test in Task 7.
4. **A build's Plane project exists but its Build plan item was deleted, or a Module is empty**: the dispatcher skips that build with one log line, no crash, other work continues. Test in Task 11.
5. **Planner names an item id that doesn't exist or isn't in a loop project**: ignored, logged; dates and starts only touch known items. Test in Task 9.

---

### Task 1: Stop a running step from Plane (Needs you)

**Files:**
- Modify: `pc/worker.ps1` (`Invoke-Agent`, the code step in `Invoke-Coding`)
- Modify: `test/fake-docker.ps1` (named containers, `kill`, a `slow` scenario)
- Test: `test/coding.tests.ps1`

**Interfaces:**
- Produces: `Invoke-Agent([string]$step, [string[]]$mounts, [hashtable]$envs, [string]$script, [scriptblock]$Watch = $null) -> [pscustomobject]@{ Code; Out; Stopped }`. With `$Watch`, the container runs as `--name vault-loop-<step>-<pid>-<n>` in a background process; every `$cfg.stopPollSeconds` (default 60) the worker calls `& $Watch`; a `$true` result runs `docker kill <name>` and returns `Stopped = $true`.
- Produces: `Test-StoppedByOwner($proj, $item) -> [bool]` (item's current state is `Needs you`, re-read from Plane).
- Produces in `state.json`: `stopped` - list of item ids the owner put in Needs you (used by Task 11).

- [ ] **Step 1: Write the failing test** - in `coding.tests.ps1`, with `FAKE_AGENT_SCENARIO=slow` (fake code step loops until a `killed` marker exists, max 30 s) and `stopPollSeconds = 1` in the test config: approve an item, start the worker as a background job, after 2 s move the item to Needs you through `Api PATCH`, wait for the job. Checks: `stop: container killed` (calls.log has `{kill: "vault-loop-code-..."}`), `stop: job done, says stopped by you`, `stop: no publish step ran`, `stop: item stays Needs you`, `stop: note back to queued with a Loop line 'stopped by you'`, `stop: alert 'Stopped: ALP-n'`.
- [ ] **Step 2: Run it, expect FAIL** - `pwsh -File test\coding.tests.ps1` → the stop checks FAIL (no kill).
- [ ] **Step 3: Implement** the `-Watch` path in `Invoke-Agent` (start `docker` with `System.Diagnostics.Process`, environment inherited as today, stdout+stderr captured asynchronously, `WaitForExit(pollMs)` loop) and pass `{ Test-StoppedByOwner $proj $item }` for the code step only. On `Stopped`: comment "vault-loop: stopped by you", note `queued` + Loop line "stopped by you", add item id to `state.stopped`, return `@{ status='done'; detail="${key}: stopped by you"; outcome='stopped'; alert=@{ title="Stopped: $key"; priority='default'; tags='stop_sign' } }`. Fake docker: accept `--name`, handle `kill <name>` by writing `killed` in its root and logging it.
- [ ] **Step 4: Run all suites, expect PASS.**
- [ ] **Step 5: Commit** `worker: moving an item to Needs you stops its running coding step`.

### Task 2: Standards in every coding run

**Files:**
- Create: `pc/standards.ps1`
- Modify: `pc/worker.ps1` (install `-Standards`, config `standards`, prompt and mounts in `Invoke-Coding`)
- Test: `test/coding.tests.ps1` (a tiny standards vault fixture)

**Interfaces:**
- Produces (`pc/standards.ps1`, dot-sourced by the worker):
  - `Get-Requirement([string]$standardsDir, [string]$id) -> [pscustomobject]@{ Id; Title; Priority; Applies; Text }` - parses `Requirements.md` headings `### <ID> <Title>` and the next line `**Core** · applies: \`tags\``; `$null` if missing.
  - `Get-Checklists([string]$standardsDir) -> [string[]]` - relative paths of notes whose frontmatter `tags:` contains `checklist`.
  - `Get-ItemRequirementIds([string]$descriptionText) -> [string[]]` - IDs from a line `Requirements: A-01, B-02`.
  - `Get-StandardsPrompt([string]$standardsDir, [string[]]$ids, [string]$system) -> [string]` - the prompt section (spec 5b "Every coding run"), naming `/standards/Systems/<system>.md` when it exists.
- Produces: config key `standards` (absolute path), mounted `"${standards}:/standards:ro"`.

- [ ] **Step 1: Write failing tests** - fixture `Standards/Requirements.md` with `### OBS-01 Metrics` / `**Core** · applies: \`all\``, `Standards/Release gate.md` tagged `checklist`, `Standards/Systems/alpha.md`; an item whose description has `Requirements: OBS-01`. Checks: `standards: mounted read-only at /standards` (calls.log mounts include `/standards` and the arg ends `:ro`), `standards: prompt has OBS-01 and its text`, `standards: prompt lists Release gate.md as a checklist`, `standards: prompt names the system's graded report`, `standards: prompt asks for a Requirements section in the summary`, `standards: no standards configured -> run still works, no mount`.
- [ ] **Step 2: Run, expect FAIL.**
- [ ] **Step 3: Implement** the four functions, `-Standards` on install (validated to exist, written to config), and the prompt + mount in `Invoke-Coding`. Fake docker: record whether a mount ends in `:ro`.
- [ ] **Step 4: Run all suites, expect PASS.**
- [ ] **Step 5: Commit** `worker: coding runs work against the requirements and checklists`.

### Task 3: Labels, project setup helper, fake Plane for builds

**Files:**
- Modify: `pc/loop-common.ps1`, `pc/setup-plane.ps1`, `test/fake-plane.py`, `test/pc.tests.ps1`

**Interfaces:**
- Produces (`loop-common.ps1`):
  - `$LoopStates` (the seven, with groups/colours as in `setup-plane.ps1` today) and `$LoopLabels = @('change','project','incident','small','build-plan','decision','planner','release-gate')` - moved here; `setup-plane.ps1` uses them.
  - `Initialize-LoopProject([string]$projectId) -> [string[]]` - creates missing states (Proposed default, reuse Plane's Done) and labels; returns what it created. Idempotent.
  - `Get-Me() -> [pscustomobject]` - `GET /api/v1/users/me/` (the token's user; the worker's bot id).
- Fake Plane gains: `GET /users/me/`; `POST/GET /projects/{p}/modules/`; `POST/GET /projects/{p}/modules/{m}/module-issues/` (`{"issues": [ids]}`); comments store `created_by` = token user, and `POST /_comment` (test-only) adds one as another user; `PATCH` issues accepts `start_date`, `target_date`, `labels`.

- [ ] **Step 1: Write failing tests** - in `pc.tests.ps1`: `setup-plane: plan counts 4 more changes per project` (today's 22 plus 4 new labels for each project in the fixture), `setup-plane: build-plan, decision, planner, release-gate labels exist after -Apply`, `Initialize-LoopProject: second call creates nothing`.
- [ ] **Step 2: Run, expect FAIL.**
- [ ] **Step 3: Implement** the helpers and fake routes (Plane 1.5.0 route shapes: check `apps/api/plane/api/urls/module.py` in makeplane/plane v1.5.0 and note the exact paths in a comment).
- [ ] **Step 4: Run all suites, expect PASS.**
- [ ] **Step 5: Commit** `plane: build labels, shared project setup, fake modules and comment authors`.

### Task 4: The plan step (`plan-build` from triage)

**Files:**
- Create: `pc/builds.ps1`, `test/builds.tests.ps1` (harness copied from `coding.tests.ps1`: fakes, Write-Note, Api, Dump)
- Modify: `pc/worker.ps1` (dot-source `builds.ps1`; triage's new-system branch), `pc/loop-common.ps1`, `test/fake-docker.ps1` (`plan` step)

**Interfaces:**
- Consumes: `Initialize-LoopProject`, `Get-StandardsPrompt`, `Invoke-Agent`, `Get-CodingBlock`, `Update-Note`.
- Produces (`builds.ps1`):
  - `Invoke-PlanBuild([string]$ref, $note, [string]$full) -> hashtable` (job result shape as today).
  - `Test-Roadmap($rm) -> [string]` - `$null` when valid, else the reason. Rules: `name`, `identifier` (`^[A-Z][A-Z0-9]{1,9}$`, not already a Plane project), `repo` (`^[\w.-]+/[\w.-]+$`), `visibility` in public/private, 1+ modules each with `name`,`goal`,`items`; each item `name`,`description`, `requirements` array; total items ≤ 60; `decisions[].blocks_module` an existing module number; `not_covered` array.
- Produces (`loop-common.ps1`): `Add-RegistryRow([string]$path, [hashtable]$row)` - appends a row to the `## For the loop` table by header names (`System`, `Name`, `Plane project`, `Repo` = `-`, `Vault`); refuses a duplicate System.
- Behaviour (spec §1): triage of a ready `type: idea` note whose single system is unknown → if `Get-CodingBlock` or one-per-run blocks, report done "new system plan waits: <reason>" and leave the note `ready` (the 15-min scan retries); else counts a coding start and runs the `plan` container (Claude token only; mounts `/job`, plan vault `:ro` at `/vault`, `/standards:ro`, the note copied to `/job/idea.md`). Then creates: project (name/identifier from roadmap) + `Initialize-LoopProject`, one (empty) Module per roadmap module **in order**; the items are written into the note as unticked `## Tickets` lines (`### Module n: name`, `- [ ] name %%m<n>/i<n>%%`), and each becomes a Proposed item with description = description + acceptance list + `Requirements: ...` line + `Module goal: ...`, added to its Module, only when the owner ticks it (changed 5 Dec; `docs/PHASE5.md`); **Build plan** item (label `build-plan`, priority `medium`, description: summary, `Repo: <repo> (<visibility>)`, order, not_covered list, approval instructions); decision items (label `decision`, state Needs you, `Blocks module: <n>` line); **Deploy + Release gate** item last in the last Module, state Needs you, label `release-gate` (how the worker knows it; it is never coded), description = `Release gate.md` checklist text (from `/standards`, else a one-line fallback); registry row; note `status: queued`, `plane: [<IDENT>-<buildplan seq>]`, Loop line; alert `Plan ready: <name>` (click = Build plan URL).

- [ ] **Step 1: Write failing tests** (`builds.tests.ps1`, `FAKE_PLAN` picks a roadmap fixture the fake docker copies to `/job/roadmap.json`): `plan: project NB created with seven states and labels`, `plan: modules in roadmap order`, `plan: no roadmap item in Plane until its line is ticked`, `plan: the roadmap is in the note under ## Tickets`, `tick: each ticked line -> one Proposed item in its module, from the roadmap`, `plan: Build plan item labelled build-plan`, `plan: decisions in Needs you labelled decision`, `plan: Deploy + Release gate last, in Needs you, with the gate checklist`, `plan: registry row added (Repo -)`, `plan: note queued with plane: [NB-1]`, `plan: alert Plan ready`, `plan: keys - Claude only, /vault and /standards read-only`, `plan: capped -> note stays ready, nothing created`, `plan: 403 then ready -> continues with the saved plan, no second Claude run`, `plan: Plane fails part-way -> project kept, note says where it stopped`, `plan: continue -> nothing duplicated, items in order, no Claude run, no cap use`, and Review Focus 2: `plan: bad roadmap (61 items | taken identifier | missing goal) -> nothing created, note open with the reason, alert Needs you`.
- [ ] **Step 2: Run, expect FAIL.**
- [ ] **Step 3: Implement** `Invoke-PlanBuild`, `Test-Roadmap`, `Add-RegistryRow`; the plan prompt (spec §1 + §5b plan-step rules: cover every applicable Core requirement, write `requirements` per item and `not_covered`). If project creation fails with 403 (bot can't create projects), Needs you on the note: make loop-bot a workspace Admin in Plane, then set the note ready again (not `setup-plane`: a registry row would turn the retry into an ordinary item).
- Resume, never restart (owner's rule, 4 Dec): once the roadmap is checked it is saved to `~\.vault-loop\builds\<system>.json` (`ref`, `session`, `roadmap`, `projectId` once made). Every Plane step first looks for what exists - items by external id (Build plan: source `vault-loop`, `<note>#<system>`; build items, decisions, Gate: source `vault-loop-build`, `<IDENT>/m<n>/i<n>`, `<IDENT>/d<n>`, `<IDENT>/gate`, so nothing reads them as linked to a ticket note), Modules by name, Module links by membership - and adds only what is missing. A failure part-way keeps what exists; the note goes to `open` with the step it stopped at, the error and "set this note to ready to continue"; alert `Plan stopped`. A ready note with a saved roadmap skips Claude and the cap and continues. The file is removed when the plan is complete, or when the identifier turns out taken by someone else (409).
- [ ] **Step 4: Run all suites, expect PASS.**
- [ ] **Step 5: Commit** `P5: a ready idea for a new system becomes a Plane roadmap`.

### Task 5: Approving the build (repo + auto-merge flag)

**Files:**
- Modify: `pc/builds.ps1`, `pc/worker.ps1` (`Invoke-Coding` dispatches by label first), `test/fake-docker.ps1` (`create-repo` step, `FAKE_REPO=new|exists-ours|exists-other`), `test/builds.tests.ps1`

**Interfaces:**
- Produces:
  - `Get-ItemLabels($proj, $item) -> [string[]]` (label names).
  - `Get-AutoMerge($proj, $buildPlanItem) -> [bool]` - any comment whose `created_by` ≠ `(Get-Me).id` and that is, or has a line that is, exactly `auto-merge` (any case). Re-read every time; never cached.
  - `Invoke-BuildStart($job, $f) -> hashtable` - for an Approved `build-plan` item: create-repo step (GitHub token only; `gh repo view` → exists? if the Build plan has a comment `vault-loop: created repo <repo>` it's ours → skip; exists and not ours → Needs you "repo exists and this build didn't create it: pick another name or delete it"; else `gh repo create "$REPO" --$VIS --add-readme`), comment `vault-loop: created repo <repo>`, registry row `Repo` → `` `<repo>` ``, Build plan → **In review**, alert `Build started: <name>`.
  - `Get-Build($proj) -> [pscustomobject]@{ Proj; Plan (item); Modules (ordered, each @{ Id; Name; Goal; Items (ordered) }); Decisions; Gate; AutoMerge; Repo }` or `$null` when the project has no `build-plan` item.

- [ ] **Step 1: Write failing tests**: `build: approve -> repo created once, Build plan In review, registry Repo set, alert`, `build: approve again -> repo step skipped (ours)`, `build: repo exists, not ours -> Needs you, nothing created`, `build: auto-merge off without the comment`, `build: auto-merge on with the owner's comment`, `build: bot's own comment saying auto-merge doesn't count`, `build: keys - create-repo GitHub only`.
- [ ] **Step 2: Run, expect FAIL.**
- [ ] **Step 3: Implement**; in `Invoke-Coding`, after `Find-PlaneItem`, branch: label `build-plan` → `Invoke-BuildStart`; label `decision` → `Invoke-Decision` (Task 6).
- [ ] **Step 4: Run all suites, expect PASS.**
- [ ] **Step 5: Commit** `P5: approving the Build plan creates the repo and reads auto-merge`.

### Task 6: Decision items

**Files:** Modify `pc/builds.ps1`, `test/builds.tests.ps1`

**Interfaces:**
- Produces: `Invoke-Decision($f) -> hashtable` (Approved `decision` item → Done, comment "vault-loop: answer recorded", no containers); `Get-DecisionAnswers($build) -> [object[]]` of `@{ Key; Question; Answer }` where Answer = the latest non-bot comment text of each decision the worker recorded. A decision the owner moves straight to **Done** was not needed: it unblocks its Module, and its comments reach no prompt. The item's text says: answer in a comment, then Approved; Done if not needed.

- [ ] **Step 1: Failing tests**: `decision: approved -> Done, no container`, `decision: answer is the owner's latest comment`, `decision: approved with no owner comment -> Needs you "answer in a comment first"`, `decision: moved straight to Done -> left out of the answers`.
- [ ] **Step 2: Run, expect FAIL.** - [ ] **Step 3: Implement.** - [ ] **Step 4: Run all suites, PASS.**
- [ ] **Step 5: Commit** `P5: decision items are answered by comment`.

### Task 7: Build items in the coding run (+ proposed items, auto-merge hand-off)

**Files:** Modify `pc/builds.ps1`, `pc/worker.ps1` (`Invoke-Coding` prompt/after-PR hooks, `Invoke-Merge`), `test/fake-docker.ps1` (code step may write `/job/proposed.json`; merge scenario `running` exits **8**), `test/builds.tests.ps1`

**Interfaces:**
- Produces: `Get-BuildPromptSection($build, $item) -> [string]` (Module goal, build summary, answered decisions, "do only this item; other needed work goes in /job/proposed.json as [{name, description}]").
- Produces: `Add-ProposedItems($proj, [object[]]$list) -> [string[]]` keys created (Proposed, **no Module**, max 10).
- Modifies `Invoke-Merge($job, [switch]$Auto)` (direct calls pass `@{ ref = $item.id }` as `$job`): merge script exits **8** for running checks (6 stays failed checks). Without `-Auto`, 8 → Needs you as today. With `-Auto`, 8 → item stays in Merge, `state.pendingMerges[<itemId>] = firstSeenUnix` (kept), result `@{ status='done'; detail='checks still running' }`; after **2 h** → Needs you "checks still running after 2 hours".
- After a build item's PR opens: if `Get-AutoMerge` → move it to **Merge** and call `Invoke-Merge -Auto` directly (no webhook round-trip).

- [ ] **Step 1: Failing tests**: `build item: prompt has module goal, summary, answered decisions`, `build item: proposed.json -> Proposed items without a module`, `auto-merge on: PR merged in the same run`, `auto-merge on: running checks -> stays Merge, pendingMerges set`, `auto-merge: pending > 2h -> Needs you`, `auto-merge on: failed checks -> Needs you`, Review Focus 3: `auto-merge comment deleted -> next PR waits In review`, `owner's own Merge with running checks -> Needs you (unchanged)`.
- [ ] **Step 2: Run, expect FAIL.** - [ ] **Step 3: Implement.** - [ ] **Step 4: Run all suites, PASS.**
- [ ] **Step 5: Commit** `P5: build items get their module's context; auto-merge merges when checks pass`.

### Task 8: The chain and build completion

**Files:** Modify `pc/builds.ps1`, `test/builds.tests.ps1`

**Interfaces:**
- Produces: `Get-BuildNext($build, [string[]]$stopped) -> $item or $null` - spec §3 eligibility: Build plan in Approved/In review; no Module item in Needs you (except decisions not blocking it, and the Gate); blocking decisions Done; previous Module item Done; item in Proposed/Approved; not in `$stopped`. The Gate item is never returned.
- Produces: `Complete-Builds() -> [hashtable[]]` alerts - for each build whose Module items are all Done (Gate included): Build plan → Done, comment, alert `Build finished: <name>`, inbox note `status: done` + Loop line.
- Produces: `Get-Builds() -> [object[]]` - `Get-Build` over every Plane project that has a `build-plan` item.

- [ ] **Step 1: Failing tests**: `chain: item 2 not eligible until item 1 Done`, `chain: blocking decision holds its module only`, `chain: any build item in Needs you stops the chain`, `chain: Gate is never started`, `chain: stopped id never returned`, `chain: no-module items ignored`, `complete: all Done incl. Gate -> Build plan Done, alert, note done`, `complete: Gate still Needs you -> not finished`.
- [ ] **Step 2-4:** run FAIL, implement, run all PASS.
- [ ] **Step 5: Commit** `P5: build chain eligibility and completion`.

### Task 9: The daily planner (`plan-day`)

**Files:**
- Create: `pc/planner.ps1`, `test/planner.tests.ps1`
- Modify: `pc/worker.ps1` (dot-source; run the planner when due; switch case `plan-day`), `test/fake-docker.ps1` (`plan-day` step, `FAKE_PLANDAY` fixture)

**Interfaces:**
- Produces:
  - `Get-PlannerSnapshot() -> hashtable` - `@{ today; capLeft; items = @(@{ id; key; project; name; state; priority; labels; ageDays; build; position; note = first 40 lines of the linked note }) }` over open items (not Done) in registry projects and build projects.
  - `Test-PlanDayDue([hashtable]$state, [datetime]$now) -> [bool]` - `$now.Hour -ge $cfg.planHour` (default 6) and `state.lastPlanDay -ne today`, and no usage-limit pause.
  - `Invoke-PlanDay() -> hashtable` - container `plan-day` (Claude only; `/job`, `/standards:ro`), reads `/job/plan.json` `{ order: [{id, start, reason}], summary }`; drops ids not in the snapshot (logged); writes `~\.vault-loop\plan.json`; sets `start_date`/`target_date` for ranked items at 3 a day from today; `state.lastPlanDay = today`; alert `Today's plan` with the summary. On failure: keep the old plan.json, alert once `Planner failed`.
- Worker: at the start of each run, if `Test-PlanDayDue` → `Invoke-PlanDay` (not counted in the cap); the `plan-day` job kind (from Run now) calls it regardless of the hour.

- [ ] **Step 1: Failing tests**: `planner: due after 06:00 once a day`, `planner: not due during a usage-limit pause`, `planner: dates set 3 a day in order`, `planner: plan.json saved`, `planner: alert Today's plan`, `planner: keys - Claude only`, Review Focus 5: `planner: unknown id ignored, others applied`, `planner: failure keeps yesterday's plan, one alert`.
- [ ] **Step 2-4:** run FAIL, implement, run all PASS.
- [ ] **Step 5: Commit** `planner: a daily Claude run ranks open work and dates it in Plane`.

### Task 10: n8n - Plan now, `plan-day` kind, `jobs/peek`

**Files:** Modify `n8n/src/workflow.js`, regenerate `n8n/workflows/vault-loop.json` (`bash n8n/build.sh` from Git Bash), `test/scripts/n8n-workflow.test.sh`, `test/fake-n8n.py` (`jobs/peek`), `pc/worker.ps1` (blocked kinds include `plan-day`)

**Interfaces:**
- Run now form gets a choice **Plan now** → queues `plan-day` (ref `run-now`).
- `POST /webhook/vault-loop/jobs/peek` (`X-Worker-Token`) → `{ "queued": n, "running": n }` for a `kinds` filter in the body; changes nothing.

- [ ] **Step 1: Failing tests** (`n8n-workflow.test.sh`): `Run now: Plan now queues plan-day`, `jobs/peek counts queued and running plane-item jobs`, `jobs/peek needs the worker token`.
- [ ] **Step 2: Run `bash test/run-n8n.sh`, expect FAIL.** - [ ] **Step 3: Implement, rebuild.** - [ ] **Step 4: Run it and all PowerShell suites, PASS.**
- [ ] **Step 5: Commit** `n8n: Plan now, plan-day jobs and jobs/peek`.

### Task 11: The dispatcher

**Files:** Modify `pc/planner.ps1`, `pc/worker.ps1` (call after the job loop), `test/planner.tests.ps1`

**Interfaces:**
- Consumes: `plan.json`, `Get-Builds`, `Get-BuildNext`, `Complete-Builds`, `state.stopped`, `state.pendingMerges`, `Get-CodingBlock`, `Invoke-Merge -Auto`.
- Produces: `Get-DispatchCandidates($plan, $builds, $state) -> [object[]]` - planner-ordered startable items + each build's next item inserted by its Build plan's priority (urgent > high > medium > low > none) before lower-priority planner items.
- Produces: `Invoke-Dispatch() -> [hashtable[]]` alerts. Each worker run, after the job loop: (1) retry `pendingMerges` with `Invoke-Merge -Auto`; (2) `Complete-Builds`; (3) refresh `state.stopped` (add ids now in Needs you; remove ids the owner moved to Proposed/Approved/Done); (4) if no `Get-CodingBlock`, no coding job ran this run, and n8n has no queued/running `plane-item` (`jobs/next` is not used for this - the read-only `POST jobs/peek` from Task 10), take the first candidate that is startable per spec §5 (`start:true` or build-next; Proposed or eligible; not stopped; `autoStart` allows - config `autoStart` default `@('error','urgent','core','build')`); **re-read its state from Plane** and skip if it changed; move it to Approved, add label `planner`, comment `vault-loop: started by the planner: <reason>`. At most one per run.

- [ ] **Step 1: Failing tests**: `dispatch: starts the top startable item`, `dispatch: one per run`, `dispatch: nothing when capped`, `dispatch: nothing while a plane-item job is queued`, `dispatch: should/nice not started by default`, `dispatch: autoStart widened -> should started`, `dispatch: stopped id never started; cleared when owner moves it to Proposed`, `dispatch: build next item before medium items, after urgent`, `dispatch: Build plan raised to High -> before core`, `dispatch: owner-approved jobs unaffected`, Review Focus 1: `dispatch: item moved to Needs you just before -> skipped`, Review Focus 4: `dispatch: build with no Build plan / empty module -> skipped, others still dispatched`.
- [ ] **Step 2-4:** run FAIL, implement, run all PASS.
- [ ] **Step 5: Commit** `planner: the dispatcher starts the top startable item within the cap`.

### Task 12: Docs and vault notes

**Files:**
- Create: `docs/PHASE5.md` (how to start a build, approve, auto-merge, decisions, Needs you to stop, the planner and `autoStart`, standards, outcomes table, alerts, tested/not tested)
- Modify: `README.md` (layout lines for the new files), `CLAUDE.md` (invariants: planner may start only what `autoStart` allows and never an item in `state.stopped`; auto-merge only from a non-bot `auto-merge` comment on the Build plan; plan and planner steps hold no GitHub or Plane token; standards read-only), `docs/PHASE4.md` (link PHASE5, exit codes 6/8), `docs/ENDPOINTS.md` (`jobs/peek`; no new secrets)
- Vault (not in git): `AI Things\Vault-loop-plan\P5 New systems with their own roadmap.md` (built, tests), `Vault-loop-plan.md` phase line, `Open items.md` (planner placed), `AI Things\Vault-loop setup guide\07 …` and `08 Using the loop.md` (builds, planner, stop), `Traps and lessons.md` if anything was learned

- [ ] **Step 1: Write the docs.** - [ ] **Step 2: Run all suites one last time, PASS.**
- [ ] **Step 3: Commit** `docs: Phase 5 builds and the planner`.

### Task 13: Rollout (owner runs, then live test)

Not code. After the owner approves pushing:
1. `git push origin main`.
2. PC: `pwsh -File pc\setup-plane.ps1 ... -Apply` with the owner's own token (adds the four labels).
3. PC: re-run the worker install with `-Standards "<Requirements Checklist vault>"`.
4. CT 110: `git pull`, `setup-n8n.sh` (plan, `--yes`) with `SYNCTHING_FOLDER` set.
4a. Plane: make loop-bot a workspace Admin (once; it creates the build projects).
5. Live: the owner writes *Build News Bulletin* (`type: idea`, `systems: [news-bulletin]`, `plan: News Bulletin`) and sets it ready; check Plan ready, the project, the gate item; approve with or without `auto-merge`; watch the first item; move one item to Needs you to check the stop.
