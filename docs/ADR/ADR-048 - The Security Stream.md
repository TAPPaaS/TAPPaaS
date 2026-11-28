# ADR-048 — The Security Stream

| | |
|---|---|
| **Status** | **Proposed** — v0.6: ADRs reach Codeberg with the release, no `design` branch; the documentation site is built from `main`; no question open; for the operator's acceptance |
| **Version** | 0.6 |
| **Date** | 2026-11-28 |
| **Author** | Lars Rossen |
| **Deciders** | @LarsRossen |
| **Closes / addresses** | The delivery half of [ADR-047](<ADR-047 - CVE Decisions and the Daily Work.md>). Amends ADR-028 (private channels, a daily patch line, a public line 14 days behind), ADR-033 (subscriber tags, a second remote, a stream key for data) and ADR-045 (decisions no longer travel only with a release). |
| **Changelog** | v0.1 (2026-11-10): first draft, a soft paywall over open development. v0.2 (2026-11-11): the operator's model, replacing it. **Development is private**: unstable and staging live on a server we run. **Production exists twice**: a subscriber line with daily bug, security and decision patches, and a public line that gets the same feature releases at the same boundaries and each patch 14 days later. Access by **per-site tokens** on that server. Both the decision feed and the patches are paid. A person signs every patch release. Canary: hrossen and makerfloss, two days. v0.3 (2026-11-11): **Proposed.** A fix for a known-exploited CVE goes to the public line at once. The licence stays plain MPL-2.0 and the embargo is practical only: no subscriber terms, no contributor agreement. The forge is Forgejo on a rented server, its own TAPPaaS site, administered by Lars, best effort. A lapsed token works for 14 more days. A production canary on the subscriber line joins the ring. The roadmap and the ADRs are published at once from private `main`. A bug fix enters the daily patch only with a `Patch:` trailer naming how it affects operation. v0.4 (2026-11-11): the production canary runs a separately signed **canary tag** that only canary-ring sites accept, signed in the same `sign-day` sitting (D4, D8). The two remaining choices are listed as deferred. No question is open. v0.5 (2026-11-24): the operator's decisions for the self-hosting cut-over. **The forge is forgejo.tappaas.org in hrossen's `tappaas` environment**, with a Hetzner standby later; development lives in `TAPPaaS/TAPPaaS`, the subscriber line in `TAPPaaSBiz/production`, and the staging site reads development with a read token (D7). **Codeberg receives a filtered publication**, never a push mirror: public `stable`, the tags reachable from it and `design`; its other branches are deleted after the 2.6 boundary (D6). Codeberg issues are the public intake, the forge holds the work tracker and a public reference list (D6). The paid line carries security and serious bug fixes only (D2). A line's cherry-picked patches replace ADR-028's `staging ⊆ main` with a provenance rule (D3). The pipelines that run it are D10. A first cut for the 2.6 boundary is named under Phases. Tokens are issued by hand and billing is outside TAPPaaS. The five draft questions were answered the same day (Open questions); an image tag may only sit on a publishable commit (D3 rule 7). `ROADMAP.md` is retired: the roadmap is generated from the tracker into `TAPPaaS/Roadmap`, and `design` carries the ADRs only (D6, D10). 2026-11-25: four weeks and a boundary drawn; **patched staging is paid** and is published as `staging` in the subscriber repository, there is no unpatched staging (D1, D7); **urgent patches are signed at once, the rest weekly** (D4); the embargo counts from the day subscriber production got a patch, across releases, and a tag from a release's days on staging reaches production only after its days there (D3, D10). 2026-11-26: **the production canary is the Hetzner site and it gates the release**: a signed subscriber tag goes to a `canary` branch first, and `production` moves when the canary has updated and passed its tests; the `-rc` canary tags are dropped (D4, D8, D10). **Names**: `main`, `staging`, `production` (subscribers) and `stable` (public: production minus the embargoed patches); the subscriber branch is `production`, no longer `stable` (D1); the subscriber repository is renamed `TAPPaaSBiz/TAPPaaS` (was `TAPPaaSBiz/production`), since it holds `staging` too (D7). v0.6 (2026-11-28): **ADRs travel with the release** (operator). An ADR is a file like any other: it is on `main` and every branch, and Codeberg gets a new or corrected ADR when the production release that holds it reaches `stable`. The `design` branch and its pipeline are dropped; the public roadmap cites issues, not ADRs. **The documentation site, tappaas.org, is built from the forge's private `main`** and so shows documents, ADRs included, before their release: the operator's choice, with the embargo consequence stated in D6 (D6, D10). |

A production site gets a fix or a CVE decision when the release that carries it reaches `stable`,
up to four weeks after it was made. This ADR adds a daily stream of bug fixes, security patches
and decisions to production, and makes that stream the paid product: subscribers get it daily,
everyone gets it 14 days later. Features keep the train and its soak, and reach both at the same
boundary.

## Context

- A site reads its code and its CVE decisions from the branch it tracks. `stable` moves every two
  weeks and is one release behind `staging`.
- Debian guests, the nodes and the firewall patch themselves from their distributions (ADR-028
  D5). NixOS guests move when the pin moves, a container image when its pin line moves, and
  TAPPaaS's own code when a release moves.
- ADR-028 D12 and D15 allow an urgent fix on `stable` between boundaries, by hand, numbered
  `vMAJOR.MINOR.N` and signed.
- ADR-033 makes `stable` and `staging` tips signed tags, verified before a checkout moves.
- Today everything is developed in the open on Codeberg, pushed on to a GitHub mirror, and the
  documentation site is built from the same repository. Three people have commits in the tree.
