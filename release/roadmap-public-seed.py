#!/usr/bin/env python3
"""roadmap-public-seed.py — the public roadmap list on the forge, from Vikunja (ADR-053 D11).

    roadmap-public-seed.py [--url URL] [--token-file F]
                           --forgejo-url URL --forgejo-token-file F [--public-repo TAPPaaS/Roadmap]
                           [--private RULE]... [--codeberg-last N] [--dry-run] [--verbose]

After the cut-over the forge's `TAPPaaS/TAPPaaS` issues are the private work tracker; the public
repository `TAPPaaS/Roadmap` (issues only) holds one item per row of the roadmap that may be
published, and the published roadmap cites those items as `Roadmap#N`. This script:

  1. marks private rows: every row in the waves that matches a --private rule gets the Vikunja label
     `roadmap: private`. Rules: `group:G1.6`, `wave:1`, `label:security` (a label on the task,
     case ignored). Default: `group:G1.6` and `label:security` (secrets and privileged access, and
     anything labelled security); `--private none` turns the default off. The label is only ever
     added; take it off by hand in Vikunja to publish a row;
  2. makes one issue in the public repository per row in the waves that is not private and is open
     (or done but above --codeberg-last, so it was never public on Codeberg): its title (the
     `Roadmap title:` line, else Forgejo's), a short text from the note and the group, the labels
     `Wave N` and `Gx.y` (never `wave: …`/`group: …`: the relay mirrors the public repository
     into Vikunja with its labels, and those are the roadmap's own); closed when the row is done;
  3. writes `Public: Roadmap#N` into the private task's text (its roadmap block, which the relay
     keeps), so the private issue carries its public number and `roadmap-generate.py --public`
     cites it.
Released rows (in a release section) keep their Codeberg numbers and get no public item.

Idempotent: a row's item is found by the `Public:` line, or by the `roadmap-key` marker in the
item's text (a run that stopped between the two steps); a second run changes nothing, or brings a
changed title, text, labels or state in line. A private row that already has an item is reported,
never changed. --dry-run reads both sides and writes nothing.

Tokens: Vikunja's from --token-file or VIKUNJA_TOKEN (the roadmap writer's), the URL from --url or
VIKUNJA_URL. Forgejo's from --forgejo-token-file: a token with `write:issue` of a user that may
write to the public repository only (release/README.md says how to make it). Neither the
repository nor the tokens are made here. Stdlib only.

Exit 0 on success, 1 on an error, 2 on bad arguments.
"""

import argparse
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import roadmap_vikunja as R  # noqa: E402

DEFAULT_PRIVATE = ["group:G1.6", "label:security"]
REL_LABEL_RE = re.compile(r"^release: \d+(?:\.\d+)* — ")
KEY_RE = re.compile(r"<!-- roadmap-key: (\S+) -->")
LABEL_COLOR = {"wave": "#1971c2", "group": "#2f9e44"}
PUBLIC_LABEL_RE = re.compile(r"^(Wave \d+|G\d+\.\d+)$")
SITE = "https://tappaas.org/roadmap/"


def say(m):
    print("roadmap-public-seed: " + m)


class ForgejoError(Exception):
    pass


class Forgejo:
    """The few issue calls the seed needs, on one repository. `writes=False` refuses writes."""

    def __init__(self, url, token, repo, writes=True):
        self.base = url.rstrip("/") + "/api/v1/repos/" + repo
        self.token, self.writes, self.wrote = token, writes, 0

    def call(self, method, path, body=None):
        if method != "GET" and not self.writes:
            raise ForgejoError("write refused (dry run): {} {}".format(method, path))
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(self.base + path, data=data, method=method)
        req.add_header("Authorization", "token " + self.token)
        req.add_header("Accept", "application/json")
        if data is not None:
            req.add_header("Content-Type", "application/json")
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                raw = r.read()
        except urllib.error.HTTPError as e:
            raise ForgejoError("{} {}: HTTP {} {}".format(method, path, e.code, e.read()[:300]))
        except urllib.error.URLError as e:
            raise ForgejoError("{} {}: {}".format(method, path, e.reason))
        if method != "GET":
            self.wrote += 1
        return json.loads(raw) if raw.strip() else None

    def pages(self, path):
        sep = "&" if "?" in path else "?"
        page = 1
        while True:
            items = self.call("GET", "{}{}page={}&limit=50".format(path, sep, page)) or []
            if not items:
                return
            yield from items
            page += 1

    def issues(self):
        return [i for i in self.pages("/issues?state=all&type=issues") if not i.get("pull_request")]

    def labels(self):
        return {l["name"]: l for l in self.pages("/labels")}

    def create_label(self, name, color, description):
        return self.call("POST", "/labels", {"name": name, "color": color, "description": description})

    def create_issue(self, title, body, label_ids, closed):
        return self.call("POST", "/issues", {"title": title, "body": body, "labels": label_ids, "closed": closed})

    def edit_issue(self, n, **fields):
        return self.call("PATCH", "/issues/{}".format(n), fields)

    def set_labels(self, n, label_ids):
        return self.call("PUT", "/issues/{}/labels".format(n), {"labels": label_ids})


