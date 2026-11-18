# Publishing tappaas.org (and tappaas.biz) from TAPPaaS

**Status:** DRAFT 0.1 (2026-11-18). For the operator's review. Part of
`docs/design/tappaas-org-hosting.md` (the documentation is distribution-plane content, §3
there). Related: #931, the Documentation repository's ADR-001 §11a.5 (today's Codeberg pages
setup), `src/web-hosting/lazysite`.

## 1. The question

Can tappaas.org, and later a commercial tappaas.biz, be served by TAPPaaS itself, from the DMZ
of hrossen and of the Hetzner system, on the lazysite module, while keeping today's way of
writing and building the documentation?

**Short answer: yes.** Keep the build (MkDocs Material, as today) and change only the server.
lazysite's module already has the shape of Codeberg pages: a git branch, pulled by a small VM in
the DMZ, served behind the firewall's Caddy. It needs five small additions (§4). tappaas.biz is a
second lazysite instance, written in lazysite's own Markdown (§6).

## 2. Today

- Source: `TAPPaaS/Documentation` on Codeberg. MkDocs Material, one site; the home page is a
  template override; Kroki renders the diagrams; `sync-source.py` pulls the READMEs of the
  TAPPaaS repository (`main`) and generates the navigation and the roadmap page.
- Build: Woodpecker on ci.codeberg.org, started by a push to the Documentation repository or by
  the TAPPaaS repository's path-filtered `docs-trigger` (no cron).
- Serve: the build pushes the HTML to the `pages` branch; Codeberg's git-pages server serves it
  for tappaas.org, www and staging.tappaas.org after a webhook ping per domain, with a ~600 s
  edge cache. Previews are `spikes/<branch>/` sub-directories.
- Weak points, seen on 2026-11-18: when Codeberg is down, the site is down **and** cannot be
  rebuilt; custom domains depend on Codeberg's domain verification; the edge cache delays every
  correction by ten minutes.

## 3. What carries over, what changes

| Today | On lazysite | Change |
|---|---|---|
| MkDocs Material, Kroki, `sync-source.py`, the roadmap page | the same | none: the build is unchanged |
| Woodpecker on ci.codeberg.org | `woodpecker-tappaas`, building from the Documentation repository in the `tappaas` Forgejo (a mirror while Codeberg is canonical) | the pipeline file's last step: push to the site repository instead of `pages`; Kroki as a pipeline service on our agents |
| `docs-trigger` in the TAPPaaS repository | the same pipeline, path-filtered, on our Woodpecker | the target repository id |
| the `pages` branch | the lazysite instance's repository (`websites/<vmname>` in the site's Forgejo, made by `forgejo:repo`), branch named by a new field | §4 c |
| git-pages pulling on a webhook ping | `lazysite-pull` asking the site's own Forgejo every minute (`git ls-remote`, never Codeberg) | none |
| custom-domain verification by CNAME | `proxyDomain` on `network:proxy`; Caddy gets the certificate | apex + www (§4 d), DNS-01 for two sites (§5) |
| ~600 s edge cache | none: a change is live within a minute | none |
| `spikes/<branch>/` previews | the same sub-directories, served as they are | none; a separate `staging` instance is possible but not needed |

**Why not rewrite the documentation in lazysite's Markdown.** lazysite renders plain Markdown
with its own layouts. The documentation leans on MkDocs Material: search, the generated
navigation over a few hundred synced READMEs, admonitions, tabs, Kroki diagrams, the roadmap
generator. Porting all of that buys nothing a reader sees; serving the built HTML keeps it. The
module serves files "as they are", so built HTML is in its scope already.

## 4. What the lazysite module needs

1. **A static mode** (`siteMode: static`, default `lazysite`). MkDocs writes `page/index.html`;
   the module today has `index index.htm` and hands any URL that is not a file to the renderer,
   because `index.html` is lazysite's own rendered home page. In static mode nginx answers
   `try_files $uri $uri/index.html =404`, the renderer is not started, and nothing else of
   lazysite is reachable. Smaller attack surface than today's default.
