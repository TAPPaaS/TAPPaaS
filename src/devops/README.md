# DevOps stack

Development and delivery tooling: a self-hosted source forge, its CI, an artifact repository
and Nix binary caches. The code, the issues, the pipelines and what they build stay on your
own hardware.

<!-- BEGIN GENERATED MODULES -- edit the module JSONs and src/module-catalog.json, not this block -->

| Module | What it is | Status |
|---|---|---|
| [artifact-keeper](artifact-keeper/README.md) | Artifact Keeper — an artifact repository: hosts the site's own container images, packages and files, and caches the public registries its builds pull from (Docker Hub, ghcr.io, PyPI, npm, Go, Maven, GitHub Releases …). | Development |
| [forgejo](forgejo/README.md) | Forgejo — self-hosted Git service and DevOps platform (Gitea fork) | Testing |
| [nix-cache](nix-cache/README.md) | Nix binary caches: Attic for the site's own builds (public or private caches, push and pull tokens) and ncps, a cache of cache.nixos.org for the site's builders. | Development |
| [static-target](static-target/README.md) | Static deploy target — a small web server that follows one line of a project's builds: it installs the newest build, runs the build's own tests against itself and reports the result on the commit. An Environment asks the site for one; the devops Stack's manager tells it what to follow. | Development |
| [woodpecker-builder](woodpecker-builder/README.md) | Woodpecker image builder — a Woodpecker agent with KVM that runs one repository's image pipelines: it builds the TAPPaaS VM images (the NixOS template, the OPNsense firewall) and publishes them. | Development |
| [woodpecker-tester](woodpecker-tester/README.md) | Woodpecker test runner — a Woodpecker agent that runs one repository's test pipelines in fresh, unprivileged containers behind an egress fence, and never holds a secret. | Development |
| [vikunja](vikunja/README.md) | Vikunja — kanban boards, backlogs and task lists for the team, with Gantt and table views, CalDAV and an API; sign-in with the site's Authentik. | Development |
| [woodpecker](woodpecker/README.md) | Woodpecker CI — runs the pipelines of the site's Forgejo repositories, sign-in with Forgejo. | Testing |
| [leantime](leantime/README.md) | Leantime — project and portfolio management (projects under clients, milestones on a Gantt, goals, timesheets, a cross-project My Work view); on trial beside Vikunja, filled one way from it (ADR-053 D12). Sign-in with the site's Authentik. | Development |

Install them as [INSTALL.md](INSTALL.md) says.

<!-- END GENERATED MODULES -->

How modules are grouped into stacks: [ADR-004](../../docs/ADR/ADR-004-module-catalog-config-cascade.md),
*Where a module's directory is*. The module lists here and in [INSTALL.md](INSTALL.md) are generated
by `src/foundation/tappaas-cicd/scripts/gen-stack-readme.py` from `src/module-catalog.json`.
