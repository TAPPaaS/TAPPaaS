# Copyright (c) 2026 TAPPaaS org
#
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# vikunja-to-leantime: the one-way copy of Vikunja into Leantime for the
# ADR-053 D12 trial (imported by leantime.nix). Python, standard library only.
# It lives in a .nix file because update-os ships a module's .nix siblings to
# the VM, not other files. Inside the string below, Nix forbids two single
# quotes and dollar-brace: the Python avoids both (tested with
# test-vikunja-to-leantime.py beside this file).
{ pkgs }:

pkgs.writeScriptBin "vikunja-to-leantime" (''
#!${pkgs.python3}/bin/python3
'' + ''
# vikunja-to-leantime: copies what Vikunja holds into Leantime, one way
# (ADR-053 D12). Vikunja stays the master: a change made in Leantime to an item
# this sync made is overwritten at the next run; items it did not make are
# never touched. What it made is kept in STATE_DIR/state.db (sqlite).
#
# The mapping:
#   a Vikunja project     -> a Leantime project under the client CLIENT_NAME
#                            (the project ROADMAP_PROJECT -> ROADMAP_NAME)
#   a task                -> a ticket: title, text (the Roadmap note with it),
#                            done or open, assignees by user name
#   every label           -> a tag on the ticket
#   a label "group: ..."  -> a milestone in each project that has its tasks,
#                            dated from its tasks, so the plan shows on the Gantt
#   a label "wave: ..."   -> a goal on the board WAVES_BOARD in ROADMAP_NAME,
#                            tracking the milestones of its groups
#   a deleted task        -> its ticket done, tagged "deleted in Vikunja"
#   the task's stage      -> the ticket's status column, found by name in the
#                            project's columns (To do, Doing, Review, Waiting
#                            or blocked, Done, Parked), else Leantime's default
#                            of that kind: done -> Done; label "roadmap: parked"
#                            -> Parked; Kanban bucket Doing or Review -> that;
#                            anything else -> To do
#   a label "risk: H/M/L" -> priority High, Medium, Low
#   done, in a group, no "release: ..." label -> the tag "for next release"
#
# Leantime's JSON-RPC methods used (verified against Leantime v3.17.0,
# app/Domain/*/Services): Users.getAll, Users.getAllBySource, Clients.get,
# Clients.create, Clients.patch, Projects.getProject, Projects.addProject,
# Projects.patchProject, Tickets.getAll, Tickets.getTicket,
# Tickets.getStatusLabels, Tickets.addTicket, Tickets.patchTicket,
# Goalcanvas.getSingleCanvas, Goalcanvas.createGoalboard,
# Goalcanvas.updateGoalboard, Goalcanvas.getCanvasItemsById,
# Goalcanvas.createGoal, Goalcanvas.patchGoalItem,
# Goalcanvas.addMilestoneToGoal, Goalcanvas.removeMilestoneFromGoal.
#
# Environment:
#   VIKUNJA_URL, VIKUNJA_TOKEN       vikunja:tasks (/etc/secrets/vikunja-tasks.env)
#   LEANTIME_URL                     default http://127.0.0.1:8080 (the container;
#                                    the VM's nginx refuses /api/jsonrpc)
#   LEANTIME_API_KEY                 lt_<user>_<secret>, made by leantime-setup
#   LEANTIME_API_USER_ID             that user's id (goals need an author)
#   STATE_DIR                        default /var/lib/vikunja-to-leantime
#   CLIENT_NAME (TAPPaaS), ROADMAP_PROJECT (Roadmap),
#   ROADMAP_NAME (TAPPaaS roadmap), WAVES_BOARD (TAPPaaS waves),
#   READER_USER (tasks-reader: its own projects are left out),
#   LEANTIME_DATE_FORMAT (%m/%d/%Y: the date format of Leantime's default
#   language, en-US, in which Leantime parses dates sent to it)
import datetime
import hashlib
import json
import os
import sqlite3
import sys
import time
import urllib.error
import urllib.request

VIKUNJA_URL = os.environ.get("VIKUNJA_URL", "http://127.0.0.1:3456").rstrip("/")
VIKUNJA_TOKEN = os.environ.get("VIKUNJA_TOKEN", "")
LEANTIME_URL = os.environ.get("LEANTIME_URL", "http://127.0.0.1:8080").rstrip("/")
LEANTIME_API_KEY = os.environ.get("LEANTIME_API_KEY", "")
LEANTIME_API_USER_ID = int(os.environ.get("LEANTIME_API_USER_ID") or 0)
STATE_DIR = os.environ.get("STATE_DIR", "/var/lib/vikunja-to-leantime")
CLIENT_NAME = os.environ.get("CLIENT_NAME", "TAPPaaS")
ROADMAP_PROJECT = os.environ.get("ROADMAP_PROJECT", "Roadmap")
ROADMAP_NAME = os.environ.get("ROADMAP_NAME", "TAPPaaS roadmap")
WAVES_BOARD = os.environ.get("WAVES_BOARD", "TAPPaaS waves")
READER_USER = os.environ.get("READER_USER", "tasks-reader")
DATE_FORMAT = os.environ.get("LEANTIME_DATE_FORMAT", "%m/%d/%Y")
TODAY = os.environ.get("SYNC_TODAY") or datetime.date.today().isoformat()

GROUP = "group: "
WAVE = "wave: "
DELETED_TAG = "deleted in Vikunja"
RISK = "risk: "
RELEASE = "release: "
PARKED_LABEL = "roadmap: parked"
NEXT_RELEASE_TAG = "for next release"
PRIORITY = {"H": "2", "M": "3", "L": "4"}
# Stage -> the column names looked for in a project, then the kind of column
# to fall back on (Leantime's statusType) when the project has none of them.
STAGES = {"todo": (["to do", "status.new"], "NEW"),
          "doing": (["doing", "status.in_progress"], "INPROGRESS"),
          "review": (["review", "status.waiting_for_approval"], "INPROGRESS"),
          "waiting": (["waiting or blocked", "status.blocked"], "INPROGRESS"),
          "parked": (["parked"], "NEW"),
          "done": (["done", "status.done"], "DONE")}
BUCKET_STAGE = {"doing": "doing", "review": "review"}
NO_DATE = "0001-01-01"


def log(msg):
    print(msg, flush=True)


class SyncError(Exception):
    pass


# -- Vikunja (read only) -------------------------------------------------------

class Vikunja:
    def __init__(self, url, token):
        self.base = url + "/api/v1"
        self.token = token

    def get(self, path):
        req = urllib.request.Request(self.base + path)
        req.add_header("Authorization", "Bearer " + self.token)
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                raw = r.read()
        except urllib.error.HTTPError as e:
            raise SyncError("Vikunja GET {}: HTTP {} {}".format(path, e.code, e.read()[:300]))
        except urllib.error.URLError as e:
            raise SyncError("Vikunja GET {}: {}".format(path, e.reason))
        return json.loads(raw) if raw.strip() else None

    def pages(self, path):
        sep = "&" if "?" in path else "?"
        page = 1
        while True:
            items = self.get("{}{}page={}&per_page=50".format(path, sep, page)) or []
            if not items:
                return
            for it in items:
                yield it
            page += 1

    def table_view(self, pid):
        for v in self.get("/projects/{}/views".format(pid)) or []:
            if v.get("view_kind") in ("table", 2):
                return v["id"]
        return None

    def buckets(self, pid):
        """Task id -> the title of its Kanban bucket, lower case; {} without a Kanban view.
        The Kanban view pages every bucket at once: read pages until all are empty."""
        view = None
        for v in self.get("/projects/{}/views".format(pid)) or []:
            if v.get("view_kind") in ("kanban", 3):
                view = v["id"]
                break
        if view is None:
            return {}
        out, page = {}, 1
        while page <= 100:
            got = 0
            for b in self.get("/projects/{}/views/{}/tasks?page={}&per_page=50".format(pid, view, page)) or []:
                if not isinstance(b, dict):
                    continue
                for t in b.get("tasks") or []:
                    out.setdefault(t["id"], str(b.get("title") or "").strip().lower())
                    got += 1
            if not got:
                break
            page += 1
        return out

    def tasks(self, pid):
        """Every task of the project, done ones too: the Table view has no done filter."""
        view = self.table_view(pid)
        if view is None:
            raise SyncError("Vikunja project {} has no Table view".format(pid))
        seen, out = set(), []
        for t in self.pages("/projects/{}/views/{}/tasks".format(pid, view)):
            if t["id"] not in seen:
                seen.add(t["id"])
                out.append(t)
        return out


# -- Leantime (JSON-RPC on 127.0.0.1) -----------------------------------------

class Leantime:
    def __init__(self, url, key):
        self.url = url + "/api/jsonrpc"
        self.key = key
        self.n = 0
        self.writes = 0

    def call(self, method, params, write=False):
        self.n += 1
        body = json.dumps({"jsonrpc": "2.0", "method": "leantime.rpc." + method,
                           "params": params, "id": self.n}).encode()
        req = urllib.request.Request(self.url, data=body, method="POST")
        req.add_header("Content-Type", "application/json")
        req.add_header("Accept", "application/json")
        req.add_header("x-api-key", self.key)
        # Leantime's rate limiter refuses a call before it runs it (HTTP 429),
        # so the same call is sent again after a pause.
        for attempt in range(12):
            try:
                with urllib.request.urlopen(req, timeout=120) as r:
                    raw = r.read()
                break
            except urllib.error.HTTPError as e:
                if e.code == 429 and attempt < 11:
                    wait = as_int(e.headers.get("Retry-After")) or 30
                    log("Leantime is rate-limiting; waiting {} s".format(min(wait, 120)))
                    time.sleep(min(wait, 120))
                    continue
                raise SyncError("Leantime {}: HTTP {} {}".format(method, e.code, e.read()[:300]))
            except urllib.error.URLError as e:
                raise SyncError("Leantime {}: {}".format(method, e.reason))
        try:
            reply = json.loads(raw)
        except ValueError:
            raise SyncError("Leantime {}: not JSON: {}".format(method, raw[:200]))
        if reply.get("error"):
            err = reply["error"]
            raise SyncError("Leantime {}: {} {} {}".format(method, err.get("code"), err.get("message"), err.get("data") or ""))
        result = reply.get("result")
        # Some services report a refusal as a value, not as an error.
        if isinstance(result, dict) and (result.get("type") == "error" or result.get("status") == "error"):
            raise SyncError("Leantime {}: {}".format(method, result.get("msg") or result.get("message")))
        if write:
            self.writes += 1
        return result


# -- State: what this sync made ------------------------------------------------

class State:
    def __init__(self, path):
        self.db = sqlite3.connect(path)
        self.db.execute("""create table if not exists items (
            kind text not null, vkey text not null, lid integer not null,
            vhash text not null, lhash text not null,
            gone integer not null, primary key (kind, vkey))""")
        self.db.commit()

    def get(self, kind, vkey):
        r = self.db.execute("select lid, vhash, lhash, gone from items where kind = ? and vkey = ?",
                            (kind, str(vkey))).fetchone()
        return {"lid": r[0], "vhash": r[1], "lhash": r[2], "gone": r[3]} if r else None

    def put(self, kind, vkey, lid, vhash, lhash, gone=0):
        self.db.execute("insert or replace into items (kind, vkey, lid, vhash, lhash, gone) values (?, ?, ?, ?, ?, ?)",
                        (kind, str(vkey), int(lid), vhash, lhash, gone))
        self.db.commit()

    def all(self, kind):
        return [(r[0], r[1], r[2]) for r in self.db.execute(
            "select vkey, lid, gone from items where kind = ?", (kind,))]


def digest(obj):
    return hashlib.sha256(json.dumps(obj, sort_keys=True).encode()).hexdigest()


def as_int(v):
    try:
        return int(v or 0)
    except (TypeError, ValueError):
        return 0


def day(v):
    """YYYY-MM-DD of a Vikunja or Leantime date, or None when unset."""
    s = str(v or "")[:10]
    if len(s) < 10 or s.startswith(NO_DATE) or s.startswith("0000"):
        return None
    return s


def leantime_date(iso_day):
    return datetime.date.fromisoformat(iso_day).strftime(DATE_FORMAT)


def tag_of(title):
    # Leantime keeps a ticket's tags as one comma separated string.
    return title.replace(",", ";").strip()


def split_tags(s):
    return sorted({t.strip() for t in str(s or "").split(",") if t.strip()})


# -- The sync -------------------------------------------------------------------

class Sync:
    def __init__(self, vik, lean, state):
        self.vik = vik
        self.lean = lean
        self.state = state
        self.made = 0
        self.changed = 0
        self.kept = 0
        self.done_ids = {}
        self.stage_ids = {}

    # One item: missing -> make it; changed in Vikunja (vhash) or in Leantime
    # (lhash) -> write the whole desired copy. lhash is Leantime's own version
    # of the item after the last write, so a field Leantime stores differently
    # (an HTML cleanup) does not count as drift.
    def ensure(self, kind, vkey, desired, current, create, update):
        row = self.state.get(kind, vkey)
        vh = digest(desired)
        if row is None or current is None:
            if row is not None:
                log("{} {}: {} {} is gone from Leantime; making it again".format(kind, vkey, kind, row["lid"]))
            lid = create()
            self.made += 1
            self.state.put(kind, vkey, lid, vh, "")
            return lid, True
        if vh == row["vhash"] and digest(current) == row["lhash"]:
            self.kept += 1
            return row["lid"], False
        if vh == row["vhash"]:
            log("{} {}: changed in Leantime; written back".format(kind, vkey))
        update(row["lid"])
        self.changed += 1
        self.state.put(kind, vkey, row["lid"], vh, row["lhash"])
        return row["lid"], True

    def settle(self, kind, vkey, current):
        """Record Leantime's version of an item after it was written."""
        row = self.state.get(kind, vkey)
        if row is not None and current is not None:
            self.state.put(kind, vkey, row["lid"], row["vhash"], digest(current), row["gone"])

    # -- reading Vikunja
    def read_vikunja(self):
        labels = {}
        for lab in self.vik.pages("/labels"):
            labels[lab["id"]] = lab
        projects = []
        for p in self.vik.pages("/projects"):
            if p.get("is_archived") or p.get("id", 0) <= 0:
                continue
            if ((p.get("owner") or {}).get("username") or "") == READER_USER:
                continue
            tasks = self.vik.tasks(p["id"])
            if not tasks and p.get("title") != ROADMAP_PROJECT:
                continue
            for t in tasks:
                for lab in t.get("labels") or []:
                    labels.setdefault(lab["id"], lab)
            projects.append((p, tasks))
        return projects, labels

    # -- users: Leantime's OIDC accounts are named by e-mail; a Vikunja user
    #    name matches the whole name, else the part before the @ (if only one)
    def read_users(self):
        exact, local = {}, {}
        for u in self.lean.call("Users.Users.getAll", {"activeOnly": True}) or []:
            name = str(u.get("username") or "").lower()
            if not name:
                continue
            exact[name] = as_int(u["id"])
            local.setdefault(name.split("@")[0], []).append(as_int(u["id"]))
        self.user_exact = exact
        self.user_local = {k: v[0] for k, v in local.items() if len(v) == 1}

    def user_id(self, username):
        n = (username or "").lower()
        return self.user_exact.get(n) or self.user_local.get(n)

    # -- the client
    def ensure_client(self):
        desired = {"name": CLIENT_NAME}
        row = self.state.get("client", "client")
        current = None
        if row:
            c = self.lean.call("Clients.Clients.get", {"id": row["lid"]})
            current = {"name": c.get("name")} if c else None
        lid, wrote = self.ensure(
            "client", "client", desired, current,
            lambda: as_int(self.lean.call("Clients.Clients.create", {"values": desired}, write=True)),
            lambda lid: self.lean.call("Clients.Clients.patch", {"id": lid, "params": desired}, write=True))
        if wrote:
            c = self.lean.call("Clients.Clients.get", {"id": lid})
            self.settle("client", "client", {"name": c.get("name")} if c else None)
        return lid

    # -- projects
    def project_repr(self, p):
        if not p:
            return None
        return {"name": p.get("name"), "details": p.get("details") or "",
                "clientId": as_int(p.get("clientId")), "psettings": p.get("psettings") or ""}

    def ensure_project(self, vkey, name, details, client):
        # psettings "all": every Leantime user may open it. Leantime cannot
        # take Authentik groups as teams; the gate already limits who signs in.
        desired = {"name": name, "details": details or "", "clientId": client, "psettings": "all"}
        row = self.state.get("project", vkey)
        current = self.project_repr(self.lean.call("Projects.Projects.getProject", {"id": row["lid"]})) if row else None
        lid, wrote = self.ensure(
            "project", vkey, desired, current,
            lambda: as_int(self.lean.call("Projects.Projects.addProject", {"values": desired}, write=True)),
            lambda lid: self.lean.call("Projects.Projects.patchProject", {"id": lid, "values": desired}, write=True))
        if wrote:
            self.settle("project", vkey, self.project_repr(self.lean.call("Projects.Projects.getProject", {"id": lid})))
        return lid

    # -- tickets and milestones of one Leantime project
    def project_rows(self, lp):
        rows = self.lean.call("Tickets.Tickets.getAll", {"searchCriteria": {"currentProject": lp, "status": "all"}}) or []
        if isinstance(rows, dict):
            rows = list(rows.values())
        return {as_int(r["id"]): r for r in rows}

    def done_set(self, lp):
        if lp not in self.done_ids:
            labels = self.lean.call("Tickets.Tickets.getStatusLabels", {"projectId": lp}) or {}
            items = labels.items() if isinstance(labels, dict) else enumerate(labels)
            done = {-1}
            for k, v in items:
                if isinstance(v, dict) and str(v.get("statusType") or "").upper() == "DONE":
                    done.add(as_int(k))
            self.done_ids[lp] = done
        return self.done_ids[lp]

    def status_of(self, lp, stage):
        """The status id of a stage in project lp: its column by name, else the
        first column of the stage's kind (by sort order)."""
        if lp not in self.stage_ids:
            labels = self.lean.call("Tickets.Tickets.getStatusLabels", {"projectId": lp}) or {}
            items = labels.items() if isinstance(labels, dict) else enumerate(labels)
            cols = []
            for k, v in items:
                if isinstance(v, dict):
                    cols.append((as_int(v.get("sortKey") or 99), as_int(k), str(v.get("name") or "").strip().lower(),
                                 str(v.get("statusType") or "").upper()))
            cols.sort()
            ids = {}
            for st, (names, kind) in STAGES.items():
                hit = [c[1] for n in names for c in cols if c[2] == n]
                hit = hit or [c[1] for c in cols if c[3] == kind and c[1] != -1]
                ids[st] = hit[0] if hit else (0 if kind == "DONE" else 3)
            self.stage_ids[lp] = ids
        return self.stage_ids[lp][stage]

    def ticket_repr(self, r, lp_done):
        if not r:
            return None
        return {"headline": r.get("headline") or "", "description": r.get("description") or "",
                "tags": split_tags(r.get("tags")), "milestoneid": as_int(r.get("milestoneid")),
                "editorId": as_int(r.get("editorId")), "done": as_int(r.get("status")) in lp_done,
                "priority": str(r.get("priority") or ""), "projectId": as_int(r.get("projectId"))}

    def milestone_repr(self, r, lp_done):
        if not r:
            return None
        return {"headline": r.get("headline") or "", "description": r.get("description") or "",
                "color": r.get("tags") or "", "from": day(r.get("editFrom")), "to": day(r.get("editTo")),
                "done": as_int(r.get("status")) in lp_done, "projectId": as_int(r.get("projectId"))}

    def find_row(self, rows, lid):
        """A ticket made here but not in its project's list: moved by hand, or deleted."""
        if lid in rows:
            return rows[lid]
        t = self.lean.call("Tickets.Tickets.getTicket", {"id": lid})
        return t if t else None

    def ensure_milestone(self, vkey, desired, rows, lp):
        done = self.done_set(lp)
        row = self.state.get("milestone", vkey)
        current = self.milestone_repr(self.find_row(rows, row["lid"]), done) if row else None
        status = "DONE" if desired["done"] else "NEW"
        fields = {"headline": desired["headline"], "description": desired["description"],
                  "tags": desired["color"], "editFrom": leantime_date(desired["from"]),
                  "editTo": leantime_date(desired["to"]), "projectId": lp}

        def create():
            v = dict(fields, type="milestone", status=status)
            return as_int(self.lean.call("Tickets.Tickets.addTicket", {"values": v}, write=True))

        def update(lid):
            v = dict(fields)
            if current is None or current["done"] != desired["done"]:
                v["status"] = status
            self.lean.call("Tickets.Tickets.patchTicket", {"id": lid, "values": v}, write=True)
        lid, wrote = self.ensure("milestone", vkey, desired, current, create, update)
        return lid, wrote

    def ensure_ticket(self, vkey, desired, collaborators, rows, lp):
        done = self.done_set(lp)
        row = self.state.get("ticket", vkey)
        current = self.ticket_repr(self.find_row(rows, row["lid"]), done) if row else None
        status = self.status_of(lp, desired["stage"])
        fields = {"headline": desired["headline"], "description": desired["description"],
                  "tags": ",".join(desired["tags"]), "milestoneid": desired["milestoneid"] or "",
                  "editorId": desired["editorId"] or "", "collaborators": collaborators,
                  "priority": desired["priority"], "projectId": lp}
        vikunja_changed = row is None or digest(desired) != row["vhash"]

        def create():
            v = dict(fields, type="task", status=status)
            return as_int(self.lean.call("Tickets.Tickets.addTicket", {"values": v}, write=True))

        def update(lid):
            v = dict(fields)
            # The column follows the task's stage when the task changed in
            # Vikunja; a ticket moved by hand between open columns in
            # Leantime stays there until then (Done always follows Vikunja).
            if vikunja_changed or current is None or current["done"] != desired["done"]:
                v["status"] = status
            self.lean.call("Tickets.Tickets.patchTicket", {"id": lid, "values": v}, write=True)
        return self.ensure("ticket", vkey, desired, current, create, update)

    # -- one Vikunja project
    def sync_project(self, p, tasks, labels, client):
        title = p.get("title") or str(p["id"])
        name = ROADMAP_NAME if title == ROADMAP_PROJECT else title
        lp = self.ensure_project(str(p["id"]), name, p.get("description"), client)
        rows = self.project_rows(lp)
        buckets = self.vik.buckets(p["id"])

        # Its milestones: one per group label its tasks carry.
        groups = {}
        for t in tasks:
            g = sorted((lab for lab in t.get("labels") or [] if lab["title"].startswith(GROUP)),
                       key=lambda lab: lab["title"])
            if g:
                groups.setdefault(g[0]["id"], []).append(t)
        milestones = {}
        written = []
        for gid, gtasks in sorted(groups.items()):
            lab = labels.get(gid) or {}
            starts = [day(t.get("created")) for t in gtasks]
            ends = []
            for t in gtasks:
                ends += [day(t.get("created")), day(t.get("due_date"))]
                ends.append(day(t.get("done_at")) if t.get("done") else TODAY)
            starts = [d for d in starts if d] or [TODAY]
            ends = [d for d in ends if d] or [TODAY]
            hexc = (lab.get("hex_color") or "").lstrip("#")
            desired = {"headline": lab.get("title", GROUP + str(gid))[len(GROUP):].strip(),
                       "description": lab.get("description") or "",
                       "color": ("#" + hexc) if hexc else "",
                       "from": min(starts), "to": max(max(ends), min(starts)),
                       "done": all(t.get("done") for t in gtasks), "projectId": lp}
            vkey = "{}:{}".format(p["id"], gid)
            mid, wrote = self.ensure_milestone(vkey, desired, rows, lp)
            milestones[gid] = mid
            if wrote:
                written.append(("milestone", vkey))

        # Its tasks.
        for t in tasks:
            tlabels = t.get("labels") or []
            assignees = [self.user_id(a.get("username")) for a in t.get("assignees") or []]
            assignees = [a for a in assignees if a]
            g = sorted((lab for lab in tlabels if lab["title"].startswith(GROUP)), key=lambda lab: lab["title"])
            titles = [lab["title"] for lab in tlabels]
            tags = {tag_of(x) for x in titles if tag_of(x)}
            if t.get("done") and g and not any(x.startswith(RELEASE) for x in titles):
                tags.add(NEXT_RELEASE_TAG)
            if t.get("done"):
                stage = "done"
            elif PARKED_LABEL in titles:
                stage = "parked"
            else:
                stage = BUCKET_STAGE.get(buckets.get(t["id"], ""), "todo")
            risk = [x[len(RISK):].strip() for x in titles if x.startswith(RISK)]
            desired = {"headline": t.get("title") or "", "description": t.get("description") or "",
                       "tags": sorted(tags), "stage": stage,
                       "priority": PRIORITY.get(risk[0], "") if risk else "",
                       "milestoneid": milestones.get(g[0]["id"], 0) if g else 0,
                       "editorId": assignees[0] if assignees else 0,
                       "done": bool(t.get("done")), "projectId": lp,
                       "collaborators": assignees[1:]}
            vkey = str(t["id"])
            _, wrote = self.ensure_ticket(vkey, desired, assignees[1:], rows, lp)
            if wrote:
                written.append(("ticket", vkey))

        # Leantime's own version of what was written, from one fresh read.
        if written:
            rows = self.project_rows(lp)
            done = self.done_set(lp)
            for kind, vkey in written:
                lid = self.state.get(kind, vkey)["lid"]
                r = self.find_row(rows, lid)
                rep = self.milestone_repr(r, done) if kind == "milestone" else self.ticket_repr(r, done)
                self.settle(kind, vkey, rep)
        return lp, milestones

    # -- tasks gone from Vikunja: done, and tagged; never deleted
    def mark_deleted(self, seen):
        for vkey, lid, gone in self.state.all("ticket"):
            if gone or vkey in seen:
                continue
            t = self.lean.call("Tickets.Tickets.getTicket", {"id": lid})
            if t:
                tags = split_tags(t.get("tags"))
                if DELETED_TAG not in tags:
                    tags.append(DELETED_TAG)
                self.lean.call("Tickets.Tickets.patchTicket",
                               {"id": lid, "values": {"status": "DONE", "tags": ",".join(sorted(tags))}}, write=True)
                log("task {} is gone from Vikunja: ticket {} done, tagged".format(vkey, lid))
            row = self.state.get("ticket", vkey)
            self.state.put("ticket", vkey, lid, row["vhash"], row["lhash"], gone=1)
            self.changed += 1

    # -- waves as goals, tracking their groups' milestones
    def goals_repr(self, board):
        out = {}
        for g in self.lean.call("Goalcanvas.Goalcanvas.getCanvasItemsById", {"id": board}) or []:
            out[as_int(g.get("id"))] = {
                "title": g.get("title") or "", "description": g.get("description") or "",
                "milestones": sorted(as_int(m.get("id")) for m in g.get("milestones") or [])}
        return out

    def sync_waves(self, lp, wave_groups, labels):
        # Leantime links a goal only to milestones of its own project, so each
        # project that holds group milestones gets its own waves board.
        bkey = "waves:{}".format(lp)
        desired_board = {"title": WAVES_BOARD, "projectId": lp}
        row = self.state.get("board", bkey)
        current = None
        if row:
            b = self.lean.call("Goalcanvas.Goalcanvas.getSingleCanvas", {"id": row["lid"]})
            if isinstance(b, list):
                b = b[0] if b else None
            current = {"title": b.get("title"), "projectId": as_int(b.get("projectId"))} if b else None
        board, wrote = self.ensure(
            "board", bkey, desired_board, current,
            lambda: as_int(self.lean.call("Goalcanvas.Goalcanvas.createGoalboard",
                                          {"values": dict(desired_board, description="")}, write=True)),
            lambda lid: self.lean.call("Goalcanvas.Goalcanvas.updateGoalboard",
                                       {"values": {"id": lid, "title": WAVES_BOARD}}, write=True))
        if wrote:
            b = self.lean.call("Goalcanvas.Goalcanvas.getSingleCanvas", {"id": board})
            if isinstance(b, list):
                b = b[0] if b else None
            self.settle("board", bkey, {"title": b.get("title"), "projectId": as_int(b.get("projectId"))} if b else None)

        goals = self.goals_repr(board)
        written = []
        for wid in sorted(wave_groups):
            lab = labels.get(wid) or {}
            want = sorted(set(wave_groups[wid]))
            desired = {"title": lab.get("title", WAVE + str(wid))[len(WAVE):].strip(),
                       "description": lab.get("description") or "", "milestones": want}
            vkey = "{}:{}".format(lp, wid)
            row = self.state.get("goal", vkey)
            current = goals.get(row["lid"]) if row else None

            def create():
                return as_int(self.lean.call("Goalcanvas.Goalcanvas.createGoal", {"values": {
                    "canvasId": board, "box": "goal", "author": LEANTIME_API_USER_ID,
                    "title": desired["title"], "description": desired["description"]}}, write=True))

            def update(lid):
                self.lean.call("Goalcanvas.Goalcanvas.patchGoalItem", {"id": lid, "params": {
                    "title": desired["title"], "description": desired["description"]}}, write=True)
            gid, wrote = self.ensure("goal", vkey, desired, current, create, update)
            # The goal's milestones, as a set: links this sync made and no
            # longer wants go, and so does any link added by hand to a goal it
            # made (drift); missing ones are added.
            have = set((goals.get(gid) or {}).get("milestones") or []) if current is not None else set()
            for m in sorted(have - set(want)):
                self.lean.call("Goalcanvas.Goalcanvas.removeMilestoneFromGoal", {"goalId": gid, "milestoneId": m}, write=True)
            for m in sorted(set(want) - have):
                if not self.lean.call("Goalcanvas.Goalcanvas.addMilestoneToGoal", {"goalId": gid, "milestoneId": m}, write=True):
                    log("goal {}: Leantime did not link milestone {}".format(gid, m))
            if wrote or have != set(want):
                written.append(vkey)
        if written:
            goals = self.goals_repr(board)
            for vkey in written:
                self.settle("goal", vkey, goals.get(self.state.get("goal", vkey)["lid"]))

    def run(self):
        projects, labels = self.read_vikunja()
        self.read_users()
        client = self.ensure_client()
        seen = set()
        wave_groups = {}   # Leantime project -> wave label id -> its milestones there
        for p, tasks in projects:
            lp, milestones = self.sync_project(p, tasks, labels, client)
            for t in tasks:
                seen.add(str(t["id"]))
                tl = t.get("labels") or []
                g = sorted((lab for lab in tl if lab["title"].startswith(GROUP)), key=lambda lab: lab["title"])
                for w in (lab for lab in tl if lab["title"].startswith(WAVE)):
                    if g and g[0]["id"] in milestones:
                        wave_groups.setdefault(lp, {}).setdefault(w["id"], []).append(milestones[g[0]["id"]])
        self.mark_deleted(seen)
        for lp in sorted(wave_groups):
            self.sync_waves(lp, wave_groups[lp], labels)
        log("vikunja-to-leantime: {} projects; {} made, {} written back or changed, {} unchanged; {} Leantime writes".format(
            len(projects), self.made, self.changed, self.kept, self.lean.writes))


def main():
    if not VIKUNJA_TOKEN or not LEANTIME_API_KEY:
        log("vikunja-to-leantime: VIKUNJA_TOKEN or LEANTIME_API_KEY not set; nothing to do")
        return 0
    os.makedirs(STATE_DIR, exist_ok=True)
    sync = Sync(Vikunja(VIKUNJA_URL, VIKUNJA_TOKEN), Leantime(LEANTIME_URL, LEANTIME_API_KEY),
                State(os.path.join(STATE_DIR, "state.db")))
    try:
        sync.run()
    except SyncError as e:
        log("vikunja-to-leantime: stopped: {}".format(e))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
'')
