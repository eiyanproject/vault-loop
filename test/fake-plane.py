"""A tiny in-memory stand-in for the parts of Plane's REST API that
pc/setup-plane.ps1 uses. For tests only.

Usage: python -I test/fake-plane.py <token>
Prints the port it listens on (127.0.0.1) as its first line.

Mirrors Plane 1.5.0 where the script depends on it: the X-Api-Key header, the
paginated list shape, default states created with a project, "default": true
moving the default, and 409 on a duplicate identifier / state / label name.
GET /_dump returns the whole store and POST /_count the number of writes, so
tests can check that plan mode changed nothing.
"""
import json
import re
import sys
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

TOKEN = sys.argv[1]
# Optional: allow at most LIMIT API requests per WINDOW seconds, then answer 429
# with Retry-After - like Plane's API_KEY_RATE_LIMIT (60/minute by default).
LIMIT = int(sys.argv[2]) if len(sys.argv) > 2 else 0
WINDOW = int(sys.argv[3]) if len(sys.argv) > 3 else 1
HITS = []
RATE = {"limited": 0}
# Who the token belongs to, for the project-membership check on work items.
ACTOR = sys.argv[4] if len(sys.argv) > 4 else "u-bot"
STORE = {"projects": []}   # each project: {id, name, identifier, states, labels, members, issues}
# Workspace members: the owner (who made the token) and a bot account.
MEMBERS = [{"id": "u-owner", "email": "owner@example.test", "display_name": "owner"},
           {"id": "u-bot", "email": "bot@example.test", "display_name": "loop-bot"}]
WRITES = {"n": 0}
# POST /_deny_project_create {"on": true}: creating a project answers 403, like a
# bot account that may not create projects.
DENY = {"create": False}
# POST /_fail_module_issues {"on": true}: adding items to a module answers 500, so a
# plan fails part-way, after its project was made.
FAIL = {"module_issues": False, "modules": False}
# POST /_fail_get {"match": "<substring>", "times": n}: the next n GETs whose path contains
# the substring answer 500 (a Plane hiccup on one read).
FAIL_GET = {"match": None, "times": 0}
# Every API request (authenticated paths), for tests that bound a run's Plane load.
REQS = {"n": 0}
# Plane 1.5.0 Project.FORBIDDEN_IDENTIFIER_CHARS_PATTERN, checked on name and identifier
FORBIDDEN = r"^.*[&+,:;$^}{*=?@#|'<>.()%!-].*$"

DEFAULT_STATES = [
    ("Backlog", "backlog", True), ("Todo", "unstarted", False),
    ("In Progress", "started", False), ("Done", "completed", False),
    ("Cancelled", "cancelled", False),
]


def page(items):
    return {"results": items, "next_page_results": False, "next_cursor": "1000:1:0", "count": len(items)}


