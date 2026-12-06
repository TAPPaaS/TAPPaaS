#!/usr/bin/env python3
# Tests the vikunja-to-leantime sync against a fake Vikunja and a fake Leantime
# JSON-RPC API, on any machine with python3 (no Nix needed): the sync's Python
# is read out of vikunja-to-leantime.nix. The fake Leantime checks each
# method's parameter names the way Leantime's dispatcher does (named
# parameters, required ones missing -> -32602), with the names of v3.17.0.
# Usage: python3 -I test-vikunja-to-leantime.py
import copy, json, os, re, subprocess, sys, tempfile, threading
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

API_KEY = "lt_abc_def"
TOKEN = "tk_reader"

# -- Vikunja ------------------------------------------------------------------
LBL = {
    1: {"id": 1, "title": "bug", "description": "", "hex_color": "e11d48"},
    2: {"id": 2, "title": "group: G7.1 DevOps stack", "description": "<p>The devops intro. Ease H, Risk M.</p>", "hex_color": "1b75bb"},
    3: {"id": 3, "title": "wave: 7 Enhance the stacks", "description": "<p>Wave 7 intro.</p>", "hex_color": ""},
    4: {"id": 4, "title": "release: 2.4 — staging 2026-11-09, prod 2026-11-16", "description": "summary", "hex_color": ""},
    5: {"id": 5, "title": "roadmap: decision", "description": "", "hex_color": ""},
    6: {"id": 6, "title": "feature", "description": "", "hex_color": ""},
    7: {"id": 7, "title": "group: G2.1 Identity", "description": "<p>Identity intro.</p>", "hex_color": "00aa00"},
    8: {"id": 8, "title": "risk: H", "description": "", "hex_color": ""},
    9: {"id": 9, "title": "roadmap: parked", "description": "", "hex_color": ""},
}
# Kanban buckets of project 10 (title -> task ids); other projects have none.
KANBAN = {10: {"Backlog": [101, 103], "Next": [], "Doing": [], "Review": [], "Done": [102]}}
V = {
    "projects": [
        {"id": 10, "title": "TAPPaaS", "description": "tappaas/TAPPaaS", "is_archived": False, "owner": {"username": "forgejo-link"}},
        {"id": 11, "title": "Roadmap", "description": "", "is_archived": False, "owner": {"username": "lars"}},
        {"id": 12, "title": "Inbox", "description": "", "is_archived": False, "owner": {"username": "tasks-reader"}},
        {"id": 13, "title": "Old", "description": "", "is_archived": True, "owner": {"username": "lars"}},
        {"id": 14, "title": "Empty", "description": "", "is_archived": False, "owner": {"username": "lars"}},
    ],
    "tasks": {
        10: [
            {"id": 101, "title": "#1 First issue", "description": "<p>Text<br>more</p><p>Roadmap note: keep it.</p>", "done": False,
             "created": "2026-11-01T10:00:00Z", "due_date": "0001-01-01T00:00:00Z", "done_at": "0001-01-01T00:00:00Z",
             "labels": [LBL[1], LBL[2], LBL[3]], "assignees": [{"username": "lars"}, {"username": "erik"}, {"username": "ghost"}]},
            {"id": 102, "title": "#2 Done issue", "description": "", "done": True,
             "created": "2026-10-20T10:00:00Z", "due_date": "0001-01-01T00:00:00Z", "done_at": "2026-11-05T09:00:00Z",
             "labels": [LBL[2], LBL[3]], "assignees": []},
            {"id": 103, "title": "#3 Released", "description": "", "done": True,
             "created": "2026-09-01T10:00:00Z", "due_date": "0001-01-01T00:00:00Z", "done_at": "2026-11-09T09:00:00Z",
             "labels": [LBL[4]], "assignees": None},
        ],
        11: [
            {"id": 111, "title": "Decide the tracker", "description": "<p>Owner: Lars</p>", "done": False,
             "created": "2026-11-18T10:00:00Z", "due_date": "0001-01-01T00:00:00Z", "done_at": "0001-01-01T00:00:00Z",
             "labels": [LBL[5]], "assignees": []},
        ],
        12: [{"id": 121, "title": "reader inbox task", "description": "", "done": False, "created": "2026-11-18T10:00:00Z",
              "labels": [], "assignees": []}],
        13: [{"id": 131, "title": "archived", "description": "", "done": False, "created": "2026-11-18T10:00:00Z",
              "labels": [], "assignees": []}],
        14: [],
    },
}

