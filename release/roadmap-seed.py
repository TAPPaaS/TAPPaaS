#!/usr/bin/env python3
"""roadmap-seed.py — write today's ROADMAP.md into Vikunja, once (ADR-053 D11).

    roadmap-seed.py [--file ROADMAP.md] [--url URL] [--token-file F] [--repo-project tappaas/TAPPaaS]
                    [--roadmap-project Roadmap] [--dry-run] [--verbose]

It writes, from ROADMAP.md (see roadmap_vikunja.py for the layout in Vikunja):
  - on each issue row's mirrored task (`#N …` in the repo project — `tappaas/TAPPaaS`, or
    `tappaas/<Repo>` for a row written `<Repo>#N`, the organisation taken from --repo-project):
    labels `ease: X`, `risk: X`,
    `group: …`, `wave: …` (and `release: …` for a row in a release section, `from: future work`
    for an `FW #N` row), a `Roadmap note:` paragraph, and its position in the Table view;
  - labels for every wave, group and release with their texts, and `release: next`;
  - the project `Roadmap` with a task per decision, gate, ADR still to write, housekeeping item and
    parked row, shared (read and write) with the teams the main repo's project is shared with, or its
    parent's (the relay shares the organisation's project) — the relay's team (--no-share leaves
    sharing alone);
  - a `Roadmap title:` paragraph on a task whose Forgejo title differs from the row's short title,
    so the generated file keeps ROADMAP.md's titles. A `Public:` line and `roadmap: private` (the
    public seed's) are kept.
A row that left the file takes the roadmap's labels off its task, and a planning item that left
it is deleted (unless a release carries it), so a rerun brings Vikunja level with the file.
A row whose issue has no task (or whose repo has no project) is reported and the mirrored task is
not created: in a wave the row is kept as a `roadmap: row` task in `Roadmap` (deleted again by the
seed once the mirrored task exists); in a release section it stays in the release's frame as text. Running it again changes only what differs (idempotent), so it can run once
more after the go-live pull. --dry-run reads Vikunja and writes nothing.

The token comes from --token-file or VIKUNJA_TOKEN, the URL from --url or VIKUNJA_URL.
Exit 0 on success, 1 on an error, 2 on bad arguments.
"""

import argparse
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import roadmap_vikunja as R  # noqa: E402


def say(m):
    print("roadmap-seed: " + m)


class Seeder:
    def __init__(self, vk, dry, verbose):
        self.vk, self.dry, self.verbose = vk, dry, verbose
        self.changes = 0
        self.report = []
        self.moves, self.occ = {}, {}
        self.next_fake = -1

    def write(self, what, fn, *a):
        self.changes += 1
        if self.verbose or self.dry:
            say(("would " if self.dry else "") + what)
        if self.dry:
            return None
        return fn(*a)

    # labels
    def load_labels(self):
        self.labels = self.vk.labels()

    def label(self, title, desc=None):
        """The label's id, made or its text brought in line (desc None: leave the text alone)."""
        lab = self.labels.get(title)
        if lab is None:
            got = self.write("make label {!r}".format(title), self.vk.create_label, title, desc or "")
            if got is None:
                got = {"id": self.next_fake, "title": title, "description": desc or ""}
                self.next_fake -= 1
            self.labels[title] = got
            return got["id"]
        if desc is not None and (lab.get("description") or "") != desc:
            lab = dict(lab, description=desc)
            self.write("update the text of label {!r}".format(title), self.vk.update_label, lab)
            self.labels[title] = lab
        return lab["id"]

    def set_task_labels(self, t, want):
        """Managed labels on task t become exactly `want` (titles); others stay."""
        have = {l["title"]: l["id"] for l in t["labels"]}
        for title in want:
            if title not in have:
                lid = self.label(title)
                self.write("label {!r} on {!r}".format(title, t["title"]), self.vk.add_label, t["id"], lid)
        for title, lid in have.items():
            if title.startswith(R.MANAGED) and title not in want and title not in R.KEPT:
                self.write("take label {!r} off {!r}".format(title, t["title"]), self.vk.remove_label, t["id"], lid)

    def occupy(self, view, tasks):
        """Remember where every task of a view is, so moves never land on a taken position."""
        self.occ.setdefault(view, {}).update({t["id"]: float(t.get("position") or 0) for t in tasks})

    def set_position(self, t, view, pos):
        """Queue a move; flush_positions() makes them, a view at a time."""
        self.moves.setdefault(view, []).append((t, float(pos)))

    def flush_positions(self):
        """Vikunja renumbers a whole view when a task is put on a position another holds, so a
        block shifting in place (a row added or gone) would land on its own neighbours: when any
        target is taken, the moving tasks go to a temporary place first, then to their own."""
        for view, moves in self.moves.items():
            need = [(t, p) for t, p in moves if float(t.get("position") or 0) != p]
            if not need:
                continue
            occ = self.occ.get(view, {})
            clash = any(abs(q - p) < 1 for t, p in need for tid, q in occ.items() if tid != t["id"])
            if clash:
                for t, _ in need:
                    self.write("move {!r} aside".format(t["title"]), self.vk.set_position, t["id"], view,
                               R.TEMP_BASE + t["id"])
            for t, p in need:
                self.write("position {} for {!r}".format(p, t["title"]), self.vk.set_position, t["id"], view, p)
        self.moves = {}


