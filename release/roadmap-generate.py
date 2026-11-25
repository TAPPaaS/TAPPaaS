#!/usr/bin/env python3
"""roadmap-generate.py — write ROADMAP.md from Vikunja (ADR-053 D11).

    roadmap-generate.py [--file ROADMAP.md] [--url URL] [--token-file F] [--check]
    roadmap-generate.py --cut <version> --date YYYY-MM-DD [--promoted <version>] [--dry-run] …
    roadmap-generate.py --public --file <Documentation>/roadmap/ROADMAP.public.md [--codeberg-last N] …

Reads the mirrored tasks of every `<org>/<repo>` project (the main one is --repo-project; a task
from any other is written `<Repo>#N`), the rows kept as `roadmap: row` tasks, the `Roadmap` project and the roadmap's labels (layout in
roadmap_vikunja.py) and writes ROADMAP.md in its usual layout. The fixed text — the introduction,
*How to read it*, the scores — is in roadmap_vikunja.py. Counts and *At a glance* are computed:
*released* counts a group's rows in the release sections, *done for <next>* its done tasks still in
the waves, *open* the rest. A group is listed in the waves until a cut finds nothing of it open
(`Left the waves …` in its label's text); a wave with no group listed is left out.

--cut is the release-train boundary's step, done in Vikunja before the file is written:
  - every done task in the waves (a `group:` label and no `release:` label) and every done parked
    item gets a new label `release: <version> — staging <date> · production at the next boundary`;
  - the label's text is the summary (`release: next`'s text, which is emptied, or a count if it was
    empty) and the section's frame, with the wave and group headings as they are today;
  - a group the cut leaves with nothing open leaves the waves;
  - `--promoted` names the release that reached production today: its label gets the date (an
    urgent fix's version with no label of its own, 2.5.1, dates the release it fixes, 2.5).
A second cut for a version that already has its label changes nothing in Vikunja. --check (and
--dry-run for a cut) writes nothing. The generator only reads; --cut writes. Use the roadmap
writer's token for both (`release: next` is on no task, and Vikunja shows a label only to its owner
or to a reader of a task that carries it).

A row's title is its task's `Roadmap title:` line when it has one, else the Forgejo title.

--public writes the published copy (ADR-053 D11, *After the cut-over*):
  - a row labelled `roadmap: private` is left out of the waves, and so is a planning item with it
    or whose first column names a private row; a private row's number elsewhere in the open plan reads `(private)`;
    a group whose every row is private is left out;
  - a row cites its public item, `Roadmap#N`, when its task text has `Public: Roadmap#N`; else its
    own `#N`, which the published page links to Codeberg's TAPPaaS/TAPPaaS — right only for issues
    that were on Codeberg, so with --codeberg-last N a main-repo row above N with no public item is
    left out (a new private-tracker issue), with a warning. Released rows keep their `#N`.

Exit 0 on success, 1 on an error, 2 on bad arguments.
"""

import argparse
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import roadmap_vikunja as R  # noqa: E402

# An issue number as rows and texts write it: `#N` or `<Repo>#N`, not inside a word or a URL.
PRIVATE_REF_RE = re.compile(r"(?<![\w/#])(?:[A-Z][A-Za-z0-9_-]*)?#\d+(?!\w)")

REL_LABEL_RE = re.compile(r"^release: (\d+(?:\.\d+)*) — ")


def say(m):
    print("roadmap-generate: " + m)


