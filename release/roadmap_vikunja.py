"""roadmap_vikunja.py — what roadmap-seed.py and roadmap-generate.py share (ADR-053 D11).

The roadmap's model, how it is parsed from ROADMAP.md, how it is rendered back, how it is stored in
Vikunja's labels and tasks, and a small Vikunja API v1 client. Python stdlib only.

Where each part of ROADMAP.md lives in Vikunja:

  issue row          the task mirrored from Forgejo (`#N title`, done) in the project `tappaas/TAPPaaS`;
                     labels `ease: X`, `risk: X`, `group: …`, `wave: …`; a `<p>Roadmap note: …</p>`
                     paragraph in its text; its place in a group is its position in the project's
                     Table view. A row written `FW #N` also has the label `from: future work`.
  another repo's row a row written `<Repo>#N` (no space, e.g. `Community#36`) is issue N of the repo
                     `<Repo>` in the same Forgejo organisation: its task is `#N title` in the project
                     `tappaas/<Repo>`, which the relay (forgejo-link) makes beside `tappaas/TAPPaaS`
                     under the organisation's parent project. The generator reads every `tappaas/…`
                     project and writes `<Repo>#N` for a task from any but the main one.
  a row with no task a row in a wave whose task is missing (its repo's project not imported, or the
                     issue not mirrored yet) is kept as a task `<Repo>#N title` (`#N title` for the
                     main repo) in the project `Roadmap`, label `roadmap: row` plus the row's labels,
                     note and tick, at the row's position — so the row survives the round trip. The
                     seed reports it, never makes the mirrored task, and deletes that Roadmap task
                     once the mirrored one exists. In a release section such a row stays text in the
                     release's frame.
  group              label `group: G7.1 DevOps stack`; text: `Ease H · Risk M`, the intro, and
                     `Left the waves …` once a release carried it completely.
  wave               label `wave: 7 enhance the stacks`; text: the intro (`<hr>` first: a rule before it).
  planning items     tasks in the project `Roadmap`, label `roadmap: decision|gate|adr|housekeeping|
                     parked`; each column a `<p>Column: value</p>` paragraph; ordered by position.
  next release       the text of the label `release: next`.
  the task's block   everything from `<p>Roadmap note: …</p>` on is the roadmap's and the relay keeps
                     it (D10 rewrites only the text above). After the note, optional paragraphs
                     `<p>Roadmap title: …</p>` (the row's title when it differs from Forgejo's; the
                     generator prefers it) and `<p>Public: Roadmap#N</p>` (the row's item in the
                     public list, which `--public` cites). With either, the note paragraph is written
                     even when empty, so the block always starts at the relay's mark.
  private rows       label `roadmap: private` on the task: `--public` leaves the row out of the waves
                     and the public seed makes no public item for it.
  a release          label `release: 2.4 — staging …`; text: the summary paragraphs, then the section's
                     frame in a `<pre><code>` block where each row is `{{5:#N}}` (rendered from task N;
                     `{{5:Community#N}}` for another repo's, `{{5:FW #N}}` for a Future Work row).
"""

import html
import json
import re
import urllib.error
import urllib.parse
import urllib.request

# ── the file's fixed shapes ─────────────────────────────────────────────────────────────────
WAVE_RE = re.compile(r"^## Wave (\d+) — (.*)$")
RELEASE_RE = re.compile(r"^## Release (\S+) — (.*)$")
GROUP_RE = re.compile(r"^### (✅ )?(G\d+\.\d+) (.*)$")
REL_GROUP_RE = re.compile(r"^#### (✅ )?(G\d+\.\d+) (.*)$")
REPO = r"[A-Za-z0-9_.-]+"
ROW_RE = re.compile(r"^\| (✅ )?(FW )?(" + REPO + r")?#(\d+) \|")
SEP_RE = re.compile(r"^\|[-:| ]+\|$")
COUNT_RE = re.compile(r" · (released(?: in [\d.]+)?|done for [\d.]+|open): (\d+)")
SCORE_RE = re.compile(r"^(.*?) — (Ease [LMH–-] · Risk [LMH–-])$")
PLACEHOLDER_RE = re.compile(r"^\{\{(\d):(FW )?(" + REPO + r")?#(\d+)\}\}$")
TASK_REF_RE = re.compile(r"^(" + REPO + r")?#(\d+) ")
PARKED_PH_RE = re.compile(r"^\{\{parked:(.+)\}\}$")
SUMMARY_BEGIN = "<!-- next-release summary -->"
SUMMARY_END = "<!-- /next-release summary -->"
ROWS_INTRO = "The rows below are what it carried, by the wave and group they came from."
NOTE_MARK = "<p>Roadmap note:"
LEFT_MARK = "Left the waves"

