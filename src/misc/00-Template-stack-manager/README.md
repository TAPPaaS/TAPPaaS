# 00-Template-stack-manager

A working Stack manager to copy. It manages the inside of its Stack's running
modules from the Environment's control plane (`env-control`): it reads what each
module holds, keeps a desired state, shows drift, and changes one thing on
request. Each verb appears in the Environment Console as a button.

How to write one from it, and what every Stack manager must do, is in
[README-stack-manager.md](../00-Template/README-stack-manager.md).

| File | What it is |
|---|---|
| `template-manager.json` | the module: an application on `env-control`, with `stackManager` |
| `src/main.ts` | the program: its verbs (`--help --json`), and the three functions to replace for your application (`probe`, `apply`, `reportOf`) |
| `cmdb-model.json` | its classes in the Environment CMDB |
| `install.sh`, `update.sh` | build it on the mothership and put it on `env-control` |
| `test.sh` | it is on `env-control` and answers as its own user |

It manages `template-app`, a module that does not exist: replace it with yours.
