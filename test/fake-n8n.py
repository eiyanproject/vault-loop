"""A tiny stand-in for the vault-loop workflow's worker API (docs/PHASE2.md),
for testing pc/worker.ps1. For tests only.

Usage: python -I test/fake-n8n.py <worker-token>
Prints the port it listens on (127.0.0.1) as its first line.

  POST /webhook/vault-loop/jobs/next    -> {"job": {...}} oldest queued (of "kinds", if given; not in "skip"), now running; or {"job": null}
  POST /webhook/vault-loop/jobs/peek    {"kinds": [...]} (optional) -> {"queued": n, "running": n}; changes nothing
  POST /webhook/vault-loop/jobs/report  {"id", "status": done|failed|queued, "detail"} -> {"ok": true}
Both need the X-Worker-Token header, like the real workflow (403 otherwise).

Test hooks, no token: POST /_enqueue {"kind", "ref"} -> the job; GET /_jobs -> all jobs.

Also a stand-in for VictoriaMetrics and ntfy: any POST under /vm<x>/ or /ntfy/ is
recorded (path, query, Authorization, body) and answered 204; GET /_captures.
"""
import json
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse

TOKEN = sys.argv[1]
JOBS = []
CAPTURES = []


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def send(self, code, body):
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return json.loads(self.rfile.read(n) or b"{}")

    def do_GET(self):
        if urlparse(self.path).path == "/_jobs":
            return self.send(200, JOBS)
        if urlparse(self.path).path == "/_captures":
            return self.send(200, CAPTURES)
        self.send(404, {"message": "not found"})

    def do_POST(self):
        u = urlparse(self.path)
        path = u.path
        if path.startswith("/vm") or path.startswith("/ntfy/"):
            n = int(self.headers.get("Content-Length") or 0)
            CAPTURES.append({"path": path, "query": u.query, "auth": self.headers.get("Authorization", ""),
                             "body": self.rfile.read(n).decode("utf-8")})
            self.send_response(204)
            self.end_headers()
            return
        if path == "/_enqueue":
            b = self.body()
            job = {"id": len(JOBS) + 1, "kind": b["kind"], "ref": b.get("ref", ""), "source": b.get("source", "test"),
                   "status": "queued", "attempts": 0, "detail": ""}
            JOBS.append(job)
            return self.send(200, job)
        if self.headers.get("X-Worker-Token") != TOKEN:
            return self.send(403, {"message": "Authorization data is wrong!"})
        if path == "/webhook/vault-loop/jobs/next":
            # Like the workflow: {"kinds": [...]} limits the pick to those kinds.
            # {"skip": [ids]} leaves those out.
            b = self.body()   # read once: a second read waits for bytes that never come
            kinds = b.get("kinds") or None
            skip = set(b.get("skip") or [])
            # Run now's jobs first, then the oldest.
            pool = sorted(JOBS, key=lambda j: (j["source"] != "run-now", j["id"]))
            job = next((j for j in pool if j["status"] == "queued" and j["id"] not in skip
                        and (not kinds or j["kind"] in kinds)), None)
            if job:
                job["status"] = "running"
                job["attempts"] += 1
            return self.send(200, {"job": job})
        if path == "/webhook/vault-loop/jobs/peek":
            kinds = self.body().get("kinds") or None
            mine = [j for j in JOBS if not kinds or j["kind"] in kinds]
            return self.send(200, {"queued": sum(j["status"] == "queued" for j in mine),
                                   "running": sum(j["status"] == "running" for j in mine)})
        if path == "/webhook/vault-loop/jobs/report":
            b = self.body()
            job = next((j for j in JOBS if j["id"] == b.get("id")), None)
            if not job or job["status"] != "running" or b.get("status") not in ("done", "failed", "queued"):
                return self.send(400, {"ok": False, "error": "unknown or not running job, or bad status"})
            job["status"] = b["status"]
            job["detail"] = b.get("detail", "")
            return self.send(200, {"ok": True})
        self.send(404, {"message": "not found"})


srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
print(srv.server_address[1], flush=True)
srv.serve_forever()
