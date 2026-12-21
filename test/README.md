# test/

| Path | What it tests |
|---|---|
| `*.tests.ps1` | Pester tests for the PC worker: triage, coding, builds, planner, the agent image |
| `fake-plane.py`, `fake-n8n.py`, `fake-docker.ps1` | Stand-ins so the worker can be tested without real Plane, n8n or Docker |
| `scripts/` | Shell tests for the host scripts, ShellCheck, and the n8n workflow |
| `run-scripts.sh` | Runs the shell tests in Debian containers |
| `run-n8n.sh` | Runs the workflow against a throwaway n8n |

```
bash test/run-scripts.sh
pwsh -File test/worker.tests.ps1
```