# -- Leantime -------------------------------------------------------------------
# Status ids of Leantime's default labels: 3 New, 1 Blocked, 4 In progress, 2
# Waiting, 0 Done, -1 Archived.
STATUS = {"3": {"name": "status.new", "statusType": "NEW"}, "1": {"name": "status.blocked", "statusType": "INPROGRESS"},
          "4": {"name": "status.in_progress", "statusType": "INPROGRESS"}, "2": {"name": "status.waiting_for_approval", "statusType": "INPROGRESS"},
          "0": {"name": "status.done", "statusType": "DONE"}, "-1": {"name": "status.archived", "statusType": "DONE"}}
L = {"users": [{"id": 1, "username": "leantime-admin@tappaas.invalid"}, {"id": 5, "username": "lars@rossen.example"},
               {"id": 6, "username": "erik@example.org"}],
     "clients": {}, "projects": {}, "tickets": {}, "boards": {}, "goals": {}, "edges": set(), "next": 1000,
     "calls": [], "writes": 0, "paths": set()}

# name -> (required params, optional params, writes)
SIG = {
    "Users.Users.getAll": ([], ["activeOnly"], False),
    "Clients.Clients.get": (["id"], [], False),
    "Clients.Clients.create": (["values"], [], True),
    "Clients.Clients.patch": (["id", "params"], [], True),
    "Projects.Projects.getProject": (["id"], [], False),
    "Projects.Projects.addProject": (["values"], [], True),
    "Projects.Projects.patchProject": (["id", "values"], [], True),
    "Tickets.Tickets.getAll": ([], ["searchCriteria", "limit"], False),
    "Tickets.Tickets.getTicket": (["id"], [], False),
    "Tickets.Tickets.getStatusLabels": ([], ["projectId"], False),
    "Tickets.Tickets.addTicket": (["values"], [], True),
    "Tickets.Tickets.patchTicket": (["id", "values"], ["strict"], True),
    "Goalcanvas.Goalcanvas.getSingleCanvas": (["id"], [], False),
    "Goalcanvas.Goalcanvas.createGoalboard": (["values"], [], True),
    "Goalcanvas.Goalcanvas.updateGoalboard": (["values"], [], True),
    "Goalcanvas.Goalcanvas.getCanvasItemsById": (["id"], [], False),
    "Goalcanvas.Goalcanvas.createGoal": (["values"], [], True),
    "Goalcanvas.Goalcanvas.patchGoalItem": (["id", "params"], [], True),
    "Goalcanvas.Goalcanvas.addMilestoneToGoal": (["goalId", "milestoneId"], [], True),
    "Goalcanvas.Goalcanvas.removeMilestoneFromGoal": (["goalId", "milestoneId"], [], True),
}
PATCHABLE = {"headline", "description", "status", "type", "priority", "tags", "editorId", "projectId", "milestoneid",
             "dependingTicketId", "sprint", "storypoints", "planHours", "hourRemaining", "dateToFinish", "editFrom",
             "editTo", "acceptanceCriteria", "collaborators"}


def nid():
    L["next"] += 1
    return L["next"]


class RpcError(Exception):
    def __init__(self, code, msg):
        super().__init__(msg)
        self.code = code


def resolve_status(s):
    if s in (None, ""):
        return None
    if isinstance(s, int) or (isinstance(s, str) and re.match(r"^-?\d+$", s)):
        if str(int(s)) not in STATUS:
            raise RpcError(-32602, "unknown status")
        return int(s)
    want = s.lower().replace(" ", "").replace("_", "")
    for k, v in STATUS.items():
        if v["name"].split(".")[-1].replace("_", "").replace(" ", "").lower() == want:
            return int(k)
    for k, v in STATUS.items():
        if v["statusType"].lower() == want:
            return int(k)
    raise RpcError(-32602, "unknown status " + s)


