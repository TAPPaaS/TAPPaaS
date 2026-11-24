#!/usr/bin/env python3
"""roadmap-edit.py — edit the roadmap in Vikunja (ADR-053 D11, go-live item 5).

    roadmap-edit.py show <ref>
    roadmap-edit.py set <ref> [--ease L|M|H] [--risk L|M|H] [--note TEXT] [--group Gx.y|none]
                              [--wave N] [--title TEXT|--no-title] [--private|--not-private]
                              [--top | --after <ref> | --before <ref>]
    roadmap-edit.py item add <section> <value>... [--done] [--top | --after <item> | --before <item>]
    roadmap-edit.py item set <item> <Column>=<value>...
    roadmap-edit.py item move <item> (--top | --after <item> | --before <item>)
    roadmap-edit.py item close <item> [--reopen]
    roadmap-edit.py item show <item>
    roadmap-edit.py next [--text TEXT | --file F]          (no option: print it)

What sessions and people use instead of editing ROADMAP.md by hand. A <ref> is an issue row:
`#N` (the main repo, TAPPaaS/TAPPaaS), `Community#36` (another repo of the organisation). An
<item> is a planning item in the project `Roadmap`: its key — the first column (`#D3`, `G2.1`,
`ADR-055`, `#412` for a parked row) or a housekeeping item's title — or `id:<task id>`. Sections:
decision, gate, adr, housekeeping, parked; give the values in the section's column order
(decision: #, Question, Waits on; gate: Wave · group, Still open; adr: ADR, Covers, Gates;
housekeeping: Item; parked: #, Issue, Unpark when).

`set` on a row:
  --ease, --risk     the labels `ease: X`, `risk: X`;
  --note             the row's `Roadmap note:` (at most two lines, 200 characters, by the rules);
  --group            moves the row into a group (labels `group: …` and its wave's `wave: …`, at the
                     group's end unless placed); `none` takes it off the roadmap. The group's label
                     must exist (groups are made by the seed, or by hand in Vikunja);
  --wave             a row's wave is its group's: accepted only when it agrees with the group;
  --title            the row's short title, kept as `Roadmap title:`; --no-title goes back to Forgejo's;
  --private          the label `roadmap: private` (left out of the public copy); --not-private removes it;
  --top/--after/--before  its place in its group (its position in the project's Table view).
Done or open follows the issue (close it on the forge); a planning item's tick is `item close`.

Every command takes --dry-run (say what would change, write nothing). The token is the roadmap
writer's (--token-file, or VIKUNJA_TOKEN; the URL from --url or VIKUNJA_URL). Stdlib only.
Exit 0 on success, 1 on an error, 2 on bad arguments.
"""

import argparse
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import roadmap_vikunja as R  # noqa: E402

REL_LABEL_RE = re.compile(r"^release: \d+(?:\.\d+)* — ")
REF_RE = re.compile(r"^(" + R.REPO + r")?#(\d+)$")
STEP = 1000.0


def say(m):
    print("roadmap-edit: " + m)


class Fail(Exception):
    pass


