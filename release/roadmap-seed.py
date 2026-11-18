#!/usr/bin/env python3
"""roadmap-seed.py — write today's ROADMAP.md into Vikunja, once (ADR-053 D11).

    roadmap-seed.py [--file ROADMAP.md] [--url URL] [--token-file F] [--repo-project tappaas/TAPPaaS]
                    [--roadmap-project Roadmap] [--dry-run] [--verbose]

It writes, from ROADMAP.md (see roadmap_vikunja.py for the layout in Vikunja):
  - on each issue row's mirrored task (`#N …` in the repo project): labels `ease: X`, `risk: X`,
    `group: …`, `wave: …` (and `release: …` for a row in a release section, `from: future work`
    for an `FW #N` row), a `Roadmap note:` paragraph, and its position in the Table view;
  - labels for every wave, group and release with their texts, and `release: next`;
  - the project `Roadmap` with a task per decision, gate, ADR still to write, housekeeping item and
    parked row.
A row whose issue has no task is reported and not created; in a release section it stays in the
release's frame as text. Running it again changes only what differs (idempotent), so it can run once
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
            if title.startswith(R.MANAGED) and title not in want:
                self.write("take label {!r} off {!r}".format(title, t["title"]), self.vk.remove_label, t["id"], lid)

    def set_position(self, t, view, pos):
        if float(t.get("position") or 0) != float(pos):
            self.write("position {} for {!r}".format(pos, t["title"]), self.vk.set_position, t["id"], view, pos)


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


def planning_title(key, vals):
    if key == "decision":
        t = "{} {}".format(vals[0], vals[1])
    elif key == "gate":
        t = "Gate {}".format(vals[0])
    elif key == "adr":
        t = "ADR: {}".format(vals[0])
    elif key == "housekeeping":
        m = re.match(r"^\*\*(.+?)\*\*", vals[0])
        t = (m.group(1) if m else vals[0].split("\n")[0]).rstrip(":")
    else:
        t = "{} {}".format(vals[0], vals[1])
    t = re.sub(r"\s+", " ", t)
    return t if len(t) <= 240 else t[:239] + "…"


def planning_key(key, vals):
    return planning_title(key, vals) if key == "housekeeping" else vals[0]


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--file", default="ROADMAP.md")
    ap.add_argument("--url", default=os.environ.get("VIKUNJA_URL", ""))
    ap.add_argument("--token-file")
    ap.add_argument("--repo-project", default="tappaas/TAPPaaS")
    ap.add_argument("--roadmap-project", default="Roadmap")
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
    proj = vk.project_by_title(a.repo_project)
    if not proj:
        raise R.RoadmapError("no project {!r} in Vikunja: is the Forgejo link importing?".format(a.repo_project))
    view = vk.table_view(proj["id"])
    tasks = vk.tasks(proj["id"], view)
    by_num = {}
    for t in tasks:
        n = R.task_number(t["title"])
        if n is not None:
            by_num.setdefault(n, t)
    s.load_labels()

    waves, groups = wave_and_group_labels(model)
    for n, (title, desc) in sorted(waves.items()):
        s.label(title, desc)
    for code, (title, desc) in sorted(groups.items(), key=lambda kv: R.group_key(kv[0])):
        s.label(title, desc)
    s.label(R.NEXT_LABEL, R.paras_to_html(model["next"]))

    # every issue row: the first row of an issue owns its task; later rows stay text
    want, owner, missing, ticks, titles, fw = {}, {}, [], [], 0, []

    def own(row, labels, where):
        nonlocal titles
        n = row["num"]
        t = by_num.get(n)
        if t is None:
            missing.append("{}#{} ({})".format("FW " if row["fw"] else "", n, where))
            return False
        if n in owner:
            return False
        owner[n] = where
        if row["fw"]:
            labels.append(R.FW_LABEL)
            fw.append(n)
        if row["ease"]:
            labels.append("ease: " + row["ease"])
        if row["risk"]:
            labels.append("risk: " + row["risk"])
        want[n] = {"labels": labels, "note": row["note"], "pos": None}
        if bool(t.get("done")) != row["done"]:
            ticks.append("#{} ({}): {} in ROADMAP.md, {} in Vikunja".format(
                n, where, "ticked" if row["done"] else "open", "done" if t.get("done") else "open"))
        if t["title"] != "#{} {}".format(n, row["title"]):
            titles += 1
            if a.verbose:
                say("title differs for #{}: {!r} / {!r}".format(n, row["title"], t["title"]))
        return True

    pos = 0
    for w in model["waves"]:
        for g in w["groups"]:
            for row in g["rows"]:
                if own(row, [groups[g["code"]][0], waves[w["n"]][0]], g["code"]):
                    pos += 1000
                    want[row["num"]]["pos"] = pos

    for rel in model["releases"]:
        rel_label = "release: " + rel["title"][len("Release "):]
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
                    out.append("{{{{{}:{}#{}}}}}".format(row["ncols"], "FW " if row["fw"] else "", row["num"]))
                    continue
            out.append(l)
        s.label(rel_label, R.release_desc(summary, out if frame else None))

    for n, w in want.items():
        t = by_num[n]
        s.set_task_labels(t, w["labels"])
        if R.task_note(t.get("description")) != w["note"]:
            nt = dict(t, description=R.with_note(t.get("description"), w["note"]))
            s.write("note on {!r}".format(t["title"]), vk.update_task, nt)
        if w["pos"] is not None:
            s.set_position(t, view, w["pos"])

    # the Roadmap project
    rp = vk.project_by_title(a.roadmap_project)
    if rp is None:
        rp = s.write("make project {!r}".format(a.roadmap_project), vk.create_project, a.roadmap_project,
                     "The roadmap's planning items (ADR-053 D11). ROADMAP.md is generated from Vikunja.")
    rview = vk.table_view(rp["id"]) if rp else None
    existing = {}
    for t in (vk.tasks(rp["id"], rview) if rp else []):
        sec = R.label_value(t, "roadmap: ")
        if sec in R.PLANNING_COLS:
            vals = R.columns_from_html(R.PLANNING_COLS[sec], t.get("description"))
            existing.setdefault((sec, planning_key(sec, vals)), t)
    rpos, made = 0, 0
    for key, _, _, cols in R.PLANNING:
        s.label("roadmap: " + key)
        for vals in model["planning"][key]:
            vals = list(vals)
            done = vals[0].startswith("✅ ")
            if done:
                vals[0] = vals[0][2:]
            desc = R.columns_html(cols, vals)
            title = planning_title(key, vals)
            rpos += 1000
            t = existing.get((key, planning_key(key, vals)))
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
            s.set_position(t, rview, rpos)

    s.report.append("{} issue rows on {} tasks; {} Roadmap tasks ({} new)".format(
        sum(1 for _ in owner), len(want), rpos // 1000, made))
    if fw:
        s.report.append("FW rows, seeded on the issue's task with `{}`: {}".format(
            R.FW_LABEL, ", ".join("#%d" % n for n in fw)))
    if missing:
        s.report.append("{} row{} with no task in {!r}, not created: {}".format(
            len(missing), "" if len(missing) == 1 else "s", a.repo_project, ", ".join(missing)))
    for t in ticks:
        s.report.append("tick differs: " + t)
    if titles:
        s.report.append("{} task title{} differ from ROADMAP.md; the generated file takes Forgejo's".format(
            titles, "" if titles == 1 else "s"))
    return s


if __name__ == "__main__":
    sys.exit(main())
