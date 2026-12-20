# Updates

What patches what, and who does it. Nothing newer than two weeks is adopted
(CLAUDE.md).

| Piece | How | When |
|---|---|---|
| Debian in CT 110 `vault-loop` | `unattended-upgrades`, Debian security origin only, no automatic reboot; `install/loop.sh` sets it up and re-running it repairs it | Daily, automatic. Reboot the CT yourself after a kernel or libc update |
| Debian in CT 107 (Syncthing) and CT 108 (Plane) | Not installed by this repo. Run `apt-get install unattended-upgrades` in each, or `dpkg-reconfigure -plow unattended-upgrades` | Once, by hand |
| n8n | Bump `N8N_VERSION_PIN` in `install/loop.sh`, then `proxmox/update-lxc.sh --snapshot` | Monthly check |
| Plane | Community script's update (`docs/PLANE.md`) | Monthly check |
| `agent/Dockerfile` base image | Dependabot (`.github/dependabot.yml`) opens a monthly PR, with a 14-day cooldown | Review and merge |
| `agent/Dockerfile` ARGs (Claude Code, gh, PowerShell) | By hand: bump the ARG, rebuild | Monthly |

Check that CT 110 is patching: `systemctl list-timers apt-daily-upgrade.timer`
and `/var/log/unattended-upgrades/unattended-upgrades.log`.