def user_date(s, end):
    # Leantime parses dates in the user's format: en-US m/d/Y.
    d = datetime.strptime(s, "%m/%d/%Y")
    return d.strftime("%Y-%m-%d") + (" 23:59:59" if end else " 00:00:00")


def store_ticket(t, v):
    for k, val in v.items():
        if k == "status":
            st = resolve_status(val)
            if st is not None:
                t["status"] = st
        elif k == "editFrom":
            t["editFrom"] = user_date(val, False) if val else None
        elif k == "editTo":
            t["editTo"] = user_date(val, True) if val else None
        elif k == "description":
            # Leantime cleans HTML on the way in: the sync must not see this as drift.
            t["description"] = (val or "").replace("<br>", "<br />")
        elif k == "collaborators":
            t["collaborators"] = list(val or [])
        elif k in ("milestoneid", "editorId"):
            t[k] = str(val) if val not in ("", None, 0) else ""
        elif k in PATCHABLE or k == "type":
            t[k] = val


def rpc(method, p):
    if method not in SIG:
        raise RpcError(-32601, "Method not found " + method)
    req, opt, writes = SIG[method]
    for r in req:
        if r not in p:
            raise RpcError(-32602, "Required Parameter Missing: " + r)
    for k in p:
        if k not in req and k not in opt:
            raise RpcError(-32602, "unexpected parameter " + k)  # Leantime ignores them; the test is stricter
    if writes:
        L["writes"] += 1
    if method == "Users.Users.getAll":
        return copy.deepcopy(L["users"])
    if method == "Clients.Clients.get":
        return copy.deepcopy(L["clients"].get(int(p["id"]), False))
    if method == "Clients.Clients.create":
        i = nid(); L["clients"][i] = {"id": i, "name": p["values"]["name"]}; return i
    if method == "Clients.Clients.patch":
        L["clients"][int(p["id"])].update(p["params"]); return True
    if method == "Projects.Projects.getProject":
        return copy.deepcopy(L["projects"].get(int(p["id"]), False))
    if method == "Projects.Projects.addProject":
        v = p["values"]; i = nid()
        L["projects"][i] = {"id": i, "name": v["name"], "details": v.get("details", ""), "clientId": str(v["clientId"]),
                            "psettings": v.get("psettings", "restricted"), "type": "project"}
        return i
    if method == "Projects.Projects.patchProject":
        pr = L["projects"][int(p["id"])]
        for k, val in p["values"].items():
            pr[k] = str(val) if k == "clientId" else val
        return True
    if method == "Tickets.Tickets.getStatusLabels":
        return copy.deepcopy(STATUS)
    if method == "Tickets.Tickets.getAll":
        sc = p.get("searchCriteria") or {}
        assert sc.get("status") == "all", "the sync must ask for every status"
        out = []
        for t in L["tickets"].values():
            if str(t["projectId"]) == str(sc.get("currentProject")) and (t["status"] != -1 or sc.get("status") == "all"):
                r = {k: t.get(k) for k in ("id", "headline", "description", "projectId", "status", "tags", "editorId",
                                           "milestoneid", "editFrom", "editTo", "type")}
                out.append(r)
        return out
    if method == "Tickets.Tickets.getTicket":
        return copy.deepcopy(L["tickets"].get(int(p["id"]), False))
    if method == "Tickets.Tickets.addTicket":
        v = p["values"]
        if not v.get("headline"):
            return {"msg": "notifications.ticket_save_error_no_headline", "type": "error"}
        i = nid()
        t = {"id": i, "headline": "", "description": "", "projectId": v["projectId"], "status": 3, "tags": "",
             "editorId": "", "milestoneid": "", "editFrom": None, "editTo": None, "type": v.get("type", "task"),
             "collaborators": []}
        store_ticket(t, {k: val for k, val in v.items() if k != "projectId"})
        L["tickets"][i] = t
        return i
    if method == "Tickets.Tickets.patchTicket":
        t = L["tickets"].get(int(p["id"]))
        if not t:
            raise RpcError(-32004, "The task you tried to edit could not be found.")
        unknown = [k for k in p["values"] if k not in PATCHABLE]
        if len(unknown) == len(p["values"]):
            raise RpcError(-32602, "No fields to update")
        before = copy.deepcopy(t)
        store_ticket(t, {k: v for k, v in p["values"].items() if k in PATCHABLE})
        return t != before
    if method == "Goalcanvas.Goalcanvas.getSingleCanvas":
        b = L["boards"].get(int(p["id"]))
        return [copy.deepcopy(b)] if b else []
    if method == "Goalcanvas.Goalcanvas.createGoalboard":
        v = p["values"]; i = nid()
        L["boards"][i] = {"id": i, "title": v["title"], "projectId": v["projectId"]}
        return str(i)
    if method == "Goalcanvas.Goalcanvas.updateGoalboard":
        L["boards"][int(p["values"]["id"])]["title"] = p["values"]["title"]; return 1
    if method == "Goalcanvas.Goalcanvas.getCanvasItemsById":
        out = []
        for g in L["goals"].values():
            if g["canvasId"] == int(p["id"]):
                r = copy.deepcopy(g)
                r["milestones"] = [{"id": m} for (gg, m) in sorted(L["edges"]) if gg == g["id"]]
                out.append(r)
        return out
    if method == "Goalcanvas.Goalcanvas.createGoal":
        v = p["values"]
        assert v["box"] == "goal" and "author" in v, "createGoal needs box and author (the repository reads both)"
        i = nid()
        L["goals"][i] = {"id": i, "canvasId": int(v["canvasId"]), "title": v.get("title", ""),
                         "description": v.get("description", ""), "box": "goal"}
        return str(i)
    if method == "Goalcanvas.Goalcanvas.patchGoalItem":
        g = L["goals"][int(p["id"])]; before = dict(g); g.update(p["params"]); return g != before
    if method == "Goalcanvas.Goalcanvas.addMilestoneToGoal":
        # As Leantime: only a milestone of the goal's own project, else false.
        g = L["goals"][int(p["goalId"])]; m = L["tickets"].get(int(p["milestoneId"]))
        if not m or str(m["projectId"]) != str(L["boards"][g["canvasId"]]["projectId"]):
            return False
        L["edges"].add((int(p["goalId"]), int(p["milestoneId"]))); return True
    if method == "Goalcanvas.Goalcanvas.removeMilestoneFromGoal":
        L["edges"].discard((int(p["goalId"]), int(p["milestoneId"]))); return True
    raise RpcError(-32601, method)


