# Releasing TAPPaaS

**A release is a release-train boundary.** Every two weeks `tappaas-train.sh boundary`, run on
the mothership of the site where TAPPaaS is developed, promotes the revision that has soaked on
`staging` to `stable` and cuts the next one from `main` into `staging`. The revision it cuts gets
the next version — an annotated tag, `v<MAJOR>.<MINOR>` — and the same version reaches
production at the boundary after. How to run a boundary, and what it refuses, is the operator
reference: [RELEASE-TRAIN.md](../src/foundation/tappaas-cicd/RELEASE-TRAIN.md). Why it works
this way is [ADR-028](../docs/ADR/ADR-028%20-%20Release%20Cadence%20and%20Patching.md), D9
(the train), D12 (urgent fixes) and D13 (versions).

```mermaid
flowchart LR
  M[main] -->|boundary: cut + tag v2.2| S[staging]
  S -->|next boundary, after the soak| P[stable]
  F[urgent fix] -.->|patch: v2.2.1| S
```

## What is in this directory

| File | What it is |
|------|------------|
| [`releases.json`](releases.json) | **The release history**: every version, the commit it names, and the day it reached staging and production. Written by `tappaas-train` at each boundary and urgent fix; [`RELEASES.md`](../RELEASES.md) at the repository root is rendered from it. |
| [`roadmap-cut.py`](roadmap-cut.py) | **The ROADMAP.md cut**, run by the boundary just before `main` reaches staging: every ✅ row (`#N`, `FW #N`, `Community#N`) leaves the waves for a `## Release <version>` section, `## Next release` becomes its summary, the promoted release gets its production date. `--check` shows what it would do; `--normalize` rewrites counts without cutting. Tested by `scripts/test/test-roadmap-cut.sh`. |
| [`roadmap-generate.py`](roadmap-generate.py) | **ROADMAP.md from Vikunja** ([ADR-053](../docs/ADR/ADR-053%20-%20Backlog%20Board%20Module.md) D11): reads the mirrored tasks of `TAPPaaS/TAPPaaS` and every other `TAPPaaS/<repo>` project (`Community#36`), the `Roadmap` project and the roadmap's labels and writes the roadmap in its usual layout; counts and *At a glance* computed; a row's title is its `Roadmap title:` line, else Forgejo's. `--cut <version> --date …` is the boundary's step done in Vikunja (done rows get the release's label, `release: next` becomes its summary, a finished group leaves the waves), then the file is written; `--check` writes nothing. `--public [--codeberg-last N]` writes the published copy (private rows out, rows cite `Roadmap#N`) for the Documentation repository's `roadmap/ROADMAP.public.md`. The boundary uses it when `tappaas-train roadmap-source vikunja …` is recorded; the default stays `roadmap-cut.py`. |
| [`roadmap-seed.py`](roadmap-seed.py) | **The one-time seed** of Vikunja from today's ROADMAP.md (scores, notes, groups, waves, planning items, releases); idempotent, `--dry-run`, run again after the go-live pull. Rows whose issue has no task are reported, not created; a wave's row is kept as a `roadmap: row` task in `Roadmap`. `<Repo>#N` rows go to `tappaas/<Repo>` (the organisation of `--repo-project`). |
| [`roadmap-public-seed.py`](roadmap-public-seed.py) | **The public list** on the forge, `TAPPaaS/Roadmap`: marks private rows (`roadmap: private`, by `--private` rules; default `group:G1.6` and `label:security`), makes one issue per open publishable row and writes `Public: Roadmap#N` into the private task; idempotent, `--dry-run`. *The public list*, below. |
| [`roadmap-edit.py`](roadmap-edit.py) | **Editing the roadmap** in Vikunja: `show`, `set` (scores, note, group, place, title, private), `item add/set/move/close/show` for planning items, `next`. What sessions use instead of editing ROADMAP.md: *Editing the roadmap*, below. |
| `roadmap_vikunja.py` | What they share: the model, parse and render, where each part lives in Vikunja (its docstring), the task text's roadmap block, the API client. |
| `test-roadmap-roundtrip.py` | All of them against a fake Vikunja (and a fake Forgejo for the public seed): seed, generate, compare with ROADMAP.md, the relay's rewrite, `--cut` against `roadmap-cut.py`, titles, the public list and `--public`, the editing CLI. Run by `scripts/test/test-roadmap-generate.sh`. |
| `changelog.sh` | Release notes between two refs: the issues delivered and the changes, grouped, plus the config migrations added (ADR-025 D6). `--enrich` adds issue titles from the forge. |
| `bump-version.sh` | Repoints `templates/tappaas-nixos.json` and `network/network.json` at newly built VM images and writes each image's SHA-256 beside its URL, from the release's signed `SHA256SUMS`; `--check` reports drift. Tested by `scripts/test/test-image-hashes.sh`. |
| `publish-image-release.sh` | Publishes a built image release (a build script's output directory) to `artifacts.tappaas.org` and to the GitHub backup release in `TAPPaaS/images`, then reads both back; `--ak-only` (the test repository, no GitHub) and `--remove` for test runs, `--draft` for a GitHub draft by hand. The image pipelines run it. Tested by `scripts/test/test-publish-image-release.sh`. |
| `mirror-image-release.sh` | The repair tool: copies an image release from GitHub into `artifacts.tappaas.org` (each file checked against `SHA256SUMS` first), or with `--sig-only` its signature alone. Run from inside the site with a write token. Tested by `scripts/test/test-mirror-image-release.sh`. |
| `image-hosts.sh` | What those scripts and `sign-image-release.sh` share: uploads, downloads and read-backs on both hosts. |
| `sign-image-release.sh` | Signs an image release's `SHA256SUMS` with a release manager's key and uploads `SHA256SUMS.sig` — the step CI cannot do. See `src/foundation/tappaas-cicd/SIGNING.md`, *Signing an image release*. |
| `lib.sh` | Logging helpers shared by the release scripts (sourced, not run). |

`make-release.sh`, the driver for the procedure before the train (cut `rc/<ver>`, tag it,
fast-forward `stable` from the candidate), was retired on 2026-10-02: it skipped staging, so it
could not keep `stable ⊆ staging`.

## The roadmap from Vikunja

**Until the self-hosting cut-over (2026-12-01/02, done before the 2.6 boundary on 2026-12-07)** production `ROADMAP.md` is written by hand
on `main`, and the boundary runs `roadmap-cut.py`; the scripts below run against the test Vikunja
on hrossen's `tappaas` environment. **From the cut-over** `ROADMAP.md` is sunset: the roadmap
lives in Vikunja, is edited there (*Editing the roadmap*) and published from it (ADR-053 D11,
*After the cut-over*).

**The freeze**, in one commit at the cut-over: `ROADMAP.md` as it stands is copied to
`release/ROADMAP.frozen.md` and `ROADMAP.md` becomes a pointer to the published page. The roadmap
tests (`test-roadmap-cut.sh`, `test-roadmap-generate.sh`) read the frozen copy once `ROADMAP.md`
has no waves, and fail if it is missing; it is also what the first generate is compared with and
what `roadmap-cut.py` cuts if 2.6 has to fall back: `cp release/ROADMAP.frozen.md ROADMAP.md`,
commit, `tappaas-train roadmap-source roadmap-cut`, `boundary --resume` (edits made in Vikunja since
the freeze are not in it).

| In ROADMAP.md | In Vikunja |
|---|---|
| an issue row | the task mirrored from Forgejo; labels `ease: H/M/L`, `risk: H/M/L`, `group: …`, `wave: …`; a paragraph `Roadmap note: …` in its text; its place in the group is its position in the project's **Table** view |
| a row of another repo, `Community#36` | the same, on task `#36 …` in the project `tappaas/Community` that the relay makes for that repo; the generator reads every `tappaas/…` project and writes `<Repo>#N` for a task outside `tappaas/TAPPaaS` |
| its short title, when Forgejo's differs | a paragraph `Roadmap title: …` after the note (the seed writes it; the generator prefers it) |
| its public item | a paragraph `Public: Roadmap#N` after the note (the public seed writes it; `--public` cites it) |
| a row that is not published | the label `roadmap: private` |
| a row whose task is missing (not mirrored yet, or its repo has no project) | the seed reports it and never makes the mirrored task. In a wave the row is **kept** as a task `Community#36 …` in `Roadmap`, label `roadmap: row` plus the row's labels, note and tick, so the round trip loses nothing; the seed deletes it once the mirrored task exists. In a release section the row stays text in the frame |
| a group, a wave | labels `group: G7.1 DevOps stack` (text: `Ease H · Risk M`, the intro, `Left the waves …` once released completely) and `wave: 7 enhance the stacks` (text: the intro) |
| decisions, gates, ADRs to write, housekeeping, parked | tasks in the project `Roadmap`, label `roadmap: decision` …; one `Column: value` paragraph per column |
| Next release | the text of the label `release: next` |
| a release section | the label `release: 2.4 — staging …` on the tasks it carried; text: the summary, then the section's frame with `{{5:#N}}` (`{{5:Community#N}}`) for each row |

The note, title and public paragraphs are the task text's **roadmap block**: everything from
`<p>Roadmap note:` on is Vikunja's own, and the relay keeps it when it rewrites the text above
from Forgejo. With a title or public line the note paragraph is written even when empty.

**The token** is the vikunja module's roadmap writer (`roadmap-writer`, since vikunja 0.4.0):
every vikunja update copies it to the mothership. Use it for seeding, cutting, generating, editing
and the public seed alike: Vikunja shows a label only to its owner or to a reader of a task that
carries it (`release: next` is on no task), and lets only its owner change it — the writer takes
over the roadmap's labels when it is set up.

```bash
export VIKUNJA_URL="$(cat ~/secrets/vikunja-roadmap.vikunja-tappaas.url)"
T=~/secrets/vikunja-roadmap.vikunja-tappaas.token
release/roadmap-seed.py --token-file "$T" --dry-run        # then without --dry-run
release/roadmap-generate.py --token-file "$T" --file /tmp/ROADMAP.generated.md
```

### The public list

`TAPPaaS/Roadmap` on the forge (issues only, public) holds one item per open row that may be
published; the published roadmap cites them as `Roadmap#N`, released rows keep their Codeberg
`#N`. Security rows stay private: `roadmap-public-seed.py` marks every row matching a `--private`
rule with `roadmap: private` — by default every row of **G1.6** (secrets and privileged access) and
every task labelled **security** (`--private group:G1.6 --private label:security`; `wave:N` also
works; `--private none` for no rule). The label is only added; to publish a row, take it off in
Vikunja (`roadmap-edit.py set #N --not-private`) and run the seed again.

What the operator makes once, on the forge (the script makes neither the repository nor tokens):

```bash
# on the Forgejo VM: a restricted user that may write to the public list only
sudo forgejo-admin admin user create --username roadmap-publisher --email roadmap-publisher@tappaas.invalid \
  --random-password --must-change-password=false --restricted
# in the web UI, as an owner of TAPPaaS: new public repository TAPPaaS/Roadmap (issues on, code, wiki
# and pull requests off); Settings → Collaborators: roadmap-publisher with Write
sudo forgejo-admin admin user generate-access-token --username roadmap-publisher \
  --token-name roadmap-public-seed --scopes write:issue --raw   # → ~/secrets/forgejo-roadmap.token on the mothership (0600)
```

Then, from the mothership (`--codeberg-last` is the highest issue number migrated from Codeberg):

```bash
release/roadmap-public-seed.py --token-file "$T" --forgejo-url https://forgejo.tappaas.org \
  --forgejo-token-file ~/secrets/forgejo-roadmap.token --codeberg-last <N> --dry-run   # then without
release/roadmap-generate.py --token-file "$T" --public --codeberg-last <N> \
  --file <Documentation checkout>/roadmap/ROADMAP.public.md
```

The Documentation repository builds its Roadmap page from that file (its BUILD.md, *The
roadmap*). Run the public seed again after rows are added; it also brings a changed title, note,
group or done state to the public item.

### Editing the roadmap

From the cut-over nobody edits `ROADMAP.md`: people use Vikunja's web app or `roadmap-edit.py`,
Claude sessions use `roadmap-edit.py` on the mothership (writer token in `VIKUNJA_TOKEN` or
`--token-file`, `VIKUNJA_URL` set as above). Every command takes `--dry-run`.

| To … | Run |
|---|---|
| see a row | `release/roadmap-edit.py show #930` (also `Community#36`) |
| set its scores or note | `release/roadmap-edit.py set #930 --ease M --risk L --note "2026-12-03: built in abc1234; live test next"` |
| put an issue on the roadmap, or move it | `release/roadmap-edit.py set #930 --group G7.1` (its wave follows; at the group's end) |
| place it in its group | `… set #930 --top`, `--after #415`, `--before #415` |
| take it off the roadmap | `… set #930 --group none` |
| give it a short title | `… set #930 --title "Backlog board"` (`--no-title`: Forgejo's) |
| keep it out of the public copy | `… set #930 --private` (`--not-private` to publish) |
| add a decision, gate, ADR, housekeeping item or parked row | `release/roadmap-edit.py item add decision "#D12" "Which forge for images?" "#415" --top` (the values in the section's column order) |
| change, move, tick one | `… item set "#D12" "Waits on=the operator"`, `… item move "#D12" --after "#D3"`, `… item close "#D12"` |
| write the next release's summary | `release/roadmap-edit.py next --text "What 2.7 delivers …"` (no option prints it) |

The rules stay those of *How to read it* in the roadmap: a note at most two lines (200
characters), status, date, commit and the one fact that matters; a row is done when its issue is
closed on the forge (the relay ticks it), a planning item with `item close`. Groups and waves are
labels (`group: G7.1 DevOps stack`, `wave: 7 …`), their intros the labels' texts in Vikunja.
Generate and publish afterwards (*The public list*), or wait for the next boundary.

## Versions

| Change | Version | Made by |
|---|---|---|
| a boundary | the next minor: 2.1 → 2.2 | `tappaas-train.sh boundary` |
| a boundary that changes shape | the next major: 2.7 → 3.0 | `tappaas-train.sh boundary --major` |
| an urgent fix | a third number: 2.2 → 2.2.1 | `tappaas-train.sh patch <channel> <commit> --why …` |

`tappaas-train.sh releases` lists them; `git checkout v<version>` gives you the code of one. Two
other version surfaces are separate from the product version and are not touched by the train:

- **Image tags** (`nixos-template-v*`, `opnsense-firewall-v*`) name VM images built on GitHub
  Actions. `bump-version.sh` moves the module configs to a new one.
- **Each module's own `version`** in its JSON, maintained by hand with the module.

## Release notes

```bash
release/changelog.sh --from v2.1 --to v2.2 --enrich > NOTES.md
```

## New VM images

Images are built on the forge by the image pipelines (`.woodpecker/image-nixos.yml`,
`.woodpecker/image-opnsense.yml`), on the image builder (`src/devops/woodpecker-builder`), from a
tag only release managers may push to the forge (`origin`). The pipeline publishes the release
to `artifacts.tappaas.org` and, as the backup, to a GitHub release in the unmirrored
`TAPPaaS/images`, and reads both back. Then the release is signed and the configs are
repointed; the change travels the train like any other commit:

```bash
git tag nixos-template-v1.5      # then send the tag to origin (the forge) only
# … wait for the image pipeline on ci.tappaas.org …
AK_TOKEN_FILE=~/.tappaas/artifacts-token release/sign-image-release.sh nixos-template-v1.5
release/bump-version.sh --nixos 1.5      # then commit and push to main
```

`sign-image-release.sh` puts `SHA256SUMS.sig` on both hosts (the artifact repository only from
inside the site, with its token; otherwise `mirror-image-release.sh <tag> --sig-only` copies it
later).

A test run first, when the build itself changed: run the pipeline by hand with `IMAGE=nixos` (or
`opnsense`) and `IMAGE_VERSION=0.0-<something>`. It publishes to `tappaas-images-test` only,
reads it back and removes it. It never touches GitHub or the real repository: a manual run gets
only the test repository's token (`ak_image_test_token`); `ak_image_token` and
`github_release_token` are given to tag runs alone.

Installs download from `artifacts.tappaas.org` first (`imageLocation`) and from the GitHub
release when that fails (`imageLocationFallback`); either way the file must match
`imageSha256`. `bump-version.sh` writes both, and refuses until the repository serves the image
with the release's hash (`TAPPAAS_IMAGE_PRIMARY_BASE=` points at the GitHub release alone). The
releases built before the move are in `TAPPaaS/TAPPaaS`: for those, set
`TAPPAAS_IMAGE_RELEASE_BASE=https://github.com/TAPPaaS/TAPPaaS/releases/download` and
`TAPPAAS_IMAGE_TAG_REMOTES="origin github"`.
