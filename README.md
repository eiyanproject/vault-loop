# vault-loop

**Phone note → ticket → Claude Code → pull request → lesson back in my notes.**

An automation loop for my homelab: I jot an idea or bug in Obsidian on my
phone, it becomes a ticket in Plane, Claude Code works on it on my PC inside a
container, opens a PR, and the result is written back into my notes. Built
with Claude Code.

## How it works

```
 Obsidian (phone/PC) ──Syncthing──▶ always-on sync copy
                                         │ note marked "ready"
                                         ▼
                n8n (queue, triggers, "Run now" page)
                                         │
                                         ▼
           Plane (one project per system, tickets, roadmaps)
                                         │ ticket moved to "Approved"
                                         ▼
      PC worker (PowerShell) ─▶ Claude Code in a Docker container ─▶ GitHub PR
                                         │ ticket moved to "Merge"
                                         ▼
                          merged; lesson written back to the vault
```

- **Triage:** ready notes become Plane work items for the right system.
- **Coding:** approved items are coded one PR at a time in a throwaway
  container with Claude Code, git and the GitHub CLI.
- **Builds:** an idea for a *new* system becomes a Plane roadmap, a repo and
  a chain of work items.
- **Daily planner:** ranks all open work, dates it on Plane's timeline and
  starts the top items, within a daily cap.
- **Human in the loop:** nothing merges without me moving the ticket.
- Nothing is exposed to the internet; the phone reaches it over Tailscale.

**Stack:** PowerShell · n8n (JavaScript) · Bash · Docker · Plane · Obsidian ·
Syncthing · Claude Code · Proxmox LXC

## Repository layout

| Folder | What's in it |
|---|---|
| [`pc/`](pc/) | The PC worker: triage, coding, builds, planner |
| [`agent/`](agent/) | Docker image Claude Code runs in |
| [`n8n/`](n8n/) | The n8n workflow source and its setup |
| [`proxmox/`](proxmox/) | Host scripts: create/update the container, nightly vault backup |
| [`install/`](install/) | Installer run inside the container |
| [`vault/`](vault/) | Note templates and an example system registry |
| [`test/`](test/) | Pester tests, fake Plane/n8n servers, script tests |
| [`docs/`](docs/) | Phase-by-phase runbooks and the full write-up |

Full technical details: [docs/DETAILS.md](docs/DETAILS.md).
