#!/usr/bin/env python3
"""test-roadmap-roundtrip.py — roadmap-seed.py and roadmap-generate.py against a fake Vikunja.

    python3 -I release/test-roadmap-roundtrip.py [--file ROADMAP.md] [--keep DIR]

A Vikunja API v1 in-process (stdlib; pages of 50, a Table view without filter, positions per view,
a read-only token) holds a task `#N title` for every issue in ROADMAP.md, as the Forgejo link
would. Then:
  1. parse and render agree on their own;
  2. --dry-run writes nothing; the seed writes; a second seed changes nothing;
  3. the generator, with the read-only token, writes the same file as parse+render of ROADMAP.md,
     and the differences from ROADMAP.md itself are only the ones listed below (counts the file has
     stale, and G3.2's empty table);
  4. the relay rewriting a task's text keeps its note; the file is unchanged;
  5. --cut moves the done rows, as roadmap-cut.py does on the same file, and a second cut is a no-op
     (the version after the file's latest release; the latest one, if not in production, is promoted);
  6. rows without a task are reported, the mirrored task not created; a wave's row is kept in the
     Roadmap project and the file comes back the same; a release's row stays text;
  7. rows of another repo (`Community#N`, project `tappaas/Community`): in a wave and in a release
     section, the task missing, the project missing, and the mirror arriving after the seed;
  8. titles: Forgejo titles that differ from the roadmap's are kept as `Roadmap title:` and the file
     comes back the same; the relay's rewrite keeps the line;
  9. the public list against a fake Forgejo (roadmap-public-seed.py): private rows marked by the
     rule, one item per open publishable row, `Public: Roadmap#N` on the private task, idempotent,
     a lost link found again by the item's marker; `--public` leaves private rows out and cites
     `Roadmap#N`, released rows keep `#N`, `--codeberg-last`; the private file is unchanged;
 10. roadmap-edit.py: show, set (scores, note, group, place, title, private), item add/set/move/
     close, next, --dry-run.
Exit 0 when all pass.
"""

import argparse
import difflib
import json
import os
import random
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import roadmap_vikunja as R  # noqa: E402

RW, RO = "rw-token", "ro-token"
TEAM = {"id": 7, "name": "TAPPaaS developers"}         # the relay's team


class FakeVikunja:
    def __init__(self):
        self.projects, self.views, self.tasks, self.labels, self.pos = {}, {}, {}, {}, {}
        self.recalcs = 0                                   # position recalculations (clashes)
        self.shares = {}                                   # project id -> [team with its permission]
        self.next = 1000
        self.writes = 0
        self.lock = threading.Lock()

    def nid(self):
        self.next += 1
        return self.next

    def project(self, title, parent=0):
        pid = self.nid()
        self.projects[pid] = {"id": pid, "title": title, "parent_project_id": parent}
        self.views[pid] = [{"id": self.nid(), "view_kind": k, "filter": ({"filter": "done = false"} if k == "list" else None)}
                           for k in ("list", "gantt", "table", "kanban")]
        return pid

    def task(self, pid, title, description="", done=False):
        tid = self.nid()
        self.tasks[tid] = {"id": tid, "project_id": pid, "title": title, "description": description,
                           "done": done, "labels": None, "assignees": None, "priority": 0}
        return self.tasks[tid]

    def view_tasks(self, pid, vid):
        view = [v for v in self.views[pid] if v["id"] == vid][0]
        out = []
        for t in self.tasks.values():
            if t["project_id"] != pid or (view["filter"] and t["done"]):
                continue
            self.pos.setdefault((vid, t["id"]), t["id"] * 65536.0)
            out.append(dict(t, position=self.pos[(vid, t["id"])]))
        return sorted(out, key=lambda t: (t["position"], t["id"]))


