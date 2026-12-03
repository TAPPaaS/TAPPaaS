# Writing a Stack manager

A Stack manager configures the **inside** of its Stack's running modules: the models vLLM serves,
LiteLLM's keys and teams, Jellyfin's libraries and who may watch what. It runs on its Environment's
control plane, `env-control`, and its verbs are what the Environment's administrators see in the
Environment Console.

What a Stack manager never does: install, update or remove a module, or touch what a module's
`<module>.json` declares (its VM, firewall, proxy, backup, identity, sizing). That stays the
foundation's. A Stack manager works with modules that are already running.

**Start from the template:** [`../00-Template-stack-manager/`](../00-Template-stack-manager/) is a
working one. Copy it, rename `template-manager` to your component's name everywhere, and replace the
functions marked APP in `src/main.ts`. This page explains what each part is for. How `env-control`
itself is built is in `platform/env-control/DESIGN.md` of TAPPaaSBiz/TAPPaaSBiz (the platform
subscription, ADR-002 D9).

## 1. The module

A Stack manager is a module of kind `application` that runs on `env-control`:

```json
{
  "kind": "application",
  "stack": "home",
  "version": "0.1.0",
  "node": "env-control",
  "vmname": "env-control",
  "dependsOn": ["env-control:stackHost"],
  "stackManager": {
    "component": "household-manager",
    "role": "manager",
    "manages": ["jellyfin", "immich"]
  }
}
```

- `node: env-control` names the module, not an instance: module-manager places it on its
  Environment's instance (`env-control-<env>`), and installs that first if the Environment has none.
- `env-control:stackHost` gives it a user of its own named after `component` (lowercase, at most 32
  characters), its folder `/var/lib/tappaas/stack/<component>/`, and `~tappaas/config/<stack>/`.
- `manages` lists the modules it may be handed a credential for. A module never lists its managers,
  so a manager released later can manage modules that already exist.
- Its `stack` is not `foundation`: the foundation's managers run on the mothership. The one
  exception is the foundation-manager, the foundation's own Stack manager, which reaches them
  through the foundation peer.

It is released in a repository like any module: a free one in the forge's `TAPPaaS` organisation,
built on the mothership from its TypeScript; a paid one as a ready binary (ADR-054 D8) from the paid
module repository, read with the site's own credentials. Install and update follow that
repository's release line.

## 2. The modules it manages

Each module it manages must offer it a credential: `stackCredential` in its JSON and a
`stack-credential.sh` hook ([README-stack-credential.md](README-stack-credential.md)). Without one,
the manager never sees the module.

The credentials arrive in `/var/lib/tappaas/stack/<component>/credentials/<instance>.json`, one file
per module instance, readable by the manager's user only:

```json
{ "credential": 1, "instance": "jellyfin", "kind": "api-key",
  "url": "http://jellyfin.home.internal:8096", "header": "Authorization", "value": "…" }
```

**What it holds is what it manages.** A file appears when a module it manages is installed (or it
is), and goes when either is removed. The manager re-reads the folder; it keeps no list of its own.

## 3. The program

A TypeScript program on tappaas-cicd's `lib/ts`, built by the same builder as the foundation's
managers and delivered to `env-control` as a signed build: no source on the VM (paid managers are
delivered compiled). `install.sh` does it in one call:

```bash
. "${TAPPAAS_BIN:-/home/tappaas/bin}/component-install-lib.sh"
. "${TAPPAAS_BIN:-/home/tappaas/bin}/stack-deploy.sh"
stack_component_deploy "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" "$1"
```

It writes the descriptor the Environment Console reads (`descriptor.json`: component, role, module,
stack, version, repository, `bin`, `cmdbModel`) and links the executable as
`/var/lib/tappaas/stack/<component>/bin/<component>`. `tsconfig.json` extends
`../../lib/ts/tsconfig.base.json` and the code imports `../../../lib/ts/src/…`, as in the template.

It always runs as its own user, never as `tappaas` and never as root: the Environment Console runs
it with `sudo -n -u <component>`.