class Roadmap:
    def __init__(self, vk, a):
        self.vk, self.a, self.dry = vk, a, a.dry_run
        self.changes = 0

    def write(self, what, fn, *args):
        self.changes += 1
        say(("would " if self.dry else "") + what)
        return None if self.dry else fn(*args)

    # ── loading ──────────────────────────────────────────────────────────────────────────────
    def load_rows(self):
        vk = self.vk
        self.projects = R.repo_projects(vk, self.a.repo_project)
        if "" not in self.projects:
            raise Fail("no project {!r} in Vikunja".format(self.a.repo_project))
        self.by_key, self.view_of = {}, {}
        for repo, proj in sorted(self.projects.items()):
            view = vk.table_view(proj["id"])
            for t in vk.tasks(proj["id"], view):
                n = R.task_number(t["title"])
                if n is not None and (repo, n) not in self.by_key:
                    self.by_key[(repo, n)] = t
                    self.view_of[t["id"]] = view
        self.load_roadmap()
        for t in self.rtasks:                            # rows kept in Roadmap (their task is missing)
            k = R.task_ref(t["title"])
            if R.roadmap_section(t) == "row" and k and k not in self.by_key:
                self.by_key[k] = t
                self.view_of[t["id"]] = self.rview

    def load_roadmap(self):
        self.rp = self.vk.project_by_title(self.a.roadmap_project)
        if self.rp is None:
            raise Fail("no project {!r} in Vikunja (roadmap-seed.py makes it)".format(self.a.roadmap_project))
        self.rview = self.vk.table_view(self.rp["id"])
        self.rtasks = self.vk.tasks(self.rp["id"], self.rview)

    def load_labels(self):
        self.labels = self.vk.labels()

    def row(self, ref):
        m = REF_RE.match(ref)
        if not m:
            raise Fail("{!r} is not a row reference (#N or <Repo>#N)".format(ref))
        k = (m.group(1) or "", int(m.group(2)))
        if k[0] and k[0] not in self.projects:
            raise Fail("no project {}/{} in Vikunja".format(self.a.repo_project.split("/")[0], k[0]))
        t = self.by_key.get(k)
        if t is None:
            raise Fail("no task for {} (is the issue mirrored?)".format(ref))
        return k, t

    def label(self, title, desc=""):
        lab = self.labels.get(title)
        if lab is None:
            lab = self.write("make label {!r}".format(title), self.vk.create_label, title, desc) \
                or {"id": -len(self.labels) - 1, "title": title, "description": desc}
            self.labels[title] = lab
        return lab

    def set_labels(self, t, add=(), drop_prefixes=(), drop=()):
        """Labels on task t: those starting with a drop prefix (or named in drop) go, unless wanted."""
        have = {l["title"]: l["id"] for l in t.get("labels") or []}
        for title, lid in have.items():
            if title not in add and (title.startswith(tuple(drop_prefixes)) or title in drop):
                self.write("take {!r} off {!r}".format(title, t["title"]), self.vk.remove_label, t["id"], lid)
        for title in add:
            if title not in have:
                self.write("put {!r} on {!r}".format(title, t["title"]), self.vk.add_label, t["id"],
                           self.label(title)["id"])

    # ── positions ────────────────────────────────────────────────────────────────────────────
    @staticmethod
    def pos(t):
        return float(t.get("position") or 0)

    def place(self, t, siblings, view, top=False, after=None, before=None):
        """A position for t among siblings (ordered tasks of its group or section, t excluded)."""
        sib = sorted((s for s in siblings if s["id"] != t["id"]), key=lambda s: (self.pos(s), s["id"]))
        if top:
            p = self.pos(sib[0]) / 2 if sib and self.pos(sib[0]) > 0 else (self.pos(sib[0]) - STEP if sib else STEP)
        elif after is not None or before is not None:
            anchor = after if after is not None else before
            ids = [s["id"] for s in sib]
            if anchor["id"] not in ids:
                raise Fail("{!r} is not beside it (another group or section)".format(anchor["title"]))
            i = ids.index(anchor["id"])
            if after is not None:
                lo, hi = self.pos(sib[i]), (self.pos(sib[i + 1]) if i + 1 < len(sib) else None)
            else:
                lo, hi = (self.pos(sib[i - 1]) if i > 0 else None), self.pos(sib[i])
            if lo is None:
                p = hi / 2 if hi > 0 else hi - STEP
            elif hi is None:
                p = lo + STEP
            else:
                p = (lo + hi) / 2
        else:
            p = (self.pos(sib[-1]) + STEP) if sib else STEP
        if p != self.pos(t):
            self.write("position {:g} for {!r}".format(p, t["title"]), self.vk.set_position, t["id"], view, p)
        return p

    def group_rows(self, code):
        out = []
        for t in self.by_key.values():
            g = R.label_value(t, "group: ")
            if g and g.split(" ", 1)[0] == code and not any(REL_LABEL_RE.match(x) for x in R.task_label_titles(t)):
                out.append(t)
        return out

    # ── planning items ───────────────────────────────────────────────────────────────────────
    def items(self, section=None):
        out = []
        for t in self.rtasks:
            sec = R.roadmap_section(t)
            if sec in R.PLANNING_COLS and (section is None or sec == section) \
                    and not any(REL_LABEL_RE.match(x) for x in R.task_label_titles(t)):
                out.append(t)
        return out

    def item(self, ref):
        if ref.startswith("id:"):
            tid = int(ref[3:])
            got = [t for t in self.items() if t["id"] == tid]
        else:
            got = []
            for t in self.items():
                sec = R.roadmap_section(t)
                vals = R.columns_from_html(R.PLANNING_COLS[sec], t.get("description"))
                if R.planning_key(sec, vals) == ref or (sec != "housekeeping" and vals[0] == ref):
                    got.append(t)
        if not got:
            raise Fail("no planning item {!r} in {!r}".format(ref, self.a.roadmap_project))
        if len(got) > 1:
            raise Fail("{!r} names {} items; use id:<task id> ({})".format(
                ref, len(got), ", ".join("id:{} {}".format(t["id"], t["title"]) for t in got)))
        return got[0]


