# n8n/

The loop's single n8n workflow: queue, webhooks from Plane, triggers and the
"Run now" page.

| Path | Purpose |
|---|---|
| `src/workflow.js` | Source of the workflow; edit this |
| `build.sh` | Generates `workflows/vault-loop.json` from the source |
| `workflows/vault-loop.json` | Generated; this is what gets imported |
| `setup-n8n.sh` | Creates the queue table and credentials, imports and activates the workflow |

Keeping the workflow as code means it is reviewed, versioned and tested like
everything else instead of living only in n8n's web editor.