class State:
    """Everything the roadmap needs, read from Vikunja."""

    def __init__(self, vk, repo_project, roadmap_project, public=False, codeberg_last=None):
        self.vk = vk
        self.public, self.codeberg_last = public, codeberg_last
        projects = R.repo_projects(vk, repo_project)
        if "" not in projects:
            raise R.RoadmapError("no project {!r} in Vikunja".format(repo_project))
        # every repo project's tasks, the main repo's first; key: (repo, number)
        self.tasks, self.key_of, self.by_key = [], {}, {}
        for repo, proj in sorted(projects.items()):
            for t in vk.tasks(proj["id"], vk.table_view(proj["id"])):
                n = R.task_number(t["title"])
                if n is not None and (repo, n) not in self.by_key:
                    self.tasks.append(t)
                    self.key_of[t["id"]] = (repo, n)
                    self.by_key[(repo, n)] = t
        rp = vk.project_by_title(roadmap_project)
        self.rtasks = vk.tasks(rp["id"], vk.table_view(rp["id"])) if rp else []
        # rows kept in the Roadmap project because their task was missing (`roadmap: row`)
        for t in self.rtasks:
            k = R.task_ref(t["title"])
            if R.ROW_LABEL in R.task_label_titles(t) and k and k not in self.by_key:
                self.tasks.append(t)
                self.key_of[t["id"]] = k
                self.by_key[k] = t
        self.labels = vk.labels()
        self.warnings = []
        self.waves, self.groups, self.releases = {}, {}, {}
        for title, lab in self.labels.items():
            m = re.match(r"^wave: (\d+) (.*)$", title)
            if m:
                intro, rule = R.parse_wave_desc(lab.get("description"))
                self.waves[int(m.group(1))] = {"n": int(m.group(1)), "name": m.group(2), "intro": intro, "rule": rule}
            m = re.match(r"^group: (G\d+\.\d+) (.*)$", title)
            if m:
                score, intro, left = R.parse_group_desc(lab.get("description"))
                self.groups[m.group(1)] = {"code": m.group(1), "name": m.group(2), "score": score,
                                           "intro": intro, "left": left, "label": lab}
            m = REL_LABEL_RE.match(title)
            if m:
                self.releases[title] = lab
        # Two labels for one release (a heading renamed by hand, an old seed): the one that
        # carries tasks wins, then the newest; the other is left out with a warning.
        by_version = {}
        for title, lab in self.releases.items():
            by_version.setdefault(REL_LABEL_RE.match(title).group(1), []).append(title)
        for version, titles in by_version.items():
            if len(titles) > 1:
                carried = lambda x: sum(1 for t in self.tasks if x in R.task_label_titles(t))  # noqa: E731
                keep = max(titles, key=lambda x: (carried(x), self.releases[x]["id"]))
                for x in titles:
                    if x != keep:
                        del self.releases[x]
                        self.warnings.append("label {!r} left out: {!r} is release {}'s".format(x, keep, version))
        nl = self.labels.get(R.NEXT_LABEL)
        self.next_summary = R.paras_to_lines(R.html_paras(nl.get("description"))) if nl else []

    @staticmethod
    def released(t):
        return any(REL_LABEL_RE.match(x) for x in R.task_label_titles(t))

    def cite(self, t):
        """(repo, number) the row cites: its own; for --public its public item, or None (left out)."""
        k = self.key_of[t["id"]]
        if not self.public:
            return k
        b = R.task_block(t.get("description"))
        if b["public"]:
            return b["public"]
        if k[0] == "" and self.codeberg_last is not None and k[1] > self.codeberg_last:
            self.warnings.append("{} has no public item and was never on Codeberg: left out "
                                 "(roadmap-public-seed.py makes one)".format(R.key_ref(k)))
            return None
        return k

    def row(self, t):
        repo, n = self.key_of[t["id"]]
        b = R.task_block(t.get("description"))
        title = b["title"] or t["title"][len("{}#{} ".format(repo if R.ROW_LABEL in R.task_label_titles(t) else "", n)):]
        if self.public:
            repo, n = self.cite(t) or (repo, n)
        return {"num": n, "repo": repo, "fw": R.FW_LABEL in R.task_label_titles(t), "done": bool(t.get("done")),
                "title": title,
                "ease": R.label_value(t, "ease: ") or "–", "risk": R.label_value(t, "risk: ") or "–",
                "note": b["note"]}

    def shown(self, t):
        """Whether a row in the waves is in this copy (--public leaves out private and uncitable rows)."""
        return not self.public or (not R.is_private(t) and self.cite(t) is not None)

    def wave_tasks(self):
        """{group code: [tasks in the waves, by position]}."""
        out = {}
        for t in self.tasks:
            g = R.label_value(t, "group: ")
            if g is None or self.released(t) or t["id"] not in self.key_of:
                continue
            out.setdefault(g.split(" ", 1)[0], []).append(t)
        for v in out.values():
            v.sort(key=lambda t: (float(t.get("position") or 0), t["id"]))
        return out

    def private_numbers(self):
        """The issue numbers (`#N`, `Community#N`) of open-plan rows marked `roadmap: private`.
        A released row keeps its number: it was public on Codeberg when it shipped."""
        return {R.key_ref(k) for k, t in self.by_key.items() if R.is_private(t) and not self.released(t)}

    def mask_private(self, text):
        """--public: a private row's number named in any other text reads `(private)`."""
        refs = self.private_numbers()
        if not refs:
            return text
        # Only the open plan: the release sections are history, public on Codeberg when they shipped.
        head, sep, tail = text.partition("\n## Next release\n")
        return PRIVATE_REF_RE.sub(lambda m: "(private)" if m.group(0) in refs else m.group(0), head) + sep + tail

    def planning(self):
        out = {k: [] for k, *_ in R.PLANNING}
        refs = self.private_numbers() if self.public else set()
        for t in sorted(self.rtasks, key=lambda t: (float(t.get("position") or 0), t["id"])):
            sec = R.roadmap_section(t)
            if sec not in out or self.released(t) or (self.public and R.is_private(t)):
                continue
            vals = R.columns_from_html(R.PLANNING_COLS[sec], t.get("description"))
            # --public: a planning item about a private row (its first column names it) is left out.
            if refs and any(m.group(0) in refs for m in PRIVATE_REF_RE.finditer(vals[0] if vals else "")):
                continue
            out[sec].append((vals, bool(t.get("done")) and sec != "housekeeping"))
        return out

    def parked_task(self, key):
        for t in self.rtasks:
            if R.roadmap_section(t) == "parked":
                vals = R.columns_from_html(R.PLANNING_COLS["parked"], t.get("description"))
                if vals[0] == key:
                    return t, vals
        return None, None

    def render_frame(self, frame):
        out = []
        for l in frame:
            m = R.PLACEHOLDER_RE.match(l)
            if m:
                k = (m.group(3) or "", int(m.group(4)))
                t = self.by_key.get(k)
                if t is None:
                    self.warnings.append("a release names {} and no task has that number".format(R.key_ref(k)))
                    out.append(R.row_line([R.key_ref(k), "(no task)"]))
                    continue
                if self.public and self.cite(t) is None:
                    continue
                r = self.row(t)
                r["fw"] = bool(m.group(2))
                out.append(R.issue_row_line(r, int(m.group(1))))
                continue
            m = R.PARKED_PH_RE.match(l)
            if m:
                t, vals = self.parked_task(m.group(1))
                if t is None:
                    self.warnings.append("a release names parked item {} and it is gone".format(m.group(1)))
                    out.append(R.row_line([m.group(1), "(gone)", ""]))
                else:
                    out.append(R.planning_row("parked", vals, bool(t.get("done"))))
                continue
            out.append(l)
        return out

    def model(self):
        wt = self.wave_tasks()
        codes = {c for c, g in self.groups.items() if not g["left"]} | set(wt)
        waves = {}
        for code in sorted(codes, key=R.group_key):
            g = dict(self.groups.get(code) or {"code": code, "name": "(no group label)", "score": None, "intro": []})
            if code not in self.groups:
                self.warnings.append("tasks name group {} and it has no label".format(code))
            g["rows"] = [self.row(t) for t in wt.get(code, []) if self.shown(t)]
            if self.public and wt.get(code) and not g["rows"]:
                continue                                  # every row private: not published
            n = R.group_key(code)[0]
            if n not in waves:
                w = self.waves.get(n)
                if w is None:
                    self.warnings.append("group {} is in wave {}, which has no label".format(code, n))
                    w = {"n": n, "name": "(no wave label)", "intro": [], "rule": False}
                waves[n] = dict(w, groups=[])
            waves[n]["groups"].append(g)
        releases = []
        for title, lab in self.releases.items():
            summary, frame = R.parse_release_desc(lab.get("description"))
            if frame is None:
                carried = [t for t in self.tasks if title in R.task_label_titles(t)]
                frame = self.build_frame(carried, [], set()) if carried else None
            body = summary + ([""] + self.render_frame(frame) if frame else [])
            releases.append({"title": "Release " + title[len("release: "):], "body": body})
        return {"waves": sorted(waves.values(), key=lambda w: -w["n"]), "planning": self.planning(),
                "next": self.next_summary, "releases": releases}

    def build_frame(self, carried, parked, whole):
        """A release section's frame for these tasks, with today's wave and group headings."""
        by_group = {}
        for t in carried:
            g = R.label_value(t, "group: ")
            if g:
                by_group.setdefault(g.split(" ", 1)[0], []).append(t)
        frame = [R.ROWS_INTRO]
        for n in sorted({R.group_key(c)[0] for c in by_group}):
            w = self.waves.get(n, {"name": "(no wave label)"})
            frame += ["", "### Wave {} — {}".format(n, w["name"])]
            for code in sorted((c for c in by_group if R.group_key(c)[0] == n), key=R.group_key):
                g = self.groups.get(code, {"name": "(no group label)", "score": None, "intro": []})
                frame += ["", "#### {} {}".format(code, g["name"] + (" — " + g["score"] if g["score"] else ""))]
                if code in whole and g["intro"]:
                    frame += [""] + g["intro"]
                frame += [""] + R.ISSUE_HEADER
                for t in sorted(by_group[code], key=lambda t: (float(t.get("position") or 0), t["id"])):
                    frame.append("{{{{5:{}}}}}".format(R.row_ref(self.row(t))))
        others = [t for t in carried if not R.label_value(t, "group: ")]
        if others:
            frame += ["", "### Future Work", ""] + R.FW_HEADER
            frame += ["{{{{3:{}}}}}".format(R.key_ref(self.key_of[t["id"]])) for t in others]
        if parked:
            frame += ["", "### Parked", ""] + [h for k, _, h, _ in R.PLANNING if k == "parked"][0]
            frame += ["{{{{parked:{}}}}}".format(v[0]) for _, v in parked]
        return frame