def wave_and_group_labels(model):
    """{n: (title, desc)}, {code: (title, desc)} for the waves listed and those only in releases."""
    waves, groups = {}, {}
    for w in model["waves"]:
        waves[w["n"]] = ("wave: {} {}".format(w["n"], w["name"]), R.wave_desc(w["intro"], w["rule"]))
        for g in w["groups"]:
            groups[g["code"]] = ("group: {} {}".format(g["code"], g["name"]), R.group_desc(g["score"], g["intro"]))
    for rel in model["releases"]:                         # newest first, as in the file
        body = rel["body"]
        for i, l in enumerate(body):
            m = re.match(r"^### Wave (\d+) — (.*)$", l)
            if m and int(m.group(1)) not in waves:
                waves[int(m.group(1))] = ("wave: {} {}".format(m.group(1), m.group(2)), "")
            m = R.REL_GROUP_RE.match(l)
            if m and m.group(2) not in groups:
                rest = m.group(3)
                sm = R.SCORE_RE.match(rest)
                name, score = (sm.group(1), sm.group(2)) if sm else (rest, None)
                intro, j = [], i + 1
                while j < len(body) and not body[j].strip():
                    j += 1
                while j < len(body) and body[j].strip() and not body[j].startswith(("|", "#", "<")):
                    intro.append(body[j])
                    j += 1
                groups[m.group(2)] = ("group: {} {}".format(m.group(2), name),
                                      R.group_desc(score, intro, R.LEFT_MARK + "."))
    return waves, groups


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--file", default="ROADMAP.md")
    ap.add_argument("--url", default=os.environ.get("VIKUNJA_URL", ""))
    ap.add_argument("--token-file")
    ap.add_argument("--repo-project", default="tappaas/TAPPaaS",
                    help="the main repo's project; `<Repo>#N` rows are in `<org>/<Repo>` beside it")
    ap.add_argument("--roadmap-project", default="Roadmap")
    ap.add_argument("--no-share", action="store_true",
                    help="do not share the Roadmap project with the main repo project's teams")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--verbose", action="store_true")
    a = ap.parse_args(argv)
    token = open(a.token_file).read().strip() if a.token_file else os.environ.get("VIKUNJA_TOKEN", "")
    if not a.url or not token:
        ap.error("give --url (or VIKUNJA_URL) and --token-file (or VIKUNJA_TOKEN)")
    try:
        model = R.parse(open(a.file, encoding="utf-8").read())
        s = seed(R.Vikunja(a.url, token), model, a)
    except (OSError, R.RoadmapError, R.VikunjaError) as e:
        print("roadmap-seed: {}".format(e), file=sys.stderr)
        return 1
    for r in s.report:
        say(r)
    say("{} change{}{}".format(s.changes, "" if s.changes == 1 else "s", " (dry run, nothing written)" if a.dry_run else ""))
    return 0