TITLE_MARK = "Roadmap title:"
PUBLIC_MARK = "Public:"
PUBLIC_RE = re.compile(r"^(" + REPO + r")#(\d+)$")

# Planning items sit in the Roadmap project's Table view beside the rows kept there, whose
# positions follow the waves (1000, 2000 …); planning positions start here so the two never
# collide (Vikunja recalculates every position in a view when two are too close).
PLANNING_BASE = 1e9
# A task that left the roadmap is moved here (plus its id), out of the way of the rows' positions.
PARK_BASE = 2e9
# Where a task waits while a block of positions shifts (plus its id).
TEMP_BASE = 3e9

FW_LABEL = "from: future work"
NEXT_LABEL = "release: next"
ROW_LABEL = "roadmap: row"
PRIVATE_LABEL = "roadmap: private"
MANAGED = ("ease: ", "risk: ", "group: ", "wave: ", "release: ", "roadmap: ", FW_LABEL)
# Managed by prefix, but never taken off by the seed: set by the public seed's rule or by hand.
KEPT = (PRIVATE_LABEL,)

ISSUE_HEADER = ["| # | Issue | Ease | Risk | Note |", "|---|-------|:-:|:-:|------|"]
FW_HEADER = ["| # | Issue | Note |", "|---|-------|------|"]

# Planning sections: label, heading, table header, columns, the column that keys a task.
PLANNING = [
    ("decision", "### Decisions", ["| # | Question | Waits on |", "|---|----------|----------|"],
     ["#", "Question", "Waits on"]),
    ("gate", "### Gates", ["| Wave · group | Still open |", "|--------------|------------|"],
     ["Wave · group", "Still open"]),
    ("adr", "### ADRs still to write", ["| ADR | Covers | Gates |", "|-----|--------|-------|"],
     ["ADR", "Covers", "Gates"]),
    ("housekeeping", "### Housekeeping", None, ["Item"]),
    ("parked", "## Parked — not now", ["| # | Issue | Unpark when |", "|---|-------|------|"],
     ["#", "Issue", "Unpark when"]),
]
PLANNING_COLS = {k: cols for k, _, _, cols in PLANNING}