class Fake(BaseHTTPRequestHandler):
    def log_message(self, *a): pass

    def send(self, code, obj):
        b = json.dumps(obj).encode()
        self.send_response(code); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)

    def do_GET(self):
        p = self.path
        if self.headers.get("Authorization") != "Bearer " + TOKEN:
            return self.send(401, {"message": "bad token"})
        page = int((re.search(r"page=(\d+)", p) or [0, "1"])[1])
        if p.startswith("/api/v1/labels"):
            return self.send(200, list(LBL.values()) if page == 1 else [])
        if re.match(r"/api/v1/projects\?", p):
            return self.send(200, V["projects"] if page == 1 else [])
        m = re.match(r"/api/v1/projects/(\d+)/views$", p)
        if m:
            views = [{"id": int(m[1]) * 10 + 1, "view_kind": "list"}, {"id": int(m[1]) * 10 + 3, "view_kind": "table"}]
            if int(m[1]) in KANBAN:
                views.append({"id": int(m[1]) * 10 + 4, "view_kind": "kanban"})
            return self.send(200, views)
        m = re.match(r"/api/v1/projects/(\d+)/views/(\d+)/tasks", p)
        if m and int(m[2]) == int(m[1]) * 10 + 4:
            byid = {t["id"]: t for t in V["tasks"][int(m[1])]}
            return self.send(200, [{"id": i, "title": b, "tasks": [copy.deepcopy(byid[x]) for x in ids if x in byid] if page == 1 else []}
                                   for i, (b, ids) in enumerate(KANBAN[int(m[1])].items())])
        if m:
            assert int(m[2]) == int(m[1]) * 10 + 3, "tasks must be read from the Table view"
            return self.send(200, copy.deepcopy(V["tasks"][int(m[1])]) if page == 1 else [])
        self.send(404, {"message": "no route " + p})

    def do_POST(self):
        L["paths"].add(self.path)
        if self.path != "/api/jsonrpc":
            return self.send(404, {})
        if self.headers.get("x-api-key") != API_KEY:
            return self.send(401, {"error": "unauthorized"})
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)))
        assert body.get("jsonrpc") == "2.0"
        m = body["method"]
        assert m.startswith("leantime.rpc."), m
        name = m[len("leantime.rpc."):]
        L["calls"].append(name)
        try:
            res = rpc(name, body.get("params") or {})
            return self.send(200, {"jsonrpc": "2.0", "result": res, "id": body.get("id")})
        except RpcError as e:
            return self.send(200, {"jsonrpc": "2.0", "error": {"code": e.code, "message": str(e)}, "id": body.get("id")})


