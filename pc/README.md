# pc/

PowerShell scripts that run on my Windows PC, where Claude Code lives.

| Script | Purpose |
|---|---|
| `worker.ps1` | The worker: triages ready notes into Plane, codes Approved items into PRs, merges items moved to Merge |
| `builds.ps1` | Turns an idea for a new system into a Plane roadmap, repo and chain of work items |
| `planner.ps1` | Daily planner and dispatcher: ranks work and starts it within the daily cap |
| `standards.ps1` | Reads my requirements checklists so plans and code follow them |
| `loop-common.ps1` | Shared registry reader and Plane API client |
| `setup-plane.ps1` | Creates Plane projects, states and labels from the registry (plan first, `-Apply` to act) |
| `new-vault.ps1` | Creates the note vault's folder skeleton |
| `check-pc.ps1` | Read-only check that the PC has everything the worker needs |