def public(obj):
    return {k: v for k, v in obj.items() if k not in ("states", "labels", "members", "issues", "modules", "cycles")}


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def send(self, code, body=None, headers=None):
        data = b"" if body is None else json.dumps(body).encode()
        self.send_response(code)
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return json.loads(self.rfile.read(n) or b"{}")

    def route(self, method):
        path = urlparse(self.path).path
        if path == "/_dump":
            return self.send(200, STORE)
        if path == "/_comment" and method == "POST":
            # test only: add a comment authored by another user
            b = self.body()
            proj = next((p for p in STORE["projects"] if p["id"] == b.get("project")), None)
            item = next((i for i in proj["issues"] if i["id"] == b.get("issue")), None) if proj else None
            if item is None:
                return self.send(404, {"detail": "not found"})
            entry = {"id": str(uuid.uuid4()), "comment_html": b.get("comment_html", ""),
                     "created_by": b.get("created_by", ACTOR)}
            item.setdefault("comments", []).append(entry)
            return self.send(201, entry)
        if path == "/_uncomment" and method == "POST":
            # test only: delete an issue's comments by one author
            b = self.body()
            proj = next((p for p in STORE["projects"] if p["id"] == b.get("project")), None)
            item = next((i for i in proj["issues"] if i["id"] == b.get("issue")), None) if proj else None
            if item is None:
                return self.send(404, {"detail": "not found"})
            item["comments"] = [c for c in item.get("comments", []) if c.get("created_by") != b.get("created_by")]
            return self.send(200, {"comments": len(item["comments"])})
        if path == "/_unlink_module" and method == "POST":
            # test only: take an item out of every module of its project
            b = self.body()
            proj = next((p for p in STORE["projects"] if p["id"] == b.get("project")), None)
            for m in (proj or {}).get("modules", []):
                m["issue_ids"] = [i for i in m["issue_ids"] if i != b.get("issue")]
            return self.send(200, {})
        if path == "/_deny_project_create" and method == "POST":
            DENY["create"] = bool(self.body().get("on"))
            return self.send(200, DENY)
        if path == "/_fail_modules" and method == "POST":
            FAIL["modules"] = bool(self.body().get("on"))
            return self.send(200, FAIL)
        if path == "/_fail_module_issues" and method == "POST":
            FAIL["module_issues"] = bool(self.body().get("on"))
            return self.send(200, FAIL)
        if path == "/_fail_get" and method == "POST":
            b = self.body()
            FAIL_GET["match"], FAIL_GET["times"] = b.get("match"), int(b.get("times", 1))
            return self.send(200, FAIL_GET)
        if path == "/_count":
            return self.send(200, {"writes": WRITES["n"], "limited": RATE["limited"], "requests": REQS["n"]})
        if self.headers.get("X-Api-Key") != TOKEN:
            return self.send(401, {"detail": "Authentication credentials were not provided."})
        REQS["n"] += 1
        if method == "GET" and FAIL_GET["times"] > 0 and FAIL_GET["match"] and FAIL_GET["match"] in self.path:
            FAIL_GET["times"] -= 1
            return self.send(500, {"error": "Internal Server Error"})
        if LIMIT:
            now = time.monotonic()
            HITS[:] = [t for t in HITS if t > now - WINDOW]
            if len(HITS) >= LIMIT:
                RATE["limited"] += 1
                return self.send(429, {"error_code": 5900, "error_message": "RATE_LIMIT_EXCEEDED"},
                                 {"Retry-After": str(WINDOW)})
            HITS.append(now)
        parts = [p for p in path.split("/") if p]
        # Route shapes follow Plane's public API docs for 1.5.0. apps/api/plane/api/urls/module.py
        # at v1.5.0 could not be fetched here, so they are NOT confirmed against the source:
        #   GET  /api/v1/users/me/
        #   GET/POST /api/v1/workspaces/{slug}/projects/{project_id}/modules/
        #   GET/POST /api/v1/workspaces/{slug}/projects/{project_id}/modules/{module_id}/module-issues/
        #            (POST body {"issues": [ids]})
        if path == "/api/v1/users/me/" and method == "GET":
            return self.send(200, next(m for m in MEMBERS if m["id"] == ACTOR))
        # api v1 workspaces <slug> members | projects [<id> (states|labels|project-members|issues) [<id>]]
        if parts[:3] == ["api", "v1", "workspaces"] and len(parts) == 5 and parts[4] == "members" and method == "GET":
            return self.send(200, MEMBERS)
        if parts[:3] != ["api", "v1", "workspaces"] or len(parts) < 5 or parts[4] != "projects":
            return self.send(404, {"detail": "not found"})
        rest = parts[5:]
        if method != "GET":
            WRITES["n"] += 1
        if not rest:
            if method == "GET":
                return self.send(200, page([public(p) for p in STORE["projects"]]))
            if method == "POST":
                if DENY["create"]:
                    return self.send(403, {"error": "You don't have the required permissions."})
                b = self.body()
                ident = b.get("identifier", "").upper()
                if re.match(FORBIDDEN, b.get("name", "")):
                    return self.send(400, {"non_field_errors": ["Project name cannot contain special characters."]})
                if re.match(FORBIDDEN, ident):
                    return self.send(400, {"non_field_errors": ["Project identifier cannot contain special characters."]})
                if any(p["identifier"] == ident for p in STORE["projects"]):
                    return self.send(409, {"identifier": "The project identifier is already taken"})
                p = {"id": str(uuid.uuid4()), "name": b["name"], "identifier": ident, "labels": [],
                     "module_view": bool(b.get("module_view", True)), "cycle_view": bool(b.get("cycle_view", True)), "cycles": [],
                     "members": ["u-owner"], "issues": [], "modules": [],
                     "states": [{"id": str(uuid.uuid4()), "name": n, "group": g, "default": d, "color": "#000000"}
                                for n, g, d in DEFAULT_STATES]}
                STORE["projects"].append(p)
                return self.send(201, public(p))
        proj = next((p for p in STORE["projects"] if p["id"] == rest[0]), None)
        if proj is not None and len(rest) == 1 and method == "PATCH":
            b = self.body()
            for k in ("module_view", "cycle_view", "name"):
                if k in b:
                    proj[k] = b[k]
            return self.send(200, public(proj))
        if proj is None or len(rest) < 2 or rest[1] not in ("states", "labels", "project-members", "issues", "modules", "cycles", "work-items"):
            return self.send(404, {"detail": "not found"})
        kind = rest[1]
        if kind == "project-members" and len(rest) == 2:
            if method == "GET":
                return self.send(200, [m for m in MEMBERS if m["id"] in proj["members"]])
            if method == "POST":
                b = self.body()
                if b.get("member") not in [m["id"] for m in MEMBERS]:
                    return self.send(400, {"member": ["Member not found in workspace"]})
                if b["member"] not in proj["members"]:
                    proj["members"].append(b["member"])
                return self.send(201, {"id": str(uuid.uuid4()), "member": b["member"], "role": b.get("role")})
        if kind == "cycles":
            cycles = proj.setdefault("cycles", [])
            if len(rest) == 2 and method == "GET":
                return self.send(200, page([{k: v for k, v in c.items() if k != "issue_ids"} for c in cycles]))
            if len(rest) == 2 and method == "POST":
                b = self.body()
                if not proj.get("cycle_view", True):
                    return self.send(400, {"error": "Cycles are not enabled for this project"})
                if not b.get("name") or not b.get("start_date") or not b.get("end_date") or b["start_date"] > b["end_date"]:
                    return self.send(400, {"error": "name, start_date and end_date (start <= end) are required"})
                if any(not (b["end_date"] < c["start_date"] or b["start_date"] > c["end_date"]) for c in cycles):
                    return self.send(409, {"error": "You already have a cycle on the given dates"})
                c = {"id": str(uuid.uuid4()), "project": proj["id"], "issue_ids": [], **b}
                cycles.append(c)
                return self.send(201, {k: v for k, v in c.items() if k != "issue_ids"})
            c = next((x for x in cycles if len(rest) > 2 and x["id"] == rest[2]), None)
            if c is None or len(rest) != 4 or rest[3] != "cycle-issues":
                return self.send(404, {"detail": "not found"})
            if method == "GET":
                return self.send(200, page([i for i in proj["issues"] if i["id"] in c["issue_ids"]]))
            if method == "POST":
                ids = self.body().get("issues", [])
                for x in cycles:   # an item is in one cycle: adding moves it
                    x["issue_ids"] = [i for i in x["issue_ids"] if i not in ids]
                c["issue_ids"] += ids
                return self.send(201, {"issues": ids})
        if kind == "work-items":
            item = next((i for i in proj["issues"] if len(rest) > 2 and i["id"] == rest[2]), None)
            if item is None or len(rest) != 4 or rest[3] != "relations":
                return self.send(404, {"detail": "not found"})
            rel = item.setdefault("relations", {k: [] for k in ("blocking", "blocked_by", "duplicate", "relates_to")})
            if method == "GET":
                return self.send(200, rel)
            if method == "POST":
                b = self.body()
                kind_ = b.get("relation_type")
                if kind_ not in rel or not b.get("issues"):
                    return self.send(400, {"error": "relation_type and issues are required"})
                for i in b["issues"]:
                    if i not in rel[kind_]:
                        rel[kind_].append(i)
                return self.send(201, rel)
        if kind == "modules":
            def pub(m):
                return {k: v for k, v in m.items() if k != "issue_ids"}
            if len(rest) == 2 and method == "GET":
                return self.send(200, page([pub(m) for m in proj["modules"]]))
            if len(rest) == 2 and method == "POST":
                b = self.body()
                if FAIL["modules"]:
                    return self.send(500, {"error": "Internal Server Error"})
                if not proj.get("module_view", True):
                    return self.send(400, {"non_field_errors": ["Modules are not enabled for this project"]})
                if not b.get("name"):
                    return self.send(400, {"name": ["This field is required."]})
                mod = {"id": str(uuid.uuid4()), "project": proj["id"], "issue_ids": [], **b}
                proj["modules"].append(mod)
                return self.send(201, pub(mod))
            mod = next((m for m in proj["modules"] if len(rest) > 2 and m["id"] == rest[2]), None)
            if mod is not None and len(rest) == 3 and method == "PATCH":
                b = self.body()
                if b.get("status") and b["status"] not in ("backlog", "planned", "in-progress", "paused", "completed", "cancelled"):
                    return self.send(400, {"status": ["not a valid choice"]})
                mod.update(b)
                return self.send(200, pub(mod))
            if mod is None or len(rest) != 4 or rest[3] != "module-issues":
                return self.send(404, {"detail": "not found"})
            if method == "GET":
                return self.send(200, page([i for i in proj["issues"] if i["id"] in mod["issue_ids"]]))
            if method == "POST":
                if FAIL["module_issues"]:
                    return self.send(500, {"error": "Internal Server Error"})
                ids = self.body().get("issues", [])
                known = [x["id"] for x in proj["issues"]]
                if any(i not in known for i in ids):
                    return self.send(400, {"issues": ["Work item not found"]})
                for i in ids:
                    if i not in mod["issue_ids"]:
                        mod["issue_ids"].append(i)
                return self.send(201, {"issues": ids})
            return self.send(405, {"detail": "method not allowed"})
        if kind == "issues" and len(rest) >= 3:
            item = next((i for i in proj["issues"] if i["id"] == rest[2]), None)
            if item is None:
                return self.send(404, {"error": "Work item not found"})
            if len(rest) == 3:
                if method == "GET":
                    return self.send(200, item)
                if method == "PATCH":
                    b = self.body()
                    if b.get("state") and b["state"] not in [st["id"] for st in proj["states"]]:
                        return self.send(400, {"state": ["State is not valid"]})
                    item.update(b)
                    return self.send(200, item)
            if len(rest) == 4 and rest[3] in ("links", "comments") and method == "GET":
                return self.send(200, page(item.get(rest[3], [])))
            if len(rest) == 4 and rest[3] in ("links", "comments") and method == "POST":
                b = self.body()
                entry = {"id": str(uuid.uuid4()), **b}
                if rest[3] == "comments":
                    entry["created_by"] = ACTOR
                item.setdefault(rest[3], []).append(entry)
                return self.send(201, entry)
            return self.send(405, {"detail": "method not allowed"})
        if kind == "issues" and len(rest) == 2:
            q = parse_qs(urlparse(self.path).query)
            if method == "GET":
                ext, src = q.get("external_id", [None])[0], q.get("external_source", [None])[0]
                if ext and src:
                    hit = next((i for i in proj["issues"] if i.get("external_id") == ext and i.get("external_source") == src), None)
                    return self.send(200, hit) if hit else self.send(404, {"error": "Work item not found"})
                return self.send(200, page(proj["issues"]))
            if method == "POST":
                # Plane only lets project members create work items.
                if ACTOR not in proj["members"]:
                    return self.send(403, {"error": "You don't have the required permissions."})
                b = self.body()
                if not b.get("name"):
                    return self.send(400, {"name": ["This field is required."]})
                if b.get("state") and b["state"] not in [st["id"] for st in proj["states"]]:
                    return self.send(400, {"state": ["State is not valid"]})
                if b.get("external_id") and b.get("external_source"):
                    dup = next((i for i in proj["issues"] if i.get("external_id") == b["external_id"]
                                and i.get("external_source") == b["external_source"]), None)
                    if dup:
                        return self.send(409, {"error": "Issue with the same external id and external source already exists",
                                               "id": dup["id"]})
                item = {"id": str(uuid.uuid4()), "sequence_id": len(proj["issues"]) + 1, "project": proj["id"], **b}
                proj["issues"].append(item)
                return self.send(201, item)
        items = proj[kind]
        if len(rest) == 2:
            if method == "GET":
                return self.send(200, page(items))
            if method == "POST":
                b = self.body()
                if any(i["name"].lower() == b["name"].lower() for i in items):
                    return self.send(409, {"error": f"{kind[:-1]} with the same name already exists"})
                item = {"id": str(uuid.uuid4()), **b}
                if kind == "states":
                    item.setdefault("default", False)
                    if item["default"]:
                        for i in items:
                            i["default"] = False
                items.append(item)
                return self.send(200, item)
        if len(rest) == 3 and method == "PATCH" and kind == "states":
            item = next((i for i in items if i["id"] == rest[2]), None)
            if item is None:
                return self.send(404, {"detail": "not found"})
            b = self.body()
            if b.get("default"):
                for i in items:
                    i["default"] = False
            item.update(b)
            return self.send(200, item)
        return self.send(405, {"detail": "method not allowed"})

    def do_GET(self):
        self.route("GET")

    def do_POST(self):
        self.route("POST")

    def do_PATCH(self):
        self.route("PATCH")


srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
print(srv.server_address[1], flush=True)
srv.serve_forever()