srv = ThreadingHTTPServer(("127.0.0.1", 0), Fake)
threading.Thread(target=srv.serve_forever, daemon=True).start()
url = "http://127.0.0.1:{}".format(srv.server_address[1])

here = os.path.dirname(os.path.abspath(__file__))
nix = open(os.path.join(here, "vikunja-to-leantime.nix")).read()
assert "''" not in nix.split("\n'' + ''\n", 1)[1].rsplit("'')", 1)[0], "two single quotes inside the Nix string"
assert "${" not in nix.split("\n'' + ''\n", 1)[1], "dollar-brace inside the Nix string"
code = nix.split("\n'' + ''\n", 1)[1].rsplit("'')", 1)[0]
tmp = tempfile.mkdtemp()
script = os.path.join(tmp, "vikunja-to-leantime.py")
open(script, "w").write(code)
env = dict(os.environ, VIKUNJA_URL=url, VIKUNJA_TOKEN=TOKEN, LEANTIME_URL=url, LEANTIME_API_KEY=API_KEY,
           LEANTIME_API_USER_ID="7", STATE_DIR=os.path.join(tmp, "state"), SYNC_TODAY="2026-11-23")

PASSED = FAILED = 0


def check(cond, what):
    global PASSED, FAILED
    if cond:
        PASSED += 1; print("  ok   " + what)
    else:
        FAILED += 1; print("  FAIL " + what)


def run(what):
    L["writes"] = 0
    r = subprocess.run([sys.executable, script], env=env, capture_output=True, text=True, timeout=60)
    print("-- " + what + ": " + (r.stdout.strip().splitlines() or ["(no output)"])[-1])
    if r.returncode != 0:
        print(r.stdout + r.stderr)
    check(r.returncode == 0, what + ": the sync exits 0")
    return L["writes"]


def project(name):
    return next((p for p in L["projects"].values() if p["name"] == name), None)


def ticket(headline, kind="task"):
    return next((t for t in L["tickets"].values() if t["headline"] == headline and t["type"] == kind), None)


def done(t):
    return STATUS[str(t["status"])]["statusType"] == "DONE"


