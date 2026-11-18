# Publishing tappaas.org (and tappaas.biz) from TAPPaaS

**Status:** DRAFT 0.5 (2026-11-18). For the operator's review. 0.5: §9 step 3, the docs live at
docs.tappaas.hrossen.dk (§12). 0.4: §9 step 2 built and
live-tested (§11). 0.3 added the spike's results (§10): the
whole site rendered by lazysite on hrossen with no broken link or anchor. 0.2 answered the operator's
question whether lazysite's own Markdown renderer can serve the documentation instead of HTML
compiled by MkDocs, measured on both repositories and on lazysite's parser, and makes that the
proposal (the Codeberg pages copy may go). Part of `docs/design/tappaas-org-hosting.md` (the
documentation is distribution-plane content, §3 there). Related: #931, the Documentation
repository's ADR-001 §11a.5 (today's setup), `src/web-hosting/lazysite`.

## 1. The question

Can tappaas.org, and later tappaas.biz, be served by TAPPaaS from the DMZ of hrossen and of the
Hetzner system on the lazysite module, rendering the Markdown that already exists (the TAPPaaS
repository's READMEs and design documents, the Documentation repository's own pages) with
lazysite's renderer, rather than compiling HTML with MkDocs?

**Answer: yes, with one normalising step.** The content is Markdown already, and almost none of
it uses MkDocs' extensions. What stands in the way is the dialect: the TAPPaaS repository is
written as GitHub-flavoured Markdown (it is read on Codeberg), and lazysite renders with
Text::MultiMarkdown, a Markdown.pl descendant. Six differences matter (§3). Today's
`sync-source.py` already copies and rewrites every synced page; taught to normalise those six,
its output renders correctly in lazysite, and the build disappears: a commit is live within a
minute, as Markdown.

## 2. What exists today

- `TAPPaaS/Documentation`: MkDocs Material, 25 hand-written pages, a landing page as a template
  override, Kroki for diagrams. `sync-source.py` (512 lines) clones TAPPaaS `main`, copies about
  180 pages under `docs/generated/` and `docs/stacks/`, rewrites relative links and `#123`
  issue references, and writes the `SUMMARY.md` files that `literate-nav` turns into the
  navigation. `roadmap_page.py` turns `ROADMAP.md` into the roadmap page.
- Built by Woodpecker on ci.codeberg.org (a Kroki service container; it sometimes fails to start),
  pushed to `pages`, served by Codeberg's git-pages with a ~600 s edge cache.

## 3. Measured: the Markdown and lazysite's parser

**What the content uses** (count over the git-tracked Markdown, `spike/` and `docs/plans/` left
out):

| | TAPPaaS (375 files) | Documentation (25 files) |
|---|---|---|
| pipe tables | 298 files, 10,586 rows | 8 files |
| code fences | 206 files, 2,238 | 7 files |
| relative `.md` links | 196 files, 709 (289 to a `README.md`/`INSTALL.md`) | 17 files, 126 |
| links to a heading anchor (`#…`) | 28 files, 131 | — |
| task lists (`- [ ]`) | 30 files, 380 items | 1 file |
| mermaid diagrams | 18 files, 44 | 1 |
| Kroki-type fences (plantuml, graphviz …) | 3 | 3 files, 8 |
| MkDocs-only: admonitions, attribute lists, Material icons | 1 file (4 attribute lists) | 4 / 4 / 5 files (6 / 11 / 43 uses) |
| front matter | none | 24 (title only) |

So the synced content is GitHub-flavoured Markdown with no MkDocs syntax at all; MkDocs-specific
syntax lives in a handful of hand-written pages.

**How lazysite renders it.** lazysite 0.16/0.17 runs its own pre-passes (code fences, `:::`
boxes, includes) and then Text::MultiMarkdown 1.001 with fenced code on. A probe of the
constructs above, rendered on hrossen with exactly that module (2026-11-18):

