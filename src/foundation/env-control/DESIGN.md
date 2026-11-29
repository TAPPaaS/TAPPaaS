# env-control — design

How an Environment's control plane is put together. What it is for is in
[README.md](README.md); how to write a Stack manager that runs on it is in
[README-stack-manager.md](../../misc/00-Template/README-stack-manager.md).

Marked **built** where it runs today, **designed** where the decision is made and the code is
not written yet.

## The VM (built)

A NixOS VM per Environment, from the module `env-control` (`env-control.nix`, VMID block 160).

- **One per Environment, in its zone.** A foundation module that declares
  `"scope": "environment"`: still official-only and deleted only with `--force`, but installed once
  per Environment instead of once per site. Its instance is `env-control-<environment>`, and
  `env-control` in the default Environment. `mgmt` has none: the mothership is its control plane.
- **Installed with the first Stack manager.** A module that depends on `env-control:stackHost`
  makes module-manager install that Environment's `env-control` first, and point the module's
  `node` and `vmname` at it. Removing the last Stack manager leaves it; `environment-manager
  delete` removes it with the Environment.
- **Updated by the nightly run** like every module. Its update also brings the Environment
  Console's newest build.
- **Network.** SSH from the mothership; port 9097 for the Environment Console, reached through the
  proxy; logs shipped to logging through `network:rules`.

## Users and folders (built)

| Who | What it is | May |
|---|---|---|
| `tappaas` | the baseline user, which the mothership reaches over SSH | sudo (it is the foundation's) |
| `<component>` | one system user per Stack manager, made by `stackHost` when the manager is installed and removed with it; in `stack-<stack>` and `stack-managers` | read its own credentials; write its Stack's config |
| `env-console` | the Environment Console's user | run `/var/lib/tappaas/stack/*/bin/*`, and only as a member of `stack-managers` (sudo) |
| `env-cmdb` | the Environment CMDB's user | its own database; read the stack folder |

No Stack manager runs as `tappaas`: that user has sudo, so a manager running as it would be root.
`env-control`'s test checks it.

| Path | Owner, mode | Holds |
|---|---|---|
| `/var/lib/tappaas/stack/<component>/` | `tappaas`, 0755 | the manager's `bin/`, `descriptor.json`, `cmdb-model.json` |
| `/var/lib/tappaas/stack/<component>/credentials/` | `<component>`, 0700 | the credentials its modules issued for it, one file per module instance |
| `~tappaas/config/<stack>/` | `tappaas:stack-<stack>`, 2770 | the Stack's config and desired state, shared by its managers |
| `~tappaas`, `~tappaas/config` | 0711 | passed through, not listed |
| `/var/lib/tappaas/env-console/` | `env-console`, 0750 | the console's Activity, settings and gate key |
| `/var/lib/env-cmdb/` | `env-cmdb`, 0711 | the Environment CMDB's `current` build and `reader-token` (`env-cmdb:env-console`, 0640) |
| `/var/lib/env-cmdb/tokens/` | `env-cmdb`, 0700 | one token per Stack manager, which names it as a reporter |

Deleting a manager removes its folder, its credentials, its CMDB token, its user and its store root, and keeps
`~tappaas/config/<stack>/`, so a reinstall finds the desired state it left.

## Delivery (built)

A Stack manager is built on the mothership with tappaas-cicd's TypeScript builder (`lib.tsComponent`,
the nixpkgs the release pins: `build_ts_component`), signed with the site's Nix key (ADR-033 D8),
copied to `env-control` with `nix copy`, and linked into its folder (`stack-deploy.sh`,
`stack_component_deploy`). `env-control` takes nothing unsigned. The Environment Console's own build
travels the same way (`stack_store_copy`). A store root per component keeps the build from being
collected; it goes with the component.

A paid Stack manager comes as **one ready binary** instead (ADR-054 D8). Its release's own
`install.sh` fetches it from Artifact Keeper with the site's read-only token and checks it against
the SHA-256 in the release; `stack_binary_deploy` then puts it in a store path of its own
(`<component>-<version>/bin/<component>`) and delivers it the same way, signed and copied. Before
the link moves, `env-control` checks the SHA-256 again and starts the new binary once as the
manager's user (`--help --json`); if either fails, the link stays and the version there keeps
running. The descriptor says `"delivery": "binary"` and carries the SHA-256. A ready binary is a
generic x86_64 Linux program, which NixOS cannot start by itself: `env-control.nix` turns on
**nix-ld**, which answers at the standard loader path with this system's own loader and libraries,
and needs no environment, so it works under sudo. `scripts/test/test-env-control-ready-binary.sh`
holds `env-control.nix` to that; `test.sh` checks it on the VM.

## Credentials (built)

A module that a Stack manager may manage declares `stackCredential` and ships `stack-credential.sh`
([README-stack-credential.md](../../misc/00-Template/README-stack-credential.md)). module-manager,
on the mothership:

1. when a Stack manager is installed, runs the hook of each module it `manages` in the same
   Environment, and when such a module is installed later, for each manager already there;
2. pipes what `issue` prints straight to the manager's `credentials/<instance>.json` on
   `env-control`, written as the manager's own user with umask 077: no copy on the mothership;
3. on deleting either, runs `revoke` at the module and removes the file.

`stack-credentials.sh reissue <env-control instance>` hands every manager its credentials again,
after `env-control` is rebuilt; its install does it by itself.

Not yet: the firewall rule from `env-control` to a module in another zone (a module that names its
own `zone0`, such as `dmz`).

## The Environment Console (built)