# 1. First import.
w = run("first import")
client = next(iter(L["clients"].values()), None)
check(client and client["name"] == "TAPPaaS" and len(L["clients"]) == 1, "one client TAPPaaS")
tp, rp = project("TAPPaaS"), project("TAPPaaS roadmap")
check(tp and rp and tp["clientId"] == str(client["id"]) and rp["clientId"] == str(client["id"]), "projects TAPPaaS and TAPPaaS roadmap under the client")
check(tp and tp["psettings"] == "all" and tp["details"] == "tappaas/TAPPaaS", "the project is open to every Leantime user, with its description")
check(not project("Inbox") and not project("Old") and not project("Empty"), "the reader's own, archived and empty projects are left out")
t1, t2, t3, t4 = ticket("#1 First issue"), ticket("#2 Done issue"), ticket("#3 Released"), ticket("Decide the tracker")
check(all([t1, t2, t3, t4]), "a ticket per task")
ms = ticket("G7.1 DevOps stack", "milestone")
check(ms and str(ms["projectId"]) == str(tp["id"]), "the group label is a milestone in the project")
check(ms and ms["description"] == "<p>The devops intro. Ease H, Risk M.</p>" and ms["tags"] == "#1b75bb", "the milestone has the group's intro and colour")
check(ms and ms["editFrom"] == "2026-10-20 00:00:00" and ms["editTo"] == "2026-11-23 23:59:59", "the milestone runs from its first task to today (a task is open)")
check(ms and not done(ms), "a milestone with an open task is open")
check(t1 and t1["milestoneid"] == str(ms["id"]) and t2["milestoneid"] == str(ms["id"]), "the group's tickets are on the milestone")
check(t1 and set(t1["tags"].split(",")) == {"bug", "group: G7.1 DevOps stack", "wave: 7 Enhance the stacks"}, "every label is a tag")
check(t3 and t3["tags"] == "release: 2.4 — staging 2026-11-09; prod 2026-11-16", "a comma in a label does not split the tag")
check(t1 and t1["editorId"] == "5" and t1["collaborators"] == [6], "assignees by user name: the first owns it, the rest collaborate, unknown names are left out")
check(t1 and t1["description"] == "<p>Text<br />more</p><p>Roadmap note: keep it.</p>", "the text, with its Roadmap note")
check(t1 and not done(t1) and done(t2) and done(t3), "done and open as in Vikunja")
check(t1 and t1["status"] == 3 and t2["status"] == 0, "an open task in Backlog is in To do (New), a done one in Done")
check(t2 and "for next release" in t2["tags"].split(",") and "for next release" not in t3["tags"].split(","),
      "done in a group without a release label: tagged for next release; a released one is not")
check(t4 and str(t4["projectId"]) == str(rp["id"]) and t4["tags"] == "roadmap: decision", "the Roadmap project's tasks are tickets in TAPPaaS roadmap")
board = next(iter(L["boards"].values()), None)
check(board and board["title"] == "TAPPaaS waves" and str(board["projectId"]) == str(tp["id"]), "a goal board in the project that holds the milestones")
goal = next(iter(L["goals"].values()), None)
check(goal and goal["title"] == "7 Enhance the stacks" and goal["description"] == "<p>Wave 7 intro.</p>", "the wave label is a goal")
check(goal and L["edges"] == {(goal["id"], ms["id"])}, "the goal tracks its group's milestone")
check(L["paths"] == {"/api/jsonrpc"}, "Leantime is written only through /api/jsonrpc")

# 2. A second run with nothing changed writes nothing.
check(run("second run, nothing changed") == 0, "no Leantime writes on an unchanged second run")

# 2b. Stage and risk.
KANBAN[10]["Backlog"].remove(101); KANBAN[10]["Doing"].append(101)
V["tasks"][10][0]["labels"] = [LBL[1], LBL[2], LBL[3], LBL[8]]
run("moved to Doing in Vikunja, risk H")
check(t1["status"] == 4 and t1["priority"] == "2", "Kanban bucket Doing is In progress; risk H is priority High")
KANBAN[10]["Doing"].remove(101); KANBAN[10]["Review"].append(101)
run("moved to Review in Vikunja")
check(t1["status"] == 2, "Kanban bucket Review is Waiting for approval (Review)")
STATUS["5"] = {"name": "Parked", "statusType": "NONE", "sortKey": 7}
STATUS["3"]["name"] = "To do"
V["tasks"][10][0]["labels"] = [LBL[1], LBL[2], LBL[3], LBL[8], LBL[9]]
run("parked in Vikunja, project has a Parked column")
check(t1["status"] == 5 and not done(t1), "roadmap: parked goes to the column named Parked, which is not done")
V["tasks"][10][0]["labels"] = [LBL[1], LBL[2], LBL[3]]
KANBAN[10]["Review"].remove(101); KANBAN[10]["Backlog"].append(101)
run("back to Backlog, no risk")
check(t1["status"] == 3 and t1["priority"] == "", "back in Backlog: the column named To do; no risk, no priority")

