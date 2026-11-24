#!/usr/bin/env python3
# Tests the forgejo-link relay against a fake Vikunja and Forgejo, on any machine
# with python3 (no Nix needed): the relay's Python is read out of forgejo-link.nix.
# Usage: python3 -I test-forgejo-link.py
import hashlib, hmac, json, os, re, subprocess, sys, tempfile, threading, time, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

V = {"projects": {}, "tasks": {}, "labels": {}, "comments": [], "teams": [], "next": 100}
ISSUES = {("tappaas", "app"): [
    {"number": 1, "title": "First", "body": "hello\n\nworld", "state": "open", "labels": [{"name": "bug", "color": "ff0000"}],
     "milestone": {"title": "2.5"}, "assignees": [{"login": "lars"}], "html_url": "http://fj/tappaas/app/issues/1"},
    {"number": 9, "title": "Old", "body": "", "state": "closed", "labels": [], "milestone": None, "assignees": [],
     "html_url": "http://fj/tappaas/app/issues/9"},
]}


def nid():
    V["next"] += 1
    return V["next"]


class Fake(BaseHTTPRequestHandler):
    def log_message(self, *a): pass

    def send(self, code, obj):
        b = json.dumps(obj).encode()
        self.send_response(code); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return json.loads(self.rfile.read(n) or b"{}")

    def route(self, method):
        p = self.path
        if p.startswith("/api/v1/orgs/tappaas/repos"):
            return self.send(200, [{"name": "app"}] if "page=1" in p else [])
        m = re.match(r"/api/v1/repos/(\w+)/(\w+)/issues\?", p)
        if m:
            want = "all" if "state=all" in p else "open"
            return self.send(200, [i for i in ISSUES.get((m[1], m[2]), []) if want == "all" or i["state"] == "open"] if "page=1" in p else [])
        m = re.match(r"/api/v1/repos/(\w+)/(\w+)/issues/(\d+)$", p)
        if m:
            for i in ISSUES.get((m[1], m[2]), []):
                if i["number"] == int(m[3]): return self.send(200, i)
            return self.send(404, {})
        assert self.headers["Authorization"] == "Bearer vk", self.headers["Authorization"]
        if p.startswith("/api/v1/projects?"): return self.send(200, [])
        if p == "/api/v1/projects" and method == "PUT":
            b = self.body(); i = nid(); V["projects"][i] = b; return self.send(201, {"id": i, **b})
        m = re.match(r"/api/v1/projects/(\d+)$", p)
        if m: return self.send(200, V["projects"][int(m[1])]) if int(m[1]) in V["projects"] else self.send(404, {})
        m = re.match(r"/api/v1/projects/(\d+)/teams$", p)
        if m: V["teams"].append((int(m[1]), self.body())); return self.send(201, {})
        m = re.match(r"/api/v1/projects/(\d+)/tasks$", p)
        if m:
            b = self.body(); i = nid(); t = {"id": i, "project_id": int(m[1]), "labels": [], "assignees": [], **b}
            V["tasks"][i] = t; return self.send(201, t)
        m = re.match(r"/api/v1/tasks/(\d+)$", p)
        if m:
            i = int(m[1])
            if i not in V["tasks"]: return self.send(404, {})
            if method == "POST":
                b = self.body(); t = V["tasks"][i]
                for k in ("title", "description", "done", "project_id", "assignees"): t[k] = b[k]
            return self.send(200, V["tasks"][i])
        m = re.match(r"/api/v1/tasks/(\d+)/labels$", p)
        if m:
            lid = self.body()["label_id"]; V["tasks"][int(m[1])]["labels"].append({"id": lid, "title": V["labels"][lid]})
            return self.send(201, {})
        m = re.match(r"/api/v1/tasks/(\d+)/labels/(\d+)$", p)
        if m:
            t = V["tasks"][int(m[1])]; t["labels"] = [l for l in t["labels"] if l["id"] != int(m[2])]; return self.send(200, {})
        m = re.match(r"/api/v1/tasks/(\d+)/comments$", p)
        if m:
            if int(m[1]) not in V["tasks"]: return self.send(404, {})
            V["comments"].append((int(m[1]), self.body()["comment"])); return self.send(201, {})
        if p.startswith("/api/v1/labels?s="):
            return self.send(200, [{"id": k, "title": v} for k, v in V["labels"].items()])
        if p == "/api/v1/labels":
            b = self.body(); i = nid(); V["labels"][i] = b["title"]; return self.send(201, {"id": i})
        if p.startswith("/api/v1/users?s="):
            return self.send(200, [{"id": 7, "username": "lars"}])
        self.send(599, {"unknown": method + " " + p})

    def do_GET(self): self.route("GET")
    def do_PUT(self): self.route("PUT")
    def do_POST(self): self.route("POST")
    def do_DELETE(self): self.route("DELETE")