A paid manager is released as one ready binary (ADR-054 D8): its release repository holds no
source, its module definition names the binary under `stackManager.binary` (version, SHA-256, where
in Artifact Keeper), and its `install.sh` fetches it with the site's own Artifact Keeper token,
checks it and hands it over with `stack_binary_deploy <module dir> <instance> <file> <sha256>`,
which delivers it as above and switches to it only once it starts on `env-control`.

## 4. Its verbs

Its verbs are a `HelpSpec` (lib/ts `help.ts`), and `<component> --help --json` renders it: the
Environment Console offers exactly what that declares, and nothing else.

| Verb | Required | What it does |
|---|---|---|
| `status` | yes | what it manages and in what state (a read) |
| `report [--discover] [--json]` | yes | what the modules really hold, sent to the Environment CMDB; `--json` prints it |
| `drift [--json]` | yes | desired state against what the modules hold |
| `adopt <instance> [--apply]` | yes | take what a module holds now as its desired state: a manager changes nothing it has not adopted |
| your changes | as needed | `profile set`, `library remove`, … |

**The preview contract.** A change is a plan by default and is made with `--apply`. Without
`--apply` it says exactly what it would change, changes nothing, and exits **2** when there is
something to apply (0 when there is nothing). The console runs the plan first, shows it, and offers
one Apply. A verb named for a removal (`library remove`, `delete`, `purge` …) is destructive: the console
asks for the object's name typed before it applies. Reads exit 0.

## 5. Its state

| State | Where |
|---|---|
| its own settings, and the desired state of the modules it manages | JSON files in `~tappaas/config/<stack>/`, changed only through its verbs |
| what the modules really hold | the Environment CMDB, through `report` |

`~tappaas/config/<stack>/` is shared by the Stack's managers (group `stack-<stack>`). It is kept when
the manager is removed, so a reinstall finds its desired state again. The VM's backup covers it.

## 6. Its CMDB model

The Environment CMDB has no model of its own: each manager brings its classes in `cmdb-model.json`,
beside its executable, in cmdb-controller's metamodel format (`classes`, `relations`).

- Class names start with the Stack: `home.library`, `home.person`. A class another Stack already
  declares is refused.
- A class with `desiredRecord: true` is one the manager keeps desired state for: an object of it that
  no desired state declares shows as unmanaged.
- **Another Stack's class** is declared as a stub, `"productivity.workspace": {"stub": {"owner":
  "productivity"}}`, and replaced by the owner's model when its manager installs.
- **The foundation's objects** (`foundation.module`, `foundation.user`, `foundation.group`) are the
  foundation-manager's. Refer to them; never copy them.
- **Two relations say where an object stands.** `hosted-by` joins it to the module that keeps it (a
  repository to the forge it is served from): the module's page lists it and what the rules find on
  it. `part-of` is for what owns it (a repository is part of its project). Do not say `part-of` a
  module.
- A report may refer to an object no one has reported yet: it becomes a placeholder and merges into
  the real object when its owner reports it.
- **Sending it.** `report` posts to `http://127.0.0.1:9098/v1/report` with
  `Authorization: Bearer <token>`, the token `stackHost` put in `credentials/cmdb-token`. The token
  says who reports; objects of a class that is not in its model are refused (403). It ends its
  objects with `"end": true` in a report: it cannot retire them.
- A model that claims a class another Stack or an earlier manager owns is left out whole; the
  CMDB's `/v1/health` names it and why.

The model is versioned with the manager. A new version may add or loosen fields, never retype one.

## 7. Checklist

- `module-manager validate --blueprint <dir>` passes (README, INSTALL, install, update, test).
- `<component> --help --json` lists every verb; each change previews without `--apply` and exits 2
  when there is something to do.
- It reads its credentials from its folder, and does nothing with a module it holds none for.
- It changes nothing in a module it has not adopted.
- `report --json` gives objects of its own classes; `drift` is empty right after `adopt`.
- `test.sh` passes on `env-control`: its descriptor is there and it answers as its own user.

_Built today: the module, the delivery, the credentials, the verbs, the Environment Console, the
Environment CMDB with its viewer, the sweep, and the foundation-manager with its peer
(`managers/foundation-manager/` of TAPPaaSBiz/TAPPaaSBiz)._