- Sites do not report back.
- Constraints: no scheduled job and no polling against Codeberg; images are on GitHub Releases.
- From the self-hosting cut-over (#935, early December 2026) development moves to a Forgejo
  instance in hrossen's `tappaas` environment, reached as forgejo.tappaas.org. It has three
  organisations: `TAPPaaS` (the open source), `TAPPaaSBiz` (paid content, never public) and
  `TAPPaaSAdm` (administration).

## Decision

### D1. Private development, two production lines

**Four lines, four names** (operator, 2026-11-26). They are used everywhere with this meaning:

| Name | What it is | Where it lives | Who gets it |
|---|---|---|---|
| `main` | development | the forge, `TAPPaaS/TAPPaaS`, private | maintainers and contributors |
| `staging` | the next release, patched | the forge, the subscriber repository | subscribers who run a staging site; our own staging site |
| `production` | the current release with every patch | the forge, the subscriber repository | subscribers |
| `stable` | the public open-source version: `production` minus the patches still under embargo | Codeberg, and GitHub after it | everyone |

`stable` used to name whatever production ran; it now names the public line only. A site on
either `production` or `stable` is a production site: its channel is production.

| Channel | Where | Who can read it | Moves |
|---|---|---|---|
| **unstable** (`main`) | the private forge (D7) | maintainers and contributors | continuously |
| **staging** (patched) | the private forge, in the subscriber repository | subscribed sites that choose to run staging, and our own staging sites | at the boundary; each patch the day it is signed |
| **production** (`production`) | the private forge, the subscriber repository | subscribed sites | feature releases at the boundary; an urgent patch within two days of its staging tag, the rest weekly |
| **stable**, the public line (`stable`) | Codeberg, public | everyone | the **same feature releases at the same boundary**; each patch **14 days after** subscribers got it |

A feature never reaches a subscriber's production earlier than the public's. What a subscription
buys is 14 days on every fix and every decision, and patched staging: a subscriber who runs a
staging site sees the next release, patches included, two weeks before it is production
(operator, 2026-11-25). There is no unpatched staging.

### D2. What a patch may be

A patch is a commit from `main` that a release line takes between boundaries. The paid line
carries **security fixes and serious bug fixes only** (operator, 2026-11-23); features keep the
boundary and its soak. These kinds qualify:

| Kind | Examples | How it is recognised |
|---|---|---|
| Security | a nixpkgs lock move inside the same NixOS release; an image pin inside the same minor; a code fix for a vulnerability | commit type `build(pin)`, or a `fix` with `Patch: security` |
| Decisions | component records (ADR-047) | commit type `chore(vex)` |
| Bug fix that affects operation | a backup that does not run, an update that fails, a service that does not start, a check that reports wrongly | a `fix` with a `Patch:` trailer |
| Health rule correction | a released rule file that reports wrongly (ADR-049 D7) | a `fix(health-rules)` with a `Patch:` trailer; it changes rule files only, and is a patch like any other bug fix |

**The marker is a commit trailer** on the `fix` commit on `main`:

```
fix(backup): pull job skipped when the buddy answers late

Patch: operation
```

| `Patch:` value | Means | From ADR-028 D12 |
|---|---|---|
| `data` | data is lost, or a backup believed to exist does not | data safety |
| `security` | a vulnerability in TAPPaaS's own code or configuration | security |
| `service` | a service is down or cannot start | service down |
| `operation` | an update, a test, a check or an operator path fails or misleads | disruption |

The author sets it; the maintainer who runs the patch day reads the list of marked commits and
can drop one. **A `fix` without the trailer is cosmetic by definition and waits for the
release**: wording, layout, a log line, a refactor that fixes nothing an operator meets. The
commit-message hook accepts the trailer beside the three body lines and refuses any other value.

Never on a patch line, marked or not: `feat` commits, a migration, a change to a configuration
schema, a new module, a new NixOS release, a minor or major version of an image.
`tappaas-train.sh patch-scope` refuses a patch that carries one, by commit type, by the trailer,
and by a list of paths that only a release may touch (`migrations/`, `fields.json`,
`module-catalog.json`, `flake.nix`). The site's verifier applies the path list too, so a mistake
in the release tooling cannot put a migration on a patch.

### D3. One release, two branches: how the lines stay the same

Each release in service has two branches on the private forge:

| Branch | Holds | Tagged |
|---|---|---|
| `rel/X.Y` | the release as cut, plus every patch whose embargo has ended | `vX.Y.N`: the **public** line |
| `sub/X.Y` | `rel/X.Y` plus the patches still under embargo | `vX.Y.N+sK`: the **subscriber** line, K patches ahead of public `vX.Y.N` |

The rules that keep them from drifting:

1. **A patch enters through `sub` only.** It is cherry-picked from `main` onto `sub/X.Y`. Nothing
   is ever committed to `rel` directly.
2. **A patch leaves the embargo in the order it entered.** Fourteen days after subscriber
   production got it (on whichever release was production then; a tag on staging does not start
   the clock), the oldest embargoed patch is cherry-picked from `sub` onto `rel`, `rel` is merged
   back into `sub`, and both are tagged: public `vX.Y.(N+1)` and subscriber `vX.Y.(N+1)+s(K-1)`.
   The merge changes no file. Two cases are taken out of order, and the check covers them like
   any other: the boundary's release-fault ports (below), and a fix for a known-exploited CVE,
   which is ported the day it is released to subscribers (D4).
3. **The check.** `tappaas-train.sh embargo-check` computes, for every line: the tree of `sub`
   must equal the tree of `rel` with the embargoed patches applied in order, and when no patch is
   under embargo the two trees must be identical. It runs before every tag on either branch. A
   mismatch stops the publication. The lines cannot drift without it being seen the same day.
4. **Each tag says what it holds.** The tag message of a subscriber tag lists the ids of the
   patches still under embargo; a public tag lists the ones it has taken. The verifier uses this
   in D8.
5. **A fault found during the soak is a patch like any other.** It goes to `sub`, and is public
   14 days later. If the release it fixes becomes public production before that, the boundary
   takes it across early (below).
6. **Provenance replaces ancestry.** A cherry-pick is not an ancestor of `main`, so ADR-028's
   `stable ⊆ staging ⊆ main` cannot hold once a line is patched. It is replaced, for `rel/` and
   `sub/` branches, by: every commit past the line's cut is a `git cherry-pick -x` whose source
   commit is on `main`, or the merge of rule 2, which changes no file. `embargo-check` tests it
   with the tree rule; a patch that lives only on a line is refused, which keeps D15's promise
   that the next boundary cannot reintroduce a fault. The staging release has its lines too:
   patched staging is `sub/X.Y` of the release on staging, and the `staging` branch follows it.
7. **Nothing public points into the embargo.** A ref that leaves the forge for Codeberg or
   GitHub (a public tag, `stable`, an image-build tag) must point at a commit with no embargoed
   patch in its history. `embargo-check --publishable <commit>` tests it, and `publish` and the
   image tag step refuse anything else. One exception: a boundary's feature release ends the
   embargo of every patch it already holds, since a release cut from `main` reaches public
   production 14 days after the cut while a patch's embargo runs 14 days from its subscriber tag.

**At a boundary**, for the release leaving staging:

- subscriber production moves to the tip of `sub/X.Y`;
- public production moves to the tip of `rel/X.Y`, after the boundary has ported every patch on
  `sub/X.Y` that fixes a fault this release introduced. Those are named when they are made
  (`fix … --release-fault`). The public never gets a release with a known fault of its own that
  subscribers have already had fixed. Security and other patches keep their 14 days.

A release line was cut from `main` 14 days before it becomes production, so every fix that was on
`main` at the cut is in `rel/X.Y` from the start, and each of them reached subscribers at least
14 days earlier on the previous line. The cadence and the embargo are both 14 days on purpose.

### D4. The daily rhythm and the gates

| When | Who | What |
|---|---|---|
| nightly | the staging site (hrossen) | scan, rescan, `candidates` (ADR-047 D8) |
| morning | a maintainer | the queues; fixes, pin moves and records are pushed to private `main` |
| on that push | the build | the **decision feed** (D5): lint, sign, gate, publish to subscribers the same day |
| the same day | `tappaas-train.sh patch-day` | picks the day's qualifying commits (D2) onto `sub/X.Y` for each line in service; `patch-scope`; `embargo-check` |
| **gate 1**, hours | hrossen | every NixOS module's system is built from each patched line; the canary guest is deployed from it and its module test runs; a moved image runs its module's test |
| **gate 2**, two days | makerfloss, and any subscriber running staging | the patched staging line, signed the day gate 1 passes. The patch moves on unless `tappaas-train patch-fault` records a fault against it |
| **the signature** | a maintainer with a release key | `vX.Y.N+sK` on the production line, once the patch has had its two days |
| **gate 3**, an hour or two | the production canary, the Hetzner site | the signed tag goes to the subscriber repository's `canary` branch; the canary updates at once and runs its tests. On a pass `production` moves and subscribers get it that night; on a failure it stays, and the maintainer is told |
| 14 days after gate 3 | the forge, then a maintainer | the port of D3, `embargo-check`, a signature on the public tag, a push to Codeberg |

So an urgent fix written on day 0 is on subscriber production on day 2 and on public production
on day 16. Days with no patch commit produce nothing.

**Urgent now, the rest weekly** (operator, 2026-11-25). A person signs, so the rhythm is set by
what waits, not by the calendar:

| What waits | Signed |
|---|---|
| A fix marked `Patch: security`, `data` or `service`, or a pin move marked so | the same day, on staging; two days later on production |
| `Patch: operation` fixes, unmarked pin moves, decisions (`chore(vex)`) | once a week, in one tag that carries all of them |

`sign-day` says which each waiting tag is. Unsigned patches wait on their line and lose nothing;
the 14 days to the public count from the day subscriber production got the patch, so a week's
wait is a week later for the public too. Decisions reach subscribers daily again when the feed
of D5 is built, which no person signs.

**Known-exploited: the same day, and for everyone.** A fix for a CVE on the known-exploited
list skips gate 2 and the embargo: `patch-day --expedite --why "security: …"`. Gate 1 and the
signatures stay. It is tagged on `sub` and ported to `rel` in the same sitting, so subscriber and
public production get it the same day. Nobody is left open to an attack in progress because
they do not pay. Every other patch waits its 14 days, a critical one included.

**Three sites see a patch before a subscriber's production does.**

| Site | Runs | Shows |
|---|---|---|
| hrossen | unstable; gate 1 builds every module's system from each patched line there | the patch builds for every module |
| makerfloss | the patched staging line, for two days | the patch under real use on the next release |
| the Hetzner site, the production canary | the subscriber production line, from the `canary` branch, hours ahead of the others | the signed release updates a real production install and its tests pass |

**The production canary is the TAPPaaS site on Hetzner** (operator, 2026-11-26), a production
install we run ourselves. It is a gate, not an observer: `production` in the subscriber repository
does not move until the canary has taken the same signed tag and passed.

- The canary follows `canary` in `TAPPaaSBiz/TAPPaaS`. What it gets is the release tag
  itself, signed once; there is no separate canary tag and no second signature.
- The staging site drives it: hourly, `tappaas-train gate canary` asks the canary to update,
  waits for the run, checks that it runs the tag's commit, and runs `site-manager test` there.
  The pass is recorded on the forge as `canary/<commit>`; the publish job reads it.
- A failure records nothing. The tag stays on `canary`, subscribers keep what they have, and the
  fix is a new patch: a release is never pulled back.
- The gate is on from the day the canary site is recorded (`tappaas-train production-canary
  <host>`). Until the Hetzner site is production-ready, `production` moves as soon as a tag has had
  its two days on staging.
- With the canary unreachable, production patches wait. A maintainer can pass it over for one
  tag, with the reason on record: `tappaas-train gate canary --skip --why "…"`.

**Signing, made cheap.** One sitting a day at most. `tappaas-train.sh sign-day` on the signer's
machine fetches every tag that waits, prints one screen for each (the commits, the scope check,
the gates passed, the tree hash, for a public tag the embargo dates), and signs them after one
confirmation. A typical day is one subscriber tag per line and, two weeks into the model, one
public tag per line: two to four signatures from one command. The signature stays a person's
statement about one commit, as ADR-033 has it; no automation key can sign a release.

### Four weeks, drawn

Two boundaries (day 0 and day 14) and three patches. Every commit starts on `main`. **F** is a
feature, **P** a patch (a marked fix, a pin move or a decision). A dot copied to another lane is
a cherry-pick. Tags carry the day they are signed.

| Lane | Branch on the forge | Who runs it |
|---|---|---|
| main | `main` on the forge | hrossen (unstable) |
| staging | `sub/X.Y` of the release on staging, which the `staging` branch follows; published to `TAPPaaSBiz/TAPPaaS` as `staging`. The only staging there is: the release as cut plus every patch | subscribers who run a staging site, and our own (makerfloss) |
| production | `sub/X.Y` of the release in production, published as `production` in `TAPPaaSBiz/TAPPaaS` | subscribed sites |
| stable | `rel/X.Y` of the release in production: the forge's `stable`, published to Codeberg | everyone else |

No site runs a staging without patches, so it is not a channel. `rel/X.Y` of the release on
staging exists only as the branch the public line starts from at the boundary.

```mermaid
---
config:
  gitGraph:
    mainBranchName: "main"
    showCommitLabel: true
---
gitGraph LR:
  commit id: "cut 2.4" tag: "v2.4"
  branch stable order: 3
  commit id: "public runs 2.4"
  checkout main
  branch production order: 2
  commit id: "subscribers run 2.4"
  checkout main
  commit id: "day 0: cut 2.5" tag: "v2.5"
  branch staging order: 1
  commit id: "staging runs 2.5"
  checkout main
  commit id: "d1 F3"
  commit id: "d3 P1" type: HIGHLIGHT
  checkout staging
  cherry-pick id: "d3 P1" tag: "d3 v2.5.0+s1"
  checkout production
  cherry-pick id: "d3 P1" tag: "d5 v2.4.0+s1"
  checkout main
  commit id: "d5 F4"
  commit id: "d7 P2" type: HIGHLIGHT
  checkout staging
  cherry-pick id: "d7 P2" tag: "d7 v2.5.0+s2"
  checkout production
  cherry-pick id: "d7 P2" tag: "d9 v2.4.0+s2"
  checkout main
  commit id: "d12 F5"
  commit id: "day 14: cut 2.6" tag: "v2.6"
  checkout stable
  commit id: "d14 public moves to 2.5 as cut on day 0" tag: "v2.5"
  checkout production
  merge staging id: "d14 subscribers get patched 2.5" tag: "v2.5.0+s2"
  checkout staging
  merge main id: "d14 staging runs 2.6"
  checkout main
  commit id: "d16 P3" type: HIGHLIGHT
  checkout staging
  cherry-pick id: "d16 P3" tag: "d16 v2.6.0+s1"
  checkout production
  cherry-pick id: "d16 P3" tag: "d18 v2.5.0+s3"
  checkout stable
  cherry-pick id: "d3 P1" tag: "d19 v2.5.1"
  checkout main
  commit id: "d21 F6"
  checkout stable
  cherry-pick id: "d7 P2" tag: "d23 v2.5.2"
  checkout main
  commit id: "day 28: cut 2.7" tag: "v2.7"
```

**What a boundary moves**, shown for day 14. Three things move at once, and the two production
lines move differently: subscriber production takes patched staging as it is; public production
takes the release as it was cut 14 days earlier, plus the patches whose embargo has ended. The
patches still under embargo follow one by one. The lines of the release that left production
(2.4) are retired.

```mermaid
flowchart LR
  M["main on day 14<br/>F3, F4, F5 and P1, P2"] -->|"cut, tag v2.6"| S26["staging runs 2.6<br/>patch count starts at 0"]
  S25["staging before: 2.5<br/>as cut, plus P1 and P2"] -->|"as it is, tag v2.5.0+s2"| SP["subscriber production<br/>runs 2.5 with P1 and P2"]
  C25["2.5 as cut on day 0<br/>no patches in it"] -->|"tag v2.5"| PP["public production runs 2.5<br/>P1 on day 19, P2 on day 23"]
```

Reading one patch, P1: written on day 3, on staging the same day (`v2.5.0+s1`), on subscriber
production on day 5 after two days there (`v2.4.0+s1`), and public on day 19, 14 days later
(`v2.5.1`). A feature takes the other road: F3, written on day 1, is cut into 2.6 on day 14 and
reaches both production lines together on day 28. A patch written before a cut is in that
release from the start (P1 and P2 are in 2.6), so it is never applied twice.

### D5. The decision feed

ADR-047's component records, delivered as data the day they are made.

- **Content.** One file, `tappaas-decisions.json`: every module's records from private `main`,
  with `sequence`, `generated`, `validUntil` (14 days) and the source commit. Records name the
  versions they hold for, so one feed serves every line.
- **Built by an event**: a push to `main` that touches a records file.
- **Signed** with `ssh-keygen -Y sign -n tappaas-decisions` by a **stream key** that
  `.tappaas/allowed_signers` restricts to that namespace. It can sign a feed and nothing else. It
  lives with the build on the private forge.
- **Gate.** hrossen applies each feed first. It is published when the lint passed, the scan with
  it did not fail, and every unit whose level dropped is explained by a record that changed.
- **Verified at the site**: the signature and namespace, a `sequence` higher than the last, a
  `validUntil` in the future, the schema. A feed that fails is not applied. Past `validUntil` the
  site falls back to the records in its checkout and raises `decisions-stale`.
- **A known-exploited CVE counts at its upstream severity whatever the feed says.** That rule is
  in the site's code and uses the scanner's own database.
- **Paid.** The feed is served only to subscribers, from the forge (D7). The same records are
  patch commits on `sub`, so they reach the public line with the 14-day port, and a free site
  reads them from its checkout as it does today.

### D6. What becomes of the public repository, the mirror and the docs

| Thing | Today | With this ADR |
|---|---|---|
| Codeberg `TAPPaaS` | all development; `main`, `staging`, `stable` | the **publication repository**: `stable` (the public line) and the signed tags reachable from it. Default branch `stable`. Nothing is developed there. Fed by D10's `publish` job, never by a push mirror: a mirror would send `main` and every `sub/` branch. A boundary's `vX.Y` tag is cut on staging and reaches Codeberg one boundary later, when that release becomes production; earlier would publish staging code. At the cut-over `main` and `staging` stop moving there; they and every other branch are deleted after the 2.6 boundary |
| History on Codeberg | every commit as it is pushed | the same commits, arriving with the release that contains them: a feature four weeks after it was written, a patch 14 days after subscribers got it |
| Codeberg CI | builds and tests on push | none. Releases arrive tested and signed |
| Issues | Codeberg | Three places, one meaning each. **Codeberg issues are the public intake**: anyone reports there, and an intake issue is answered with a link and closed. **The work tracker is `TAPPaaS/TAPPaaS` on the forge**, private, migrated with today's numbers so `#N` and `close #N` keep their meaning. **A public reference list on the forge** (working name `TAPPaaS/Roadmap`, public, no code) holds one item per roadmap line the public may see; the public roadmap cites only those. Security reports never become public before their fix. Its details are settled with the cut-over |
| GitHub mirror | push mirror of Codeberg | unchanged, and it mirrors only Codeberg. It must never be pointed at the forge. Subscriber tags (`+sK`) never reach Codeberg, so they never reach GitHub |
| Images on GitHub Releases | built at releases | unchanged. Images change at feature releases, which both lines get on the same day, so they stay public |
| Documentation site (tappaas.org) | built from the repository | built on our own site from the forge's `main`, the `Documentation` repository and the tracker's roadmap, on every push that touches a synced document. It shows `main`, so it runs ahead of what the public can install (below) |
| ADRs | on `main`, public at once | in the **public repository** with the release: an ADR is on `main` and every branch like any file, and reaches Codeberg when the production release that holds it reaches `stable`. There is no `design` branch. On the **documentation site** it is readable as soon as it is on `main` |
| The roadmap | `ROADMAP.md` on `main`, public at once | still public at once: generated from the tracker (ADR-053) into the public reference list `TAPPaaS/Roadmap`. It cites issues, not ADRs. `ROADMAP.md` is retired with the cut-over |
| `channels.json` | declares unstable, staging, production | the public repository declares production only. The forge's repositories declare all three, and the subscriber line |
| Image builds | a tag pushed to GitHub builds the template and firewall images | unchanged for now; such a tag publishes its commit before the release (Open questions) |

**Two public views, on purpose different** (operator, 2026-11-28).

| View | Built from | Shows |
|---|---|---|
| The public repository, Codeberg `stable` | the release line | code and documents as released: an ADR arrives with the production release that contains it |
| The documentation site, tappaas.org | the forge's private `main` | every synced document as it is on `main` today: install guides, module pages, the ADRs, the release list |
| The roadmap, `TAPPaaS/Roadmap` | the tracker | the plan as it is made; it cites issues, not ADRs |

- **ADRs** are ordinary files on `main` and on every release line cut from it. No branch carries
  them ahead of the code into the public repository, so nothing has to keep code from leaving
  by it.
- **The site runs ahead of the release.** It is built from `main`, so it can describe something
  the public cannot install for up to four weeks. Readers see what is coming; a page does not
  say which release carries it.
- **The embargo does not cover documents on the site.** A patch's code is held back 14 days from
  the public repository; whatever its commit changes in a synced document is on tappaas.org the
  day it is on `main`. This is accepted. It puts the rule below on the author, and the site
  build does not enforce it.
- **The rule for authors:** a document, an ADR or a roadmap line does not describe an unfixed
  vulnerability in detail before its patch is public. It names the work ("harden the pull
  path"); the detail follows when the embargo ends. For a security fix this means: keep the
  how out of the synced documents in the same commit, and add it in a later one.
- **Links into the private repository are not published.** A page's "view source" link points
  at the public repository's `stable`; a file not yet released has no such link.
- A public issue may link an ADR in the public repository that is not there yet. That link is
  broken until the release arrives; this is accepted.
- Codeberg issues are the public intake; the public reference list answers them, so a plan and
  its discussion stay public.

**Outside contributors.**

- **Regular contributors** get an account on the forge and work against private `main` as today.
  They see patches before the public does and are asked to keep the embargo. That is a request
  between colleagues, not a licence term (D9).
- **A pull request on Codeberg** is made against public `stable`, which is weeks behind `main`.
  A maintainer ports it to private `main`, with the author kept on the commit. It appears on
  Codeberg with the release that contains it. This is slower for the contributor than today and
  the page that explains contributing has to say so.
- **A fork** such as AndreasJe's keeps working against the public line. Integrating it becomes a
  port to `main` like any pull request; with a forge account it becomes direct.
- **Community and site module repositories** are their own repositories and are not affected.

### D7. The forge: tokens on a server we run

**What it is.** forgejo.tappaas.org: the `forgejo-tappaas` and `woodpecker-tappaas` modules
in hrossen's `tappaas` environment, an environment of its own beside the test workloads, with
identity and backup, administered by Lars. A Hetzner standby follows when the Hetzner site runs
(`docs/design/tappaas-org-hosting.md`). Until then the private repositories exist on hrossen, in
developer clones and in PBS, so the cut-over proves a restore first. Availability is best effort:
no on-call. That is acceptable because no site needs the forge to keep running (see "When the
forge is down"). It holds:

| Repository | Readable by | Content |
|---|---|---|
| `TAPPaaS/TAPPaaS` | maintainers, contributors | `main`, `staging`, every `rel/` and `sub/` branch, all tags |
| `TAPPaaSBiz/TAPPaaS` | subscribers (read-only, team `subscribers`); our staging site makerfloss is one | the paid branches: `production`, `staging` (patched staging) and `canary`; with their `+sK` tags, pushed there when signed. Its releases carry the decision feed |

A subscriber can read `TAPPaaSBiz/TAPPaaS` and nothing else. Development is not visible to
them. Paid solution feeds are other repositories in `TAPPaaSBiz`.

**How a site authenticates.**

- A subscription creates one account per site with one read-only access token. The operator
  enters it once: `site-manager subscription set` reads it from the terminal and stores it with
  the site's secrets. It is never put in a URL or a config file.
- The site's repository entry for TAPPaaS points at the forge. Fetches go over HTTPS with the
  token through a credential helper. The decision feed is fetched the same way, once a night,
  inside the update the site already runs.
- What arrives is verified exactly as today (ADR-033 D6): the tag's signature against the
  enrolled signers, the tree hash, the ancestry. The forge is transport. A compromised forge can
  withhold a release; it cannot make a site run something unsigned.

**Revocation and figures.** Disabling the account ends access at once. The forge's access log
gives, per site: last fetch, the tag it fetched, and so which sites are behind. Accounts and
tokens are issued by hand, and billing is outside TAPPaaS (operator, 2026-11-23): the maintainer
keeps `site → account → paid until` and disables an account 14 days after its subscription
ended. A licence service that does this by itself comes when there are enough subscribers to
need it.

**When a subscription lapses**, the site falls back to the public line without the operator
doing anything, and without ever going backwards:

1. **Grace, 14 days.** From the day the subscription ends the token still works. The forge adds
   "subscription ended on <date>, access until <date>" to its answers, and the site raises a
   `subscription` warning that says so.
2. **The token is disabled.** The forge answers the site's fetch with "subscription ended" (a
   status the site can tell from an outage). The site stops asking for the feed.
3. The site keeps the subscriber tag it runs. It paid for those patches.
4. Each night it looks at the public line. It moves there when a public tag exists whose base
   release is the same or newer **and** whose tag message lists every patch its own tag held
   under embargo (D3 rule 4). That is at most 14 days later, or at the next boundary.
5. From then on it follows Codeberg as any free site. Renewing at any point returns it to the
   subscriber line.

A public tag is not a git descendant of a subscriber tag, so ADR-033's "never backwards" rule
gains this one case: a move from a subscriber tag to a public tag that contains all its patches.
The same rule lets a free site subscribe: a subscriber tag always contains its public base.

**When the forge is down**, subscribers get no patches until it is back. Nothing breaks: a site
stays on its last verified release. An outage longer than `validUntil` makes the feed stale and
sites say so.

### D8. What changes in the verifier and the train

- **The canary runs release tags, from a branch of its own.** `canary` in the subscriber
  repository holds the newest signed subscriber tag; `production` follows it after the canary's
  pass. `channels.json` lists `production` and `canary` beside `stable` as production branches, so the canary
  site verifies what it takes exactly as any production site does. The separately signed `-rc`
  canary tags of v0.4 are dropped: the canary tests the very release subscribers get.
- Release tags match `vX.Y.N` and `vX.Y.N+sK`. A subscriber tag's message carries
  `embargoed: <patch ids>`; a public tag's `patches: <patch ids>`.
- The ancestry rule accepts the two cross-line moves of D7 and no other.
- `patch-scope` (paths) runs in the verifier for any tag that is not a feature release.
- The train gains `patch-day`, `embargo-check`, `sign-day`, `gate canary`, and the port. `tappaas-train patch`
  (ADR-028 D15) becomes `patch-day --expedite`.
- The stream key is one line in `allowed_signers` with `namespaces="tappaas-decisions"`.

### D9. The licence: plain MPL-2.0, a practical embargo

Everything stays MPL-2.0, for subscribers and for the public. There are no subscriber terms and
no contributor agreement.

- **MPL-2.0 requires** that whoever receives the software can get its source under MPL.
  Subscribers receive source. It does not require publishing to the public and sets no deadline,
  so a 14-day delay before the public release breaks nothing.
- **MPL-2.0 lets every recipient pass the software on.** A subscriber may lawfully publish a
  patch on the day they receive it. Nothing in the subscription says otherwise, and nothing may.
- **So the embargo is practical, not legal.** It holds because the patches are served only to
  tokens, because a subscriber gains nothing by republishing, and because the public gets the
  same patch 14 days later anyway. A leak costs 14 days on that patch and nothing else.
- **What a subscription buys is a service**: the triage done, the patch built, tested on three
  sites, signed and delivered daily, and the decision feed. It does not buy exclusive rights to
  code.
- **Contributions** come in under MPL-2.0 as today. No rights beyond the licence are needed from
  Erik, Andreas or anyone else, because nothing is distributed under other terms.
- **Upstream is never embargoed.** A CVE and its upstream fix are public from the first minute;
  what waits 14 days is our work on top of them.

### D10. The pipelines

Everything between a push and a signature runs on woodpecker-tappaas, from `.woodpecker/` in
`TAPPaaS/TAPPaaS`. Codeberg is contacted only when there is something to publish.

| Job | Starts on | Does |
|---|---|---|
| `patch-day` | a push to `main` that adds a commit with a `Patch:` trailer, a `build(pin)` or a `chore(vex)` | D4's selection: cherry-picks onto `sub/X.Y` of every line in service, `patch-scope`, `embargo-check`; pushes the candidates to the forge |
| gate 1 | the staging site's nightly run on hrossen | builds every NixOS module's system from each candidate, deploys the canary guest, runs the moved images' tests; records the result on the forge |
| `embargo-port` | once a day, against the forge only | D3 rule 2 for every patch whose 14 days ended; `embargo-check`; leaves the tags for `sign-day` |
| `publish` | a cron on the forge, every 15 minutes; a due subscriber tag goes to `canary` first and to `production` once `canary/<commit>` records the canary's pass; `production` in the subscriber repository gets the newest subscriber tag that has had its two days on staging, its `staging` gets patched staging; it reads only the forge and contacts Codeberg only when the forge holds something not yet published (tags `published/*` record what was). Not the tag event: a pipeline builds from the tagged commit, and a release line's tree may predate the pipeline | `vX.Y.N+sK`: to `TAPPaaSBiz/TAPPaaS` `stable`; `-rc`: to its `canary` branch; a public tag: `rel/X.Y` to Codeberg `stable` with the tags reachable from it. GitHub follows Codeberg's own mirror |
| docs | a push to `main` touching the synced documentation paths | starts the documentation site's build on the forge's Woodpecker; the site reads the forge's `main` with a read token of its own |

`publish` verifies before it pushes: a branch moves only to a release whose tag is signed by a
key the target's own tip lists (ADR-033's check, with what the public or the subscribers already
hold as the base), and only signed tags travel. Write access to the forge is therefore not
enough to publish. The jobs hold no release key. A push token for Codeberg and one for `TAPPaaSBiz/TAPPaaS` are
Woodpecker secrets, limited to the publish events.

## Consequences

- **Good.**
  - A subscriber gets a fix in two days and a decision the same day; a known-exploited fix the
    same day.
  - The public line loses nothing against today: it gets features at the same boundary and fixes
    within 14 days, where today a fix waits up to four weeks.
  - The two production lines are held together by a tree check, not by care.
  - Revocation is immediate and usage is visible.
- **Cost.**
  - A server to run, back up and keep available, with a licence service.
  - Moving development off Codeberg: accounts, CI, the docs build, the mirror's source, every
    session's and contributor's remotes.
  - Two branches and two tag series per release, a daily patch routine and a daily signature.
  - Open development of code ends. The plan and the documents, designs included, stay readable on the site as they are written. Outside contributions get slower.
- **Risk.**
  - **A patch breaks production.** Gate 1 builds every module; gate 2 is two days on two sites;
    the way back is the previous tag by an operator command.
  - **The lines drift.** `embargo-check` before every tag.
  - **The embargo leaks.** It lawfully can (D9). A leak gives the public early what it gets on
    day 14.
  - **The public waits 14 days for a fix subscribers have.** Never for a known-exploited CVE
    (D4). For the rest, the upstream fix and advisory are public, the Debian half of every site
    patches itself, and today the same fix waits up to four weeks.
  - **The forge is the single way to patches for subscribers, on best effort, on hrossen until
    the Hetzner standby runs.** Signed content
    limits what a compromise can do; an outage delays patches and breaks nothing. A
    known-exploited fix also goes to Codeberg, so it is reachable with the forge down.

## Alternatives considered

- **A soft paywall over open development** (v0.1): everything authored on public `main`, the
  daily delivery sold. Replaced by the operator's decision.
- **The public line as the subscriber line 14 days late, with no second branch.** No porting at
  all, and the simplest. It fails at the boundary: features would also arrive 14 days late on the
  public line, or the public would get every fresh patch at each boundary.
- **Encryption to a site key on a public host.** No server, and no instant revocation or usage
  figures. Replaced by tokens.
- **Move the boundary forward for every fix** (ADR-028 today). Kept for anything outside the
  patch scope.

## Phases

| Phase | Content | Done when |
|---|---|---|
| S1 | The forge as a TAPPaaS site; development, CI and the docs preview move there; Codeberg becomes the publication repository; the docs site is built from the forge's `main` | A boundary runs from the forge; Codeberg receives only `stable` and its tags; a push to `main` that touches a synced document rebuilds the docs site |
| S2 | `rel/` and `sub/` branches, `+sK` tags, `patch-scope`, `embargo-check`, the port, the verifier's cross-line rule | A rehearsal line takes three patches, ports them in order, and the check stops a deliberately wrong port |
| S3 | The `Patch:` trailer and the hook; `patch-day`; gates 1 and 2 with the production canary; `sign-day`; `--expedite` with its same-day public port | A marked fix pushed in the morning is on the canary that day and on a subscribed test site two days later with one signing command; an unmarked fix is left for the release |
| S4 | The decision feed: builder, stream key, site verification, fallback | hrossen applies a feed and refuses a replayed and an expired one |
| S5 | Tokens: accounts, `site-manager subscription`, the licence service, the 14-day grace, lapse and fallback | A lapsed test site warns for 14 days, holds its tag, then joins the public line by itself when the public tag covers its patches |

**First cut for the 2.6 boundary (2026-12-07), live-tested by 2026-12-04.** S1 with the cut-over
(the forge as source, D10's `publish`, Codeberg filtered); S2 whole; S3 without the
canary tags, which are dropped; the production canary on Hetzner gates it once that site runs the subscriber line; S5 as accounts and tokens issued by
hand with `site-manager subscription`, without the licence service. S4 (the decision feed) comes
after: decisions still reach subscribers as `chore(vex)` patches. Done when a marked fix reaches a
token-subscribed test site as `vX.Y.N+s1` with one signing sitting, and Codeberg and GitHub show
no ref that is not public `stable` or its tags.

## Settled in review

Settled in v0.2 (operator, 2026-11-11): a hard paywall with a 14-day embargo; unstable and
staging private; production as a subscriber line and a public line with the same feature
boundaries; per-site tokens on a server we run, with fallback to the public line when a
subscription lapses; the feed and the patches both paid; a person signs each patch release with a
release key; the canary ring is hrossen and makerfloss for two days.

Settled in v0.3 (operator, 2026-11-11): a fix for a known-exploited CVE goes to the public line
at once, every other patch waits 14 days; the licence is plain MPL-2.0 with a practical embargo,
no subscriber terms and no contributor agreement; the forge is Forgejo on a rented server, its
own TAPPaaS site, administered by Lars, best effort; a lapsed token is disabled after 14 days of
grace; one production canary on the subscriber line joins hrossen and makerfloss; the roadmap
and the ADRs are published at once; the daily patch takes security fixes, decisions, and bug
fixes marked as affecting operation, and cosmetic fixes wait for the release.

Settled in v0.4 (operator, 2026-11-11): the production canary runs a separately signed canary
tag that only canary-ring sites accept, signed in the same `sign-day` sitting as the rest.

Settled for v0.5 (operator, 2026-11-23/24): the paid line carries security and serious bug fixes
only; access is a per-site read token, issued by hand, billing outside TAPPaaS; the forge is
forgejo.tappaas.org in hrossen's `tappaas` environment and is the source repository; organisations
`TAPPaaS`, `TAPPaaSBiz`, `TAPPaaSAdm`; Codeberg gets a filtered publication and its other branches
are deleted after 2.6; Codeberg issues are the intake, with a public reference list on the forge;
the staging site reads development with a token; no cron or polling against Codeberg.

Settled in v0.6 (operator, 2026-11-28): ADRs live on `main` and every other branch; the public
Codeberg version gets new or corrected ADRs when the production release reaches `stable`; no
`design` branch; a link from an issue to an ADR not yet public may be broken; the public roadmap
references issues only. The documentation site is built from the forge's `main`, with the
Roadmap from the tracker: it shows documents before their release, embargoed fixes' documents
included, and that is accepted. This replaces v0.3's "the roadmap and the ADRs are published at once"
for the ADRs.

## Open questions

None open. The five questions of the v0.5 draft were answered on 2026-11-24 by the plan session
on Lars's instruction; he can override any of them.

1. **Is `Patch: operation` serious?** Yes. Serious covers data safety, security, service down,
   and an update or check that fails or misleads, because a broken update blocks every later
   patch. `chore(vex)` and `fix(health-rules)` ride the paid line as commits. *Answered 2026-11-24, by the plan session on Lars's instruction.*
2. **A daily job against our own forge** (`embargo-port`): allowed. The no-polling rule is about
   Codeberg, which is contacted only on publish events. *Answered 2026-11-24, by the plan session on Lars's instruction.*
3. **Image tags** publish their commit through GitHub: accepted for 2.6 on one condition. An image
   tag may only be put on a commit that passes `embargo-check`'s publication test: it carries no
   patch still under embargo (D3, rule 7). Images move to our own runners (#415) after 2.6. *Answered 2026-11-24, by the plan session on Lars's instruction.*
4. **The first cut** leaves out the decision feed (S4), the
   licence service and the grace automation, as listed under Phases. `sign-day` is the operator's
   daily step on his own machine: one screen, one confirmation. *Answered 2026-11-24, by the plan session on Lars's instruction.*
5. **The test subscriber site** for the first live patch is lab2, with htest as the fallback;
   gate 2 is makerfloss alone. *Answered 2026-11-24, by the plan session on Lars's instruction.*
6. **Further input on the patch channel** from the operator: none. The ADR stands as written.
   *Closed 2026-11-27 by the operator.*

## Deferred

Nothing. The production canary is the Hetzner site (2026-11-26).