srv = ThreadingHTTPServer(("127.0.0.1", 0), Fake)
threading.Thread(target=srv.serve_forever, daemon=True).start()
fake = "http://127.0.0.1:%d" % srv.server_port
state = tempfile.mkdtemp()
team = os.path.join(state, "team-id"); open(team, "w").write("1\n")
env = dict(os.environ, FORGEJO_URL=fake, FORGEJO_TOKEN="fj", FORGEJO_WEBHOOK_SECRET="s3cret", FORGEJO_ORGS="tappaas",
           VIKUNJA_URL=fake, VIKUNJA_TOKEN="vk", TEAM_ID_FILE=team, STATE_DIR=state, LISTEN="127.0.0.1:34571")
nix = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "forgejo-link.nix")).read()
code = nix.split("\n'' + ''\n", 1)[1].rsplit("'')", 1)[0]
script = os.path.join(state, "forgejo-link.py"); open(script, "w").write(code)
relay = subprocess.Popen([sys.executable, script], env=env)
fails = []


def check(name, cond):
    print(("ok   " if cond else "FAIL ") + name); cond or fails.append(name)


def post(event, payload, secret=b"s3cret"):
    raw = json.dumps(payload).encode()
    req = urllib.request.Request("http://127.0.0.1:34571/forgejo", data=raw, method="POST")
    req.add_header("X-Forgejo-Event", event)
    req.add_header("X-Forgejo-Signature", hmac.new(secret, raw, hashlib.sha256).hexdigest())
    try:
        with urllib.request.urlopen(req) as r: return r.status, json.loads(r.read())
    except urllib.error.HTTPError as e: return e.code, json.loads(e.read())