def parse_rules(values):
    rules = []
    for v in values:
        if v == "none":
            continue
        kind, _, arg = v.partition(":")
        if kind not in ("group", "wave", "label") or not arg:
            raise SystemExit("roadmap-public-seed: --private takes group:G1.6, wave:1, label:security or none, "
                             "not {!r}".format(v))
        rules.append((kind, arg))
    return rules


def matches(rules, t, group_code, wave_n):
    labels = {x.lower() for x in R.task_label_titles(t)}
    for kind, arg in rules:
        if kind == "group" and group_code == arg:
            return "group " + arg
        if kind == "wave" and str(wave_n) == arg:
            return "wave " + arg
        if kind == "label" and arg.lower() in labels:
            return "label " + arg
    return None


def same_title(have, want):
    """Forgejo cuts a title at 255 bytes and ends it with `…`: a title it cut is not a change."""
    return have == want or (have.endswith("…") and len(want.encode()) > 255 and want.startswith(have[:-1]))


def first_para(lines):
    out = []
    for l in lines:
        if not l.strip():
            if out:
                break
            continue
        out.append(l.strip())
    return " ".join(out)


def public_text(key, row, group, wave):
    """The public item's text: the note, the group and wave it belongs to, and its marker."""
    parts = []
    if row["note"]:
        parts.append(row["note"])
    g = "**Group:** {} {}".format(group["code"], group["name"])
    intro = first_para(group.get("intro") or [])
    parts.append(g + (" — " + intro if intro else ""))
    parts.append("**Wave:** {} — {}".format(wave["n"], wave["name"]))
    if row["ease"] or row["risk"]:
        parts.append("**Ease · Risk:** {} · {}".format(row["ease"] or "–", row["risk"] or "–"))
    parts.append("One row of the TAPPaaS roadmap ({}), published from the project's backlog. The work "
                 "itself is tracked in the project's own tracker; comment here to discuss it.".format(SITE))
    parts.append("<!-- roadmap-key: {} -->".format(key))
    return "\n\n".join(parts)


