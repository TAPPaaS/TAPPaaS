# ADR-054 — Stack Control Planes in Environments

| | |
|---|---|
| **Status** | **Moved** (2026-12-02). A stub: what the open platform still provides. The design of the Environment manager and of Stack managers is a paid module's, kept with its code in `TAPPaaSBiz/TAPPaaSBiz` (its ADR-001) |
| **Version** | 1.0 (stub of v0.31) |
| **Date** | 2026-12-02 |
| **Author** | Lars Rossen |
| **Deciders** | @LarsRossen |
| **Closes / addresses** | Still amends ADR-022e (a foundation module may declare `scope: environment`), ADR-040 (the CMDB engine runs per Environment) and ADR-034 (the console code also serves an Environment). |
| **Changelog** | v1.0 (2026-12-02): **moved.** The Environment manager (`env-control` with the foundation-manager) became a paid module, so this ADR's design went to `TAPPaaSBiz/TAPPaaSBiz` with the code; licensing and delivery of paid modules are designed in `TAPPaaSAdm/subscriptions`. This stub keeps the decision numbers that the open code cites, each cut to what the open platform provides. v0.1–v0.31 (2026-11-23 to 2026-11-26): the full design, kept in the history of this file. |

A **Stack manager** manages the inside of running applications (the models a model server serves,
who may use what), where the foundation managers manage what a module declares. Stack managers run
on a control-plane VM per Environment, which is a paid module: without it a site has Environments
and no Stack managers. This stub records what the open platform provides for it, so that a site
that installs it, and code that serves it, has its contract here.

## What the open platform provides

### D2. A Stack manager is an optional application module

A Stack manager is a module of `kind: application` whose Host is the Environment's control-plane VM,
installed, updated and deleted by module-manager from a registered repository like any module. Every
module works with or without its Stack manager, and keeps its configuration when the manager is
removed.

### D3. A foundation module may be installed per Environment

A foundation module may declare **`scope: environment`** (amends ADR-022e): one instance per
Environment, `<module>-<environment>`, in that Environment's zone, removed only through
`environment-manager` or with `--force`. Only a foundation module may declare it; both lints check
it. A dependency on such a module installs its instance in the consumer's Environment first, and an
application module whose `node` names it runs on that instance. `mgmt` is refused.

### D5. The credential handover

- A module that a Stack manager may manage declares `stackCredential: {kind: api-key | ssh-user,
  port, contract}` and ships `stack-credential.sh issue|revoke <instance> <manager>`, which prints a
  credential dedicated to that manager (an admin API credential, or a user with sudo limited to
  declared commands, never root). A Stack manager declares `stackManager: {component, role,
  manages}`.
- module-manager hands the credential over (`lib/stack-credentials.sh`): when a manager is
  installed, from every module it manages in its Environment; when such a module is installed, to
  every manager already there. It goes straight to the control-plane VM and is never kept on the
  mothership. Deleting either revokes it.
- The template `src/misc/00-Template/README-stack-credential.md` says how a module offers it.

### D6. An Environment's administrators

An Environment's administrators are the Authentik group `<environment>-admins`; `environment-manager
add` makes it and `<environment>-users`. The console's gate takes the group as a setting, so an
Environment's console admits that group only.

### D7. The console serves an Environment too

The console code in `tappaas-cicd/ui` has an environment mode (`console environment`): the same
gate, jobs, preview and apply as the site console, reading only the Stack managers found in its stack
directory and their `--help --json`. It is built on the mothership and is open code; it runs where
the control-plane VM deploys it. Its route is a module's `network:proxy` with `proxyName: console`.

### D8. A manager delivered as a ready binary

`lib/stack-deploy.sh` builds a free Stack manager from its TypeScript, as the foundation managers
are built, or takes a **ready binary** a release declares in the module's `binary` field (name,
version, platform, file, sha256) and checks it against the checksum. Where a paid binary comes from,
and the licence that lets a site install it, are designed in `TAPPaaSAdm/subscriptions`.

### D13. The CMDB engine's environment mode

cmdb-controller runs per Environment with `CMDB_MODE=environment`: only the root `object` is built
in, every other class comes from the `cmdb-model.json` each installed Stack manager names, a class
another Stack owns is refused, stubs and placeholders let one Stack refer to another's objects, and
a token per manager names the reporter (`src/main.ts`, `src/server.ts`).

### D14. The foundation peer

The site console has a second HTTPS listener on the mothership's mgmt address, port 9443, the
**foundation peer** (`ui/src/peer.ts`). It accepts only client certificates of the internal CA whose
name is a live control-plane instance of the site's config, takes the Environment from the
certificate and never from the request, and shows that Environment its own modules, groups, users
and roles only. A change is run as a site job (`env:<environment>`) through the foundation's own
managers. The API is versioned in its path (`/api/v1/…`). ca-manager issues the client certificates
(`cert issue --days`, `cert remove`); rules-manager lets exactly the control-plane VM's rule to port
9443 through to `mgmt`.

## Moved

D1 (two kinds of management), D4 (isolation), D9 (updates), D11 (what moves first), D12 (a Stack
manager's state), the control-plane VM itself, the foundation-manager, the phases and the live tests
are in `TAPPaaSBiz/TAPPaaSBiz` ADR-001. D10 (licensing) and the paid half of D8 are in
`TAPPaaSAdm/subscriptions`.