HEADER = """# TAPPaaS Roadmap

What we are building, in the order we build it, and what each release has delivered. The open
work is at the top; the further down you read, the more of it has already shipped. The bottom of
this file is the first release.

The current plan is **security and stability**: order the backlog so that the changes that break
or migrate an existing installation land first, while there are still few installations and few
community modules depending on today's names, schemas and layouts. It is built in **waves** — make
upgrades safe (0), make the breaking changes (1), harden the network (2), stability (3), new
capabilities (4) — each made of **groups** of related issues. Two waves stand beside that order:
**enterprise scale and tests (5)** — placement and resources beyond one node, and tests and
sign-offs on real systems, kept apart from development and fixes — **site fabric and user
experience (6)**, the switching fabric designed together with the physical view of the UI — and
**enhance the stacks (7)**: new modules and significant upgrades — and **hosting and community
modules (8)**: many instances of one module, modules from outside TAPPaaS, and a first install from
anywhere.

This file replaces the security & stability plan (2026-10-06) — kept, closed, as
[docs/plans/security-and-stability-plan.md](docs/plans/security-and-stability-plan.md) — which was compiled
on 2026-09-14 from the forge milestones *Release 2.0: Build out Stacks*, *Release 2.0
Documentation*, *Release 2.1: Security and stability release* and *Future Work*. The forge
milestone keeps its old name. Which version reached which channel on which day is in
[RELEASES.md](RELEASES.md); this file says what each version carried.

## How to read it

From the top:

1. **Planning items still open** — decisions, gates and ADRs the waves wait on.
2. **Parked** — known work deliberately not planned, each with what would bring it back.
3. **The waves, latest first** — Wave 8 down to Wave 0, each group with its open issues.
4. **Next release** — what the next release will deliver, kept current as work lands.
5. **The releases, newest first** — what shipped, grouped by the wave and group it came from.

Markers:

- **✅** in front of a row means done: the issue is closed on the forge, or the question in the
  row is answered. A ✅ row still in a wave is done on `main` and ships with the **next release**.
- A group heading says where its rows are: `released: 8 · done for 2.2: 1 · open: 3` — *released*
  counts every release; the release sections say which one carried what. A
  group, or a whole wave, that a release carried completely is no longer listed above the
  releases — it lives only in the section of the release that carried it.
- A row with no tick is still to do. Planning the next step is reading down a wave and stopping at
  the first unticked line.
- A group opens with **what it is for and what it still intends to do**, in at most three lines.
  How it got there — status logs, measurements, decisions on the way — is on the issues and in
  git; the full group text as it was is [ROADMAP.md at `a23ca653`](https://codeberg.org/TAPPaaS/TAPPaaS/src/commit/a23ca653d20996314f473beee1e9b07db8b3304c/ROADMAP.md).
- An issue's note is **at most two lines** (200 characters): its status, the date, the commit and the
  one fact that matters. The detail — investigation, decision, how it was proven — belongs on the
  issue. Notes were cut to this on 2026-10-06; the full text as it was is
  [ROADMAP.md at `a6f7074f`](https://codeberg.org/TAPPaaS/TAPPaaS/src/commit/a6f7074f778fb2877b1c22026301327a8ae9ff3a/ROADMAP.md) and the closed
  [plan](docs/plans/security-and-stability-plan.md).

**When a release is cut**, the release-train boundary does it — `release/roadmap-cut.py`, run just
before `main` is promoted to staging, so the new version's tag already holds its own roadmap.
Every ✅ row in a wave or in Future Work moves into a new `## Release <version>` section, under the
same wave and group heading; the group counts are updated; a group or wave with nothing left leaves
the waves, *At a glance* included; and **`## Next release` becomes the release's summary** — keep it
current as work lands, since nobody edits ROADMAP.md during a boundary. ([ADR-028](docs/ADR/ADR-028%20-%20Release%20Cadence%20and%20Patching.md) D13)

### The scores

Every issue and every group has two scores, each **L**ow, **M**edium or **H**igh. A group's **Risk
is its riskiest item**, not an average. **Wave** follows from the risk: Wave 1 holds the high-risk
changes that rename, re-schema or rebuild; the things that make them survivable go before it
(Wave 0).

**Ease** — how much work it is to build. *Low is easy, High is complicated.*

| Ease | Meaning |
|------|---------|
| L | small — up to 2 days, contained, often one file |
| M | medium — up to a week, several files, needs a test |
| H | large — multi-week, crosses managers/controllers, or open design; needs a decision first |

**Risk** — what an *existing* installation goes through when the change reaches it through
`update-tappaas`.

| Risk | Meaning |
|------|---------|
| L | none or low — docs, tests, opt-in capability, or tool/manager behaviour; deployed config and live state untouched; `git revert` is the rollback |
| M | the sweep changes live state automatically (firewall rules, DNS, VM config, restarts); reversible, but a mistake is an outage |
| H | persisted config, schema, paths or CLI names change and must be migrated on every install — or it needs a rebuild, reinstall or renumbering, or can lock the operator out |

### Test effort needed based on Risk

How deeply a change is tested before it merges to `main`, by its Risk. Each level includes everything
above it. From `main` a change follows the release train ([RELEASE-TRAIN.md](src/foundation/tappaas-cicd/RELEASE-TRAIN.md)):
cut into `staging` as the next version, `stable` (production) one boundary later. Test site:
hrossen.dk, which runs `main`; staging site: makerfloss.

| Risk | Required before merging to `main` |
|------|-----------------------------------|
| L | Fast tier + deep test of the touched module/manager on the test system, and of every consumer of a changed tool; the revert is a plain `git revert` |
| M | `network-manager reconcile` / `module-manager modify` dry-run diff reviewed (#645); applied live on the test system; one full scheduled sweep with no failure notice (#651) |
| H | Migration `--check`, then apply, against a **copy** of each site's `config/`; upgrade test on the test system from the current `stable`; restoring from `config/.migrations/backup/NNNN/` rehearsed once. A change that needs a rebuild or reinstall, or can lock the operator out, is operator-initiated only — never in the unattended sweep — with its runbook rehearsed on the test system |

Standing rules: one branch per group, merged to `main` as a whole after its gate; a change that
renames or re-schemas anything under `config/` ships with its migration and a fixture test
(ADR-025); data-safety bugs skip the queue (ADR-028 D12); `stable` never moves backwards — a bad
release is fixed forward.
"""

GATES_INTRO = ["What must be true before the named wave or group starts (entry) or reaches `stable` (exit). The",
               "met gates are recorded in the releases that carried their waves."]
PARKED_INTRO = ["Known work that is deliberately not planned. Each row says what would bring it back into a wave.",
                "A ✅ row is done and ships with the next release."]
