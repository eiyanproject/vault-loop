# Phase 3: the PC worker and triage

The PC worker takes jobs from n8n's queue (`docs/PHASE2.md`) and handles them.
At the end of this phase, a note you mark `status: ready` in the inbox vault
becomes Plane work items in the right projects, and the note says so.

**No AI runs in this phase.** Triage is deterministic: the system comes from
the note's `systems:`, and the registry table gives its Plane project. Claude
Code first runs in Phase 4, for coding on an Approved item.

## What the worker does

`pc/worker.ps1`. Task Scheduler starts it every 2 minutes; each run takes jobs
until the queue is empty (at most 20 jobs or about 100 s), then exits. Nothing
stays running between runs, and only one run happens at a time.

| Job | What happens |
|---|---|
| `triage <note>` | Unless the note's frontmatter says `status: ready`, nothing (reported "not ready"). A ready note becomes **one Plane work item per system** in `systems:`, in state **Proposed**, made by the bot account. The note gets `status: queued`, `plane: [ALP-1, ...]` and a line under `## Loop` linking the items |
| `triage`, no system | `systems:` empty, or a name missing from the registry: nothing is created. The note's `## Loop` says "needs you: ..." and its status goes back to `open` |
| `triage`, new system | A `type: idea` note for a system the registry doesn't have: a plan run (`docs/PHASE5.md`) turns it into a Plane project with a roadmap |
| `triage`, ticket list | A note with a `## Tickets` section: each **ticked** line becomes its own item instead (below) |
| `scan` | Triage every `ready` note in the ticket folders, and every queued list note with a ticked line that has no item yet |
| `plane-item` | An item moved to Approved. Coding is Phase 4: reported **failed** for now. Retry it from Run now once Phase 4 exists |

Only notes in `Errors/`, `Improvements/`, `Housekeeping/` and `Wishlist/` are
handled, and never a folder's own index note (`Improvements/Improvements.md`).

**Plane item fields:** name = the note's `# ` heading; description = the note's
body, plus its path; priority from `priority:` (urgent → Urgent, core → High,
should → Medium, nice → Low); label from `type:` (error → `incident`,
improvement and housekeeping → `change`, idea → `project`).

**Safe to retry.** Each item carries `external_source: vault-loop` and
`external_id: <note path>#<system>`. If a run stopped after creating an item but
before writing the note back, the next run gets Plane's 409 with the existing
item and uses it: no duplicates.

**What it writes in a note:** only `status:`, `plane:` and one line under
`## Loop` (the section is added at the end if missing). Everything else, line
endings included, is left as it was.

## Ticket lists: one ticket per ticked line

A note with a `## Tickets` heading is a list of tickets, not one ticket:

```markdown
## Tickets

- [x] Rotate the old key
- [ ] Add a health check
```

- Set the note `ready` once. Each **ticked** line (`- [x]`) becomes its own
  Proposed item, one per system in `systems:`, named after the line. Its
  description is the line plus the note's text (without the other lines). The
  line then gets the link: `- [x] Rotate the old key → [ALP-7](...)`, and the
  keys are added to `plane:`. The note itself never becomes an item.
- The note goes to `queued`. From then on (and while it is `in-progress` or
  `in-review`), **ticking another line is enough**: the sync event makes its
  ticket within a minute or two, and the 15-minute scan catches one it missed.
  No need to set `ready` again.
- Unticked lines wait. Unticking a line that already has a ticket does nothing:
  the ticket stays in Plane. A note set `ready` with nothing ticked goes to
  `queued` with a Loop line saying to tick lines.
- A line's item has `external_id: <note path>#<system>#t<hash of the line>`, so a
  retry finds it (no duplicates). Its coding run adds Loop lines and `pr:` to the
  note but leaves the note's `status:` alone: the status belongs to the list.
- Checkboxes **without** a `## Tickets` heading are steps of one ticket, as before.

Nothing starts by itself: approve each ticket in Plane (with `autoStart` empty in
`config.json`, the planner only ranks and dates them; `docs/PHASE5.md`).

## 1. Let the bot create items in every project

Plane only lets project members create work items. With **your** personal API
token (as in Phase 1):

```powershell
$env:PLANE_API_TOKEN = Read-Host -MaskInput 'Plane API token'
pwsh -File pc\setup-plane.ps1 -Registry '<inbox vault>\Systems.md' -BaseUrl http://<plane-ip> -Workspace <slug> -Member <bot email>          # plan
pwsh -File pc\setup-plane.ps1 -Registry '<inbox vault>\Systems.md' -BaseUrl http://<plane-ip> -Workspace <slug> -Member <bot email> -Apply
Remove-Item Env:\PLANE_API_TOKEN
```

## 2. Install the worker

You need two secrets; the install asks for each at a hidden prompt and stores
it in `~\.vault-loop\` (outside every vault and synced folder):

- the **worker token**: on the n8n host, the file `setup-n8n.sh` wrote
  (`/root/worker-token`)
- the **bot's Plane API token** (Phase 1)

```powershell
pwsh -File pc\worker.ps1 -Install -N8nUrl http://<n8n-ip>:5678 -PlaneUrl http://<plane-ip> -PlaneWebUrl https://<plane-host> -Workspace <slug> -Vault '<inbox vault>'          # plan
pwsh -File pc\worker.ps1 -Install -N8nUrl http://<n8n-ip>:5678 -PlaneUrl http://<plane-ip> -PlaneWebUrl https://<plane-host> -Workspace <slug> -Vault '<inbox vault>' -Apply   # do it
pwsh -File pc\worker.ps1          # one run now, by hand
```

`-PlaneWebUrl` is only for the links written into notes. The worker itself uses
the LAN addresses: Cloudflare Access would stop a script on the public ones.

The scheduled task, **vault-loop worker**, runs `pwsh` through
`conhost --headless`, so no window flashes up.

## Check

- The first manual run reports every job queued so far. Old test rows (a
  `plane-item`, a `triage` for a note that isn't `ready`) end as `failed` or
  "not ready": that is expected.
- Set one real note to `status: ready` and wait up to two minutes after it
  syncs: Plane has the item(s) in **Proposed**, and the note says `queued` with
  links. Move an item to Approved and its `plane-item` job is reported failed
  ("Phase 4") until Phase 4 exists.

## What it keeps on the PC, and removing it

`~\.vault-loop\`: `config.json`, `worker-token`, `plane-token`, `worker.lock`,
`logs\` (one small file per day, deleted after 14 days). Plus the one scheduled
task. Nothing else.

```powershell
pwsh -File pc\worker.ps1 -Uninstall          # plan
pwsh -File pc\worker.ps1 -Uninstall -Apply   # removes the task and ~\.vault-loop
```

Your vault notes and Plane items stay.

## Tested

`pwsh -File test\worker.tests.ps1` runs the worker against `test\fake-n8n.py`,
`test\fake-plane.py` and a throwaway vault: ready / not ready / no system /
unknown system / new system / several systems, CRLF notes and block lists, the
`## Loop` section, retries without duplicates, scan, a wrong token, install and
uninstall (on a test task name, never the real one). **Not covered:** the real
scheduled task and Plane's real API (checked against Plane 1.5.0's code only).