try:
    for _ in range(50):
        try:
            h = json.loads(urllib.request.urlopen("http://127.0.0.1:34571/health").read())
            if h["tasks"] >= 2: break
        except Exception: pass
        time.sleep(0.1)
    tasks = list(V["tasks"].values())
    check("import made a task for the open and the closed issue", len(tasks) == 2)
    check("the closed issue's task is done", any(x["title"] == "#9 Old" and x["done"] for x in tasks))
    t = [x for x in tasks if x["title"].startswith("#1 ")][0]
    check("title", t["title"] == "#1 First")
    check("description links the issue", 'href="http://fj/tappaas/app/issues/1"' in t["description"] and "<p>hello</p><p>world</p>" in t["description"])
    check("labels bug + milestone", sorted(l["title"] for l in t["labels"]) == ["bug", "milestone: 2.5"])
    check("assignee mapped", t["assignees"] == [{"id": 7}])
    check("org project shared with team 1", V["teams"] and V["teams"][0][1] == {"team_id": 1, "permission": 1})
    check("repo project under org project", any(p.get("parent_project_id") for p in V["projects"].values()))

    tid = t["id"]
    V["tasks"][tid]["description"] += "<p>Roadmap note: kept by Vikunja</p>"
    V["tasks"][tid]["labels"].append({"id": 999, "title": "vikunja-only"}); V["labels"][999] = "vikunja-only"
    issue = dict(ISSUES[("tappaas", "app")][0], state="closed", labels=[], milestone=None, title="First!")
    code, r = post("issues", {"action": "closed", "issue": issue, "repository": {"name": "app", "full_name": "tappaas/app", "owner": {"login": "tappaas"}}})
    t = V["tasks"][tid]
    check("issue event accepted", code == 200)
    check("closed -> done, renamed", t["done"] is True and t["title"] == "#1 First!")
    check("the Roadmap note survives a mirror update", V["tasks"][tid]["description"].endswith("<p>Roadmap note: kept by Vikunja</p>")
          and "#1" in V["tasks"][tid]["description"])
    check("mirrored labels removed, Vikunja-only kept", [l["title"] for l in t["labels"]] == ["vikunja-only"])

    code, r = post("issue_label", {"action": "label_updated", "issue": dict(issue, labels=[{"name": "wontfix", "color": "000000"}]), "repository": {"name": "app", "full_name": "tappaas/app", "owner": {"login": "tappaas"}}})
    check("issue_label event updates labels", sorted(l["title"] for l in V["tasks"][tid]["labels"]) == ["vikunja-only", "wontfix"])
    code, r = post("issues", {"action": "opened", "issue": dict(issue, number=2, state="open"), "repository": {"name": "app", "full_name": "tappaas/app", "owner": {"login": "other"}}})
    check("other organisation ignored", code == 200 and "ignored" in r["result"])

    before = len(V["tasks"])
    code, r = post("issues", {"action": "edited", "issue": dict(issue, title="First, renamed org"),
                              "repository": {"name": "app", "full_name": "TAPPaaS/app", "owner": {"login": "TAPPaaS"}}})
    check("organisation renamed in case: same task, no new one", code == 200 and len(V["tasks"]) == before
          and V["tasks"][tid]["title"] == "#1 First, renamed org")

    code, r = post("push", {"repository": {"full_name": "tappaas/app", "owner": {"login": "tappaas"}},
                            "commits": [{"id": "abcdef1234567", "url": "http://fj/c/abc", "message": "fix it, task %d\n\nmore" % tid}]})
    post("push", {"repository": {"full_name": "tappaas/app", "owner": {"login": "tappaas"}},
                  "commits": [{"id": "abcdef1234567", "url": "http://fj/c/abc", "message": "fix it, task %d" % tid}]})
    check("push reference comments once", len([c for c in V["comments"] if c[0] == tid]) == 1)

    V["tasks"][tid]["done"] = False
    code, r = post("pull_request", {"action": "closed", "repository": {"full_name": "tappaas/app", "owner": {"login": "tappaas"}},
                                    "pull_request": {"number": 5, "title": "x", "body": "Closes task %d" % tid, "merged": True, "html_url": "http://fj/pr/5"}})
    check("merged PR closes the task", V["tasks"][tid]["done"] is True)

    code, r = post("issues", {}, secret=b"wrong")
    check("bad signature refused", code == 401)
    code, r = post("forgejo-link-check", {})
    check("check event verifies the token", code == 200 and r.get("ok"))
    code, r = post("push", {"repository": {"full_name": "tappaas/app", "owner": {"login": "tappaas"}},
                            "commits": [{"id": "ffff", "url": "u", "message": "task 424242"}]})
    check("reference to an unknown task is harmless", code == 200)
    env2 = dict(env, FORGEJO_WEBHOOK_SECRET="", LISTEN="127.0.0.1:34572")
    idle = subprocess.Popen([sys.executable, script], env=env2, stderr=subprocess.DEVNULL)
    try:
        for _ in range(50):
            try:
                h = json.loads(urllib.request.urlopen("http://127.0.0.1:34572/health").read()); break
            except Exception: time.sleep(0.1)
        check("unlinked relay answers /health with linked=false", h.get("linked") is False)
        req = urllib.request.Request("http://127.0.0.1:34572/forgejo", data=b"{}", method="POST")
        try: urllib.request.urlopen(req); code = 200
        except urllib.error.HTTPError as e: code = e.code
        check("unlinked relay refuses events with 503", code == 503)
    finally:
        idle.terminate()
finally:
    relay.terminate()
print("FAILED: %s" % fails if fails else "ALL PASSED")
sys.exit(1 if fails else 0)
