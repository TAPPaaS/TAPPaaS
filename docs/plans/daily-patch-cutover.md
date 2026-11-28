# Daily patch lines: turning them on with the self-hosting cut-over

The steps that start the real subscriber line once `forgejo.tappaas.org` is the source (#935,
planned Tue 1 – Wed 2 Dec 2026), so the 2.6 boundary on Mon 7 Dec runs from patch lines. The
rehearsal on `tappaas/patch-rehearsal` proved the same steps; what differs here is named.
Everything below is the operator's, or needs the operator's yes.

## Before the cut-over

- `feat/daily-patch` merged into `main` and pushed, so the forge's first `main` carries the train
  commands, the verifier, the `.woodpecker/` pipelines and `site-manager subscription`.
- The mothership on hrossen updated from that `main` (`module-manager update tappaas-cicd`): the
  OS rebuild installs the `tappaas-patch-gate` timer.
- The rehearsal repositories are kept until the first real patch is signed, then deleted
  (`tappaas/patch-rehearsal`, `-public`, `-production`).

## On the cut-over day, after the forge is canonical

1. **Woodpecker** (woodpecker-tappaas): activate `TAPPaaS/TAPPaaS`. Secrets:

   | Secret | Value |
   |---|---|
   | `forge_train_token` | a token of a CI account with write to `TAPPaaS/TAPPaaS` (`rel/*`, `sub/*`) |
   | `forge_publish_token` | a token with write to `TAPPaaSBiz/TAPPaaS` and tags on `TAPPaaS/TAPPaaS` |
   | `codeberg_publish_token` | a Codeberg token that can push `stable` and tags to `TAPPaaS/TAPPaaS` |
   | `public_remote` | `https://codeberg.org/TAPPaaS/TAPPaaS.git` |
   | `subscriber_remote` | `https://forgejo.tappaas.org/TAPPaaSBiz/TAPPaaS.git` |
   | `woodpecker_token`, `docs_pipeline_url` | for `docs-trigger-forge.yml`: a Woodpecker API token, and Woodpecker's internal address (below) |

   No pipeline file names a forge or CI host: the forge comes from the run itself, and every
   address is a secret. `docs_pipeline_url` is Woodpecker's address inside its own zone,
   `http://<Woodpecker's VM name>.<zone>.internal:8000/api/repos/<id>/pipelines` (on hrossen
   `http://woodpecker-tappaas.tappaas.internal:8000/…`), never the public name: the public name
   is behind the sign-in gate, which removes the trigger's token and answers 302. The internal
   address is the same before and after the move to `ci.tappaas.org`. `subscriber_remote` is set
   with `forgejo.tappaas.org`.

   Crons: `publish` every 15 minutes, `embargo-port` daily. Both read only the forge until
   something is due.

2. **Codeberg**: no more pushes of `main` or `staging`. Its `stable` already holds 2.4, so the
   first `publish` run finds nothing to push but the tags Codeberg lacks. The other branches stay
   until after the 2.6 boundary, then are deleted.

3. **Open the lines** for the two releases in service, from a checkout of the forge:

   ```bash
   tappaas-train line open 2.4                 # at v2.4 (or its newest patch tag)
   tappaas-train line open 2.5                 # at v2.5.1
   tappaas-train line
   ```

   Patches count from `main`'s tip at that moment; fixes marked before it go out with 2.6.

4. **The sites move to the forge.**

   | Site | Command |
   |---|---|
   | hrossen (unstable) | `site-manager repository modify TAPPaaS --url https://forgejo.tappaas.org/TAPPaaS/TAPPaaS --branch main`, with a token for the site's own read access (`site-manager subscription set --repo TAPPaaS/TAPPaaS --branch main`) |
   | makerfloss (staging) | an account `site-makerfloss` in `TAPPaaSBiz/subscribers`, like any subscriber that runs staging: `site-manager subscription set --user site-makerfloss --branch staging --switch` |
   | the Hetzner site (production canary) | an account `site-hetzner` in `TAPPaaSBiz/subscribers`: `site-manager subscription set --user site-hetzner --branch canary --switch`; on hrossen: `tappaas-train production-canary <its ssh name>` |
   | lab2 (test subscriber) | an account `site-lab2` in `TAPPaaSBiz/subscribers`: `site-manager subscription set --user site-lab2 --switch` |

## The first real patch

- A fix on `main` with a `Patch:` trailer → the `patch-day` pipeline puts it on `sub/2.4` and
  `sub/2.5` → the gate timer builds both at 06:30 or 14:30 → `sign-day` signs `v2.5.1+s1`
  (staging moves; makerfloss takes it that night) → two days later `sign-day` signs `v2.4.0+s1` →
  `publish` puts it on `canary` → within the hour the Hetzner site updates and passes its tests → `publish` moves `production` → lab2 takes it on its nightly update.
- Done when lab2 runs `v2.4.0+s1` verified, Codeberg's refs are unchanged (compare
  `git ls-remote` before and after), and `embargo-check` passes on both lines.

## At the 2.6 boundary (Mon 7 Dec)

The boundary runs from the forge as before; with lines open it:

- moves `stable` to `rel/2.5`'s tip (which must carry a public tag; `sign-day` first);
- moves `staging` off `sub/2.5` to the new cut `v2.6`;
- opens the 2.6 lines and retires the 2.4 lines once their tips are signed;
- `publish` then sends Codeberg `stable` = 2.5 with its tags (`v2.5`, `v2.5.1`, …), and
  `production` in `TAPPaaSBiz/TAPPaaS` the newest `v2.5.N+sK`.

A subscriber on `v2.4.0+s1` moves to `v2.5.N+sK` by the verifier's cross-line rule: every patch it
had is in the 2.5 line.