# ── commands ─────────────────────────────────────────────────────────────────────────────────
def show_row(rm, ref):
    k, t = rm.row(ref)
    b = R.task_block(t.get("description"))
    titles = R.task_label_titles(t)
    rel = [x for x in titles if REL_LABEL_RE.match(x)]
    print("{} {}".format(R.key_ref(k), t["title"].split(" ", 1)[1] if " " in t["title"] else ""))
    print("  done:      {}".format("yes" if t.get("done") else "no"))
    print("  group:     {}".format(R.label_value(t, "group: ") or "— (not on the roadmap)"))
    print("  wave:      {}".format(R.label_value(t, "wave: ") or "—"))
    print("  ease/risk: {} / {}".format(R.label_value(t, "ease: ") or "–", R.label_value(t, "risk: ") or "–"))
    print("  note:      {}".format(b["note"] or "—"))
    print("  title:     {}".format(b["title"] or "— (Forgejo's)"))
    print("  public:    {}".format("{}#{}".format(*b["public"]) if b["public"] else "—"))
    print("  private:   {}".format("yes" if R.is_private(t) else "no"))
    print("  released:  {}".format(rel[0][len("release: "):] if rel else "no"))
    print("  position:  {:g}".format(rm.pos(t)))
    other = [x for x in titles if not x.startswith(R.MANAGED)]
    if other:
        print("  labels:    {}".format(", ".join(other)))
    print("  task:      {}".format(t["id"]))


def cmd_set(rm, a):
    rm.load_rows()
    rm.load_labels()
    k, t = rm.row(a.ref)
    if R.ROW_LABEL in R.task_label_titles(t):
        say("note: {} is kept in {!r} until its issue is mirrored".format(a.ref, a.roadmap_project))
    add, drop_prefixes, drop = [], [], []
    for flag, prefix in (("ease", "ease: "), ("risk", "risk: ")):
        v = getattr(a, flag)
        if v is not None:
            add.append(prefix + v)
            drop_prefixes.append(prefix)
    code = (R.label_value(t, "group: ") or "").split(" ", 1)[0] or None
    if a.group is not None:
        drop_prefixes += ["group: ", "wave: "]
        if a.group == "none":
            code = None
        else:
            gl = [x for x in rm.labels if x.startswith("group: {} ".format(a.group))]
            if not gl:
                raise Fail("no label for group {} (make the group first)".format(a.group))
            code = a.group
            wl = [x for x in rm.labels if x.startswith("wave: {} ".format(R.group_key(code)[0]))]
            if not wl:
                raise Fail("no label for wave {}".format(R.group_key(code)[0]))
            add += [gl[0], wl[0]]
    if a.wave is not None:
        if code is None or R.group_key(code)[0] != a.wave:
            raise Fail("a row's wave is its group's ({}): move it into a group of wave {} with --group".format(
                code or "no group", a.wave))
    if a.private:
        add.append(R.PRIVATE_LABEL)
    if a.not_private:
        drop.append(R.PRIVATE_LABEL)
    rm.set_labels(t, add, drop_prefixes, drop)
    change = {}
    if a.note is not None:
        if len(a.note) > 200:
            say("warning: the note is {} characters; the rule is at most 200".format(len(a.note)))
        change["note"] = a.note
    if a.title is not None:
        change["title"] = a.title
    if a.no_title:
        change["title"] = None
    if change:
        desc = R.with_block(t.get("description"), **change)
        if desc != (t.get("description") or ""):
            rm.write("{} of {}".format(" and ".join(sorted(change)), a.ref), rm.vk.update_task, dict(t, description=desc))
    moved_group = a.group is not None and a.group != "none" and \
        (R.label_value(t, "group: ") or "").split(" ", 1)[0] != a.group
    if code and (moved_group or a.top or a.after or a.before):
        sib = rm.group_rows(code)
        anchor = rm.row(a.after or a.before)[1] if (a.after or a.before) else None
        rm.place(t, sib, rm.view_of[t["id"]], a.top, anchor if a.after else None, anchor if a.before else None)
    elif a.top or a.after or a.before:
        raise Fail("{} is in no group: give --group to place it".format(a.ref))


