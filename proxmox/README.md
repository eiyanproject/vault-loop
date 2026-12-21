# proxmox/

Scripts run on a Proxmox host.

| Script | Purpose |
|---|---|
| `create-lxc.sh` | Create the `vault-loop` container that runs n8n |
| `update-lxc.sh` | Re-run the n8n installer inside it |
| `setup-vault-backup.sh` | Nightly git backup of the synced note vault |