NEXT_INTRO = ["What the next release delivers, kept current as work lands — one short paragraph, written for",
              "someone deciding whether to upgrade. The release-train boundary turns it into that release's",
              "summary (`release/roadmap-cut.py`) and leaves this block empty again."]


class RoadmapError(Exception):
    pass


def version_key(v):
    return tuple(int(x) for x in re.findall(r"\d+", v))


def bump(version):
    m = re.match(r"^(\d+)\.(\d+)", version)
    if not m:
        raise RoadmapError("not a version: {}".format(version))
    return "{}.{}".format(m.group(1), int(m.group(2)) + 1)


def group_key(code):
    a, b = code[1:].split(".")
    return int(a), int(b)


# ── table cells ─────────────────────────────────────────────────────────────────────────────
def cells(row):
    """Cells of a `| a | b |` row; `\\|` stays inside a cell."""
    return [c.strip() for c in re.split(r"(?<!\\)\|", row.strip()[1:-1])]


def row_line(cs):
    return "|" + "|".join(" {} ".format(c) if c else " " for c in cs) + "|"


def row_ref(r):
    """`#N`, `FW #N`, `Community#N` — the row's first cell without its tick."""
    return "{}{}#{}".format("FW " if r.get("fw") else "", r.get("repo") or "", r["num"])


def row_key(r):
    """(repo, number): '' is the main repo."""
    return (r.get("repo") or "", r["num"])


def key_ref(key):
    return "{}#{}".format(key[0], key[1])


def parse_issue_row(line):
    cs = cells(line)
    m = re.match(r"^(✅ )?(FW )?(" + REPO + r")?#(\d+)$", cs[0])
    if not m:
        return None
    r = {"num": int(m.group(4)), "repo": m.group(3) or "", "fw": bool(m.group(2)), "done": bool(m.group(1)),
         "title": cs[1]}
    if len(cs) == 5:
        r.update(ease=cs[2], risk=cs[3], note=cs[4])
    else:
        r.update(ease="", risk="", note=cs[-1])
    r["ncols"] = len(cs)
    return r


def issue_row_line(r, ncols=5):
    first = ("✅ " if r["done"] else "") + row_ref(r)
    if ncols == 5:
        return row_line([first, r["title"], r.get("ease", ""), r.get("risk", ""), r.get("note", "")])
    return row_line([first, r["title"], r.get("note", "")])


# ── HTML in Vikunja's texts ─────────────────────────────────────────────────────────────────
def esc(s):
    return html.escape(s, quote=False)


def paras_to_html(lines):
    """Markdown lines → <p> per paragraph, <br> per line break."""
    out, cur = [], []
    for l in list(lines) + [""]:
        if l.strip():
            cur.append(l)
        elif cur:
            out.append("<p>" + "<br>".join(esc(x) for x in cur) + "</p>")
            cur = []
    return "".join(out)


def html_paras(s):
    """[[lines] per <p>] from Vikunja's HTML; tolerant of attributes and <br/>."""
    out = []
    for m in re.finditer(r"<p(?:\s[^>]*)?>(.*?)</p>", s or "", re.S):
        inner = re.sub(r"<br\s*/?>", "\n", m.group(1))
        inner = re.sub(r"</?(?!br)[a-z][^>]*>", "", inner)
        out.append(html.unescape(inner).split("\n"))
    return out


def paras_to_lines(paras):
    out = []
    for p in paras:
        if out:
            out.append("")
        out.extend(p)
    return out


def split_pre(s):
    """(text before the <pre> block, the block's lines or None)."""
    m = re.search(r"<pre(?:\s[^>]*)?>\s*(?:<code(?:\s[^>]*)?>)?(.*?)(?:</code>)?\s*</pre>", s or "", re.S)
    if not m:
        return s or "", None
    return (s[:m.start()] + s[m.end():]), html.unescape(m.group(1)).split("\n")


def note_html(note):
    return "<p>Roadmap note: {}</p>".format(esc(note)) if note else ""


def task_block(desc):
    """{note, title, public} from the roadmap's block of a task's text (the note paragraph and what
    follows it); title and public are None when absent, public is (repo, number)."""
    out = {"note": "", "title": None, "public": None}
    desc = desc or ""
    if NOTE_MARK not in desc:
        return out
    for i, p in enumerate(html_paras(desc[desc.index(NOTE_MARK):])):
        text = "\n".join(p)
        if i == 0 and text.startswith("Roadmap note:"):
            out["note"] = text[len("Roadmap note:"):].strip()
        elif text.startswith(TITLE_MARK):
            out["title"] = text[len(TITLE_MARK):].strip() or None
        elif text.startswith(PUBLIC_MARK):
            m = PUBLIC_RE.match(text[len(PUBLIC_MARK):].strip())
            if m:
                out["public"] = (m.group(1), int(m.group(2)))
    return out