def cmd_item(rm, a):
    rm.load_roadmap()
    if a.op == "show":
        t = rm.item(a.item)
        sec = R.roadmap_section(t)
        print("{} (section {}, task {}, {})".format(t["title"], sec, t["id"], "done" if t.get("done") else "open"))
        for c, v in zip(R.PLANNING_COLS[sec], R.columns_from_html(R.PLANNING_COLS[sec], t.get("description"))):
            print("  {}: {}".format(c, v))
        if R.is_private(t):
            print("  private: yes")
        return
    if a.op == "add":
        rm.load_labels()
        if a.section not in R.PLANNING_COLS:
            raise Fail("sections: {}".format(", ".join(R.PLANNING_COLS)))
        cols = R.PLANNING_COLS[a.section]
        vals = list(a.values)
        if len(vals) > len(cols):
            raise Fail("{} has {} columns: {}".format(a.section, len(cols), ", ".join(cols)))
        vals += [""] * (len(cols) - len(vals))
        key = R.planning_key(a.section, vals)
        for t in rm.items(a.section):
            if R.planning_key(a.section, R.columns_from_html(cols, t.get("description"))) == key:
                raise Fail("{} {!r} exists already (task {}): use item set".format(a.section, key, t["id"]))
        title = R.planning_title(a.section, vals)
        t = rm.write("make {} {!r}".format(a.section, title), rm.vk.create_task, rm.rp["id"], title,
                     R.columns_html(cols, vals), bool(a.done))
        lab = rm.label("roadmap: " + a.section)
        if t is None:
            return
        rm.write("put {!r} on {!r}".format(lab["title"], title), rm.vk.add_label, t["id"], lab["id"])
        anchor = rm.item(a.after or a.before) if (a.after or a.before) else None
        t["position"] = 0
        rm.place(t, rm.items(a.section), rm.rview, a.top, anchor if a.after else None, anchor if a.before else None)
        return
    t = rm.item(a.item)
    sec = R.roadmap_section(t)
    cols = R.PLANNING_COLS[sec]
    if a.op == "set":
        vals = R.columns_from_html(cols, t.get("description"))
        for kv in a.assign:
            c, eq, v = kv.partition("=")
            if not eq or c not in cols:
                raise Fail("give <Column>=<value> with a column of {}: {}".format(sec, ", ".join(cols)))
            vals[cols.index(c)] = v
        desc, title = R.columns_html(cols, vals), R.planning_title(sec, vals)
        if desc != (t.get("description") or "") or title != t["title"]:
            rm.write("update {} {!r}".format(sec, title), rm.vk.update_task, dict(t, title=title, description=desc))
    elif a.op == "move":
        if not (a.top or a.after or a.before):
            raise Fail("item move needs --top, --after or --before")
        anchor = rm.item(a.after or a.before) if (a.after or a.before) else None
        rm.place(t, rm.items(sec), rm.rview, a.top, anchor if a.after else None, anchor if a.before else None)
    elif a.op == "close":
        want = not a.reopen
        if bool(t.get("done")) != want:
            rm.write("{} {!r}".format("close" if want else "reopen", t["title"]), rm.vk.update_task, dict(t, done=want))


