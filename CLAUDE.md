# vault-loop

Infrastructure for the vault → Plane → Claude Code → PR loop. README.md has the
shape; docs/PHASE0.md is the runbook for the current phase.

Invariants:

- Host scripts follow the homelab convention: they print a plan and change
  nothing until `--yes` (or a typed "y" at a terminal). Installers under
  `install/` run inside the container, are idempotent, and are the update path.
- Installers never overwrite secrets already in `.env`. The only key they
  rewrite on a re-run is the version pin.
- Every third-party download is pinned to an exact version at least two weeks
  old.
- Plane is **not** installed or updated by this repo: it runs in its own CT from
  the Proxmox VE community script (native install under `/opt/plane`, no
  Docker). `docs/PLANE.md` is the only Plane material here; never add a Plane
  installer back.
- Nothing in this repo opens a port to the internet. Remote access is LAN,
  Tailscale, and public hostnames that go Access → tunnel → OCI Caddy →
  Tailscale, with Access over the whole hostname and no bypass path: every
  machine-to-machine call stays on the LAN (`docs/N8N.md`).
- The vault backup keeps its git directory outside the vault, so Syncthing never
  sees `.git`.
- Never print, log or commit a secret. Generated keys stay in the container.
- New .sh files: `git update-index --chmod=+x` (authored on Windows).
- Every address, API key, token and webhook is listed in `docs/ENDPOINTS.md`:
  what it is for and where its value lives, never the value. Update it in the
  same change that adds, moves or removes one.

- The n8n workflow is generated: edit `n8n/src/workflow.js`, run
  `bash n8n/build.sh`, commit both. Never hand-edit `n8n/workflows/*.json`.
  Values that differ per install (credential IDs, Syncthing address and folder)
  are `__PLACEHOLDERS__` filled in by `n8n/setup-n8n.sh`.

Tests (Docker only): `bash test/run-scripts.sh` and `bash test/run-n8n.sh` (also
unit-tests the workflow's Syncthing filter, `test/scripts/syncthing-filter.test.js`).
PC helpers: `pwsh -File test/pc.tests.ps1`, `test/worker.tests.ps1`,
`test/coding.tests.ps1`, `test/builds.tests.ps1` and `test/planner.tests.ps1` (they need `python` on PATH and run against
`test/fake-plane.py`, `test/fake-n8n.py` and `test/fake-docker.ps1`, never a
real Plane, queue, container, Claude or scheduled task).
`test/agent-image.tests.ps1` is the one that runs the real agent image: it checks
step exit codes survive the shell. Steps run as `bash -c`, never `bash -lc` (a login
shell's `~/.bash_logout` turns `exit N` under `set -e` into 1).

- Coding runs (`docs/PHASE4.md`): the step that holds the Claude token must
  never get a GitHub token, and the steps that hold the GitHub token never run
  Claude. Secrets go into containers as `-e NAME` valued from the environment,
  never on a command line.
- The loop merges only a PR linked on a Plane item that the owner moved to
  **Merge**, or an item of a build whose approved Build plan carries a non-bot
  comment that is exactly `auto-merge` (the worker moves it to Merge itself and
  re-checks the comment before merging), and only in one of that system's registry repos.
  The owner's move to Merge of an item with no PR pushes the PC checkout's
  unpushed commits on the default branch instead: fast-forward only, never forced
  (`docs/PHASE4.md`). A PR that conflicts with its base is updated by merging the
  base into its `loop/` branch (fetch and push with the GitHub token only; Claude
  resolves conflicted files in its own step with the Claude token only) and
  pushed, never forced; the loop never pushes to a branch that isn't its own.
  The Release gate (label `release-gate`) is never coded. The worker re-reads the item's state from Plane's API
  before merging, so a forged webhook can't merge. Claude never merges.
- Phase 5 (`docs/PHASE5.md`): the planner and the dispatcher start only what
  `autoStart` allows and never an item in `state.stopped` or in Needs you; a
  start is a move to Approved, never coding itself. The plan and planner steps
  hold the Claude token and **no GitHub or Plane token**: they read a snapshot
  and write a JSON file, which the worker applies. The standards vault is
  mounted read-only.

## Observability

n8n exposes `/metrics` on 5678 (`N8N_METRICS=true`). Register it on both mon
LXCs with homelab-monitoring's `scripts/register-service.sh`. Plane has no
Prometheus endpoint; its CT is covered by the PVE guest metrics.