def block_html(b):
    if not (b.get("note") or b.get("title") or b.get("public")):
        return ""
    s = "<p>Roadmap note:{}</p>".format(" " + esc(b["note"]) if b.get("note") else "")
    if b.get("title"):
        s += "<p>{} {}</p>".format(TITLE_MARK, esc(b["title"]))
    if b.get("public"):
        s += "<p>{} {}#{}</p>".format(PUBLIC_MARK, b["public"][0], b["public"][1])
    return s


def with_block(desc, **change):
    """The task's text with its roadmap block changed (note=, title=, public=); the text above the
    block (the mirror's) is kept."""
    desc = desc or ""
    b = task_block(desc)
    b.update(change)
    if NOTE_MARK in desc:
        desc = desc[:desc.index(NOTE_MARK)]
    return desc + block_html(b)


def task_note(desc):
    return task_block(desc)["note"]


def with_note(desc, note):
    return with_block(desc, note=note)


def columns_html(cols, values):
    return "".join("<p>{}: {}</p>".format(esc(c), "<br>".join(esc(x) for x in v.split("\n")))
                   for c, v in zip(cols, values))


def columns_from_html(cols, s):
    got = {}
    for p in html_paras(s):
        text = "\n".join(p)
        for c in cols:
            if text.startswith(c + ": ") or text == c + ":":
                got[c] = text[len(c) + 2:]
                break
    return [got.get(c, "") for c in cols]


# ── group, wave and release label texts ─────────────────────────────────────────────────────
def group_desc(score, intro, left=None):
    s = "<p>{}</p>".format(esc(score)) if score else ""
    s += paras_to_html(intro)
    if left:
        s += "<p>{}</p>".format(esc(left))
    return s


def parse_group_desc(s):
    paras = html_paras(s)
    score, left = None, None
    if paras and re.match(r"^Ease \S+ · Risk \S+$", "\n".join(paras[0])):
        score = paras.pop(0)[0]
    if paras and "\n".join(paras[-1]).startswith(LEFT_MARK):
        left = "\n".join(paras.pop())
    return score, paras_to_lines(paras), left


def wave_desc(intro, rule):
    return ("<hr>" if rule else "") + paras_to_html(intro)


def parse_wave_desc(s):
    s = s or ""
    return paras_to_lines(html_paras(s)), bool(re.match(r"^\s*<hr\s*/?>", s))


def release_desc(summary, frame):
    s = paras_to_html(summary)
    if frame:
        s += "<pre><code>{}</code></pre>".format(esc("\n".join(frame)))
    return s


def parse_release_desc(s):
    text, frame = split_pre(s)
    return paras_to_lines(html_paras(text)), frame


# ── ROADMAP.md → model ──────────────────────────────────────────────────────────────────────
def split_sections(lines):
    out = [(None, [])]
    for l in lines:
        if l.startswith("## "):
            out.append((l, []))
        else:
            out[-1][1].append(l)
    return out


def trim(lines):
    lines = list(lines)
    while lines and not lines[0].strip():
        lines.pop(0)
    while lines and not lines[-1].strip():
        lines.pop()
    return lines


def table_rows(body):
    """Rows of every table in body (header and separator dropped)."""
    out, i = [], 0
    while i < len(body):
        if body[i].startswith("| ") and i + 1 < len(body) and SEP_RE.match(body[i + 1]):
            i += 2
            while i < len(body) and body[i].startswith("|"):
                out.append(body[i])
                i += 1
            continue
        i += 1
    return out


def parse_group(head, body):
    m = GROUP_RE.match(head)
    rest = COUNT_RE.sub("", m.group(3)).rstrip()
    sm = SCORE_RE.match(rest)
    name, score = (sm.group(1), sm.group(2)) if sm else (rest, None)
    intro, rows, extra, has_table, i = [], [], [], False, 0
    body = trim(body)
    while i < len(body):
        l = body[i]
        if l.startswith("| ") and i + 1 < len(body) and SEP_RE.match(body[i + 1]):
            has_table = True
            i += 2
            while i < len(body) and body[i].startswith("|"):
                rows.append(body[i])
                i += 1
            continue
        if not has_table:
            intro.append(l)
        elif l.strip():
            extra.append(l)
        i += 1
    if extra:
        raise RoadmapError("{}: text after its table is not supported: {!r}".format(m.group(2), extra[0]))
    parsed = []
    for r in rows:
        pr = parse_issue_row(r)
        if pr is None:
            raise RoadmapError("{}: a row without an issue number: {!r}".format(m.group(2), r))
        parsed.append(pr)
    return {"code": m.group(2), "name": name, "score": score, "intro": trim(intro), "rows": parsed}