def promoted_release(releases, promoted):
    """The release label that gets the production date: `promoted`'s, or for an urgent fix with
    no label of its own (2.5.1) the release it fixes (2.5), as roadmap-cut.py does."""
    if not promoted or any(t.startswith("release: {} — ".format(promoted)) for t in releases):
        return promoted
    m = re.match(r"^(\d+\.\d+)\.\d+$", promoted)
    return m.group(1) if m else promoted


def cut(st, version, date, promoted, write, report):
    promoted = promoted_release(st.releases, promoted)
    vk = st.vk
    if any(t.startswith("release: {} — ".format(version)) for t in st.releases):
        report.append("release {} already has its label: nothing to cut".format(version))
        return
    wt = st.wave_tasks()
    taken = [t for ts in wt.values() for t in ts if t.get("done")]
    parked = []
    for t in st.rtasks:
        if R.roadmap_section(t) == "parked" and t.get("done") and not st.released(t):
            parked.append((t, R.columns_from_html(R.PLANNING_COLS["parked"], t.get("description"))))
    whole = {c for c, ts in wt.items() if ts and all(t.get("done") for t in ts)}
    carried_groups = sorted({R.label_value(t, "group: ").split(" ", 1)[0] for t in taken}, key=R.group_key)
    moved = len(taken) + len(parked)
    summary = list(st.next_summary)
    if not summary:
        summary = ["{} issue{} done across {}.".format(moved, "" if moved == 1 else "s",
                                                       ", ".join(carried_groups) or "Parked")
                   if moved else "No roadmap item done since the last release."]
    frame = st.build_frame(taken, parked, whole) if moved else None
    title = "release: {} — staging {} · production at the next boundary".format(version, date)
    desc = R.release_desc(["Tag `v{}`, cut into staging {} by a release-train boundary.".format(version, date), ""]
                          + summary, frame)
    report.append("{}: {} row{} move into the release ({} group{})".format(
        version, moved, "" if moved == 1 else "s", len(carried_groups), "" if len(carried_groups) == 1 else "s"))
    for c in sorted(whole, key=R.group_key):
        report.append("{} is complete and leaves the waves".format(c))
    if promoted:
        for t, lab in st.releases.items():
            if t.startswith("release: {} — ".format(promoted)) and "production at the next boundary" in t:
                report.append("release {} reached production {}".format(promoted, date))
    if not write:
        return
    lab = vk.create_label(title, desc)
    for t in taken + [t for t, _ in parked]:
        vk.add_label(t["id"], lab["id"])
    for c in whole:
        g = st.groups.get(c)
        if g:
            gl = dict(g["label"], description=R.group_desc(g["score"], g["intro"],
                                                           "{} at release {}.".format(R.LEFT_MARK, version)))
            vk.update_label(gl)
    nl = st.labels.get(R.NEXT_LABEL)
    if nl and nl.get("description"):
        vk.update_label(dict(nl, description=""))
    if promoted:
        for t, l in st.releases.items():
            if t.startswith("release: {} — ".format(promoted)) and "production at the next boundary" in t:
                vk.update_label(dict(l, title=t.replace("production at the next boundary", "production " + date)))


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--file", default="ROADMAP.md")
    ap.add_argument("--url", default=os.environ.get("VIKUNJA_URL", ""))
    ap.add_argument("--token-file")
    ap.add_argument("--repo-project", default="tappaas/TAPPaaS")
    ap.add_argument("--roadmap-project", default="Roadmap")
    ap.add_argument("--cut", metavar="VERSION")
    ap.add_argument("--date")
    ap.add_argument("--promoted")
    ap.add_argument("--public", action="store_true",
                    help="the published copy: private rows left out, rows cite their public item")
    ap.add_argument("--codeberg-last", type=int, metavar="N",
                    help="with --public: the last issue number that was on Codeberg at the cut-over")
    ap.add_argument("--check", action="store_true", help="write nothing, say whether ROADMAP.md would change")
    ap.add_argument("--dry-run", action="store_true", help="the same as --check")
    a = ap.parse_args(argv)
    token = open(a.token_file).read().strip() if a.token_file else os.environ.get("VIKUNJA_TOKEN", "")
    if not a.url or not token:
        ap.error("give --url (or VIKUNJA_URL) and --token-file (or VIKUNJA_TOKEN)")
    if a.cut and not re.match(r"^\d{4}-\d{2}-\d{2}$", a.date or ""):
        ap.error("--cut needs --date YYYY-MM-DD")
    if a.cut and not re.match(r"^\d+\.\d+(\.\d+)?$", a.cut):
        ap.error("--cut takes a version such as 2.5")
    if a.public and a.cut:
        ap.error("--public writes the published copy; cut first, then generate it")
    if a.codeberg_last is not None and not a.public:
        ap.error("--codeberg-last goes with --public")
    check = a.check or a.dry_run
    report = []
    try:
        vk = R.Vikunja(a.url, token, writes=bool(a.cut) and not check)
        st = State(vk, a.repo_project, a.roadmap_project, a.public, a.codeberg_last)
        if a.cut:
            cut(st, a.cut, a.date, a.promoted, not check, report)
            if not check:
                st = State(vk, a.repo_project, a.roadmap_project)
        text = R.render(st.model())
        if a.public:
            text = st.mask_private(text)
        try:
            old = open(a.file, encoding="utf-8").read()
        except FileNotFoundError:
            old = None
    except (OSError, R.RoadmapError, R.VikunjaError) as e:
        print("roadmap-generate: {}".format(e), file=sys.stderr)
        return 1
    for r in report + list(dict.fromkeys(st.warnings)):
        say(r)
    if text == old:
        say("{} is unchanged".format(a.file))
        return 0
    if check:
        say("{} would change; --check, nothing written".format(a.file))
        return 0
    with open(a.file, "w", encoding="utf-8") as fh:
        fh.write(text)
    say("wrote {}".format(a.file))
    return 0


if __name__ == "__main__":
    sys.exit(main())
