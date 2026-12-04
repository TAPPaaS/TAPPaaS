# Installing the DevOps stack

Install the modules in the order below, one at a time with `module-manager module add <module>`,
or all at once with `module-manager add-stack devops` (`--dry-run` shows the plan first). Each module's
INSTALL.md says what you must do by hand. What the stack is and why: [README.md](README.md).

<!-- BEGIN GENERATED MODULES -- edit the module JSONs and src/module-catalog.json, not this block -->

Install order: a module is listed after every module of this stack it needs or integrates with.

| # | Module | Needs, in this stack | Integrates with, if installed | Needs, installed first |
|---|---|---|---|---|
| 1 | [artifact-keeper](artifact-keeper/INSTALL.md) | — | `logging:logs` (foundation) | `backup:vm` (foundation), `cluster:vm` (foundation), `identity:identity` (foundation), `network:proxy` (foundation), `network:rules` (foundation), `templates:nixos` (foundation) |
| 2 | [forgejo](forgejo/INSTALL.md) | — | `logging:logs` (foundation) | `backup:vm` (foundation), `cluster:vm` (foundation), `identity:identity` (foundation), `network:proxy` (foundation), `network:rules` (foundation), `templates:nixos` (foundation) |
| 3 | [nix-cache](nix-cache/INSTALL.md) | — | `logging:logs` (foundation) | `backup:vm` (foundation), `cluster:vm` (foundation), `network:proxy` (foundation), `network:rules` (foundation), `templates:nixos` (foundation) |
| 4 | [static-target](static-target/INSTALL.md) | — | `logging:logs` (foundation) | `cluster:vm` (foundation), `templates:nixos` (foundation) |
| 5 | [woodpecker-builder](woodpecker-builder/INSTALL.md) | — | `logging:logs` (foundation) | `cluster:vm` (foundation), `network:rules` (foundation), `templates:nixos` (foundation) |
| 6 | [woodpecker-tester](woodpecker-tester/INSTALL.md) | — | `logging:logs` (foundation) | `cluster:vm` (foundation), `network:rules` (foundation), `templates:nixos` (foundation) |
| 7 | [vikunja](vikunja/INSTALL.md) | — | `forgejo:issues`, `logging:logs` (foundation) | `backup:vm` (foundation), `cluster:vm` (foundation), `identity:identity` (foundation), `network:proxy` (foundation), `network:rules` (foundation), `templates:nixos` (foundation) |
| 8 | [woodpecker](woodpecker/INSTALL.md) | `forgejo:oauth` | `logging:logs` (foundation) | `backup:vm` (foundation), `cluster:vm` (foundation), `identity:accessControl` (foundation), `network:proxy` (foundation), `network:rules` (foundation), `templates:nixos` (foundation) |
| 9 | [leantime](leantime/INSTALL.md) | — | `logging:logs` (foundation), `vikunja:tasks` | `backup:vm` (foundation), `cluster:vm` (foundation), `identity:identity` (foundation), `network:proxy` (foundation), `network:rules` (foundation), `templates:nixos` (foundation) |

<!-- END GENERATED MODULES -->