| Construct | lazysite's result | Places in TAPPaaS |
|---|---|---|
| tables, numbered and nested lists (2- or 4-space), `snake_case` words, `<details>`, code fences | **correct** | — |
| relative link to `X.md` | kept as `X.md`, and lazysite answers a `.md` URL with the page's **source** (its Markdown alternate): the reader gets raw text | 709 links |
| `README.md` / `INSTALL.md` as a directory's page | lazysite's section page is `index.md` | every module |
| heading ids | `whomaysignin` (MultiMarkdown) where links expect `who-may-sign-in` (GitHub, MkDocs): every anchor link misses | 131 links |
| a list straight after a paragraph line, no blank line | **not a list**: one paragraph with the dashes in it | 153 places, 49 files |
| `\|` inside a table cell | splits the cell: a broken row | 104 rows, 44 files |
| `- [ ]` / `- [x]` | literal `[ ]`; two adjacent lists merge | 380 items, 30 files |
| a bare URL | plain text, not a link | 18 lines, 11 files |
| ` ```mermaid ` | `<pre><code class="language-mermaid">`: drawn by mermaid.js in the layout | 44 |
| Kroki fences | no renderer | 3 + 8 |
| syntax highlighting | none server-side: highlight.js in the layout | — |

## 4. Closing the gap

Three places it can be closed; the proposal uses the first, backed by the second:

1. **Normalise in the sync step (proposed).** `sync-source.py` already rewrites every synced page;
   it gains a `--target lazysite` mode that, per page:
   - rewrites relative `.md` links to lazysite's clean URLs (`../devops/INSTALL.md#x` →
     `/install/devops/#x`), and writes `README.md` as the directory's `index.md`;
   - gives each heading its GitHub-style id as an inline anchor (`## <a id="who-may-sign-in"></a>Who
     may sign in`; tested: the anchor survives and inline code in the heading still renders. The
     MultiMarkdown `## Title [id]` form is not supported by the Perl module), so anchor links from
     inside and outside the site keep working;
   - inserts the blank line before a list that follows a paragraph;
   - writes `\|` in a table cell as `&#124;`;
   - turns task-list items into ☐ / ☑ (or the HTML checkbox), and bare URLs into `<url>`;
   - leaves mermaid alone (drawn in the browser) and replaces the three Kroki fences with SVG
     rendered once in CI, or with mermaid.
   - found by the spike (§10): two blank lines after a table (MultiMarkdown takes one into the
     table, so a list after it stays text); a blank line before a table that follows a paragraph;
     links whose text is a code span rewritten like any other.

   Its output is still Markdown, written into the site repository. The page a reader asks for as
   `/x.md` is then the normalised Markdown, which is fine.
2. **A lint rule in TAPPaaS (cheap, optional).** Blank line before a list (markdownlint MD032) and
   no `\|` in tables keep the source portable without anyone noticing; the sync step stays the
   guarantee.
3. **A GitHub-flavoured engine in lazysite (upstream ask).** lazysite hard-codes
   Text::MultiMarkdown (`lazysite-processor/include.pm`). A `markdown_engine: gfm` setting (cmark-gfm
   or a CommonMark module) would remove most of §3 for every lazysite user. Worth raising with the
   lazysite maintainers; not something to wait for.

## 5. What the site gains and loses against MkDocs Material

| | MkDocs today | lazysite |
|---|---|---|
| Publishing | build all pages, Kroki container, push `pages`, ~10 min edge cache | sync (seconds, Python only), push Markdown, live within a minute; each page rendered on its first visit and kept |
| Editing hand-written pages | clone, build to preview | Forgejo's web editor, live a minute later |
| Navigation | generated, any depth (`literate-nav`) | lazysite's `nav.conf` holds two levels: the TAPPaaS layout draws the deeper sidebar itself, from per-section nav files the sync writes (`nav_file`) or from a `scan:` of the section |
| Search | full text (lunr) | lazysite indexes title and excerpt only: the sync writes a full-text index (JSON) and the layout searches it in the browser |
| On-this-page table of contents | yes | a few lines of script from the headings in the layout |
| Look (tabs, dark mode, landing page) | Material + overrides | a TAPPaaS layout and theme for lazysite: **the main piece of work**, shared with tappaas.biz |
| Diagrams | Kroki (server) + mermaid | mermaid in the browser; Kroki diagrams pre-rendered |
| Hand pages' MkDocs syntax | — | 6 admonitions → `::: note` boxes, 43 icons → inline SVG, 11 attribute lists → `:::` boxes or HTML |
| For machines | sitemap | sitemap, RSS/Atom, `llms.txt`, every page's Markdown at `/page.md` |
| A static copy | the build | `tools/build-static.sh` renders the whole site to static HTML: a Codeberg pages copy remains possible if wanted |

## 6. The pipeline