class Seed:
    def __init__(self, vk, fj, a):
        self.vk, self.fj, self.a = vk, fj, a
        self.dry, self.changes, self.report = a.dry_run, 0, []
        self.fake = -1

    def write(self, what, fn, *args, **kw):
        self.changes += 1
        if self.a.verbose or self.dry:
            say(("would " if self.dry else "") + what)
        if self.dry:
            return None
        return fn(*args, **kw)

    def load(self):
        vk, a = self.vk, self.a
        projects = R.repo_projects(vk, a.repo_project)
        if "" not in projects:
            raise R.RoadmapError("no project {!r} in Vikunja".format(a.repo_project))
        self.rows = []                                    # (key, task) for the rows in the waves
        seen = set()
        for repo, proj in sorted(projects.items()):
            for t in vk.tasks(proj["id"], vk.table_view(proj["id"])):
                n = R.task_number(t["title"])
                if n is None or (repo, n) in seen:
                    continue
                seen.add((repo, n))
                titles = R.task_label_titles(t)
                if R.label_value(t, "group: ") and not any(REL_LABEL_RE.match(x) for x in titles):
                    self.rows.append(((repo, n), t))
        self.rows.sort(key=lambda kt: (R.group_key(R.label_value(kt[1], "group: ").split(" ", 1)[0]),
                                       float(kt[1].get("position") or 0), kt[1]["id"]))
        # rows kept in the Roadmap project (their issue not mirrored yet): the private rule applies
        # to them too, or --public would publish them; they get a public item once mirrored
        self.kept = []
        rp = vk.project_by_title(a.roadmap_project)
        for t in (vk.tasks(rp["id"], vk.table_view(rp["id"])) if rp else []):
            k = R.task_ref(t["title"])
            if R.roadmap_section(t) == "row" and k and k not in seen and R.label_value(t, "group: ") \
                    and not any(REL_LABEL_RE.match(x) for x in R.task_label_titles(t)):
                self.kept.append((k, t))
        self.labels = vk.labels()
        self.groups, self.waves = {}, {}
        for title, lab in self.labels.items():
            m = re.match(r"^group: (G\d+\.\d+) (.*)$", title)
            if m:
                _, intro, _ = R.parse_group_desc(lab.get("description"))
                self.groups[m.group(1)] = {"code": m.group(1), "name": m.group(2), "intro": intro}
            m = re.match(r"^wave: (\d+) (.*)$", title)
            if m:
                self.waves[int(m.group(1))] = {"n": int(m.group(1)), "name": m.group(2)}

    def mark_private(self, rules):
        marked = []
        for key, t in self.rows + self.kept:
            if R.is_private(t):
                continue
            code = R.label_value(t, "group: ").split(" ", 1)[0]
            why = matches(rules, t, code, R.group_key(code)[0])
            if not why:
                continue
            lab = self.labels.get(R.PRIVATE_LABEL)
            if lab is None:
                lab = self.write("make label {!r}".format(R.PRIVATE_LABEL), self.vk.create_label, R.PRIVATE_LABEL,
                                 "<p>A row that is not published: no public item, left out of the public "
                                 "roadmap (roadmap-public-seed.py).</p>") or {"id": self.fake, "title": R.PRIVATE_LABEL}
                self.fake -= 1
                self.labels[R.PRIVATE_LABEL] = lab
            self.write("mark {} private ({})".format(R.key_ref(key), why), self.vk.add_label, t["id"], lab["id"])
            t["labels"] = (t.get("labels") or []) + [lab]
            marked.append("{} ({})".format(R.key_ref(key), why))
        if marked:
            self.report.append("{} row{} marked private: {}".format(len(marked), "" if len(marked) == 1 else "s",
                                                                   ", ".join(marked)))

    def label_ids(self, names):
        ids = []
        for name, desc in names:
            lab = self.flabels.get(name)
            if lab is None:
                lab = self.write("make public label {!r}".format(name), self.fj.create_label, name,
                                 LABEL_COLOR["wave" if name.startswith("Wave ") else "group"], desc) \
                    or {"id": self.fake, "name": name}
                self.fake -= 1
                self.flabels[name] = lab
            ids.append(lab["id"])
        return ids

    def publish(self, codeberg_last):
        a = self.a
        public_repo = a.public_repo.split("/", 1)[1]
        issues = self.fj.issues()
        by_num = {i["number"]: i for i in issues}
        by_key = {}
        for i in issues:
            m = KEY_RE.search(i.get("body") or "")
            if m:
                by_key.setdefault(m.group(1), i)
        self.flabels = self.fj.labels()
        made = updated = linked = 0
        private_with_item, skipped_done = [], 0
        for key, t in self.rows:
            ref = R.key_ref(key)
            b = R.task_block(t.get("description"))
            item = by_num.get(b["public"][1]) if b["public"] and b["public"][0] == public_repo else None
            item = item or by_key.get(ref)
            if R.is_private(t):
                if item:
                    private_with_item.append("{} (Roadmap#{})".format(ref, item["number"]))
                continue
            done = bool(t.get("done"))
            if done and not item and not (key[0] == "" and codeberg_last is not None and key[1] > codeberg_last):
                skipped_done += 1                         # released later with its Codeberg number
                continue
            code = R.label_value(t, "group: ").split(" ", 1)[0]
            group = self.groups.get(code, {"code": code, "name": "(no group label)", "intro": []})
            wn = R.group_key(code)[0]
            wave = self.waves.get(wn, {"n": wn, "name": "(no wave label)"})
            prefix = "{}#{} ".format(key[0] if R.ROW_LABEL in R.task_label_titles(t) else "", key[1])
            title = b["title"] or t["title"][len(prefix):]
            # Forgejo keeps at most 255 bytes (UTF-8) of a title; a longer one would differ on every run.
            if len(title.encode()) > 255:
                title = title.encode()[:252].decode(errors="ignore").rstrip() + "…"
            row = {"note": b["note"], "ease": R.label_value(t, "ease: "), "risk": R.label_value(t, "risk: ")}
            body = public_text(ref, row, group, wave)
            names = [("Wave {}".format(wn), "Wave {} — {}".format(wn, wave["name"])),
                     (code, "{} {}".format(code, group["name"]))]
            state = "closed" if done else "open"
            if item is None:
                ids = self.label_ids(names)
                item = self.write("make public item for {}: {!r}".format(ref, title), self.fj.create_issue,
                                  title, body, ids, done)
                made += 1
                if item is None:
                    continue
            else:
                fields = {}
                if not same_title(item.get("title") or "", title):
                    fields["title"] = title
                if (item.get("body") or "") != body:
                    fields["body"] = body
                if item.get("state") != state:
                    fields["state"] = state
                if fields:
                    self.write("bring Roadmap#{} in line ({})".format(item["number"], ", ".join(sorted(fields))),
                               self.fj.edit_issue, item["number"], **fields)
                    updated += 1
                have = sorted(l["name"] for l in item.get("labels") or [] if PUBLIC_LABEL_RE.match(l["name"]))
                if have != sorted(n for n, _ in names):
                    keep = [l["id"] for l in item.get("labels") or [] if not PUBLIC_LABEL_RE.match(l["name"])]
                    self.write("labels of Roadmap#{}".format(item["number"]), self.fj.set_labels, item["number"],
                               keep + self.label_ids(names))
                    updated += 1
            if b["public"] != (public_repo, item["number"]):
                nt = dict(t, description=R.with_block(t.get("description"), public=(public_repo, item["number"])))
                self.write("link {} to {}#{}".format(ref, public_repo, item["number"]), self.vk.update_task, nt)
                linked += 1
        self.report.append("{} public item{} made, {} brought in line, {} private task{} linked".format(
            made, "" if made == 1 else "s", updated, linked, "" if linked == 1 else "s"))
        if skipped_done:
            self.report.append("{} done row{} with no public item: released with their Codeberg number".format(
                skipped_done, "" if skipped_done == 1 else "s"))
        open_kept = [R.key_ref(k) for k, t in self.kept if not R.is_private(t)]
        if open_kept:
            self.report.append("{} kept row{} (issue not mirrored yet) get their public item once mirrored: {}".format(
                len(open_kept), "" if len(open_kept) == 1 else "s", ", ".join(open_kept)))
        if private_with_item:
            self.report.append("private rows that have a public item (left as they are; close the item by hand "
                               "if it should go): " + ", ".join(private_with_item))


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--url", default=os.environ.get("VIKUNJA_URL", ""))
    ap.add_argument("--token-file")
    ap.add_argument("--repo-project", default="TAPPaaS/TAPPaaS")
    ap.add_argument("--roadmap-project", default="Roadmap")
    ap.add_argument("--forgejo-url", default=os.environ.get("FORGEJO_URL", ""))
    ap.add_argument("--forgejo-token-file")
    ap.add_argument("--public-repo", default="TAPPaaS/Roadmap", help="owner/repo of the public list")
    ap.add_argument("--private", action="append", metavar="RULE",
                    help="group:Gx.y, wave:N or label:<name>; repeat; 'none' for no rule "
                         "(default: {})".format(" ".join(DEFAULT_PRIVATE)))
    ap.add_argument("--codeberg-last", type=int, metavar="N",
                    help="the last issue number that was on Codeberg: a done row above it still gets an item")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--verbose", action="store_true")
    a = ap.parse_args(argv)
    token = open(a.token_file).read().strip() if a.token_file else os.environ.get("VIKUNJA_TOKEN", "")
    ftoken = open(a.forgejo_token_file).read().strip() if a.forgejo_token_file else os.environ.get("FORGEJO_TOKEN", "")
    if not a.url or not token:
        ap.error("give --url (or VIKUNJA_URL) and --token-file (or VIKUNJA_TOKEN)")
    if not a.forgejo_url or not ftoken:
        ap.error("give --forgejo-url (or FORGEJO_URL) and --forgejo-token-file (or FORGEJO_TOKEN)")
    if not re.match(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", a.public_repo):
        ap.error("--public-repo takes owner/repo")
    rules = parse_rules(a.private if a.private is not None else DEFAULT_PRIVATE)
    try:
        s = Seed(R.Vikunja(a.url, token, writes=not a.dry_run),
                 Forgejo(a.forgejo_url, ftoken, a.public_repo, writes=not a.dry_run), a)
        s.load()
        s.mark_private(rules)
        s.publish(a.codeberg_last)
    except (OSError, R.RoadmapError, R.VikunjaError, ForgejoError) as e:
        print("roadmap-public-seed: {}".format(e), file=sys.stderr)
        return 1
    for r in s.report:
        say(r)
    say("{} change{}{}".format(s.changes, "" if s.changes == 1 else "s", " (dry run, nothing written)" if a.dry_run else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main())
