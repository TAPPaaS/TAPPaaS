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
| [`roadmap-generate.py`](roadmap-generate.py) | **ROADMAP.md from Vikunja** ([ADR-053](../docs/ADR/ADR-053%20-%20Backlog%20Board%20Module.md) D11): reads the mirrored tasks of `tappaas/TAPPaaS` and every other `tappaas/<repo>` project (`Community#36`), the `Roadmap` project and the roadmap's labels with a read-only token and writes the roadmap in its usual layout; counts and *At a glance* computed. **In test only** on hrossen's `tappaas` environment. `--cut <version> --date …` is the boundary's step done in Vikunja (done rows get the release's label, `release: next` becomes its summary, a finished group leaves the waves), then the file is written; `--check` writes nothing. Production keeps `roadmap-cut.py` at the boundary until go-live. |
| [`roadmap-seed.py`](roadmap-seed.py) | **The one-time seed** of Vikunja from today's ROADMAP.md (scores, notes, groups, waves, planning items, releases); idempotent, `--dry-run`, run again after the go-live pull. Rows whose issue has no task are reported, not created; a wave's row is kept as a `roadmap: row` task in `Roadmap`. `<Repo>#N` rows go to `tappaas/<Repo>` (the organisation of `--repo-project`). |
| `roadmap_vikunja.py` | What the two share: the model, parse and render, where each part lives in Vikunja (its docstring), the API client. |
| `test-roadmap-roundtrip.py` | Both against a fake Vikunja: seed, generate, compare with ROADMAP.md, the relay's rewrite, `--cut` against `roadmap-cut.py`. Run by `scripts/test/test-roadmap-generate.sh`. |
| `changelog.sh` | Release notes between two refs: the issues delivered and the changes, grouped, plus the config migrations added (ADR-025 D6). `--enrich` adds issue titles from the forge. |
| `bump-version.sh` | Repoints `templates/tappaas-nixos.json` and `network/network.json` at newly built VM images and writes each image's SHA-256 beside its URL, from the release's signed `SHA256SUMS`; `--check` reports drift. Tested by `scripts/test/test-image-hashes.sh`. |
| `sign-image-release.sh` | Signs an image release's `SHA256SUMS` with a release manager's key and uploads `SHA256SUMS.sig` — the step CI cannot do. See `src/foundation/tappaas-cicd/SIGNING.md`, *Signing an image release*. |
| `lib.sh` | Logging helpers shared by the release scripts (sourced, not run). |

`make-release.sh`, the driver for the procedure before the train (cut `rc/<ver>`, tag it,
fast-forward `stable` from the candidate), was retired on 2026-10-02: it skipped staging, so it
could not keep `stable ⊆ staging`.

## The roadmap from Vikunja

**A test, not yet the way of working.** Production `ROADMAP.md` is still written by hand on
`main`, and the boundary still runs `roadmap-cut.py`. The scripts below run against the test
Vikunja on hrossen's `tappaas` environment (ADR-053 D11); after go-live the roadmap is edited in
Vikunja and generated.

| In ROADMAP.md | In Vikunja |
|---|---|
| an issue row | the task mirrored from Forgejo; labels `ease: H/M/L`, `risk: H/M/L`, `group: …`, `wave: …`; a paragraph `Roadmap note: …` in its text; its place in the group is its position in the project's **Table** view |
| a row of another repo, `Community#36` | the same, on task `#36 …` in the project `tappaas/Community` that the relay makes for that repo; the generator reads every `tappaas/…` project and writes `<Repo>#N` for a task outside `tappaas/TAPPaaS` |
| a row whose task is missing (not mirrored yet, or its repo has no project) | the seed reports it and never makes the mirrored task. In a wave the row is **kept** as a task `Community#36 …` in `Roadmap`, label `roadmap: row` plus the row's labels, note and tick, so the round trip loses nothing; the seed deletes it once the mirrored task exists. In a release section the row stays text in the frame |
| a group, a wave | labels `group: G7.1 DevOps stack` (text: `Ease H · Risk M`, the intro, `Left the waves …` once released completely) and `wave: 7 enhance the stacks` (text: the intro) |
| decisions, gates, ADRs to write, housekeeping, parked | tasks in the project `Roadmap`, label `roadmap: decision` …; one `Column: value` paragraph per column |
| Next release | the text of the label `release: next` |
| a release section | the label `release: 2.4 — staging …` on the tasks it carried; text: the summary, then the section's frame with `{{5:#N}}` (`{{5:Community#N}}`) for each row |

```bash
VIKUNJA_URL=https://vikunja.<domain> release/roadmap-seed.py --token-file ~/.vikunja-roadmap-rw --dry-run
VIKUNJA_URL=https://vikunja.<domain> release/roadmap-generate.py --token-file ~/.vikunja-roadmap-ro
```

Use tokens of the **same Vikunja user** for seeding, cutting and generating: Vikunja lists a label to
a user who made it or who can read a task carrying it, and `release: next` is on no task.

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

Images are built from a tag pushed to the **`github`** remote (that fires the Actions build; the
mirror does not trigger it promptly), then the configs are repointed and the change travels the
train like any other commit. The tag goes to **`origin` first**: the push mirror deletes a tag
that is only on GitHub, which breaks the image's download URL. `bump-version.sh` refuses a tag
that is not on both:

```bash
git tag nixos-template-v1.5 && git push origin nixos-template-v1.5 && git push github nixos-template-v1.5
# … wait for the GitHub Release …
release/sign-image-release.sh nixos-template-v1.5
release/bump-version.sh --nixos 1.5      # then commit and push to main
```