def parse_wave(head, body, rule):
    m = WAVE_RE.match(head)
    intro, groups, cur = [], [], None
    for l in body:
        if GROUP_RE.match(l):
            cur = [l, []]
            groups.append(cur)
        elif cur is None:
            intro.append(l)
        else:
            cur[1].append(l)
    if groups and trim(groups[-1][1]) and trim(groups[-1][1])[-1] == "---":
        groups[-1][1] = trim(groups[-1][1])[:-1]
    return {"n": int(m.group(1)), "name": m.group(2), "intro": trim(intro), "rule": rule,
            "groups": [parse_group(h, b) for h, b in groups]}


def parse_planning(body):
    """{section: [values per column]} from `## Planning items still open`."""
    out = {k: [] for k, *_ in PLANNING}
    subs, cur = {}, None
    for l in body:
        if l.startswith("### "):
            cur = l
            subs[cur] = []
        elif cur:
            subs[cur].append(l)
    for key, head, hdr, cols in PLANNING:
        if key == "parked":
            continue
        b = trim(subs.get(head, []))
        if b and b[-1] == "---":
            b = trim(b[:-1])
        if key == "housekeeping":
            item = None
            for l in b:
                if l.startswith("- "):
                    item = [l[2:]]
                    out[key].append(item)
                elif item is not None and l.strip():
                    item.append(l)
            out[key] = [["\n".join(it)] for it in out[key]]
        else:
            out[key] = [cells(r) for r in table_rows(b)]
    return out


def parse(text):
    lines = text.rstrip("\n").split("\n")
    secs = split_sections(lines)
    model = {"waves": [], "planning": None, "parked": [], "next": [], "releases": []}
    prev_body = []
    for h, b in secs:
        if h is None:
            pass
        elif WAVE_RE.match(h):
            rule = bool(trim(prev_body)) and trim(prev_body)[-1] == "---"
            model["waves"].append(parse_wave(h, b, rule))
        elif h == "## Planning items still open":
            model["planning"] = parse_planning(b)
        elif h.startswith("## Parked"):
            model["parked"] = [cells(r) for r in table_rows(b)]
        elif h == "## Next release":
            t = "\n".join(b)
            if SUMMARY_BEGIN in t:
                model["next"] = trim(t.split(SUMMARY_BEGIN, 1)[1].split(SUMMARY_END, 1)[0].split("\n"))
        elif RELEASE_RE.match(h):
            model["releases"].append({"title": h[3:], "body": trim(b)})
        prev_body = b
    if model["planning"] is None:
        raise RoadmapError("no `## Planning items still open` section")
    model["planning"]["parked"] = model["parked"]
    return model


def split_release_body(body):
    """(summary lines, frame lines or None): the frame starts at ROWS_INTRO."""
    if ROWS_INTRO in body:
        i = body.index(ROWS_INTRO)
        return trim(body[:i]), body[i:]
    return trim(body), None


# ── model → ROADMAP.md ──────────────────────────────────────────────────────────────────────
def released_counts(releases):
    """Rows per group across the release sections, as the sections show them."""
    counts = {}
    for rel in releases:
        g = None
        for l in rel["body"]:
            m = REL_GROUP_RE.match(l)
            if m:
                g = m.group(2)
            elif l.startswith("### "):
                g = None
            elif g and ROW_RE.match(l):
                counts[g] = counts.get(g, 0) + 1
    return counts


def group_counts(g):
    done = sum(1 for r in g["rows"] if r["done"])
    return done, len(g["rows"]) - done


def group_heading(g, released, next_version):
    done, open_ = group_counts(g)
    parts = []
    if released:
        parts.append("released: {}".format(released))
    if done:
        parts.append("done for {}: {}".format(next_version, done))
    if open_:
        parts.append("open: {}".format(open_))
    base = g["name"] + (" — " + g["score"] if g["score"] else "")
    return "### {}{} {}{}".format("✅ " if open_ == 0 else "", g["code"], base, "".join(" · " + p for p in parts))