def seed(vk, model, a):
    s = Seeder(vk, a.dry_run, a.verbose)
    org = a.repo_project.split("/", 1)[0]
    projects = R.repo_projects(vk, a.repo_project)
    if "" not in projects:
        raise R.RoadmapError("no project {!r} in Vikunja: is the Forgejo link importing?".format(a.repo_project))
    wanted_repos = {r["repo"] for w in model["waves"] for g in w["groups"] for r in g["rows"]}
    for rel in model["releases"]:
        wanted_repos |= {R.parse_issue_row(l)["repo"] for l in rel["body"] if R.ROW_RE.match(l)}
    by_key, view_of, no_project = {}, {}, []
    for repo in sorted(wanted_repos | {""}):
        proj = projects.get(repo)
        if proj is None:
            no_project.append("{}/{}".format(org, repo))
            continue
        view = vk.table_view(proj["id"])
        ptasks = vk.tasks(proj["id"], view)
        s.occupy(view, ptasks)
        for t in ptasks:
            n = R.task_number(t["title"])
            if n is not None and (repo, n) not in by_key:
                by_key[(repo, n)] = t
                view_of[t["id"]] = view
    s.load_labels()

    waves, groups = wave_and_group_labels(model)
    for n, (title, desc) in sorted(waves.items()):
        s.label(title, desc)
    for code, (title, desc) in sorted(groups.items(), key=lambda kv: R.group_key(kv[0])):
        s.label(title, desc)
    s.label(R.NEXT_LABEL, R.paras_to_html(model["next"]))

    # every issue row: the first row of an issue owns its task; later rows stay text. A row in a
    # wave with no task is kept as a `roadmap: row` task in the Roadmap project (`kept`).
    want, owner, missing, ticks, titles, fw, kept, stale = {}, {}, [], [], 0, [], {}, []

    def row_labels(row, labels):
        labels = list(labels)
        if row["fw"]:
            labels.append(R.FW_LABEL)
        if row["ease"]:
            labels.append("ease: " + row["ease"])
        if row["risk"]:
            labels.append("risk: " + row["risk"])
        return labels

    def own(row, labels, where, pos=None):
        """True when the row is stored (on its task, or kept): it leaves the release frame's text."""
        nonlocal titles
        k = R.row_key(row)
        t = by_key.get(k)
        if t is None:
            missing.append("{} ({})".format(R.row_ref(row), where))
            if pos is None or k in owner:
                return False
            owner[k] = where
            kept[k] = {"row": row, "labels": row_labels(row, labels) + [R.ROW_LABEL], "pos": pos}
            return True
        if k in owner:
            return False
        owner[k] = where
        if row["fw"]:
            fw.append(R.row_ref(row))
        # ROADMAP.md's short title is kept as `Roadmap title:` when Forgejo's differs (D11 item 8)
        title = None
        if t["title"] != "#{} {}".format(row["num"], row["title"]):
            titles += 1
            title = row["title"]
            if a.verbose:
                say("title differs for {}: {!r} / {!r}".format(R.key_ref(k), row["title"], t["title"]))
        want[k] = {"labels": row_labels(row, labels), "note": row["note"], "title": title, "pos": pos}
        if bool(t.get("done")) != row["done"]:
            ticks.append("{} ({}): {} in ROADMAP.md, {} in Vikunja".format(
                R.key_ref(k), where, "ticked" if row["done"] else "open", "done" if t.get("done") else "open"))
        return True

    pos = 0
    for w in model["waves"]:
        for g in w["groups"]:
            for row in g["rows"]:
                if own(row, [groups[g["code"]][0], waves[w["n"]][0]], g["code"], pos + 1000):
                    pos += 1000

    for rel in model["releases"]:
        rel_label = "release: " + rel["title"][len("Release "):]
        # A release's heading changes when it reaches production (its date): the label of the
        # same version is renamed, not made twice; the tasks carrying it keep it.
        same = rel_label.split(" — ", 1)[0] + " — "
        older = [x for x in s.labels if x.startswith(same) and x != rel_label]
        if rel_label not in s.labels and len(older) == 1:
            lab = dict(s.labels.pop(older[0]), title=rel_label)
            s.write("rename label {!r} to {!r}".format(older[0], rel_label), vk.update_label, lab)
            s.labels[rel_label] = lab
            for t in by_key.values():
                for l in t["labels"]:
                    if l["id"] == lab["id"]:
                        l["title"] = rel_label
        elif older:
            stale.append("{} (beside {!r})".format(", ".join(repr(x) for x in older), rel_label))
        summary, frame = R.split_release_body(rel["body"])
        out, g_code, w_n = [], None, None
        for l in frame or []:
            m = re.match(r"^### Wave (\d+) — ", l)
            if m:
                w_n, g_code = int(m.group(1)), None
            elif l.startswith("### "):
                w_n, g_code = None, None
            m = R.REL_GROUP_RE.match(l)
            if m:
                g_code = m.group(2)
            if R.ROW_RE.match(l):
                row = R.parse_issue_row(l)
                labels = [rel_label]
                if g_code:
                    labels.append(groups[g_code][0])
                    labels.append(waves[R.group_key(g_code)[0]][0])
                if own(row, labels, rel["title"].split(" — ")[0]):
                    out.append("{{{{{}:{}}}}}".format(row["ncols"], R.row_ref(row)))
                    continue
            out.append(l)
        s.label(rel_label, R.release_desc(summary, out if frame else None))

    # a task no row names any more (its row left the file) loses the roadmap's labels
    unlisted = []
    for k, t in by_key.items():
        if k not in want and any(l["title"].startswith(R.MANAGED) and l["title"] not in R.KEPT
                                 for l in t["labels"]):
            s.set_task_labels(t, [])
            unlisted.append(R.key_ref(k))
        # out of the way first: the rows that stay take the positions it held
        if k not in want and float(t.get("position") or 0) < R.PARK_BASE \
                and any(l["title"].startswith(R.MANAGED) for l in t["labels"]):
            s.set_position(t, view_of[t["id"]], R.PARK_BASE + t["id"])
    for k, w in want.items():
        t = by_key[k]
        s.set_task_labels(t, w["labels"])
        b = R.task_block(t.get("description"))
        if b["note"] != w["note"] or b["title"] != w["title"]:
            nt = dict(t, description=R.with_block(t.get("description"), note=w["note"], title=w["title"]))
            s.write("{} on {!r}".format("note" if b["title"] == w["title"] else "note and title", t["title"]),
                    vk.update_task, nt)
        if w["pos"] is not None:
            s.set_position(t, view_of[t["id"]], w["pos"])

    # the Roadmap project
    rp = vk.project_by_title(a.roadmap_project)
    if rp is None:
        rp = s.write("make project {!r}".format(a.roadmap_project), vk.create_project, a.roadmap_project,
                     "The roadmap's planning items (ADR-053 D11). ROADMAP.md is generated from Vikunja.")
    rview = vk.table_view(rp["id"]) if rp else None
    # Roadmap is shared with the teams the main repo's project is shared with (the relay's team)
    shared = []
    if rp and not a.no_share:
        have = {x.get("id") for x in (vk.project_teams(rp["id"]) if rp.get("id", 0) > 0 else [])}
        # the relay shares the organisation's parent project, so look up the parents too
        by_id, src, teams = {p["id"]: p for p in vk.projects()}, projects[""], []
        while src and not teams:
            teams = vk.project_teams(src["id"])
            src = by_id.get(src.get("parent_project_id") or 0)
        for team in teams:
            if team.get("id") not in have:
                s.write("share {!r} with team {!r}".format(a.roadmap_project, team.get("name")),
                        vk.share_project, rp["id"], team["id"], 1)
                shared.append(team.get("name") or str(team.get("id")))
    existing, kept_tasks = {}, {}
    rtasks = vk.tasks(rp["id"], rview) if rp else []
    s.occupy(rview, rtasks)
    for t in rtasks:
        sec = R.roadmap_section(t)
        if sec in R.PLANNING_COLS:
            vals = R.columns_from_html(R.PLANNING_COLS[sec], t.get("description"))
            existing.setdefault((sec, R.planning_key(sec, vals)), t)
        elif sec == "row" and R.task_ref(t["title"]):
            kept_tasks.setdefault(R.task_ref(t["title"]), t)

    # What leaves the Roadmap project goes before anything is placed (a position freed while its
    # holder still exists makes Vikunja renumber the whole view): kept rows whose mirrored task
    # exists now or whose row left the file, and planning items no longer in the file, unless a
    # release carries them ({{parked:…}}).
    def bare(v):
        v = list(v)
        return [v[0][2:] if v[0].startswith("✅ ") else v[0]] + v[1:]
    listed = {(key, R.planning_key(key, bare(v))) for key, *_ in R.PLANNING for v in model["planning"][key]}
    retired = [t for k, t in kept_tasks.items() if k in by_key]
    for t in retired:
        s.write("delete the kept row {!r}: its mirrored task exists now".format(t["title"]), vk.delete_task, t["id"])
        s.occ.get(rview, {}).pop(t["id"], None)
    gone = [t for k, t in kept_tasks.items() if k not in by_key and k not in kept]
    gone += [t for k, t in existing.items()
             if k not in listed and not any(re.match(r"^release: \d", x) for x in R.task_label_titles(t))]
    for t in gone:
        s.write("delete Roadmap task {!r}: no longer in ROADMAP.md".format(t["title"]), vk.delete_task, t["id"])
        s.occ.get(rview, {}).pop(t["id"], None)

    # rows kept in the Roadmap project
    s.label(R.ROW_LABEL)
    for k, kr in kept.items():
        row = kr["row"]
        title = "{}#{} {}".format(row["repo"], row["num"], row["title"])
        t = kept_tasks.get(k)
        if t is None:
            t = s.write("keep {} as a Roadmap task".format(R.row_ref(row)), vk.create_task, rp["id"] if rp else 0,
                        title, R.note_html(row["note"]), row["done"])
            if t is None:
                continue
            t["labels"] = t.get("labels") or []
        elif t["title"] != title or R.task_note(t.get("description")) != row["note"] \
                or bool(t.get("done")) != row["done"]:
            t = dict(t, title=title, description=R.with_note(t.get("description"), row["note"]), done=row["done"])
            s.write("update the kept row {}".format(R.row_ref(row)), vk.update_task, t)
        s.set_task_labels(t, kr["labels"])
        s.set_position(t, rview, kr["pos"])
    rpos, made = 0, 0
    for key, _, _, cols in R.PLANNING:
        s.label("roadmap: " + key)
        for vals in model["planning"][key]:
            vals = list(vals)
            done = vals[0].startswith("✅ ")
            if done:
                vals[0] = vals[0][2:]
            desc = R.columns_html(cols, vals)
            title = R.planning_title(key, vals)
            rpos += 1000
            t = existing.get((key, R.planning_key(key, vals)))
            if t is None:
                made += 1
                t = s.write("make Roadmap task {!r}".format(title), vk.create_task, rp["id"] if rp else 0,
                            title, desc, done)
                if t is None:
                    continue
                t["labels"] = t.get("labels") or []
            elif t["title"] != title or (t.get("description") or "") != desc or bool(t.get("done")) != done:
                t = dict(t, title=title, description=desc, done=done)
                s.write("update Roadmap task {!r}".format(title), vk.update_task, t)
            s.set_task_labels(t, ["roadmap: " + key])
            s.set_position(t, rview, R.PLANNING_BASE + rpos)

    if gone:
        s.report.append("{} planning item{} no longer in ROADMAP.md, deleted: {}".format(
            len(gone), "" if len(gone) == 1 else "s", ", ".join(t["title"] for t in gone)))
    if unlisted:
        s.report.append("{} task{} no row names any more lost the roadmap's labels: {}".format(
            len(unlisted), "" if len(unlisted) == 1 else "s", ", ".join(unlisted)))
    s.report.append("{} issue rows on {} tasks; {} Roadmap tasks ({} new)".format(
        len(want), len(want), rpos // 1000, made))
    if fw:
        s.report.append("FW rows, seeded on the issue's task with `{}`: {}".format(R.FW_LABEL, ", ".join(fw)))
    for p in no_project:
        s.report.append("no project {!r} in Vikunja: its rows have no task".format(p))
    if missing:
        s.report.append("{} row{} with no mirrored task, not created: {}".format(
            len(missing), "" if len(missing) == 1 else "s", ", ".join(missing)))
    if kept:
        s.report.append("kept in {!r} as `{}` tasks (rows in a wave): {}".format(
            a.roadmap_project, R.ROW_LABEL, ", ".join(R.row_ref(kr["row"]) for kr in kept.values())))
    if retired:
        s.report.append("{} kept row{} deleted: the mirrored task exists now".format(
            len(retired), "" if len(retired) == 1 else "s"))
    for t in ticks:
        s.report.append("tick differs: " + t)
    if titles:
        s.report.append("{} task title{} differ from ROADMAP.md; kept as `Roadmap title:`".format(
            titles, "" if titles == 1 else "s"))
    for x in stale:
        s.report.append("a second label for one release, left as it is (the generator uses the one with "
                        "tasks; delete the other in Vikunja): " + x)
    if shared:
        s.report.append("{!r} shared with {}".format(a.roadmap_project, ", ".join(shared)))
    s.flush_positions()
    return s


if __name__ == "__main__":
    sys.exit(main())
