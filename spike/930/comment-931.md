## First steps (2026-11-18)

**A `tappaas` environment on hrossen** for TAPPaaS's own development, tested under `tappaas.hrossen.dk` before tappaas.org:
- organisation `tappaas`, Authentik group `tappaas-developers`, its own zone (VLAN 298);
- `forgejo-tappaas`, `woodpecker-tappaas` and `artifact-keeper-tappaas` (#930), internet-facing and limited to `tappaas-developers` (`identity:identity` now honours `gateGroups`, `57ebe9873`); module tests 14/14, 13/13, 18/18.

**Two design drafts** for review:
- `docs/design/tappaas-org-hosting.md`: hrossen and three Hetzner servers. Distribution (signed content, the website) hot-hot on both sites with an upstream list per consumer; collaboration (the forge) single-writer, Hetzner primary on the production channel, hrossen warm standby on `main`, fenced by DNS, promoted by one command; 14 failure scenarios; failback forward at the next boundaries (decided).
- `docs/design/tappaas-org-website.md`: tappaas.org (and later tappaas.biz) served from a lazysite instance in each site's DMZ.

Next: Codeberg push mirrors into the `tappaas` Forgejo; the release index and publish pipeline; a DNS provider with an API for tappaas.org.