# 3. A rename and a close, then a reopen.
V["tasks"][10][0]["title"] = "#1 First issue, renamed"
V["tasks"][10][0]["done"] = True
V["tasks"][10][0]["done_at"] = "2026-11-22T12:00:00Z"
run("rename and close")
check(t1["headline"] == "#1 First issue, renamed" and done(t1), "the ticket follows the rename and the close")
check(done(ms) and ms["editTo"] == "2026-11-22 23:59:59", "the milestone is done with its last task, and ends with it")
V["tasks"][10][0]["done"] = False
V["tasks"][10][0]["done_at"] = "0001-01-01T00:00:00Z"
run("reopen")
check(not done(t1) and t1["status"] == 3 and not done(ms), "reopened: the ticket and the milestone are open (New)")
t1["status"] = 4   # someone moves it to In progress in Leantime
check(run("moved to In progress in Leantime") == 0 and t1["status"] == 4, "an open task's ticket may be In progress: not drift")

# 4. A label change.
V["tasks"][10][0]["labels"] = [LBL[6], LBL[2], LBL[3]]
run("label change")
check(set(t1["tags"].split(",")) == {"feature", "group: G7.1 DevOps stack", "wave: 7 Enhance the stacks"}, "the tags follow the labels")

# 5. A group label on a task that had none becomes a milestone.
V["tasks"][10][2]["labels"] = [LBL[4], LBL[7], LBL[3]]
run("new group label")
ms2 = ticket("G2.1 Identity", "milestone")
check(ms2 and t3["milestoneid"] == str(ms2["id"]) and done(ms2), "the new group is a milestone, done like its only task, with the ticket on it")
check(ms2 and ms2["editFrom"] == "2026-09-01 00:00:00" and ms2["editTo"] == "2026-11-09 23:59:59", "its dates come from its task")
check(L["edges"] == {(goal["id"], ms["id"]), (goal["id"], ms2["id"])}, "the wave's goal tracks the new milestone too")

# 6. Items made by hand are left alone; drift on the sync's own is overwritten.
hp = nid(); L["projects"][hp] = {"id": hp, "name": "Customer A", "details": "", "clientId": "99", "psettings": "restricted", "type": "project"}
ht = nid(); L["tickets"][ht] = {"id": ht, "headline": "Hand-made", "description": "mine", "projectId": tp["id"], "status": 3,
                                "tags": "custom", "editorId": "", "milestoneid": "", "editFrom": None, "editTo": None,
                                "type": "task", "collaborators": []}
hm = nid(); L["tickets"][hm] = {"id": hm, "headline": "Customer milestone", "description": "", "projectId": hp, "status": 3,
                                "tags": "", "editorId": "", "milestoneid": "", "editFrom": None, "editTo": None,
                                "type": "milestone", "collaborators": []}
hg = nid(); L["goals"][hg] = {"id": hg, "canvasId": board["id"], "title": "Hand-made goal", "description": "", "box": "goal"}
L["edges"].add((hg, hm))
snap = copy.deepcopy((L["projects"][hp], L["tickets"][ht], L["tickets"][hm], L["goals"][hg]))
check(run("hand-made items present") == 0, "hand-made items cause no writes")
check(snap == (L["projects"][hp], L["tickets"][ht], L["tickets"][hm], L["goals"][hg]) and (hg, hm) in L["edges"], "hand-made project, ticket, milestone and goal untouched")
t2["headline"] = "edited in Leantime"; t2["tags"] = "x"
ms["headline"] = "renamed by hand"
goal["title"] = "goal renamed by hand"
run("drift on the sync's own items")
check(t2["headline"] == "#2 Done issue" and set(t2["tags"].split(",")) == {"group: G7.1 DevOps stack", "wave: 7 Enhance the stacks", "for next release"}, "a copied ticket changed in Leantime is written back")
check(ms["headline"] == "G7.1 DevOps stack" and goal["title"] == "7 Enhance the stacks", "a copied milestone and goal changed in Leantime are written back")
check(snap[1] == L["tickets"][ht], "the hand-made ticket is still untouched")

# 7. A task deleted in Vikunja: its ticket is done and tagged, not deleted.
del V["tasks"][10][1]
run("task deleted in Vikunja")
check(t2["id"] in L["tickets"] and done(t2) and "deleted in Vikunja" in t2["tags"].split(","), "the deleted task's ticket is done and tagged")

# 8. And once more: quiet.
check(run("final run, nothing changed") == 0, "no Leantime writes when nothing changed")

srv.shutdown()
print("Results: {} passed, {} failed".format(PASSED, FAILED))
sys.exit(1 if FAILED else 0)
