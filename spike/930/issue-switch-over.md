## Goal

Finish testing, then switch TAPPaaS's own development to a TAPPaaS site: the `tappaas` environment on hrossen (`tappaas.hrossen.dk`) now, tappaas.org on the Hetzner system later. Codeberg becomes the mirror. This is the cut-over step of #931 and builds on #930.

**When:** not before the week of 2026-11-23, once hrossen's backup is sound and the Hetzner system is set up.

## Design notes

- `docs/design/tappaas-org-hosting.md`: the two planes, site roles, how content moves between sites, the delivery pipeline, DNS fencing of the single writer, 14 failure scenarios. Distribution is hot-hot on both sites. Collaboration has Hetzner as primary on the production channel and hrossen as warm standby. Failback is forward: decided 2026-11-18.
- `docs/design/tappaas-org-website.md`: tappaas.org rendered by lazysite's own Markdown from the DMZ (§10 spike, §11 module work, §12 live site and pipeline).
- `docs/adr/ADR-053 - Backlog Board Module.md`: Vikunja, the Forgejo link, the roadmap seed and generator.
- `spike/930/RESULTS.md`: the artifact-repository spike behind #930.

## What runs today (hrossen, environment `tappaas`)

| Module | Address | State |
|---|---|---|
| `forgejo-tappaas` | forgejo.tappaas.hrossen.dk | Sign-in limited to `tappaas-developers`. Org `tappaas` holds `TAPPaaS` (a test pull from Codeberg on 2026-11-18: 99 open and 761 closed issues) and `Documentation` (Codeberg push-mirrors into it on every push). |
| `woodpecker-tappaas` | woodpecker.tappaas.hrossen.dk | Runs the docs pipeline (`lazysite-layout/woodpecker-lazysite.yml`), green since 2026-11-18 |
| `artifact-keeper-tappaas` | artifact-keeper.tappaas.hrossen.dk | Running, limited to `tappaas-developers` (#930) |
| `vikunja-tappaas` | vikunja.tappaas.hrossen.dk | Linked to Forgejo org `tappaas`: a one-way issue mirror; `task N` and `closes task N` act on tasks. Project `Roadmap` seeded with 44 tasks. A test only. |
| `lazysite-tappaas` | docs.tappaas.hrossen.dk (`www.` redirects) | The docs, published by the pipeline on every push to Documentation `main`. Codeberg pages still serves tappaas.org from the same push. |

**Platform features built for this, on main:** `gateGroups` on `identity:identity`, `proxyAliases`, `repoPushKeys` and `repoPushUser` on `forgejo:repo`, lazysite `repoBranch`, one Forgejo service token per instance, and the zone VLAN fix.

## Before the switch

- [ ] **Backup:** the PBS datastore on tappaas3 (failing `tankc1`) replaced; a restore of the `tappaas` guests verified (`forgejo-tappaas`, `vikunja-tappaas`, `woodpecker-tappaas`).
- [ ] **Hetzner:** the system installed on the production channel (hosting design §4, §11 step 3).
- [ ] **DNS for tappaas.org** at a provider with an API (Hetzner DNS or deSEC), with DNS-01 certificates on both sites (hosting design §5.1, §10).
- [ ] **People:** Erik in `tappaas-developers`. The developers in the Forgejo org `tappaas`, which the service user `tappaas-sites` created; only Lars is in its Owners team so far.
- [ ] **`forgejo-tappaas` updated** so it takes its hostname from `vmname`; until then a reboot can drop it from internal DNS.

## Final tests

- [ ] A fresh pull of TAPPaaS (repository and issues) into `forgejo-tappaas`; rerun the Vikunja roadmap seed; generator output compared with `ROADMAP.md`.
- [ ] **Vikunja gaps from ADR-053 P5:**
  - a module token with the seed and generator rights (today the seed needs a temporary SQL token);
  - the seed shares `Roadmap` with the team.
- [ ] **TAPPaaS repository:** pushed into `forgejo-tappaas` by Codeberg's push mirror. Docs rebuild on TAPPaaS changes by a path-filtered trigger on `woodpecker-tappaas`; today only Codeberg's `docs-trigger` does this.
- [ ] **Builds on the site:** Woodpecker runners with KVM (#415) building the template and firewall images; the signed release index and the publish pipeline to both sites (hosting design §5, §10).
- [ ] **Self-hosted upstream** (the #931 spike):
  - pinned images pre-warmed in Artifact Keeper;
  - `nix-cache` in the `tappaas` environment;
  - one consumer site updated from the self-hosted upstream.
- [ ] **Forge failover rehearsed** both ways between hrossen and Hetzner: restore, update, then the DNS move, fenced by DNS (hosting design §7).

## The switch

- [ ] **Freeze Codeberg:** announce, then stop writes (issues locked with a pointer to the new home).
- [ ] **Final pull** of repositories and issues into `forgejo-tappaas`; signed tags checked (ADR-033).
- [ ] **Flip the mirrors:** `forgejo-tappaas` pushes to Codeberg (TAPPaaS, Documentation, Community); the Codeberg → tappaas push mirror removed.
- [ ] **CI:**
  - `woodpecker-tappaas` replaces ci.codeberg.org for TAPPaaS and Documentation;
  - `docs-trigger` moves with it;
  - the release train and channel checks (ADR-028) point at the self-hosted repositories.
- [ ] **Docs:**
  - tappaas.org's DNS moves to lazysite, `staging.tappaas.org` first;
  - the MkDocs build and Codeberg pages are retired (or kept as a static copy by lazysite's `build-static.sh`);
  - the navigation moves out of `mkdocs.yml`.
- [ ] **Sites:** repository URLs in `site.json` move to the new home (`site-manager repository modify`), with Codeberg kept as the fallback upstream.
- [ ] **Vikunja go-live** (ADR-053): a new pull, rerun the seed, Codeberg issues locked with a link.
- [ ] **Contributor guidance:** the install docs and CONTRIBUTING updated to the new home.

## Rollback

Codeberg stays a complete mirror. Rolling back means pointing DNS and remotes back and re-enabling Codeberg CI. Keep that possible for at least one release boundary after the switch.
