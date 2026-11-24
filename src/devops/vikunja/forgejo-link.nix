# Copyright (c) 2026 TAPPaaS org
#
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# forgejo-link: the relay between the site's Forgejo and Vikunja (imported by
# vikunja.nix). Python, standard library only. It lives in a .nix file because
# update-os ships a module's .nix siblings to the VM, not other files.
# Inside the string below, Nix forbids two single quotes and dollar-brace:
# the Python avoids both (tested with test-forgejo-link.py beside this file).
{ pkgs }:

pkgs.writeScriptBin "forgejo-link" (''
#!${pkgs.python3}/bin/python3
'' + ''
# forgejo-link: mirrors the issues of the linked Forgejo organisations into
# Vikunja, one way, and turns "task 123" in commits and pull requests into a
# comment on task 123 (and "closes task 123" in a merged pull request into done).
#
# Environment:
#   FORGEJO_URL (Forgejo's own address, read from), FORGEJO_TOKEN (read issues),
#   FORGEJO_WEBHOOK_SECRET,
#   FORGEJO_ORGS (space or comma separated)
#   VIKUNJA_URL (default http://127.0.0.1:3456), VIKUNJA_TOKEN
#   TEAM_ID_FILE (default /run/forgejo-link/team-id): the Vikunja team the
#     organisation projects are shared with, written by forgejo-link-setup
#   STATE_DIR (default /var/lib/forgejo-link), LISTEN (default 0.0.0.0:3457)
import hashlib
import hmac
import html
import json
import os
import re
import sqlite3
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ENV = os.environ
FORGEJO_URL = ENV.get("FORGEJO_URL", "").rstrip("/")
FORGEJO_TOKEN = ENV.get("FORGEJO_TOKEN", "")
SECRET = ENV.get("FORGEJO_WEBHOOK_SECRET", "").encode()
# Forgejo names are case-insensitive (an organisation renamed tappaas -> TAPPaaS
# keeps its URLs), so organisations are compared and keyed in lower case.
ORGS = [o.lower() for o in re.split(r"[\s,]+", ENV.get("FORGEJO_ORGS", "")) if o]
VIKUNJA_URL = ENV.get("VIKUNJA_URL", "http://127.0.0.1:3456").rstrip("/")
VIKUNJA_TOKEN = ENV.get("VIKUNJA_TOKEN", "")
TEAM_ID_FILE = ENV.get("TEAM_ID_FILE", "/run/forgejo-link/team-id")
STATE_DIR = ENV.get("STATE_DIR", "/var/lib/forgejo-link")
LISTEN = ENV.get("LISTEN", "0.0.0.0:3457")

MILESTONE_PREFIX = "milestone: "
# The roadmap's note for a task (ADR-053 D11) is Vikunja's own: the mirror
# rewrites the task text above this paragraph and keeps it and what follows.
NOTE_MARK = "<p>Roadmap note:"
DELETED_LABEL = "deleted in Forgejo"
REF = re.compile(r"\btask\s+#?(\d+)\b", re.IGNORECASE)
CLOSE_REF = re.compile(r"\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)\s+task\s+#?(\d+)\b", re.IGNORECASE)

# Forgejo sends label, milestone and assignee changes as events of their own.
ISSUE_EVENTS = ("issues", "issue_label", "issue_milestone", "issue_assign")
LOCK = threading.Lock()
LINKED = False


def log(msg):
    print(msg, file=sys.stderr, flush=True)


class HTTPError(Exception):
    def __init__(self, code, body):
        super().__init__("HTTP %s: %s" % (code, body[:300]))
        self.code = code


def call(base, token, scheme, method, path, body=None):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(base + path, data=data, method=method)
    req.add_header("Authorization", "%s %s" % (scheme, token))
    req.add_header("Accept", "application/json")
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            raw = r.read()
    except urllib.error.HTTPError as e:
        raise HTTPError(e.code, e.read().decode(errors="replace"))
    return json.loads(raw) if raw else None


def vk(method, path, body=None):
    return call(VIKUNJA_URL + "/api/v1", VIKUNJA_TOKEN, "Bearer", method, path, body)


def fj(path):
    return call(FORGEJO_URL + "/api/v1", FORGEJO_TOKEN, "token", "GET", path)


def fj_pages(path):
    sep = "&" if "?" in path else "?"
    page = 1
    while True:
        items = fj("%s%slimit=50&page=%d" % (path, sep, page)) or []
        for it in items:
            yield it
        if len(items) < 50:
            return
        page += 1


# -- state ------------------------------------------------------------------

def db():
    os.makedirs(STATE_DIR, exist_ok=True)
    con = sqlite3.connect(os.path.join(STATE_DIR, "state.db"))
    con.execute("create table if not exists projects (key text primary key, id integer, shared integer default 0)")
    con.execute("create table if not exists tasks (key text primary key, id integer, fingerprint text,"
                " labels text default '[]', assignees text default '[]')")
    con.execute("create table if not exists labels (title text primary key, id integer)")
    con.execute("create table if not exists users (login text primary key, id integer)")
    con.execute("create table if not exists comments (key text primary key)")
    return con


def team_id():
    try:
        with open(TEAM_ID_FILE) as f:
            v = f.read().strip()
        return int(v) if v else None
    except (OSError, ValueError):
        return None


# -- Vikunja objects ----------------------------------------------------------

def ensure_project(con, key, title, parent_id=0):
    row = con.execute("select id from projects where key = ?", (key,)).fetchone()
    if row:
        try:
            vk("GET", "/projects/%d" % row[0])
            return row[0]
        except HTTPError as e:
            if e.code not in (403, 404):
                raise
            log("project %s (%d) is gone; making it again" % (key, row[0]))
    p = vk("PUT", "/projects", {"title": title, "parent_project_id": parent_id})
    con.execute("insert or replace into projects (key, id, shared) values (?, ?, 0)", (key, p["id"]))
    con.commit()
    log("project %s made (%d)" % (key, p["id"]))
    return p["id"]


def share_org_projects(con):
    tid = team_id()
    if not tid:
        return
    for key, pid in con.execute("select key, id from projects where key like 'org:%' and shared = 0").fetchall():
        try:
            vk("PUT", "/projects/%d/teams" % pid, {"team_id": tid, "permission": 1})
        except HTTPError as e:
            if e.code != 409:
                log("sharing %s with team %d failed: %s" % (key, tid, e))
                continue
        con.execute("update projects set shared = 1 where key = ?", (key,))
        con.commit()
        log("project %s shared with team %d" % (key, tid))


def repo_project(con, owner, repo):
    parent = ensure_project(con, "org:" + owner.lower(), owner)
    share_org_projects(con)
    return ensure_project(con, "repo:%s/%s" % (owner.lower(), repo), "%s/%s" % (owner, repo), parent)


def ensure_label(con, title, color=""):
    row = con.execute("select id from labels where title = ?", (title,)).fetchone()
    if row:
        return row[0]
    found = None
    for lab in vk("GET", "/labels?s=" + urllib.parse.quote(title)) or []:
        if lab.get("title") == title:
            found = lab["id"]
            break
    if found is None:
        body = {"title": title}
        if color:
            body["hex_color"] = color.lstrip("#")
        found = vk("PUT", "/labels", body)["id"]
    con.execute("insert or replace into labels (title, id) values (?, ?)", (title, found))
    con.commit()
    return found


def vikunja_user(con, login):
    row = con.execute("select id from users where login = ?", (login,)).fetchone()
    if row:
        return row[0] or None
    uid = 0
    try:
        for u in vk("GET", "/users?s=" + urllib.parse.quote(login)) or []:
            if u.get("username") == login:
                uid = u["id"]
                break
    except HTTPError as e:
        log("looking up user %s failed: %s" % (login, e))
        return None
    con.execute("insert or replace into users (login, id) values (?, ?)", (login, uid))
    con.commit()
    return uid or None


# -- the mirror ---------------------------------------------------------------

def to_html(text):
    out = []
    for para in re.split(r"\n\s*\n", (text or "").strip()):
        if para.strip():
            out.append("<p>%s</p>" % html.escape(para).replace("\n", "<br>"))
    return "".join(out)


def issue_key(owner, repo, number):
    return "%s/%s#%d" % (owner.lower(), repo, number)


def mirror_issue(con, owner, repo, issue, deleted=False):
    if issue.get("pull_request"):
        return None
    number = issue["number"]
    key = issue_key(owner, repo, number)
    url = issue.get("html_url") or "%s/%s/%s/issues/%d" % (FORGEJO_URL, owner, repo, number)
    title = "#%d %s" % (number, issue.get("title", ""))
    desc = ('<p><a href="%s">%s</a> (from Forgejo: change it there)</p>' % (html.escape(url, True), html.escape(key))
            + to_html(issue.get("body", "")))
    done = deleted or issue.get("state") == "closed"
    labels = [(lab["name"], lab.get("color", "")) for lab in issue.get("labels") or []]
    if issue.get("milestone"):
        labels.append((MILESTONE_PREFIX + issue["milestone"]["title"], ""))
    if deleted:
        labels.append((DELETED_LABEL, ""))
    logins = sorted({a["login"] for a in issue.get("assignees") or [] if a.get("login")})
    pid = repo_project(con, owner, repo)
    fingerprint = hashlib.sha256(json.dumps([pid, title, desc, done, sorted(labels), logins]).encode()).hexdigest()

    row = con.execute("select id, fingerprint, labels, assignees from tasks where key = ?", (key,)).fetchone()
    task = None
    if row:
        if row[1] == fingerprint:
            return row[0]
        try:
            task = vk("GET", "/tasks/%d" % row[0])
        except HTTPError as e:
            if e.code not in (403, 404):
                raise
            log("task for %s (%d) is gone; making it again" % (key, row[0]))
            row = None
    if task is None:
        task = vk("PUT", "/projects/%d/tasks" % pid, {"title": title, "description": desc, "done": done})
        log("task %d made for %s" % (task["id"], key))
        prev_labels, prev_assignees = [], []
    else:
        prev_labels, prev_assignees = json.loads(row[2]), json.loads(row[3])
    current_desc = task.get("description") or ""
    if NOTE_MARK in current_desc:
        desc_full = desc + current_desc[current_desc.index(NOTE_MARK):]
    else:
        desc_full = desc

    # Assignees: the issue's, plus any added in Vikunja that the issue never had.
    want_users = [u for u in (vikunja_user(con, lg) for lg in logins) if u]
    current_users = [a["id"] for a in task.get("assignees") or []]
    keep = [u for u in current_users if u not in prev_assignees]
    task["assignees"] = [{"id": u} for u in dict.fromkeys(want_users + keep)]
    task["title"], task["description"], task["done"], task["project_id"] = title, desc_full, done, pid
    task = vk("POST", "/tasks/%d" % task["id"], task)

    # Labels: the issue's (and its milestone); Vikunja-only labels stay.
    want = [ensure_label(con, t, c) for t, c in labels]
    current = [lab["id"] for lab in task.get("labels") or []]
    for lid in want:
        if lid not in current:
            vk("PUT", "/tasks/%d/labels" % task["id"], {"label_id": lid})
    for lid in prev_labels:
        if lid not in want and lid in current:
            vk("DELETE", "/tasks/%d/labels/%d" % (task["id"], lid))

    con.execute("insert or replace into tasks (key, id, fingerprint, labels, assignees) values (?, ?, ?, ?, ?)",
                (key, task["id"], fingerprint, json.dumps(want), json.dumps(want_users)))
    con.commit()
    return task["id"]


def comment_once(con, dedupe, task_id, text):
    if con.execute("select 1 from comments where key = ?", (dedupe,)).fetchone():
        return
    try:
        vk("PUT", "/tasks/%d/comments" % task_id, {"comment": text})
    except HTTPError as e:
        log("comment on task %d failed (no access, or no such task): %s" % (task_id, e))
        return
    con.execute("insert into comments (key) values (?)", (dedupe,))
    con.commit()


def mark_done(task_id):
    try:
        task = vk("GET", "/tasks/%d" % task_id)
        if not task.get("done"):
            task["done"] = True
            vk("POST", "/tasks/%d" % task_id, task)
            log("task %d done" % task_id)
    except HTTPError as e:
        log("marking task %d done failed: %s" % (task_id, e))


def on_push(con, p):
    repo = p["repository"]["full_name"]
    for c in p.get("commits") or []:
        msg = c.get("message", "")
        first = msg.splitlines()[0] if msg else ""
        for n in sorted({int(x) for x in REF.findall(msg)}):
            link = '<a href="%s">%s</a>' % (html.escape(c.get("url", ""), True), c.get("id", "")[:10])
            comment_once(con, "push:%d:%s" % (n, c.get("id")), n,
                         "<p>Commit %s in %s: %s</p>" % (link, html.escape(repo), html.escape(first)))


def on_pull_request(con, p):
    pr = p["pull_request"]
    repo = p["repository"]["full_name"]
    text = "%s\n%s" % (pr.get("title", ""), pr.get("body") or "")
    link = '<a href="%s">%s!%d</a>' % (html.escape(pr.get("html_url", ""), True), html.escape(repo), pr["number"])
    action = p.get("action")
    if action in ("opened", "edited", "reopened"):
        for n in sorted({int(x) for x in REF.findall(text)}):
            comment_once(con, "pr:%d:%s:%d" % (n, repo, pr["number"]), n,
                         "<p>Pull request %s: %s</p>" % (link, html.escape(pr.get("title", ""))))
    if action == "closed" and pr.get("merged"):
        for n in sorted({int(x) for x in CLOSE_REF.findall(text)}):
            comment_once(con, "merged:%d:%s:%d" % (n, repo, pr["number"]), n,
                         "<p>Closed by pull request %s, merged.</p>" % link)
            mark_done(n)


def handle(event, p):
    owner = (p.get("repository") or {}).get("owner", {}).get("login") or (p.get("organization") or {}).get("login")
    if owner and ORGS and owner.lower() not in ORGS:
        return "ignored: %s is not a linked organisation" % owner
    with LOCK:
        con = db()
        try:
            if event in ISSUE_EVENTS:
                repo = p["repository"]["name"]
                mirror_issue(con, owner, repo, p["issue"], deleted=p.get("action") == "deleted")
            elif event == "push":
                on_push(con, p)
            elif event == "pull_request":
                on_pull_request(con, p)
            else:
                return "ignored: %s" % event
        finally:
            con.close()
    return "ok"


def import_all():
    if not ORGS:
        log("no organisations to link")
        return
    with LOCK:
        con = db()
        try:
            open_now = set()
            for org in ORGS:
                try:
                    repos = list(fj_pages("/orgs/%s/repos" % urllib.parse.quote(org)))
                except HTTPError as e:
                    log("cannot list the repositories of %s: %s" % (org, e))
                    continue
                for r in repos:
                    # Closed ones too: the roadmap's done rows and releases are closed issues.
                    for issue in fj_pages("/repos/%s/%s/issues?state=all&type=issues" % (org, r["name"])):
                        mirror_issue(con, org, r["name"], issue)
                        open_now.add(issue_key(org, r["name"], issue["number"]))
            # Issues closed or deleted while the relay was away.
            for (key,) in con.execute("select key from tasks").fetchall():
                if key in open_now:
                    continue
                owner_repo, number = key.rsplit("#", 1)
                owner, repo = owner_repo.split("/", 1)
                if owner not in ORGS:
                    continue
                try:
                    issue = fj("/repos/%s/%s/issues/%s" % (owner, repo, number))
                    mirror_issue(con, owner, repo, issue)
                except HTTPError as e:
                    if e.code == 404:
                        mirror_issue(con, owner, repo, {"number": int(number), "title": key, "state": "closed"},
                                     deleted=True)
            share_org_projects(con)
            log("import done: %d issues in %s" % (len(open_now), ", ".join(ORGS)))
        finally:
            con.close()


class Handler(BaseHTTPRequestHandler):
    def reply(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, fmt, *args):
        pass

    def do_GET(self):
        if self.path != "/health":
            return self.reply(404, {"error": "not found"})
        con = db()
        try:
            mapped = con.execute("select count(*) from tasks").fetchone()[0]
        finally:
            con.close()
        self.reply(200, {"ok": LINKED, "linked": LINKED, "orgs": ORGS, "tasks": mapped, "team": team_id()})

    def do_POST(self):
        if self.path != "/forgejo":
            return self.reply(404, {"error": "not found"})
        if not LINKED:
            return self.reply(503, {"error": "not linked: forgejo:issues has not wired this Vikunja"})
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if 0 < length <= 5 * 1024 * 1024 else b""
        sig = self.headers.get("X-Forgejo-Signature") or self.headers.get("X-Gitea-Signature") or ""
        good = hmac.new(SECRET, raw, hashlib.sha256).hexdigest()
        if not SECRET or not hmac.compare_digest(sig, good):
            return self.reply(401, {"error": "bad signature"})
        event = self.headers.get("X-Forgejo-Event") or self.headers.get("X-Gitea-Event") or ""
        try:
            payload = json.loads(raw or b"{}")
            if event == "forgejo-link-check":
                # /user is closed to API tokens; listing projects is the
                # cheapest call this token may make.
                vk("GET", "/projects?page=1&per_page=1")
                return self.reply(200, {"ok": True, "check": "signature and Vikunja token accepted"})
            result = handle(event, payload)
        except HTTPError as e:
            log("%s event failed: %s" % (event, e))
            return self.reply(502, {"error": str(e)})
        except (KeyError, TypeError, ValueError) as e:
            log("%s event malformed: %r" % (event, e))
            return self.reply(400, {"error": "malformed event"})
        self.reply(200, {"ok": True, "result": result})


def main():
    global LINKED
    missing = [n for n, v in (("FORGEJO_WEBHOOK_SECRET", SECRET), ("VIKUNJA_TOKEN", VIKUNJA_TOKEN),
                              ("FORGEJO_URL", FORGEJO_URL), ("FORGEJO_TOKEN", FORGEJO_TOKEN)) if not v]
    # Not wired (no Forgejo, or no organisation named): answer /health and
    # refuse events, so the port is there for the update's readiness check.
    LINKED = not missing
    if LINKED:
        threading.Thread(target=import_all, daemon=True).start()
    else:
        log("not linked (missing: %s)" % ", ".join(missing))
    host, port = LISTEN.rsplit(":", 1)
    log("forgejo-link listening on %s for %s" % (LISTEN, ", ".join(ORGS) or "no organisation"))
    ThreadingHTTPServer((host, int(port)), Handler).serve_forever()


if __name__ == "__main__":
    main()
'')