def handler(fake):
    class H(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def send(self, code, obj):
            b = json.dumps(obj).encode()
            self.send_response(code)
            self.send_header("Content-Length", str(len(b)))
            self.end_headers()
            self.wfile.write(b)

        def body(self):
            n = int(self.headers.get("Content-Length") or 0)
            return json.loads(self.rfile.read(n) or b"{}")

        def page(self, items, q):
            per = min(int(q.get("per_page", ["50"])[0]), 50)
            p = int(q.get("page", ["1"])[0])
            return self.send(200, items[(p - 1) * per:p * per])

        def route(self, method):
            u = urllib.parse.urlparse(self.path)
            p, q = u.path, urllib.parse.parse_qs(u.query)
            tok = self.headers.get("Authorization", "")
            if tok not in ("Bearer " + RW, "Bearer " + RO):
                return self.send(401, {"message": "bad token"})
            if method != "GET":
                if tok != "Bearer " + RW:
                    return self.send(403, {"message": "read-only token"})
                fake.writes += 1
            with fake.lock:
                return self.dispatch(method, p, q)

        def dispatch(self, method, p, q):
            F = fake
            if p == "/api/v1/projects" and method == "GET":
                return self.page(sorted(F.projects.values(), key=lambda x: x["id"]), q)
            if p == "/api/v1/projects" and method == "PUT":
                b = self.body()
                return self.send(201, F.projects[F.project(b["title"], b.get("parent_project_id", 0))])
            m = re.match(r"^/api/v1/projects/(\d+)/teams$", p)
            if m and method == "GET":
                return self.page(F.shares.get(int(m[1]), []), q)
            if m and method == "PUT":
                b = self.body()
                F.shares.setdefault(int(m[1]), []).append(dict(TEAM, permission=b.get("permission", 0)))
                return self.send(201, b)
            m = re.match(r"^/api/v1/projects/(\d+)/views$", p)
            if m:
                return self.send(200, F.views[int(m[1])])
            m = re.match(r"^/api/v1/projects/(\d+)/views/(\d+)/tasks$", p)
            if m:
                return self.page(F.view_tasks(int(m[1]), int(m[2])), q)
            m = re.match(r"^/api/v1/projects/(\d+)/tasks$", p)
            if m and method == "PUT":
                b = self.body()
                return self.send(201, F.task(int(m[1]), b["title"], b.get("description", ""), b.get("done", False)))
            m = re.match(r"^/api/v1/tasks/(\d+)$", p)
            if m:
                t = F.tasks.get(int(m[1]))
                if t is None:
                    return self.send(404, {})
                if method == "DELETE":
                    del F.tasks[t["id"]]
                    for k in [k for k in F.pos if k[1] == t["id"]]:   # its positions go with it
                        del F.pos[k]
                    return self.send(200, {})
                if method == "POST":
                    b = self.body()
                    for k in ("title", "description", "done", "project_id", "priority"):
                        if k in b:
                            t[k] = b[k]
                return self.send(200, t)
            m = re.match(r"^/api/v1/tasks/(\d+)/position$", p)
            if m:
                b = self.body()
                vid, tid, want = b["project_view_id"], int(m[1]), float(b["position"])
                # Vikunja recalculates every position in the view when two are too close
                # (found live on hrossen, 2026-11-25): a seed must never place two tasks so.
                clash = [k for k, v in F.pos.items() if k[0] == vid and k[1] != tid and abs(v - want) < 1]
                F.pos[(vid, tid)] = want
                if clash:
                    F.recalcs += 1
                    keys = sorted((k for k in F.pos if k[0] == vid), key=lambda k: (F.pos[k], k[1]))
                    for i, k in enumerate(keys):
                        F.pos[k] = (i + 1) * 65536.0
                return self.send(200, b)
            m = re.match(r"^/api/v1/tasks/(\d+)/labels$", p)
            if m and method == "PUT":
                t = F.tasks[int(m[1])]
                lid = self.body()["label_id"]
                t["labels"] = t["labels"] or []
                if any(l["id"] == lid for l in t["labels"]):
                    return self.send(409, {"message": "already"})
                t["labels"].append(F.labels[lid])
                return self.send(201, {"label_id": lid})
            m = re.match(r"^/api/v1/tasks/(\d+)/labels/(\d+)$", p)
            if m and method == "DELETE":
                t = F.tasks[int(m[1])]
                t["labels"] = [l for l in t["labels"] or [] if l["id"] != int(m[2])] or None
                return self.send(200, {})
            if p == "/api/v1/labels" and method == "GET":
                return self.page(sorted(F.labels.values(), key=lambda x: x["id"]), q)
            if p == "/api/v1/labels" and method == "PUT":
                b = self.body()
                lid = F.nid()
                F.labels[lid] = {"id": lid, "title": b["title"], "description": b.get("description", ""),
                                 "hex_color": b.get("hex_color", "")}
                return self.send(201, F.labels[lid])
            m = re.match(r"^/api/v1/labels/(\d+)$", p)
            if m and method == "POST":
                lab = F.labels[int(m[1])]
                lab.update({k: v for k, v in self.body().items() if k in ("title", "description", "hex_color")})
                for t in F.tasks.values():          # tasks carry label copies in the real API too
                    for l in t["labels"] or []:
                        if l["id"] == lab["id"]:
                            l.update(lab)
                return self.send(200, lab)
            return self.send(599, {"unknown": method + " " + p})

        def do_GET(self):
            self.route("GET")

        def do_PUT(self):
            self.route("PUT")

        def do_POST(self):
            self.route("POST")

        def do_DELETE(self):
            self.route("DELETE")
    return H


def issues_in(text):
    """{(repo, N): (title, done)} for every issue row, the first row of an issue deciding, as the seed's."""
    m = R.parse(text)
    rows = []
    for w in m["waves"]:
        for g in w["groups"]:
            rows += g["rows"]
    for rel in m["releases"]:
        rows += [R.parse_issue_row(l) for l in rel["body"] if R.ROW_RE.match(l)]
    out = {}
    for r in rows:
        out.setdefault(R.row_key(r), (r["title"], r["done"]))
    for v in m["planning"]["parked"]:
        mm = re.match(r"^(✅ )?#(\d+)$", v[0])
        if mm:
            out.setdefault(("", int(mm[2])), (v[1], bool(mm[1])))
    return out


def mirror(fake, pid, repo, n, title, done):
    t = fake.task(pid, "#{} {}".format(n, title),
                  '<p><a href="https://forgejo/tappaas/{1}/issues/{0}">tappaas/{1}#{0}</a> '
                  '(from Forgejo: change it there)</p><p>the issue&#39;s text</p>'.format(n, repo or "TAPPaaS"), done)
    if n % 5 == 0:
        lid = fake.nid()
        fake.labels[lid] = {"id": lid, "title": "bug", "description": "", "hex_color": "e11d48"}
        t["labels"] = [fake.labels[lid]]
    return t


def start(text, skip=(), no_project=(), retitle=None):
    """A fake Vikunja with a project per repo the file names (as the relay makes them), but those in
    no_project, holding a task per issue but those in skip ((repo, N); a bare N is the main repo's)."""
    fake = FakeVikunja()
    org = fake.project("tappaas")
    issues = sorted(issues_in(text).items())
    pids = {"": fake.project("tappaas/TAPPaaS", org)}
    fake.project("tappaas/website", org)
    for repo in sorted({k[0] for k, _ in issues} - {""} - set(no_project)):
        pids[repo] = fake.project("tappaas/" + repo, org)
    fake.shares[org] = [dict(TEAM, permission=1)]      # the relay shares the organisation's project
    skip = {k if isinstance(k, tuple) else ("", k) for k in skip}
    random.Random(7).shuffle(issues)                  # the relay's order, not the roadmap's
    for (repo, n), (title, done) in issues:
        if (repo, n) not in skip and repo in pids:
            mirror(fake, pids[repo], repo, n, (retitle or {}).get((repo, n), title), done)
    srv = ThreadingHTTPServer(("127.0.0.1", 0), handler(fake))
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return fake, srv, "http://127.0.0.1:%d" % srv.server_port


def project_id(fake, title):
    return next(p["id"] for p in fake.projects.values() if p["title"] == title)


def tasks_in(fake, title):
    pid = project_id(fake, title)
    return [t for t in fake.tasks.values() if t["project_id"] == pid]


def labels_of(t):
    return [l["title"] for l in t["labels"] or []]


def run(script, url, token, *args):
    env = dict(os.environ, VIKUNJA_URL=url, VIKUNJA_TOKEN=token)
    p = subprocess.run([sys.executable, "-I", os.path.join(HERE, script)] + list(args),
                       env=env, capture_output=True, text=True)
    return p.returncode, p.stdout + p.stderr


fails = []


def check(name, cond, detail=""):
    print(("ok   " if cond else "FAIL ") + name + ("" if cond or not detail else "\n     " + detail.replace("\n", "\n     ")))
    if not cond:
        fails.append(name)


# The differences from today's ROADMAP.md that are expected, and why (printed with the diff).
KNOWN = [
    (re.compile(r"^\| \d+ \| (✅ )?G\d+\.\d+ .*\|$"), "At a glance row: counts computed from the rows"),
    (re.compile(r"^### (✅ )?G\d+\.\d+ .* · (released|done for|open): "), "group heading: counts computed from the rows"),
    (re.compile(r"^\| # \| Issue \| Ease \| Risk \| Note \|$|^\|---\|-------\|:-:\|:-:\|------\|$|^$"),
     "a group in the waves with no row gets no empty table (G3.2)"),
    (re.compile(r"^---$"), "the rule before Next release, which roadmap-cut.py drops and the generator keeps"),
]


def seed_and_generate(text, tmp, name, **kw):
    """Seed the text into a fresh fake Vikunja, generate it back; (fake, srv, url, seed output, generated)."""
    src = os.path.join(tmp, name + ".src.md")
    open(src, "w", encoding="utf-8").write(text)
    fake, srv, url = start(text, **kw)
    rc, out = run("roadmap-seed.py", url, RW, "--file", src)
    check(name + ": seed succeeds", rc == 0, out)
    gen = os.path.join(tmp, name + ".md")
    rc2, out2 = run("roadmap-generate.py", url, RO, "--file", gen)
    check(name + ": generate succeeds", rc2 == 0, out2)
    return fake, srv, url, src, out, open(gen, encoding="utf-8").read() if rc2 == 0 else ""


def same(name, want, got):
    d = list(difflib.unified_diff(want.split("\n"), got.split("\n"), "parse+render", "generated", lineterm="", n=1))
    check(name, not d, "\n".join(d[:40]))


def next_cut(text):
    """(the version to cut, the release to promote or None) from the file's release sections."""
    rels = [m for m in (R.RELEASE_RE.match(l) for l in text.split("\n")) if m]
    latest = max(rels, key=lambda m: R.version_key(m.group(1)))
    return R.bump(latest.group(1)), (latest.group(1) if "production at the next boundary" in latest.group(2) else None)


CUT_DATE = "2026-12-08"


def cut_against_roadmap_cut(name, url, gen, baseline, tmp):
    """--cut in Vikunja writes what roadmap-cut.py writes on the same file; returns the cut file."""
    version, promoted = next_cut(baseline)
    # promoted as an urgent fix's version (staging carries vX.Y.1): both tools date release X.Y
    extra = ["--promoted", promoted + ".1"] if promoted else []
    rc, out = run("roadmap-generate.py", url, RW, "--file", gen, "--cut", version, "--date", CUT_DATE, *extra)
    check("{}: --cut {} succeeds".format(name, version), rc == 0, out)
    print("     " + out.strip().replace("\n", "\n     "))
    cut = open(gen, encoding="utf-8").read()
    ref = os.path.join(tmp, name + ".cut-reference.md")
    open(ref, "w", encoding="utf-8").write(baseline)
    p = subprocess.run([sys.executable, "-I", os.path.join(HERE, "roadmap-cut.py"), "--file", ref,
                        "--version", version, "--date", CUT_DATE] + extra, capture_output=True, text=True)
    refd = open(ref, encoding="utf-8").read()
    # roadmap-cut.py loses the `---` a leaving group carried (before Wave 2 and before Next release);
    # the generator keeps its rules, so the comparison leaves rules out.
    norule = lambda s: re.sub(r"\n---\n\n", "\n", s).split("\n")  # noqa: E731
    d = list(difflib.unified_diff(norule(refd), norule(cut), "roadmap-cut.py", "generate --cut", lineterm="", n=1))
    check(name + ": --cut writes what roadmap-cut.py writes on the same file (rules aside)",
          p.returncode == 0 and not d, p.stdout + p.stderr + "\n".join(d[:80]))
    rows = lambda s: sorted(l for l in s.split("\n") if R.ROW_RE.match(l))  # noqa: E731
    check(name + ": no row lost or doubled by the cut", rows(cut) == rows(baseline))
    check(name + ": the rule before Next release stays", "---\n\n## Next release" in cut)
    whole = [g["code"] for w in R.parse(baseline)["waves"] for g in w["groups"]
             if g["rows"] and all(r["done"] for r in g["rows"])]
    check(name + ": a group with nothing open left the waves ({})".format(", ".join(whole) or "none"),
          all("### ✅ " + c not in cut and "#### " + c + " " in cut for c in whole))
    if promoted:
        check("{}: {} reached production".format(name, promoted),
              re.search(r"^## Release {} — .* · production {}$".format(re.escape(promoted), CUT_DATE), cut, re.M))
    return cut, version


FJ_TOKEN = "fj-write-issue"


def fj_cut(title):
    """Forgejo keeps 255 bytes of a title, the last of them `…` (found live on hrossen)."""
    if len(title.encode()) <= 255:
        return title
    while len(title.encode()) > 252:
        title = title[:-1]
    return title + "…"


class FakeForgejo:
    """The issue API of one repository (TAPPaaS/Roadmap): issues, labels; a write:issue token."""

    def __init__(self):
        self.issues, self.labels, self.writes, self.next_label = {}, {}, 0, 1
        self.lock = threading.Lock()

    def issue(self, n):
        i = self.issues[n]
        return dict(i, labels=[self.labels[x] for x in i["label_ids"]])


def fj_handler(F):
    class H(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def send(self, code, obj):
            b = json.dumps(obj).encode()
            self.send_response(code)
            self.send_header("Content-Length", str(len(b)))
            self.end_headers()
            self.wfile.write(b)

        def body(self):
            n = int(self.headers.get("Content-Length") or 0)
            return json.loads(self.rfile.read(n) or b"{}")

        def route(self, method):
            u = urllib.parse.urlparse(self.path)
            p, q = u.path, urllib.parse.parse_qs(u.query)
            if self.headers.get("Authorization") != "token " + FJ_TOKEN:
                return self.send(401, {"message": "bad token"})
            base = "/api/v1/repos/TAPPaaS/Roadmap"
            if not p.startswith(base):
                return self.send(404, {"message": "not this repo"})
            p = p[len(base):]
            with F.lock:
                if method != "GET":
                    F.writes += 1
                lim, page = int(q.get("limit", ["50"])[0]), int(q.get("page", ["1"])[0])
                if p == "/issues" and method == "GET":
                    items = [F.issue(n) for n in sorted(F.issues)]
                    return self.send(200, items[(page - 1) * lim:page * lim])
                if p == "/issues" and method == "POST":
                    b = self.body()
                    b["title"] = fj_cut(b["title"])
                    n = len(F.issues) + 1
                    # As Forgejo: a title keeps at most 255 bytes.
                    F.issues[n] = {"number": n, "title": fj_cut(b["title"]), "body": b.get("body", ""),
                                   "state": "closed" if b.get("closed") else "open", "label_ids": list(b.get("labels") or [])}
                    return self.send(201, F.issue(n))
                m = re.match(r"^/issues/(\d+)$", p)
                if m and method == "PATCH":
                    i = F.issues[int(m[1])]
                    i.update({k: (fj_cut(v) if k == "title" else v) for k, v in self.body().items()
                              if k in ("title", "body", "state")})
                    return self.send(201, F.issue(i["number"]))
                m = re.match(r"^/issues/(\d+)/labels$", p)
                if m and method == "PUT":
                    F.issues[int(m[1])]["label_ids"] = list(self.body()["labels"])
                    return self.send(200, F.issue(int(m[1]))["labels"])
                if p == "/labels" and method == "GET":
                    items = sorted(F.labels.values(), key=lambda l: l["id"])
                    return self.send(200, items[(page - 1) * lim:page * lim])
                if p == "/labels" and method == "POST":
                    b = self.body()
                    if any(l["name"] == b["name"] for l in F.labels.values()):
                        return self.send(409, {"message": "label exists"})
                    lid = F.next_label
                    F.next_label += 1
                    F.labels[lid] = {"id": lid, "name": b["name"], "color": b.get("color"), "description": b.get("description", "")}
                    return self.send(201, F.labels[lid])
                return self.send(599, {"unknown": method + " " + p})

        def do_GET(self):
            self.route("GET")

        def do_POST(self):
            self.route("POST")

        def do_PATCH(self):
            self.route("PATCH")

        def do_PUT(self):
            self.route("PUT")
    return H


def waves_of(text):
    """The waves part of a roadmap: from the first wave to Next release."""
    i = text.find("\n## Wave ")
    return text[i:text.find("\n## Next release\n")] if i >= 0 else ""


def task_by_ref(fake, ref):
    repo, n = (ref.split("#")[0], int(ref.split("#")[1]))
    title = "tappaas/" + (repo or "TAPPaaS")
    return next(t for t in tasks_in(fake, title) if t["title"].startswith("#{} ".format(n)))


def titles_section(text, tmp):
    """8. Forgejo titles that differ: kept as `Roadmap title:`, the file comes back the same."""
    model = R.parse(text)
    rows = [r for w in model["waves"] for g in w["groups"] for r in g["rows"]][:5]
    rel = [R.parse_issue_row(l) for l in model["releases"][0]["body"] if R.ROW_RE.match(l)][:2]
    retitle = {R.row_key(r): "Forgejo's longer title for " + R.row_ref(r) for r in rows + rel}
    baseline = R.render(R.model_for_render(model))
    fake, srv, url, src, out, g = seed_and_generate(text, tmp, "titles", retitle=retitle)
    try:
        check("titles: the seed reports them", "{} task titles differ from ROADMAP.md; kept as `Roadmap title:`".format(
            len(retitle)) in out, out)
        lines = [t for t in fake.tasks.values() if "<p>Roadmap title:" in (t["description"] or "")]
        check("titles: each one has a `Roadmap title:` line", len(lines) == len(retitle), str(len(lines)))
        same("titles: the generated file keeps ROADMAP.md's titles", baseline, g)
        t = task_by_ref(fake, R.key_ref(R.row_key(rows[0])))
        t["description"] = "<p>rewritten by the mirror</p>" + t["description"][t["description"].index(R.NOTE_MARK):]
        rc, out2 = run("roadmap-generate.py", url, RO, "--file", os.path.join(tmp, "titles.md"), "--check")
        check("titles: the relay's rewrite keeps the title line", rc == 0 and "unchanged" in out2, out2)
        w = fake.writes
        rc, out3 = run("roadmap-seed.py", url, RW, "--file", src)
        check("titles: a second seed changes nothing", rc == 0 and fake.writes == w, out3)
        t2 = task_by_ref(fake, R.key_ref(R.row_key(rows[1])))
        t2["title"] = "#{} {}".format(rows[1]["num"], rows[1]["title"])     # Forgejo renamed back
        rc, out4 = run("roadmap-seed.py", url, RW, "--file", src)
        check("titles: a title that agrees again loses its line",
              rc == 0 and "<p>Roadmap title:" not in fake.tasks[t2["id"]]["description"], out4)
    finally:
        srv.shutdown()


def release_rename_section(text, tmp):
    """A release reaching production renames its heading: the seed renames its label (found live
    on hrossen, 2026-11-25); a stale second label for one release is left out with a warning."""
    fake, srv, url, src, out, g = seed_and_generate(text, tmp, "rename")
    try:
        head = next(l for l in text.split("\n") if R.RELEASE_RE.match(l) and l.endswith("production at the next boundary"))
        new = head.replace("production at the next boundary", "production 2026-12-08")
        text2 = text.replace(head, new)
        base2 = R.render(R.model_for_render(R.parse(text2)))
        open(src, "w", encoding="utf-8").write(text2)
        before = len(fake.labels)
        rc, o = run("roadmap-seed.py", url, RW, "--file", src)
        title = "release: " + new[len("## Release "):]
        check("rename: a release's new heading renames its label, no second one",
              rc == 0 and len(fake.labels) == before
              and any(l["title"] == title for l in fake.labels.values()), o[-600:])
        gen = os.path.join(tmp, "rename.md")
        rc, o = run("roadmap-generate.py", url, RO, "--file", gen)
        same("rename: the file comes back with the new heading", base2, open(gen, encoding="utf-8").read())
        w = fake.writes
        rc, o = run("roadmap-seed.py", url, RW, "--file", src)
        check("rename: a second seed changes nothing", rc == 0 and fake.writes == w, o[-300:])
        # a stale label for the same release, with a frame, on no task (an old seed's)
        lab = next(l for l in fake.labels.values() if l["title"] == title)
        lid = fake.nid()
        fake.labels[lid] = dict(lab, id=lid, title=head[len("## "):].replace("Release ", "release: ", 1))
        rc, o = run("roadmap-generate.py", url, RO, "--file", gen)
        check("rename: a stale second label is left out, with a warning", rc == 0 and "left out" in o, o[-400:])
        same("rename: …and the file is the same", base2, open(gen, encoding="utf-8").read())
    finally:
        srv.shutdown()


def left_the_file_section(text, tmp):
    """A rerun after rows and items left the file brings Vikunja level (found live on hrossen,
    2026-11-25: a parked item cut into a release by hand stayed in the open Parked list)."""
    fake, srv, url, src, out, g = seed_and_generate(text, tmp, "left")
    try:
        lines = text.split("\n")
        parked = next(i for i, l in enumerate(lines) if l.startswith("## Parked"))
        prow = next(i for i in range(parked, len(lines)) if lines[i].startswith("| ") and not
                    lines[i].startswith(("| # ", "|--")))
        wave = next(i for i, l in enumerate(lines) if R.WAVE_RE.match(l))
        wrow = next(i for i in range(wave, len(lines)) if R.ROW_RE.match(lines[i]) and not lines[i].startswith("| ✅")
                    and not lines[i].split("|")[1].strip().startswith(("FW", "Community")))
        gone_row = R.parse_issue_row(lines[wrow])
        text3 = "\n".join(l for i, l in enumerate(lines) if i not in (prow, wrow))
        base3 = R.render(R.model_for_render(R.parse(text3)))
        open(src, "w", encoding="utf-8").write(text3)
        rc, o = run("roadmap-seed.py", url, RW, "--file", src)
        check("left: a rerun deletes the planning item and unlabels the row that left the file",
              rc == 0 and "1 planning item no longer in ROADMAP.md, deleted" in o
              and "lost the roadmap's labels: #{}".format(gone_row["num"]) in o, "rc={} {}".format(rc, o[:1500]))
        check("left: the rows that move up never land on a taken position (no renumbering)",
              fake.recalcs == 0, "{} recalculations".format(fake.recalcs))
        gen = os.path.join(tmp, "left.md")
        rc, o = run("roadmap-generate.py", url, RO, "--file", gen)
        same("left: the file comes back without them", base3, open(gen, encoding="utf-8").read())
        w = fake.writes
        rc, o = run("roadmap-seed.py", url, RW, "--file", src, "--verbose")
        check("left: a second seed changes nothing", rc == 0 and fake.writes == w, o[-600:])
    finally:
        srv.shutdown()


def public_section(text, tmp):
    """9. The public list and --public."""
    model = R.parse(text)
    baseline = R.render(R.model_for_render(model))
    fake, srv, url, src, out, g = seed_and_generate(text, tmp, "public")
    ff = FakeForgejo()
    fsrv = ThreadingHTTPServer(("127.0.0.1", 0), fj_handler(ff))
    threading.Thread(target=fsrv.serve_forever, daemon=True).start()
    furl = "http://127.0.0.1:%d" % fsrv.server_port
    ftok = os.path.join(tmp, "fj.token")
    open(ftok, "w").write(FJ_TOKEN + "\n")
    try:
        wave_rows = [(g["code"], r) for w in model["waves"] for g in w["groups"] for r in g["rows"]]
        # a security label on one open row outside G1.6, as Forgejo would mirror it
        sec_code, sec_row = next((c, r) for c, r in wave_rows if c != "G1.6" and not r["done"] and not r["repo"])
        lid = fake.nid()
        fake.labels[lid] = {"id": lid, "title": "Security", "description": "", "hex_color": ""}
        st = task_by_ref(fake, R.row_ref(sec_row))
        st["labels"] = (st["labels"] or []) + [fake.labels[lid]]
        private = {R.row_key(r) for c, r in wave_rows if c == "G1.6"} | {R.row_key(sec_row)}
        want = [r for c, r in wave_rows if not r["done"] and R.row_key(r) not in private]

        pub = lambda *x: run("roadmap-public-seed.py", url, RW, "--forgejo-url", furl,  # noqa: E731
                             "--forgejo-token-file", ftok, *x)
        w, fw = fake.writes, ff.writes
        rc, o = pub("--dry-run")
        check("public seed --dry-run succeeds and writes nothing on either side",
              rc == 0 and fake.writes == w and ff.writes == fw, o)
        rc, o = pub()
        check("public seed succeeds", rc == 0, o)
        print("     " + o.strip().replace("\n", "\n     "))
        marked = {R.task_ref(t["title"]) for t in tasks_in(fake, "tappaas/TAPPaaS") if R.PRIVATE_LABEL in labels_of(t)}
        check("the default rule marks G1.6 and the security-labelled row private ({} rows)".format(len(private)),
              marked == {k for k in private if not k[0]}, repr(sorted(marked ^ private)))
        check("one public item per open publishable row ({})".format(len(want)), len(ff.issues) == len(want),
              "{} items".format(len(ff.issues)))
        linked = {}
        for r in want:
            t = task_by_ref(fake, R.row_ref(r).replace("FW ", ""))
            linked[R.row_key(r)] = R.task_block(t["description"])["public"]
        nums = {v[1] for v in linked.values() if v}
        check("each private task carries `Public: Roadmap#N` of its own item",
              all(v and v[0] == "Roadmap" for v in linked.values()) and nums == set(ff.issues))
        first = want[0]
        i = ff.issue(linked[R.row_key(first)][1])
        check("an item's title, text and labels come from the row",
              i["title"] == first["title"] and "<!-- roadmap-key: {} -->".format(R.key_ref(R.row_key(first))) in i["body"]
              and sorted(l["name"] for l in i["labels"]) == sorted([wave_rows[0][0],
                                                                     "Wave {}".format(R.group_key(wave_rows[0][0])[0])])
              and (not first["note"] or first["note"] in i["body"]), json.dumps(i)[:400])
        w, fw = fake.writes, ff.writes
        rc, o = pub()
        check("a second public seed changes nothing", rc == 0 and fake.writes == w and ff.writes == fw and "0 changes" in o, o)

        # a run that stopped before linking: the item is found again by its marker
        t = task_by_ref(fake, R.row_ref(first))
        t["description"] = R.with_block(t["description"], public=None)
        n_items = len(ff.issues)
        rc, o = pub()
        check("a lost `Public:` line is written again from the item's marker, no second item",
              rc == 0 and len(ff.issues) == n_items and R.task_block(t["description"])["public"] == linked[R.row_key(first)], o)

        # the relay mirrors the public repository back into Vikunja, labels and all
        org = next(p["id"] for p in fake.projects.values() if p["title"] == "tappaas")
        rpid = fake.project("tappaas/Roadmap", org)
        for n_, it in sorted(ff.issues.items()):
            mt = mirror(fake, rpid, "Roadmap", n_, it["title"], it["state"] == "closed")
            for lid_ in it["label_ids"]:
                name = ff.labels[lid_]["name"]
                vl = next((l for l in fake.labels.values() if l["title"] == name), None)
                if vl is None:
                    vid = fake.nid()
                    vl = fake.labels[vid] = {"id": vid, "title": name, "description": "", "hex_color": ""}
                mt["labels"] = (mt["labels"] or []) + [vl]
        w, fw = fake.writes, ff.writes
        rc, o = pub()
        check("the mirrored public items are not rows: the public seed changes nothing",
              rc == 0 and fake.writes == w and ff.writes == fw, o)

        # the private file is unchanged by all of it
        gen = os.path.join(tmp, "public.private.md")
        rc, o = run("roadmap-generate.py", url, RO, "--file", gen)
        same("the private file is unchanged by the public seed and the mirrored public items", baseline, open(gen, encoding="utf-8").read())

        # --public
        pubf = os.path.join(tmp, "ROADMAP.public.md")
        rc, o = run("roadmap-generate.py", url, RO, "--file", pubf, "--public")
        check("generate --public succeeds", rc == 0, o)
        pt = open(pubf, encoding="utf-8").read()
        pm = R.parse(pt)
        groups = [g["code"] for w in pm["waves"] for g in w["groups"]]
        check("--public: the all-private group G1.6 is left out", "G1.6" not in groups and "G1.6" in
              [g["code"] for w in model["waves"] for g in w["groups"]])
        prow = [r for w in pm["waves"] for g in w["groups"] for r in g["rows"]]
        check("--public: open rows cite Roadmap#N",
              all(r["repo"] == "Roadmap" for r in prow if not r["done"]) and len([r for r in prow if not r["done"]]) == len(want))
        check("--public: the security-labelled row is left out",
              linked.get(R.row_key(sec_row)) is None and sec_row["title"] not in pt)
        check("--public: a done row in a wave keeps its #N",
              all(r["repo"] == "" for r in prow if r["done"]) and any(r["done"] for r in prow))
        plan_part = pt.split("\n## Next release\n", 1)[0]
        priv_refs = {R.key_ref(k) for k in private if not k[0]}
        named = [x for x in re.findall(r"(?<![\w/#])#\d+(?!\w)", plan_part) if x in priv_refs]
        check("--public: no private row's number is named above the releases", not named, repr(named))
        check("--public: a private number in other text reads (private)",
              "(private)" in plan_part or not any(x in baseline.split("\n## Next release\n", 1)[0] for x in priv_refs))
        rel_rows = [l for l in pt.split("\n## Next release\n", 1)[1].split("\n") if R.ROW_RE.match(l)]
        orig_rel = [l for l in baseline.split("\n## Next release\n", 1)[1].split("\n") if R.ROW_RE.match(l)]
        check("--public: released rows keep their #N (the release sections as in the private file)",
              rel_rows == orig_rel, "{} / {}".format(len(rel_rows), len(orig_rel)))

        # a new private-tracker issue on the roadmap with no public item yet
        pid = project_id(fake, "tappaas/TAPPaaS")
        nt = fake.task(pid, "#2000 a new issue after the cut-over", "<p>body</p>", False)
        glab = next(l for l in fake.labels.values() if l["title"].startswith("group: G7.1 "))
        wlab = next(l for l in fake.labels.values() if l["title"].startswith("wave: 7 "))
        nt["labels"] = [glab, wlab]
        rc, o = run("roadmap-generate.py", url, RO, "--file", pubf, "--public", "--codeberg-last", "1999")
        check("--public --codeberg-last: a new issue with no public item is left out, with a warning",
              rc == 0 and "#2000 has no public item" in o and "a new issue after the cut-over" not in open(pubf).read(), o)
        rc, o = pub()
        n2000 = R.task_block(fake.tasks[nt["id"]]["description"])["public"]
        rc2, o2 = run("roadmap-generate.py", url, RO, "--file", pubf, "--public", "--codeberg-last", "1999")
        check("…and once the public seed made its item it is cited as Roadmap#N",
              n2000 and "| Roadmap#{} | a new issue after the cut-over |".format(n2000[1]) in open(pubf).read(), o + o2)

        # a changed title reaches the public item; a done row closes it
        rc, o = run("roadmap-edit.py", url, RW, "set", "#2000", "--title", "the short public title")
        fake.tasks[nt["id"]]["done"] = True
        rc, o = pub("--codeberg-last", "1999")
        i = ff.issue(n2000[1])
        check("the public seed brings a changed title and the done state to the item",
              i["title"] == "the short public title" and i["state"] == "closed", json.dumps(i)[:300] + o)
        # a title longer than Forgejo keeps: cut by Forgejo, and not a change on the next run
        long_t = "a very long roadmap title " * 12
        run("roadmap-edit.py", url, RW, "set", R.row_ref(first), "--title", long_t.strip())
        rc, o = pub()
        w, fw = fake.writes, ff.writes
        rc, o = pub()
        check("a title Forgejo cut at 255 bytes is not a change on the next run",
              rc == 0 and ff.writes == fw and fake.writes == w, o[-300:])
        # a G1.6 row kept in Roadmap (its issue not mirrored) is marked private and stays out
        g16 = next(g for w_ in model["waves"] for g in w_["groups"] if g["code"] == "G1.6")
        kr = next(r for r in g16["rows"] if not r["done"] and not r["repo"])
        kt = task_by_ref(fake, R.row_ref(kr))
        kt["project_id"] = project_id(fake, "Roadmap")
        kt["title"] = "#{} {}".format(kr["num"], kr["title"])
        kt["labels"] = [l for l in kt["labels"] if l["title"] != R.PRIVATE_LABEL]
        rl = next(l for l in fake.labels.values() if l["title"] == R.ROW_LABEL)
        kt["labels"].append(rl)
        rc, o = pub()
        rc2, o2 = run("roadmap-generate.py", url, RO, "--file", pubf, "--public")
        check("a G1.6 row kept in Roadmap is marked private and left out of --public",
              rc == 0 and R.PRIVATE_LABEL in labels_of(fake.tasks[kt["id"]])
              and "| #{} |".format(kr["num"]) not in waves_of(open(pubf, encoding="utf-8").read()), o + o2[-300:])
        rc, o = pub("--private", "label:nothing-matches", "--private", "bogus")
        check("--private with a bad rule is refused", rc != 0, o)
    finally:
        srv.shutdown()
        fsrv.shutdown()


def edit_section(text, tmp):
    """10. roadmap-edit.py on a seeded fake."""
    model = R.parse(text)
    fake, srv, url, src, out, g = seed_and_generate(text, tmp, "edit")
    gen = os.path.join(tmp, "edit.md")
    ed = lambda *x: run("roadmap-edit.py", url, RW, *x)  # noqa: E731
    regen = lambda: (run("roadmap-generate.py", url, RO, "--file", gen), open(gen, encoding="utf-8").read())[1]  # noqa: E731
    try:
        g71 = next(g for w in model["waves"] for g in w["groups"] if g["code"] == "G7.1")
        g81 = next(g for w in model["waves"] for g in w["groups"] if g["code"] == "G8.1")
        r = next(r for r in g71["rows"] if not r["repo"] and not r["fw"])
        ref = R.row_ref(r)
        rc, o = ed("show", ref)
        check("edit: show a row", rc == 0 and "group:     G7.1 " in o and "ease/risk: {} / {}".format(r["ease"], r["risk"]) in o, o)
        w = fake.writes
        rc, o = ed("set", ref, "--ease", "L", "--risk", "H", "--note", "a new note", "--dry-run")
        check("edit: set --dry-run writes nothing", rc == 0 and fake.writes == w and "would" in o, o)
        rc, o = ed("set", ref, "--ease", "L", "--risk", "H", "--note", "a new note")
        f = regen()
        check("edit: set scores and note show in the generated file",
              rc == 0 and "| {} | {} | L | H | a new note |".format(ref, r["title"]) in f, o)
        rc, o = ed("set", ref, "--group", "G8.1", "--top")
        f = regen()
        g8 = f.split("### G8.1 ", 1)[1].split("\n### ", 1)[0]
        first = [l for l in g8.split("\n") if R.ROW_RE.match(l)][0]
        check("edit: --group moves the row to another group, --top first in it",
              rc == 0 and first.startswith("| {} |".format(ref)) and "| {} |".format(ref) not in f.split("### G7.1 ", 1)[1].split("\n### ", 1)[0], o + first)
        other = g81["rows"][1]
        rc, o = ed("set", ref, "--after", R.row_ref(other))
        g8 = regen().split("### G8.1 ", 1)[1].split("\n### ", 1)[0]
        refs = [R.cells(l)[0] for l in g8.split("\n") if R.ROW_RE.match(l)]
        check("edit: --after places it after another row of its group",
              rc == 0 and refs.index(ref) == refs.index(R.row_ref(other).replace("FW ", "FW ")) + 1, o + repr(refs))
        rc, o = ed("set", ref, "--wave", "3")
        check("edit: a wave that is not the group's is refused", rc == 1 and "a row's wave is its group's" in o, o)
        rc, o = ed("set", ref, "--title", "a shorter title", "--private")
        f = regen()
        rc2, o2 = ed("show", ref)
        check("edit: --title and --private", "| {} | a shorter title |".format(ref) in f and "private:   yes" in o2
              and "title:     a shorter title" in o2, o + o2)
        rc, o = ed("set", ref, "--no-title", "--not-private")
        rc2, o2 = ed("show", ref)
        check("edit: --no-title and --not-private undo them", "private:   no" in o2 and "title:     — (Forgejo's)" in o2, o2)
        rc, o = ed("set", ref, "--group", "none")
        check("edit: --group none takes it off the roadmap", "| {} |".format(ref) not in regen().split("\n## Next release\n")[0], o)

        rc, o = ed("item", "add", "decision", "#D99", "Is this a test?", "nothing", "--top")
        f = regen()
        dec = f.split("### Decisions", 1)[1].split("\n### ", 1)[0]
        drows = [l for l in dec.split("\n") if l.startswith("| ") and not l.startswith(("| #", "|--")) or l.startswith("| #D")]
        check("edit: item add puts a decision at the top", rc == 0 and drows and drows[0].startswith("| #D99 | Is this a test? | nothing |"), o + dec[:300])
        rc, o = ed("item", "add", "decision", "#D99", "again")
        check("edit: item add refuses a key that exists", rc == 1, o)
        rc, o = ed("item", "set", "#D99", "Waits on=the operator")
        rc2, o2 = ed("item", "close", "#D99")
        f = regen()
        check("edit: item set and close", "| ✅ #D99 | Is this a test? | the operator |" in f, o + o2)
        last = model["planning"]["decision"][-1][0].replace("✅ ", "")
        rc, o = ed("item", "move", "#D99", "--after", last)
        dec = regen().split("### Decisions", 1)[1].split("\n### ", 1)[0]
        keys = [R.cells(l)[0].replace("✅ ", "") for l in dec.split("\n") if l.startswith("| ") and not l.startswith(("| # |", "|--"))]
        check("edit: item move --after the last decision", rc == 0 and keys[-1] == "#D99", o + repr(keys))
        rc, o = ed("item", "show", "#D99")
        check("edit: item show", rc == 0 and "Waits on: the operator" in o, o)
        rc, o = ed("next", "--text", "A test release: the CLI works.")
        f = regen()
        rc2, o2 = ed("next")
        check("edit: next sets and prints the Next release text",
              "<!-- next-release summary -->\nA test release: the CLI works.\n<!-- /next-release summary -->" in f
              and o2.strip() == "A test release: the CLI works.", o + o2)
        rc, o = ed("show", "#99999")
        check("edit: an unknown row is an error", rc == 1 and "no task for #99999" in o, o)
    finally:
        srv.shutdown()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--file", default=os.path.join(HERE, "..", "ROADMAP.md"))
    ap.add_argument("--keep")
    a = ap.parse_args()
    text = open(a.file, encoding="utf-8").read()
    tmp = a.keep or tempfile.mkdtemp(prefix="roadmap-rt.")
    os.makedirs(tmp, exist_ok=True)
    src = os.path.join(tmp, "ROADMAP.orig.md")
    shutil.copy(a.file, src)

    baseline = R.render(R.model_for_render(R.parse(text)))
    check("parse and render agree: render(parse(render(parse(file)))) is stable",
          R.render(R.model_for_render(R.parse(baseline))) == baseline)

    fake, srv, url = start(text)
    try:
        rc, out = run("roadmap-seed.py", url, RW, "--file", src, "--dry-run")
        check("seed --dry-run succeeds and writes nothing", rc == 0 and fake.writes == 0, out)
        rc, out = run("roadmap-seed.py", url, RW, "--file", src)
        check("seed succeeds", rc == 0, out)
        print("     " + out.strip().replace("\n", "\n     "))
        writes = fake.writes
        rc, out = run("roadmap-seed.py", url, RW, "--file", src)
        check("a second seed changes nothing", rc == 0 and fake.writes == writes and "0 changes" in out, out)
        check("the seed places no two tasks of a view at the same position", fake.recalcs == 0,
              "{} recalculations".format(fake.recalcs))
        check("the seed shares Roadmap with the relay's team, read and write",
              fake.shares.get(project_id(fake, "Roadmap")) == [dict(TEAM, permission=1)],
              repr(fake.shares.get(project_id(fake, "Roadmap"))))
        check("issue labels kept (bug)", sum(1 for t in fake.tasks.values()
                                             if "bug" in [l["title"] for l in t["labels"] or []]) > 10)

        gen = os.path.join(tmp, "ROADMAP.generated.md")
        rc, out = run("roadmap-generate.py", url, RO, "--file", gen)
        check("generate with the read-only token succeeds", rc == 0, out)
        got = open(gen, encoding="utf-8").read()
        d = list(difflib.unified_diff(baseline.split("\n"), got.split("\n"), "parse+render", "generated", lineterm="", n=1))
        check("generated == parse+render of ROADMAP.md (nothing lost in Vikunja)", not d, "\n".join(d[:60]))

        diff = list(difflib.unified_diff(text.split("\n"), got.split("\n"), "ROADMAP.md", "generated", lineterm="", n=0))
        with open(os.path.join(tmp, "roundtrip.diff"), "w") as fh:
            fh.write("\n".join(diff) + "\n")
        changed = [l for l in diff if l[:1] in "+-" and not l.startswith(("+++", "---"))]
        why = {}
        unknown = []
        for l in changed:
            for rx, reason in KNOWN:
                if rx.match(l[1:]):
                    why.setdefault(reason, []).append(l)
                    break
            else:
                unknown.append(l)
        check("every difference from ROADMAP.md is a known one", not unknown, "\n".join(unknown[:30]))
        print("     remaining differences from ROADMAP.md ({} lines changed):".format(len(changed)))
        for reason, ls in why.items():
            print("     - " + reason)
            for l in ls:
                print("         " + (l[:150] + "…" if len(l) > 150 else l))

        # the relay rewrites a task's text above the note
        t = next(t for t in fake.tasks.values() if t["title"].startswith("#930 "))
        t["description"] = "<p>rewritten by the mirror</p>" + t["description"][t["description"].index(R.NOTE_MARK):]
        rc, out = run("roadmap-generate.py", url, RO, "--file", gen, "--check")
        check("the relay's rewrite keeps the note: file unchanged", rc == 0 and "unchanged" in out, out)

        # the Community row of today's file is on its task in tappaas/Community
        c36 = [t for t in tasks_in(fake, "tappaas/Community") if t["title"].startswith("#36 ")]
        check("Community#36 is seeded on its task in tappaas/Community",
              len(c36) == 1 and any(x.startswith("group: G6.1 ") for x in labels_of(c36[0]))
              and not any(x.startswith("release: ") for x in labels_of(c36[0]))
              and all(any(x.startswith("release: ") for x in labels_of(t)) and not
                      any(x.startswith("group: G6.1 ") for x in labels_of(t))
                      for t in tasks_in(fake, "tappaas/TAPPaaS") if t["title"].startswith("#36 ")))

        # --cut, against roadmap-cut.py on the same file
        before = fake.writes
        version, _ = next_cut(baseline)
        rc, out = run("roadmap-generate.py", url, RO, "--file", gen, "--cut", version, "--date", CUT_DATE)
        check("--cut with the read-only token fails and writes nothing", rc != 0 and fake.writes == before, out)
        cut_against_roadmap_cut("today", url, gen, baseline, tmp)
        w = fake.writes
        rc, out = run("roadmap-generate.py", url, RW, "--file", gen, "--cut", version, "--date", CUT_DATE)
        check("a second --cut {} changes nothing".format(version),
              rc == 0 and fake.writes == w and "unchanged" in out, out)
    finally:
        srv.shutdown()

    # rows without a task
    fake, srv, url, src, out, g = seed_and_generate(text, tmp, "missing", skip={415, 83, 917})
    try:
        check("rows without a task are reported", "#415 (G7.1)" in out and "FW #83 (G8.3)" in out
              and "#917 (Release 2.4)" in out, out)
        check("and their mirrored task is not created", not any(
            t["title"].startswith(("#415 ", "#83 ", "#917 ")) for t in tasks_in(fake, "tappaas/TAPPaaS")))
        kept = [t for t in tasks_in(fake, "Roadmap") if R.ROW_LABEL in labels_of(t)]
        check("a wave's rows are kept in Roadmap, a release's is not",
              sorted(t["title"].split(" ")[0] for t in kept) == ["#415", "#83"], [t["title"] for t in kept])
        same("rows without a task: the file comes back the same (a release keeps its row as text)", baseline, g)
        writes = fake.writes
        rc, out = run("roadmap-seed.py", url, RW, "--file", src)
        check("rows without a task: a second seed changes nothing", rc == 0 and fake.writes == writes, out)
    finally:
        srv.shutdown()

    # another repo's rows: today's Community#36 (a wave), its task missing, then the mirror arrives
    fake, srv, url, src, out, g = seed_and_generate(text, tmp, "community-no-task", skip={("Community", 36)})
    try:
        check("Community: a missing task is reported", "Community#36 (G6.1)" in out, out)
        kept = [t for t in tasks_in(fake, "Roadmap") if R.ROW_LABEL in labels_of(t)]
        check("Community: the row is kept in Roadmap with its labels",
              len(kept) == 1 and kept[0]["title"].startswith("Community#36 unifi-os:")
              and {"ease: L", "risk: L"} <= set(labels_of(kept[0]))
              and any(x.startswith("group: G6.1 ") for x in labels_of(kept[0])),
              [(t["title"], labels_of(t)) for t in kept])
        check("Community: nothing made in tappaas/Community", tasks_in(fake, "tappaas/Community") == [])
        same("Community, task missing: the file comes back the same", baseline, g)
        title, done = issues_in(text)[("Community", 36)]
        mirror(fake, project_id(fake, "tappaas/Community"), "Community", 36, title, done)
        rc, out = run("roadmap-seed.py", url, RW, "--file", src)
        check("Community: once mirrored, a seed deletes the kept row", rc == 0 and "1 kept row deleted" in out
              and not [t for t in tasks_in(fake, "Roadmap") if R.ROW_LABEL in labels_of(t)], out)
        gen = os.path.join(tmp, "community-mirrored.md")
        rc, out = run("roadmap-generate.py", url, RO, "--file", gen)
        same("Community, mirrored later: the file comes back the same", baseline, open(gen, encoding="utf-8").read())
    finally:
        srv.shutdown()

    fake, srv, url, src, out, g = seed_and_generate(text, tmp, "community-no-project", no_project={"Community"})
    try:
        check("Community: a missing project is reported", "no project 'tappaas/Community'" in out
              and "Community#36 (G6.1)" in out, out)
        check("Community: the project is not made", not any(p["title"] == "tappaas/Community"
                                                            for p in fake.projects.values()))
        same("Community, project missing: the file comes back the same", baseline, g)
    finally:
        srv.shutdown()

    # Community rows in a release section and a done one in a wave, cut against roadmap-cut.py
    lines = text.split("\n")
    i = next(i for i, l in enumerate(lines) if l.startswith("| Community#36 |"))
    lines.insert(i + 1, "| ✅ Community#8 | a Community fix done in a wave | L | L | **Closed** in Community |")
    j = next(i for i, l in enumerate(lines) if l.startswith("| ✅ #949 |"))
    lines.insert(j + 1, "| ✅ Community#7 | a Community fix a release carried | M | L | released |")
    text2 = "\n".join(lines)
    base2 = R.render(R.model_for_render(R.parse(text2)))
    fake, srv, url, src, out, g = seed_and_generate(text2, tmp, "community-release")
    try:
        same("Community rows in a wave and a release: the file comes back the same", base2, g)
        rel = [l for l in fake.labels.values() if l["title"].startswith("release: 2.5 ")]
        check("Community: the release's frame names {{5:Community#7}}",
              len(rel) == 1 and "{{5:Community#7}}" in rel[0]["description"])
        cut, version = cut_against_roadmap_cut("community-release", url, os.path.join(tmp, "community-release.md"),
                                               base2, tmp)
        sec = cut.split("## Release " + version + " ", 1)[1].split("\n## Release ", 1)[0]
        check("Community: the done wave row moved into the new release",
              "| ✅ Community#8 | a Community fix done in a wave" in sec)
    finally:
        srv.shutdown()

    fake, srv, url, src, out, g = seed_and_generate(text2, tmp, "community-release-no-project",
                                                    no_project={"Community"})
    try:
        same("Community rows, project missing: the file comes back the same (the release's row as text)", base2, g)
    finally:
        srv.shutdown()

    titles_section(text, tmp)
    release_rename_section(text, tmp)
    left_the_file_section(text, tmp)
    public_section(text, tmp)
    edit_section(text, tmp)

    class _Projects:
        def projects(self):
            return [{"id": 1, "title": "tappaas"}, {"id": 2, "title": "tappaas/TAPPaaS"},
                    {"id": 3, "title": "TAPPaaS/Roadmap"}, {"id": 4, "title": "other/TAPPaaS"},
                    {"id": 5, "title": "Roadmap"}]
    rp = R.repo_projects(_Projects(), "TAPPaaS/TAPPaaS")
    check("repo projects: the organisation matched without regard to case",
          {k: v["id"] for k, v in rp.items()} == {"": 2, "Roadmap": 3}, repr(rp))

    print("files in " + tmp)
    if not a.keep and not fails:
        shutil.rmtree(tmp)
    print("FAILED: %s" % fails if fails else "ALL PASSED")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