def glance(model, released, next_version):
    out = ["## At a glance", "",
           "Per group: its scores, and where its rows are. *released* = shipped in a release (the "
           "release sections say which); *done for {v}* = done on `main`, ships at the next "
           "boundary; *open* = still to do.".format(v=next_version), "",
           "| Wave | Group | Ease | Risk | released | done for {} | open |".format(next_version),
           "|------|-------|:-:|:-:|---:|---:|---:|"]
    for w in model["waves"]:
        for g in w["groups"]:
            done, open_ = group_counts(g)
            m = re.match(r"^Ease (\S+) · Risk (\S+)$", g["score"] or "")
            title = re.sub(r" — added .*$", "", g["name"])
            out.append("| {} | {}{} {} | {} | {} | {} | {} | {} |".format(
                w["n"], "✅ " if open_ == 0 else "", g["code"], title,
                m.group(1) if m else "–", m.group(2) if m else "–",
                released.get(g["code"]) or "–", done or "–", open_ or "–"))
    return out


def planning_row(key, vals, done):
    vals = list(vals)
    if done:
        vals[0] = "✅ " + vals[0]
    return row_line(vals)


def render(model):
    """The whole ROADMAP.md from a model whose waves hold only the groups listed in the waves,
    ordered latest wave first; planning values per section; release bodies already rendered."""
    releases = model["releases"]
    if not releases:
        raise RoadmapError("no release: nothing to count the next version from")
    latest = max((r["title"].split(" ", 2)[1] for r in releases), key=version_key)
    nv = bump(latest)
    released = released_counts(releases)
    out = HEADER.rstrip("\n").split("\n") + [""]
    out += glance(model, released, nv) + [""]
    out += ["## Planning items still open", ""]
    pl = model["planning"]
    for key, head, hdr, cols in PLANNING:
        rows = pl.get(key, [])
        if key == "parked":
            out += ["---", "", head, ""] + PARKED_INTRO + [""] + hdr
            out += [planning_row(key, v, d) for v, d in rows] + [""]
            continue
        out += [head, ""]
        if key == "gate":
            out += GATES_INTRO + [""]
        if key == "housekeeping":
            for v, d in rows:
                item = v[0].split("\n")
                out += ["- " + item[0]] + item[1:]
            out += [""]
        else:
            out += hdr + [planning_row(key, v, d) for v, d in rows] + [""]
    first = True
    for w in model["waves"]:
        if not w["groups"]:
            continue
        if first or w["rule"]:
            out += ["---", ""]
        first = False
        out += ["## Wave {} — {}".format(w["n"], w["name"]), ""] + w["intro"] + [""]
        for g in w["groups"]:
            out += [group_heading(g, released.get(g["code"]), nv), ""]
            if g["intro"]:
                out += g["intro"] + [""]
            if g["rows"]:
                out += ISSUE_HEADER + [issue_row_line(r) for r in g["rows"]] + [""]
    out += ["---", "", "## Next release", ""] + NEXT_INTRO + ["", SUMMARY_BEGIN] + \
           (model["next"] or [""]) + [SUMMARY_END, ""]
    for r in sorted(releases, key=lambda r: version_key(r["title"].split(" ", 2)[1]), reverse=True):
        out += ["## " + r["title"], ""] + r["body"] + [""]
    return re.sub(r"\n{3,}", "\n\n", "\n".join(out)).rstrip("\n") + "\n"


def model_for_render(parsed):
    """The parsed file reshaped for render() — the check that parse and render agree."""
    pl = {}
    for key, *_ in PLANNING:
        rows = []
        for v in parsed["planning"][key]:
            v = list(v)
            done = v[0].startswith("✅ ")
            if done:
                v[0] = v[0][2:]
            rows.append((v, done))
        pl[key] = rows
    return {"waves": sorted(parsed["waves"], key=lambda w: -w["n"]), "planning": pl,
            "next": parsed["next"], "releases": parsed["releases"]}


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


# ── Vikunja ─────────────────────────────────────────────────────────────────────────────────
class VikunjaError(Exception):
    pass