The site console's code (`console environment`), as `tappaas-env-console.service`, run as
`env-console` with the settings env-control's update writes: the Environment, its administrators'
group `<environment>-admins`, and the proxy whose sign-in headers it believes.

- It finds the Stack managers in `/var/lib/tappaas/stack/*/descriptor.json`, offers the verbs each
  declares in `--help --json`, and runs each as `sudo -n -u <component> -- <bin> …`.
- Every change is a job with its preview, recorded in its Activity, as on the site console.
- It is published at `console.<environment domain>` (`console-<environment>.<domain>` in the
  default Environment) through the proxy and the identity gate, for `<environment>-admins` only. The
  gate's key is read from Authentik on the mothership and handed to the console's file; `env-control`
  holds no Authentik credentials.

Not yet: the public route needs a public DNS record for its name; MFA on the route.

## The Environment CMDB (built, ADR-054 D13)

The cmdb-controller in its environment mode (`CMDB_MODE=environment`), with a PostgreSQL store of
its own, on `env-control`, holding that Environment only.

- **Its process.** `env-cmdb.service`, run as `env-cmdb`, which alone reaches the database
  `env-cmdb` (PostgreSQL's socket, peer authentication). Its build is the mothership's
  cmdb-controller, signed and copied by env-control's update as the console's is, and linked as
  `/var/lib/env-cmdb/current`. Its API listens on `127.0.0.1:9098` only; it has no socket.
- **Who may write.** Each Stack manager has a token of its own, made by `stackHost` at its install:
  the CMDB's copy is `/var/lib/env-cmdb/tokens/<component>`, the manager's is its
  `credentials/cmdb-token`. The token names the reporter, whatever the report says, and a manager
  may report only objects of the classes its model declares; it ends its objects in a report, never
  by `retire`. The console reads with `/var/lib/env-cmdb/reader-token` and writes nothing.
- **No model of its own.** Only the root `object` is built in. Each Stack manager brings its
  classes in `cmdb-model.json`, named in its descriptor (cmdb-controller's metamodel format, class
  names prefixed by the Stack). The models are taken in the order the managers were installed; one
  that claims a class another Stack or manager owns is left out, and named in `/v1/health`. A stub
  (`"stub": {"owner": "<stack>"}`) stands in for another Stack's class until its manager installs.
  The CMDB starts again when a manager comes or goes.
- **A manager removed.** Its classes stay for their history; its objects are retired. A manager
  that takes over a class starts clean: objects it never reported are retired.
- **Placeholders** stand in for objects another Stack has not reported yet, and merge into the
  real ones when it does; one still referred to is not retired.

- **Discovery, then drift.** The Environment's sweep (`env-stack-sweep`, nightly at 01:30 and
  right after a manager is delivered) runs each manager's `report --discover` (what is there, from
  the first install) and `drift --json` (once it has desired state), as the manager's own user. It
  runs as `env-console`, which may already run the managers' binaries, so it needs no right of its
  own. Each manager's outcome is in `/var/lib/tappaas/env-console/sweep/<component>.json`, and
  `sweep.json` says when it ran and which managers failed.

- **A generic viewer** in the Environment Console (CMDB in its menu): the classes by Stack with
  the manager that owns each and how many objects it has, the models left out and why, and the
  last sweep; a class's objects (`/cmdb/<stack>/<class>`), and an object's attributes, relations
  and history in the site console's CI panel. It reads the Environment CMDB with the reader token
  (`/api/v1/cmdb/*`) and changes nothing.

## The foundation-manager and its peer (built, ADR-054 D14)

The foundation as one more Stack: [`foundation-manager`](../foundation-manager/README.md), a Stack
manager module of the foundation stack on `env-control`, whose model is `foundation.module`,
`foundation.user` and `foundation.role`, and whose every verb is a call to the **foundation peer**.

- **The peer** is a second listener of the site console on the mothership (its mgmt address, port
  9443), with routes of its own: the Environment, its modules, its users, its roles, and the user
  changes. It is not the console's API behind a filter. Module status comes from the console's own
  reads (the Modules page's summaries), scoped to the Environment.
- **Who calls** is known by mutual TLS. The peer takes only client certificates of the site's internal
  CA; the certificate's DNS name must be an `env-control` instance of the site's config, and the
  Environment is that instance's record's, never the request's. `env-control:stackHost` issues
  `env-control-<environment>`'s certificate for 30 days when the foundation-manager is installed
  (`ca-manager cert issue --days 30`), delivers it into the manager's `peer/` (its group only), and
  removes it with the manager (`ca-manager cert remove`); the mothership's update renews it and puts
  it there again. The peer's own certificate is `foundation-peer`, issued by the same update.
- **What it answers** for that Environment only: its modules; the members of its own groups (a group
  belongs to an Environment by the `environment` field in its record, and `environment-manager add`
  makes `<environment>-admins` and `<environment>-users`); its groups and their roles. A user who is
  also in a group that is not the Environment's is shown by name only.
- **What it changes**: a new user in its groups; someone in or out of its groups; a user who is only
  its own, changed or removed. Each is a job of identity-manager on the mothership, with its own
  validation, recorded in the site's Activity as `env:<environment>`.
- **The network**: `env-control` declares an egress rule to `tappaas-cicd` on 9443. `mgmt` accepts
  pinholes from no Environment's zone, so rules-manager makes this one rule an exception: an
  official foundation `env-control`, to `tappaas-cicd`, port 9443 exactly, and nothing else.

No Stack manager, the foundation-manager included, holds a credential for the mothership: a
compromised `env-control` can do what its Environment's administrators may, and no more.

Not yet: the Environment Console's own pages for module status and performance; the name of the
administrator who asked, carried from the Environment Console to the site's Activity.