```
TAPPaaS push (path-filtered)  ┐
Documentation push (hand pages, layout, sync script)  ┤──▶ Woodpecker: sync-source.py --target lazysite
                                                            (copy, normalise, nav files, search index, roadmap page)
                                                                │ push (a bot's key)
                                                                ▼
                         site repository websites/tappaas-docs, branch `live`, in the site's Forgejo
                                                                │ lazysite-pull, every minute, own Forgejo only
                                                                ▼
                          lazysite in the DMZ  ──▶  Caddy  ──▶  tappaas.org
```

- The Documentation repository keeps the hand pages, the TAPPaaS layout under `lazysite/`, and the
  scripts. CI composes hand pages + synced pages into the site repository, so CI never commits
  into the repository people edit.
- On two sites (hosting design §5): the pipeline pushes to both sites' site repositories; git is
  the reconcile.

## 7. The lazysite module

Built and live-tested on 2026-11-18 (§11):

1. **The branch to serve**: `repoBranch` (lazysite), empty = the repository's default branch.
2. **More than one name**: `proxyAliases` on `network:proxy`, for every published module: each
   alias redirects to `proxyDomain`, path and query kept; an alias without a public A record (or
   the environment's certificate) is not published, and an alias no longer declared is retired.
3. **A push credential for the pipeline**: `repoPushKeys` on `forgejo:repo`, write deploy keys;
   removing a key from the field removes it from the repository.
4. lazysite's script policy (`script-src 'self'` plus hashes) runs the layout's own scripts
   served from the site; no CDN at runtime (checked in the spike).
5. nginx serves lazysite's own `/assets/lazysite-chrome.js` and `.css` from the package.

## 8. In the DMZ, on two sites, and tappaas.biz

Unchanged from draft 0.1:

- `zone0: dmz`, installed into the `tappaas` environment with `--zone0 dmz`, repository in
  `forgejo-tappaas` (pull over SSH through the pinhole `forgejo:repo` opens). An environment install
  honours an explicit `--zone0 dmz` (seen in the spike).
- Both sites serve, hot-hot; `tappaas.org` and `www` with one A/AAAA record per site, TTL 300 s, a
  health check removing a dead site's record; certificates by DNS-01 from a tappaas.org DNS
  provider with an API (to be checked: the firewall's Caddy with that provider's plugin).
- **tappaas.biz**: a second instance in its own environment and organisation, the same TAPPaaS
  layout with its own theme, pages written directly in lazysite Markdown in Forgejo's editor;
  public only (lazysite's sign-in, forms and payments stay off); subscriber material lives in
  Artifact Keeper and a later portal.

## 9. Order of work

1. **Spike** on hrossen `test`: `lazysite-spike` in the DMZ; `sync-source.py --target lazysite`
   with the six normalisations; a minimal TAPPaaS layout (sidebar, table of contents, mermaid,
   search); compare ten representative pages (a stack README, a module INSTALL, ROADMAP, an ADR
   with anchors, the landing page) with tappaas.org; measure the first-render and cached times.
   Torn down after.
2. ~~The module additions of §7; the full layout and theme; the hand pages' MkDocs syntax replaced.~~
   Done 2026-11-18 (§11); the hand pages keep their MkDocs syntax, the converter translates it.
3. `lazysite-tappaas` at `docs.tappaas.hrossen.dk`, fed by the pipeline; a period side by side
   with tappaas.org. **Running since 2026-11-18 (§12)**, published by hand until the pipeline runs.
4. tappaas.org's DNS to a provider with an API; `staging.tappaas.org`, then `tappaas.org` and
   `www` to hrossen. The MkDocs build and Codeberg pages retired (or kept as a static copy by
   `build-static.sh`).
5. The Hetzner instance; tappaas.biz.

## 10. Spike results (hrossen, environment `test`, 2026-11-18)

`lazysite-test` (VMID 381) installed with `--environment test --zone0 dmz`, fed with the whole site
and torn down after. Code: the Documentation repository, local branch `spike-lazysite`
(`scripts/lazysite-site.py`, `scripts/lazysite-check.py`, `lazysite-layout/`).

**How:** `sync-source.py` unchanged against TAPPaaS `main`, then `lazysite-site.py` turned the
MkDocs tree into a lazysite site (173 pages, 7.8 MB with mermaid and highlight.js): normalised
Markdown, the navigation tree and a full-text index as JSON, a TAPPaaS layout (header tabs, a
sidebar of any depth, on-this-page list, search, mermaid, highlighting, light and dark). The site
was copied onto the VM directly rather than pushed through Forgejo (§10.3).

| Check | Result |
|---|---|
| pages crawled / internal links checked | 169 / 653 |
| broken links, missing `#anchors`, pages served as Markdown source | **0 / 0 / 0** |
| normalisations applied | 447 links rewritten (0 unresolved), 1,490 heading anchors, 421 table endings, 77 escaped pipes, 18 task items, 14 lists after a paragraph, 6 admonitions, 43 icons and 7 attribute lists removed |
| mermaid (37 diagrams), syntax highlighting, search, admonition boxes | work, from the site's own scripts under lazysite's script policy |
| render time, cold (first visit after a deploy) | median 47 ms, p90 120 ms, roadmap 1.0 s |
| render time, cached | median 28 ms, p90 42 ms |
| left over | 1 list under an indented continuation line (site-manager), 11 Kroki diagrams shown as code, the roadmap's card styling (in MkDocs' stylesheet, to port into the layout), the landing page (a stand-in) |

### 10.1 Found in TAPPaaS and today's docs

- `sync-source.py` rewrites a link-shaped regex inside a code span into a Codeberg link
  (`network-proxy`'s `proxyDomain` format): broken on tappaas.org today as well.
- `environment-manager`'s README has two command-table rows stranded after a paragraph, with no
  table header: broken on Codeberg too.
- lazysite caches a rendered page as a sibling `.html` in the docroot; the module's pull
  (`rsync --delete`) clears them on every deploy, which is what keeps pages fresh.

### 10.2 Found in the platform

- `forgejo:repo` and `forgejo:issues` keep **one** service token file
  (`~/secrets/forgejo-sites.token`) for every Forgejo instance. With two (`forgejo` and
  `forgejo-tappaas`), each run against the other instance finds the token refused and issues a
  new one: it works, but tokens pile up on both. It wants one file per provider instance.
- `module-manager delete` keeps the module's repository (`websites/lazysite-test`), by design of
  `forgejo:repo`; the spike's starter repository is still in the `forgejo` instance and is deleted
  by hand.

### 10.3 Not tested

- The pipeline's push into the site repository: it needs a push credential for CI (§7.3), which
  does not exist yet, and minting one by hand for a spike was rightly refused. The pull side is the
  module's own, tested by its `test.sh`.
- Publishing through Caddy: the `test` environment has no domain.

### 10.4 Verdict

lazysite's own renderer carries the documentation. Seven normalisations in the sync make the
GitHub-flavoured source render correctly; the rest is layout work (the landing page, the
roadmap's cards, Kroki diagrams pre-rendered). Next: §9 step 2.

## 11. Step 2: built and live-tested (hrossen, environment `test`, 2026-11-18)

**TAPPaaS** (on main): `proxyAliases` (b636c35b1, test fix 5fe2503d5), `repoPushKeys`
(ffb207a60), lazysite `repoBranch` and the engine's chrome assets (6f0109a53, Nix fix 685a282dd).
**Documentation** (local branch `spike-lazysite`, f7431d63): the real landing page from
`overrides/home.html` with its own styles and script, the roadmap's timeline styling, Kroki diagrams
rendered once to SVG (`KROKI_URL`), the code-span fix in `sync-source.py` (§10.1, also broken on
tappaas.org today), and a draft pipeline (`lazysite-layout/woodpecker-lazysite.yml`).

| Check | Result |
|---|---|
| install with `repoBranch=live` and one key in `repoPushKeys` | the key became a write deploy key; the site waited for `live` |
| the site pushed to `live` with that key, as the pipeline would | deployed within a minute; a second push likewise |
| `test.sh` | 19/19, with the new checks (serves `live`; the chrome script answers) |
| crawl | 169 pages, 650 links: no broken link or anchor, no page served as source |
| landing page, diagrams (11 rendered), roadmap timeline, mermaid, search | as on tappaas.org |
| render time | cold median 39 ms (roadmap 1.0 s), cached median 22 ms |
| key removed from `repoPushKeys`, `forgejo:repo` reconciled | key removed; the next push refused |
| `proxyAliases` | not exercised end to end: every hrossen environment publishes per service, so an alias needs its own public A record; the code path without one is covered by the proxy test |

Found on the way, both fixed: the first `proxyAliases` commit failed `network:proxy`'s test for
every module without aliases (a `grep` with no match under `pipefail`), which rolled back module
updates until 5fe2503d5; and `repoBranch` first broke the lazysite build (a Nix escape inside an
interpolation), caught on this install before any site was touched.

Left: the repository `websites/lazysite-test` (kept by `forgejo:repo` on delete, now with a `live`
branch). Next: §9 step 3, which needs the public record `docs.tappaas.hrossen.dk` (and one for an
alias such as `www.docs.tappaas.hrossen.dk`, to prove `proxyAliases` end to end).

## 12. Step 3: docs.tappaas.hrossen.dk (2026-11-18)

`lazysite-tappaas` (VMID 381) in the `tappaas` environment, `zone0: dmz`, repository
`websites/lazysite-tappaas` in `forgejo-tappaas`, `repoBranch: live`, `proxyDomain:
docs.tappaas.hrossen.dk`, `proxyAliases: ["www.docs.tappaas.hrossen.dk"]`, and the docs pipeline's
key in `repoPushKeys` (private half on the operator's Mac, `~/.tappaas/docs-pipeline/key`, until it
becomes a Woodpecker secret). Open to the internet, no sign-in.

| Check | Result |
|---|---|
| `https://docs.tappaas.hrossen.dk/` | 200, Let's Encrypt certificate (HTTP-01) |
| `https://www.docs.tappaas.hrossen.dk/generated/zones?x=1` | its own certificate; 302 to `https://docs.tappaas.hrossen.dk/generated/zones?x=1` (path and query kept): **`proxyAliases` proven end to end** |
| module test; `network:proxy` test | all passed; the proxy test's alias checks 2/2 |
| crawl over the internet | 169 pages, 650 links, none broken; median 65 ms per page through Caddy |

**Publishing, until the pipeline runs:** `scripts/lazysite-publish.sh` in the Documentation
repository (branch `spike-lazysite`): syncs from a TAPPaaS checkout, builds, and pushes to `live`
through the mothership with the pipeline key; nothing is left on the mothership. `KROKI_URL`
renders the Kroki diagrams.

Next: the Documentation repository mirrored into `forgejo-tappaas` and the pipeline on
`woodpecker-tappaas` (§6); then tappaas.org's DNS (§9 step 4).

### 12.1 The pipeline on woodpecker-tappaas (2026-11-18, running)

Woodpecker's pipelines reach Forgejo only through the proxy (the fence refuses the Forgejo VM, by
design), so they cannot push over SSH and `repoPushKeys` does not serve them. Decided (operator):
**a push user over HTTPS**. `forgejo:repo` gained `repoPushUser` (3b542bc12, a45571ebe): a restricted
local user `push-<vmname>`, write collaborator on that one repository, with a `write:repository`
token in `~/secrets/forgejo-push.<module>.token` on the mothership. Live on `lazysite-tappaas`:
it pushed and deleted a branch over HTTPS through Caddy; it cannot see other repositories;
anonymous access is refused; a reconcile keeps the token; turning the field off deleted the user
and the old token answered 401.

**Source, while testing:** Codeberg stays the home of the Documentation repository and pushes a
mirror into `TAPPaaS/Documentation` in the tappaas Forgejo on every push (no polling). At the
switch-over the direction flips: the tappaas Forgejo is the home, Codeberg the mirror.

The pipeline (`lazysite-layout/woodpecker-lazysite.yml`, Documentation 2d4034fa) runs on `main`
and `spike-lazysite`, builds with a Kroki service, and pushes to `live` as the push user. The
operator's one-time steps: the repository and the mirror, Woodpecker activation with the config
path, and the secret `site_push_token`.

**First run (pipeline #2, 2026-11-18):** Codeberg's push mirror delivered `spike-lazysite` to
`tappaas/Documentation`; Woodpecker built and published in 44 s (clone 2 s, build with Kroki 18 s,
publish 3 s), the site deployed it within a second, and the published site checks clean (169
pages, 650 links, the Kroki diagrams rendered by the pipeline's own service). The Kroki service
ends with exit 143 when the pipeline stops it: normal, as on Codeberg. The source repository can
stay private: the pipeline needs no anonymous read (the site records the published source commit
in `.tappaas-published`, which lazysite never serves).

Learned on the way: Woodpecker offers only repositories where the user's own account has admin
rights (a Forgejo site admin outside the organisation sees none: join its Owners team); a
Woodpecker secret cannot be renamed, only deleted and added again.

Next: merge `spike-lazysite` into the Documentation `main` (the pipeline runs on both); rebuild
on TAPPaaS changes once TAPPaaS is in the tappaas Forgejo; tappaas.org's DNS (§9 step 4).