class Vikunja:
    """API v1 with a token. `writes=False` refuses every write (dry run, read-only token)."""

    def __init__(self, url, token, writes=True, log=None):
        self.base = url.rstrip("/") + "/api/v1"
        self.token = token
        self.writes = writes
        self.log = log or (lambda m: None)
        self.wrote = 0

    def call(self, method, path, body=None):
        if method != "GET" and not self.writes:
            raise VikunjaError("write refused (read-only): {} {}".format(method, path))
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(self.base + path, data=data, method=method)
        req.add_header("Authorization", "Bearer " + self.token)
        if data is not None:
            req.add_header("Content-Type", "application/json")
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                raw = r.read()
        except urllib.error.HTTPError as e:
            raise VikunjaError("{} {}: HTTP {} {}".format(method, path, e.code, e.read()[:300]))
        except urllib.error.URLError as e:
            raise VikunjaError("{} {}: {}".format(method, path, e.reason))
        if method != "GET":
            self.wrote += 1
        return json.loads(raw) if raw.strip() else None

    def pages(self, path):
        sep = "&" if "?" in path else "?"
        page = 1
        while True:
            items = self.call("GET", "{}{}page={}&per_page=50".format(path, sep, page)) or []
            if not items:
                return
            for it in items:
                yield it
            page += 1

    # projects
    def projects(self):
        return list(self.pages("/projects"))

    def project_by_title(self, title):
        for p in self.pages("/projects"):
            if p.get("title") == title:
                return p
        return None

    def create_project(self, title, description=""):
        return self.call("PUT", "/projects", {"title": title, "description": description})

    def table_view(self, pid):
        for v in self.call("GET", "/projects/{}/views".format(pid)) or []:
            if v.get("view_kind") in ("table", 2):
                return v["id"]
        raise VikunjaError("project {} has no Table view".format(pid))

    def tasks(self, pid, view):
        """Every task of the project, done ones too, with its position in the view."""
        seen, out = set(), []
        for t in self.pages("/projects/{}/views/{}/tasks".format(pid, view)):
            if t["id"] not in seen:
                seen.add(t["id"])
                t["labels"] = t.get("labels") or []
                out.append(t)
        return out

    def create_task(self, pid, title, description="", done=False):
        return self.call("PUT", "/projects/{}/tasks".format(pid),
                         {"title": title, "description": description, "done": done})

    def delete_task(self, tid):
        return self.call("DELETE", "/tasks/{}".format(tid))

    def update_task(self, task):
        return self.call("POST", "/tasks/{}".format(task["id"]), task)

    def set_position(self, tid, view, pos):
        return self.call("POST", "/tasks/{}/position".format(tid), {"project_view_id": view, "position": pos})

    def add_label(self, tid, lid):
        return self.call("PUT", "/tasks/{}/labels".format(tid), {"label_id": lid})

    def remove_label(self, tid, lid):
        return self.call("DELETE", "/tasks/{}/labels/{}".format(tid, lid))

    # labels
    def labels(self):
        out = {}
        for l in self.pages("/labels"):
            out.setdefault(l["title"], l)
        return out

    def create_label(self, title, description=""):
        return self.call("PUT", "/labels", {"title": title, "description": description})

    def delete_label(self, lid):
        return self.call("DELETE", "/labels/{}".format(lid))

    # sharing
    def project_teams(self, pid):
        return list(self.pages("/projects/{}/teams".format(pid)))

    def share_project(self, pid, team_id, permission=1):
        """Share with a team; permission 0 read, 1 read and write, 2 admin (Vikunja 2.8's field)."""
        return self.call("PUT", "/projects/{}/teams".format(pid), {"team_id": team_id, "permission": permission})

    def update_label(self, label):
        return self.call("POST", "/labels/{}".format(label["id"]),
                         {"title": label["title"], "description": label.get("description") or "",
                          "hex_color": label.get("hex_color") or ""})


def task_number(title):
    m = re.match(r"^#(\d+) ", title or "")
    return int(m.group(1)) if m else None


def task_ref(title):
    """(repo, number) from a title `#N …` or `Community#N …`, else None."""
    m = TASK_REF_RE.match(title or "")
    return (m.group(1) or "", int(m.group(2))) if m else None


def repo_projects(vk, repo_project):
    """{repo: project} for the main repo project ('') and every other `<org>/<repo>` project."""
    # The organisation is matched without regard to case, as Forgejo does
    # (tappaas and TAPPaaS are one organisation).
    org = repo_project.split("/", 1)[0].lower()
    main = repo_project.split("/", 1)[1] if "/" in repo_project else ""
    out = {}
    for p in vk.projects():
        t = p.get("title") or ""
        o, _, repo = t.partition("/")
        if o.lower() != org or not repo or "/" in repo:
            continue
        if repo == main:
            out[""] = p
        else:
            out.setdefault(repo, p)
    return out


def task_label_titles(t):
    return [l["title"] for l in t.get("labels") or []]


def roadmap_section(t):
    """The planning section (decision, gate …) or `row` of a Roadmap task; `roadmap: private` is
    not a section."""
    for x in task_label_titles(t):
        if x.startswith("roadmap: ") and x != PRIVATE_LABEL:
            return x[len("roadmap: "):]
    return None


def is_private(t):
    return PRIVATE_LABEL in task_label_titles(t)


def label_value(t, prefix):
    for x in task_label_titles(t):
        if x.startswith(prefix):
            return x[len(prefix):]
    return None