2. **The site's 404 page**: `error_page 404 /404.html` when the file exists (MkDocs makes one).
3. **The branch to serve** (`repoBranch`, default the repository's default branch, as now).
4. **More than one name**: `tappaas.org` and `www.tappaas.org`, one redirecting to the other.
   `network:proxy` takes one `proxyDomain` today; it needs a `proxyAliases` list (redirect to
   `proxyDomain`), usable by every published module.
5. **A push credential for the publishing pipeline.** `forgejo:repo` gives the VM a read-only
   deploy key and people write access through `repoEditors`. The pipeline needs its own: a
   write deploy key, or a token of a bot user in `repoEditors`, stored as a Woodpecker secret.
   Either is a field of `forgejo:repo` (`repoPushKeys`), useful to any site published by CI.

Also worth adding while there: cache headers for MkDocs' fingerprinted assets, and `robots.txt`
served from the repository in static mode. Size is no issue: the built site is tens of MB, and
the VM keeps a shallow clone.

## 5. In the DMZ, on two sites

- **Zone.** lazysite's `zone0` is `dmz` already: public, third-party code, no data of its own.
  In the `tappaas` environment it is installed with `--environment tappaas --zone0 dmz`, so it
  sits in the shared DMZ while its repository is in `forgejo-tappaas` (the `forgejo:repo`
  provider resolves per environment, #438). The repository pull is SSH from the DMZ to Forgejo
  through the pinhole `forgejo:repo` opens; Forgejo never reaches into the DMZ. To be checked on
  the first install: that an environment install honours an explicit `--zone0 dmz`.
- **hrossen first**: `lazysite-tappaas` at `docs.tappaas.hrossen.dk` (a fourth DNS record at
  one.com), fed by the Documentation pipeline, compared with tappaas.org page by page.
- **Both sites.** The website is distribution content: **hot-hot**. Each site runs its own
  lazysite instance in its own DMZ. The pipeline pushes the built site to **both** sites' site
  repositories (the publish fan-out of the hosting design, §5). Git is the transport and the
  reconcile at once: a site that was down gets everything with the next push, or by re-running
  the last pipeline.
- **DNS.** `tappaas.org` and `www` with **two A (and AAAA) records**, one per site, TTL 300 s.
  Browsers try the next address when one refuses the connection, and a health check removes a
  dead site's record through the DNS provider's API. The site is small, so hrossen's home line
  carries its half without trouble.
- **Certificates by DNS-01.** With two A records, an HTTP-01 challenge reaches either site and
  fails half the time; both sites get the certificate by DNS-01 from the tappaas.org DNS provider
  (Hetzner DNS or deSEC). To be checked: the firewall's Caddy with that provider's DNS plugin.
- **Codeberg pages stays as a third copy**: the pipeline keeps pushing `pages`, so
  `tappaas.codeberg.page/Documentation` remains a fallback URL even after tappaas.org's records
  point at our sites.
- CrowdSec on the firewall stays in front, as for every published module.

## 6. tappaas.biz

- **A second lazysite instance**, in its own environment (e.g. `biz`, its own organisation and
  editors in Authentik), on both sites like tappaas.org.
- **In lazysite's own mode**, not static: marketing pages written in Markdown by people who are
  not developers, in Forgejo's web editor, live within a minute, with no build pipeline. This is
  what lazysite is for.
- **Public only.** lazysite's sign-in, forms, mail and payments stay off, as in the module
  today. What a subscriber gets behind a login (download tokens, entitlement) is not website
  content: it lives in Artifact Keeper and, later, a customer portal (#931 Part 3). Subscriber
  documentation, if any differs, is a build variant of the MkDocs site, public like the rest.
- Pricing pages wait until the commercial offer is decided.

## 7. Order of work

1. The module additions of §4 (static mode, 404, branch, aliases, push key), with tests.
2. `lazysite-tappaas` on hrossen in the DMZ at `docs.tappaas.hrossen.dk`; the Documentation
   pipeline pushes to it (from ci.codeberg.org first, then from `woodpecker-tappaas` once the
   Documentation repository is mirrored there).
3. tappaas.org's DNS moved to a provider with an API; DNS-01 on hrossen's Caddy;
   `staging.tappaas.org` pointed at hrossen.
4. `tappaas.org` and `www` pointed at hrossen; Codeberg pages kept as the fallback copy.
5. With the Hetzner system: a second instance there, the fan-out push, the second A record.
6. tappaas.biz, when the commercial side is ready.