def cmd_next(rm, a):
    rm.load_labels()
    lab = rm.labels.get(R.NEXT_LABEL)
    if a.text is None and a.file is None:
        print("\n".join(R.paras_to_lines(R.html_paras((lab or {}).get("description")))))
        return
    text = a.text if a.text is not None else open(a.file, encoding="utf-8").read()
    desc = R.paras_to_html(text.strip("\n").split("\n"))
    if lab is None:
        rm.write("make {!r}".format(R.NEXT_LABEL), rm.vk.create_label, R.NEXT_LABEL, desc)
    elif (lab.get("description") or "") != desc:
        rm.write("the text of {!r}".format(R.NEXT_LABEL), rm.vk.update_label, dict(lab, description=desc))


def build_parser():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--url", default=os.environ.get("VIKUNJA_URL", ""))
    ap.add_argument("--token-file")
    ap.add_argument("--repo-project", default="TAPPaaS/TAPPaaS")
    ap.add_argument("--roadmap-project", default="Roadmap")
    ap.add_argument("--dry-run", action="store_true")
    sub = ap.add_subparsers(dest="cmd", required=True)

    def dry(p):                                       # --dry-run after the subcommand too
        p.add_argument("--dry-run", action="store_true", default=argparse.SUPPRESS)

    def placing(p):
        dry(p)
        g = p.add_mutually_exclusive_group()
        g.add_argument("--top", action="store_true")
        g.add_argument("--after")
        g.add_argument("--before")

    p = sub.add_parser("show", help="a row: labels, note, title, public item, position")
    p.add_argument("ref")
    p = sub.add_parser("set", help="change a row")
    p.add_argument("ref")
    p.add_argument("--ease", choices="LMH")
    p.add_argument("--risk", choices="LMH")
    p.add_argument("--note")
    p.add_argument("--group")
    p.add_argument("--wave", type=int)
    t = p.add_mutually_exclusive_group()
    t.add_argument("--title")
    t.add_argument("--no-title", action="store_true")
    v = p.add_mutually_exclusive_group()
    v.add_argument("--private", action="store_true")
    v.add_argument("--not-private", action="store_true")
    placing(p)
    p = sub.add_parser("item", help="planning items in the Roadmap project")
    isub = p.add_subparsers(dest="op", required=True)
    q = isub.add_parser("add")
    q.add_argument("section")
    q.add_argument("values", nargs="+")
    q.add_argument("--done", action="store_true")
    placing(q)
    q = isub.add_parser("set")
    q.add_argument("item")
    q.add_argument("assign", nargs="+", metavar="Column=value")
    dry(q)
    q = isub.add_parser("move")
    q.add_argument("item")
    placing(q)
    q = isub.add_parser("close")
    q.add_argument("item")
    q.add_argument("--reopen", action="store_true")
    dry(q)
    q = isub.add_parser("show")
    q.add_argument("item")
    p = sub.add_parser("next", help="print or set the text of `release: next`")
    g = p.add_mutually_exclusive_group()
    g.add_argument("--text")
    g.add_argument("--file")
    dry(p)
    return ap


def main(argv=None):
    ap = build_parser()
    a = ap.parse_args(argv)
    token = open(a.token_file).read().strip() if a.token_file else os.environ.get("VIKUNJA_TOKEN", "")
    if not a.url or not token:
        ap.error("give --url (or VIKUNJA_URL) and --token-file (or VIKUNJA_TOKEN)")
    rm = Roadmap(R.Vikunja(a.url, token, writes=not a.dry_run), a)
    try:
        if a.cmd == "show":
            rm.load_rows()
            show_row(rm, a.ref)
        elif a.cmd == "set":
            cmd_set(rm, a)
        elif a.cmd == "item":
            cmd_item(rm, a)
        elif a.cmd == "next":
            cmd_next(rm, a)
    except (OSError, Fail, R.RoadmapError, R.VikunjaError) as e:
        print("roadmap-edit: {}".format(e), file=sys.stderr)
        return 1
    if a.cmd != "show" and not (a.cmd == "item" and a.op == "show") \
            and not (a.cmd == "next" and a.text is None and a.file is None):
        say("{} change{}{}".format(rm.changes, "" if rm.changes == 1 else "s", " (dry run, nothing written)" if a.dry_run else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main())
