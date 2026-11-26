# ADR-054 — Stack Control Planes in Environments

| | |
|---|---|
| **Status** | **Proposed** — direction agreed with the operator; open questions below |
| **Version** | 0.31 |
| **Date** | 2026-11-23 |
| **Author** | Lars Rossen |
| **Deciders** | @LarsRossen |
| **Closes / addresses** | Stack managers and the Environment Console. Amends ADR-007f and ADR-009 (a Stack is installed, and brings its own management), ADR-022e (a foundation module with `scope: environment`), ADR-035 (where a component that serves an environment runs), ADR-040 (a CMDB per Environment) and ADR-034 (a second console, per environment). Takes up the questions ADR-038 parked for the manager/controller redesign. Delivery builds on ADR-033 (signing) and ADR-048 (the private forge, tokens). |
| **Changelog** | v0.31 (2026-11-26): D8's two open points decided (operator): a site fetches a closed binary with a read-only Artifact Keeper token of its own (a licence server later); a closed solution keeps its own cadence. · v0.30 (2026-11-26): D8 follows the operator's decision on closed-source code: the source in `TAPPaaSClosed/<solution>`, built by Woodpecker into one binary stored in Artifact Keeper, released (definition, scripts, version and checksum, no source) in `TAPPaaSBiz/<solution>` on `staging` and `production`. · v0.29 (2026-11-26): P7 live-tested on hrossen (second run, main ca8563bef): the certificate, the reads, the changes as site jobs, the peer's own refusals, the report; the mothership's NixOS firewall did not open 9443 (fixed). · v0.28 (2026-11-26): the P7 live test stopped at the firewall: `mgmt` accepts pinholes from no zone, so env-control's rule to the peer was refused. Decided (operator): a narrow rules-manager exception for exactly that rule; mgmt stays closed. · v0.27 (2026-11-26): P7 as built on branch `feat/adr054-p1-env-control`, offline-tested, not yet live: a group belongs to an Environment by its `environment` field (operator) and environment-manager makes `<env>-admins` and `<env>-users`; the foundation peer in the site console; the foundation-manager; ca-manager `--days` and `cert remove` (D14). · v0.26 (2026-11-26): P6 live-tested on hrossen from main 5c9f5a98c; two defects found and fixed on the branch (the sweep waits for the CMDB to take a new model; `stack-credentials.sh` executable). · v0.25 (2026-11-26): P6 as built on branch `feat/adr054-p1-env-control`, offline-tested, not yet live: the Environment CMDB on `env-control` (cmdb-controller's environment mode), a token per Stack manager, the managers' sweep, the Environment Console's CMDB viewer (D13). · v0.24 (2026-11-26): env-control's DESIGN.md, the Stack manager guide and a working template written; Stack managers are built and delivered by `stack-deploy.sh`. · v0.23 (2026-11-26): Q11–Q14 settled (operator): mutual TLS with a site-CA certificate per `env-control`; an Environment's users are the members of its own groups; status and performance from the peer's shared reads; the model file in the manager's stack folder (D13, D14). · v0.22 (2026-11-26): the Environment CMDB has no model of its own, only what Stack managers install; discovery first, then drift; a generic viewer; cross-stack stubs (D12, D13). A **foundation-manager** is the foundation as a Stack manager, talking only to a peer on the mothership that decides what an Environment may see and do; it settles the callback (D5, D14, Q3). · v0.21 (2026-11-25): the Environment Console's pages, built on branch `feat/adr054-p1-env-control` (web dist not yet built). · v0.20 (2026-11-24): the Environment Console live-tested on hrossen up to the route; the public route waits for a DNS record. · v0.19 (2026-11-24): the Environment administrators' group is `<environment>-admins` (operator). · v0.18 (2026-11-24): P4 first slice as built on branch `feat/adr054-p1-env-control`, not yet live: the Environment Console backend and its deployment on `env-control`; the gate group is `<environment>-admins` (proposed). · v0.17 (2026-11-24): P1 and P2 live-tested on hrossen and on main; three defects found and fixed. · v0.16 (2026-11-24): repositories named: free Stack managers in forge `TAPPaaS/<repo>`, paid ones in `TAPPaaSBiz/<repo>`, token only, never on Codeberg or GitHub (D2, D8). · v0.15 (2026-11-24): each Stack manager runs as its own user on `env-control`; its credentials are its alone (P2 as built). · v0.14 (2026-11-24): P2's credential handover as built on the same branch; the fields are `stackManager` and `stackCredential`, the hook `stack-credential.sh` (Q4 left over). · v0.13 (2026-11-24): P1 as built on branch `feat/adr054-p1-env-control` (below, Phases). · v0.12 (2026-11-24): a Stack may have its own cadence, and install and update follow its repository's rhythm (D9, Q8 settled); the first Stack manager is a small home stack manager, designed separately, and Erik's AI managers follow (D11, Q9 settled); sizing is parked until there is test data (Q6). · v0.11 (2026-11-24): in the default Environment, whose domain is the site's, the Environment Console is `console-<env>.<domain>` (D7). · v0.10 (2026-11-24): the Environment Console is `console.<environment's primary domain>`, through the site's Caddy and Authentik gate, open from the Environment's zones and from the internet with MFA required (D7, Q7 settled). · v0.9 (2026-11-24): a Stack manager's state has three parts: its own config and the desired state of its Stack's modules as JSON files under `~tappaas/config/<stack>/` on `env-control`, and the actual state in an Environment CMDB on `env-control` whose model the Stack's managers bring with them (D12, Q5 settled). · v0.8 (2026-11-24): the credential handover: a module hook issues a dedicated, revocable credential per Stack manager (an admin API credential, and where the API is not enough a dedicated SSH user with scoped sudo, never root); module-manager hands it to `env-control` when the manager or a later module is installed, and revokes it when the manager is removed; a manager discovers the modules it holds a credential for (D2, D5, Q4 settled). · v0.7 (2026-11-24): the Environment Console discovers the Stack managers on its VM from one directory that each manager module's install fills and its delete empties; no registry file (D7, Q2 settled). · v0.6 (2026-11-23): `env-control` stays when the last Stack manager module is removed, until the Environment is deleted (D3). · v0.5 (2026-11-23): **no switch**: Stack management is on where a Stack manager module is installed. It discovers the Environment's modules of its Stack and offers to manage them; modules work with or without it, and keep their configuration when it is removed. `env-control` comes with the first Stack manager module (D2, D3, Q10 settled). · v0.4 (2026-11-23): the control-plane VM is the foundation module **`env-control`**, instance `env-control-<env>`; a foundation module may have `scope: environment`, which amends ADR-022e (D3, Q1 settled). · v0.3 (2026-11-23): **a Stack's managers and controllers are application modules** (`kind: application`) installed on the control-plane VM by module-manager, released in a free or paid repository, updated by module-manager to the version the repository holds; the announcement is the module catalog of the registered repositories, and `stack-manager` is dropped (D2, D8, D9). · v0.2 (2026-11-23): the control-plane VM is a `module-manager add`, which `environment-manager` calls; it and the stack managers are optional, on by default where a subscription exists, not by default at `small`; a foundation `stack-manager` installs a Stack's components, and Stacks announce their components to it (D2, D3). · v0.1 (2026-11-23): first draft, from the operator's direction. |

The managers and controllers TAPPaaS has today manage one functional area: the foundation, which
is really application release and operations management. This ADR extends management to the other
functional areas, the Stacks. A Stack's own managers and controllers are installed only where the
Stack is installed, run inside each Environment that uses it, are reached by that Environment's
administrator only, and can be delivered compiled.

## Context

**How the control plane works today.**

- Every manager and controller lives in `src/foundation/tappaas-cicd/{manager,controller}/` and
  runs on the mothership (`tappaas-cicd`, in `mgmt`) as `tappaas`, with SSH keys to every node.
- The site builds them from source. On every update run, `refresh-control-plane.sh` pulls the
  verified release (ADR-033 D6), relinks `~/bin`, and builds each TypeScript manager with Nix
  (`lib/nix/ts-manager.nix`). The bash managers and the controllers are linked, not built.
- One registry, `config/control-plane.json` (written from `components.json`), lists them. The
  site console (ADR-034) reads the registry and each manager's `--help --json`.
- There is one set of managers per site. Every manager acts on every Environment, and every
  manager moves with the TAPPaaS release.
- ADR-035 lets a module contribute a manager or controller. It is built and run on the
  mothership too. No module outside tappaas-cicd contributes one yet.
- A Stack (ADR-007f, ADR-009) is a grouping of Modules, `src/<stack>/` and the module's `stack`
  field. It installs nothing of its own.

**What that cannot do.**

1. **Functional management of an application domain.** Configuring the inside of a running
   application (the models vLLM serves, LiteLLM's rules, keys and teams, who may use what) has no
   home. ADR-035 started on it with application controllers (LiteLLM, #170), and ADR-038 stalled on
   the same question for hosting.
2. **Isolation between Environments.** The AI stack installed in Environment `foo` and in `bar`
   would be managed by the same code, with the same credentials, on the same machine.
3. **The Environment's own administrator.** Only the site administrator can reach the managers.
   An Environment owned by a customer organization cannot manage its own applications.
4. **Paid managers.** A manager shipped as source in the site's checkout cannot be sold without
   giving its source away.

## Decision

### D1. Two kinds of management: the module's declaration, and the application's inside

| | Foundation managers and controllers | Stack managers and controllers |
|---|---|---|
| Manage | everything a module's `<module>.json` declares | the internal configuration of a module that is up and running |
| Examples | install, update, delete; the VM and its size; zone, firewall rules, proxy route, DNS; identity provider and groups; backup; OS updates | vLLM: which models are served. LiteLLM: models, routing rules, keys, teams, which user may use what. Open WebUI: its settings for users |
| Where they run | the mothership, once per site | the Environment's control-plane VM (D3), once per Environment |
| Who uses them | the site administrator | the Environment's administrator (D6) |
| Source | open (MPL-2.0) | open or paid (D8) |

A stack manager never installs, updates or removes a module, and never touches what the module's
declaration owns: firewall, proxy, backup, identity, sizing. When it needs any of that, it is a
change to the module's declaration, made through the foundation.

### D2. A Stack brings its management as modules, and only where it is installed

**A Stack manager or controller is an application module.** It is a module of `kind:
application` (ADR-022d): software installed onto a Host that owns no system of its own. Its Host
(`node`) is the Environment's control-plane VM (D3), and its `stack` is the Stack it manages. The
console module already works this way on the mothership.

- module-manager installs, updates and deletes it like any module, with `--environment`. Its
  `<module>.json` declares what every module declares (what it depends on, its route if it has
  one, its fields), and its basic controller (ADR-027) puts the component in place on the VM.
- A Stack can have several such modules, and an Environment holds one or more per Stack it
  manages. A site that never installs the AI stack's manager modules has no AI manager anywhere.
- **The announcement is the module catalog.** A Stack manager is released in a repository like
  any module, free or paid (D8). A free one lives in a repository of the forge's `TAPPaaS`
  organisation (`TAPPaaS/TAPPaaS`, `TAPPaaS/Community`, or a repository of its own), which reaches
  Codeberg and GitHub as public copies; until the self-hosting cut-over the canonical copy of
  `TAPPaaS/TAPPaaS` and `TAPPaaS/Community` is Codeberg's. A paid one is released in the `TAPPaaSBiz`
  organisation, its source kept in `TAPPaaSClosed` (D8). The repositories
  the site has registered (`site.json` `repositories`) are what the site can install. No list in
  the foundation, and no separate announcement mechanism.
- **No `stack-manager`.** module-manager already installs, updates and removes modules from
  registered repositories, so no new foundation manager is needed. It comes back only if a need
  appears that module-manager does not cover.

The foundation is the one Stack installed once per site. Its managers stay on the mothership as
today.

**Stack management is optional, and the module is the switch.** There is no separate setting:
Stack management is on in an Environment exactly where a Stack manager module is installed there.

- **Installed, it discovers.** A Stack manager installed in an Environment finds the modules of
  its Stack in that Environment, through the credentials the foundation hands it (D5), and offers
  to manage them. Nothing has to be registered with it.
- **Modules do not depend on it.** Every module works with or without its Stack manager. Installing
  vLLM or LiteLLM never requires the AI manager.
- **Removed, nothing changes.** When a Stack manager is removed, its modules keep running with the
  configuration they had at that moment, and are no longer managed. The foundation works the same
  way today: if identity-manager disappeared, Authentik would go on serving the users it was given.
- **The default.** Stack manager modules are installed by default where a subscription covers them
  (D10), and not by default in a `small` Environment (ADR-044). Elsewhere the operator installs
  them. Until the licence model exists there are no subscriptions, so they are installed only when
  the operator asks.

### D3. One control-plane VM per Environment, installed as a module

The **control-plane VM** is an instance of the foundation module **`env-control`**
(`src/foundation/env-control/`), in the Environment's service zone, installed by
`module-manager add` like any module. Its instance in Environment `foo` is `env-control-foo`
(ADR-007b); in the default Environment it is `env-control`. The name avoids the `-manager` and
`-controller` endings, which name components (ADR-035 D3). `environment-manager` calls module-manager:
it is installed when the first Stack manager module is installed in the Environment: by
`environment-manager add` when the default (D2) installs one at creation, or later when the
operator adds one. Once installed it stays, also when the last Stack manager module is removed,
until `environment-manager delete` removes it with the Environment. An Environment that never had a
Stack manager module has no `env-control`. `mgmt` has none, because
the mothership is its control plane.

The control-plane VM holds every manager and controller of every Stack installed in that
Environment, one or more per Stack. It holds nothing for any other Environment.

The foundation owns the VM like any other module: its declaration, sizing (ADR-044), firewall,
backup and updates. What runs on it belongs to the Stacks.

**A foundation module installed per Environment.** Today `stack: foundation` means `scope: site`:
installed in `mgmt`, official only, deleted only with `--force` (ADR-022e). `env-control` keeps
`stack: foundation` and the official-only rule, and declares **`scope: environment`**: one instance
per Environment, installed in that Environment's zone, and removed only through
`environment-manager` (or with `--force`). This amends ADR-022e: scope is derived from the Stack
unless the module declares it, and only a foundation module may declare `scope: environment`.

### D4. Isolation is between Environments

- A control-plane VM holds credentials only for its own Environment's modules, and can reach only
  its own zone and the foundation peer on the mothership (D14).
- Management of the AI stack in `foo` cannot see, reach or change the AI stack in `bar`.
- **What this does not protect against:** the site administrator. They own Proxmox, and can reach
  every VM. Isolation from the site administrator would need encryption or attestation, and is out
  of scope.

### D5. Down to the modules, up to the mothership

A stack manager has two connections.

- **Down: to its modules.** A stack manager talks to the modules it manages directly, with a
  credential the module issued for it and the foundation handed over (below). It lives on the
  control-plane VM.
- **Up: back to the mothership, through the foundation-manager only** (D14). No Stack manager
  calls the mothership itself. What an Environment may know of the foundation, and the few things it
  may ask of it, are the foundation-manager's verbs, and each is a call to its peer on the
  mothership, which decides by the Environment it is, not by what the caller says.

The firewall allows the control-plane VM to reach the mothership on the peer's port only. The
mothership reaches the control-plane VM over SSH for updates (D9), as it reaches every module.

**The credential handover.**

- **The module issues it.** A module that can be managed by a Stack manager says so in its
  `<module>.json` and has a hook in its basic controller (ADR-027) that issues and revokes a
  credential for one named Stack manager. The credential is dedicated to that manager and can be
  revoked on its own:
  - an **admin API credential** scoped to the application's internal configuration where the
    application has one (LiteLLM: an admin key, not the master key);
  - where the API is not enough, a **dedicated user on the module's VM** with an SSH key only
    `env-control` holds and sudo limited to the commands the module declares. **Never root**, and
    no shell beyond those commands.
- **The foundation hands it over.** module-manager on the mothership runs the hook and copies the
  credential to `env-control`, readable only by that manager:
  - when a Stack manager module is installed, for every module of its Stack in the Environment;
  - when a module of that Stack is installed later, for every Stack manager of it already there.
- **Revoked with the manager.** Deleting a Stack manager module revokes its credential at every
  module. Deleting a module removes the credential with it. Reinstalling either issues a new one.
- **Not kept on the mothership.** The mothership issues and copies the credential, and keeps no
  copy. If `env-control` is rebuilt, module-manager issues them again.
- **What the manager discovers is what it holds.** A Stack manager manages exactly the modules it
  has a credential for. A module that does not offer the hook is not managed.

### D6. The Environment's administrator, through the console only

- Access to an Environment's stack managers belongs to the administrators of the organization that
  owns the Environment (`ownerOrg`), through the Authentik group `<environment>-admins`.
- They work through the Environment Console (D7) and the managers' verbs. **There is no root shell
  on the control-plane VM** for them. That is also what makes compiled delivery (D8) worth
  something.
- The site administrator is not a member by default (see D4 for what that does and does not mean).

### D7. The Environment Console

Each control-plane VM serves an **Environment Console**. It works the way the site console does
(ADR-034): it finds the Stack managers on its VM (below), offers only the verbs their
`--help --json` declares, runs every change as a job with a preview, and keeps an Activity log. It
shows the Environment's modules and their state through the foundation-manager (D14). What
it can change is what the stack managers can change.

The site console stays the site administrator's. The Environment Console is the Environment
administrator's. Both are built from one code base.

**It discovers the managers on its VM.** There is no registry file. Each Stack manager module's
basic controller puts its executables and a small descriptor in one known directory on
`env-control` (for example `/var/lib/tappaas/stack/<name>/`), and its delete removes them. The
descriptor names the component, whether it is a manager or a controller, its module and Stack, its
version and the repository it came from. The console scans the directory, and asks each manager for
its `--help --json`.

- Nothing has to be kept in sync: what is in the directory is what is installed on the VM.
- The console keeps working while the mothership is down.
- module-manager's configuration on the mothership stays the site's record of which Stack manager
  modules are installed, as for every module.
- Every Stack manager answers `--help --json` (ADR-034 D4), compiled ones included; one that does
  not is shown as present but offers no verbs.

**Its route and who can reach it.**

- **`console.<environment's primary domain>`**, for example `console.foo.example`: a route the
  `env-control` module declares (`network:proxy`), through the site's Caddy and the Authentik gate
  like every module's route (ADR-032, ADR-034 D2). A customer's Environment looks like their own.
- **In the default Environment**, whose primary domain is the site's, `console.<domain>` is the site
  console. There the Environment Console is **`console-<env>.<domain>`**, for example
  `console-rossen.hrossen.dk`.
- **Open from the Environment's own zones, and from the internet**, because an Environment's
  administrators are often outside the site's network. From the internet, Authentik requires MFA.
- **Authorization** is the Environment administrators' Authentik group (D6); the backend accepts
  requests from the proxy only, as the site console's does.

Its pages are designed with P4.

### D8. Delivered compiled, from a free or a paid repository

- A Stack manager module is released in a repository like any module. A free one is open source
  in the forge's `TAPPaaS` organisation, and is built on the mothership from its TypeScript, as the
  foundation managers are.
- A paid, closed-source one goes through three places, because three groups may see three things
  (operator, 2026-11-26):

  | Step | Where | Who sees it | What is there |
  |---|---|---|---|
  | Write | forge `TAPPaaSClosed/<solution>`, one private repository per solution | its developers | the source, its tests, its pipeline |
  | Build | Woodpecker, on a release tag there | — | the **single binary built from its TypeScript**, and its checksum |
  | Store | Artifact Keeper, a private repository | sites with a token | the binaries, by version |
  | Release | forge `TAPPaaSBiz/<solution>`, branches `staging` and `production` | subscribers of the solution | the module definition, install and update scripts, the binary's version and checksum, signed release tags; **no source** |

  The site registers `TAPPaaSBiz/<solution>` with its per-site forge token (ADR-048 D7), which reads
  the release; verifies the signed release (ADR-033); and fetches the binary from Artifact Keeper
  with a **second token of its own**, a read-only Artifact Keeper service account per subscribed
  site, checking it against the checksum in the release. Later the binary is served without a
  download token and checks a licence server in TAPPaaS when it runs (to be designed). The source never leaves the forge: no Codeberg, no GitHub, no site.
  `TAPPaaSBiz` is read with a token only and is never copied out.
- A closed solution's lines are `main` (in `TAPPaaSClosed`), `staging` and `production` (in
  `TAPPaaSBiz`), and no public `stable`.
- Rust is a possible later step, for everything. The foundation managers stay open source.
- **Its own cadence** (operator, 2026-11-26): the partner decides how a closed solution is released
  and patched; following the platform's cadence is recommended, not required. Each release states
  the platform releases it works with, and keeps its `staging` and `production` branches (D9).

### D9. Updates come from the foundation's nightly run

The control-plane VM is updated by the foundation's nightly run, as part of that Environment's
update, as every module of the Environment is. Its OS is updated like any VM's, and each Stack
manager module by module-manager. A Stack manager module always runs **the version in the
repository it was installed from**, on the channel the site follows for that repository.

**A Stack may have its own cadence.** A Stack's repository may release on a rhythm of its own,
not the foundation's train boundary. Install and update follow that repository's rhythm: the
nightly run takes whatever the repository's channel holds (ADR-028 D11), as it does for every
repository the site has registered.

### D10. Licensing is designed separately

A subscription will be per Environment or per registered user of that Environment. It will be
designed together with the licence model, probably as a foundation licence manager handing out
virtual tokens. Not in this ADR.

### D11. What moves first

- **A small home stack manager is the first Stack manager.** It manages modules of the `home`
  Stack, and is designed as a separate task. It proves the model (`env-control`, the credential
  handover, the Environment CMDB, the Environment Console) on a small Stack.
- **Erik's AI stack managers** follow it as Stack manager modules on the control-plane VM.
- **ADR-035 application controllers that serve one Environment's modules** (the planned LiteLLM
  controller) become Stack manager modules on the control-plane VM.
- **Components that plug into a foundation manager** stay on the mothership as ADR-035 says:
  `unifi-controller` serves `switch-manager` and `ap-manager`, which manage the site's network.
- ADR-038's parked questions (hosting) are taken up against this model.

### D12. A Stack manager's state: its config, the desired state, the actual state

A Stack manager keeps three kinds of state, all on `env-control`:

| State | What it is | Where |
|---|---|---|
| **Config** | the manager's own settings | JSON files in `config/<stack>/` |
| **Desired** | what the manager is to make true inside its Stack's modules: the models vLLM serves, LiteLLM's rules, keys and teams, who may use what | JSON files in `config/<stack>/` |
| **Actual** | what the modules really have, as the managers last saw it | the Environment CMDB |

- **A `tappaas` user and a `config` directory, as on the mothership.** `env-control` has a user
  `tappaas`, as `tappaas-cicd` does, and under it a `config/` directory with one subdirectory per
  Stack (`~tappaas/config/ai/`). A Stack's managers own their subdirectory and change it only
  through their verbs (ADR-007f: admins drive verbs, never hand-edit JSON). The desired state is
  what ADR-038's declarations describe; that ADR is taken up against this layout.
- **An Environment CMDB, the same engine as the mothership's.** `env-control` runs a CMDB of its
  own: ADR-040's cmdb-controller, its store, API and `cmdb` CLI. It holds the actual state of that
  Environment only. Its model is D13's: none of the site's.
- **The two CMDBs stay apart.** The mothership's CMDB keeps the site: nodes, modules as nodes and
  apps, zones, people. The Environment CMDB keeps what its Stack managers manage. What the
  Environment sees of the foundation comes in the same way as any Stack's state does: through a
  Stack manager, the foundation-manager (D14), and its model.
- **Backup.** `env-control` is backed up as a whole VM, like every module (ADR-012), which covers
  `config/` and the CMDB.

### D13. The Environment CMDB: models from the Stack managers, discovery, drift, a viewer

**No model of its own.** The Environment CMDB does not take ADR-040's model (`ci`, `node`, `vm`,
`user` …). Only the engine's root, `object` with the columns every object has (name, display
name, created, ended), is built in. Every other class and relation type comes from a Stack
manager's install.

- **A Stack manager ships a model file** in the format of cmdb-controller's `metamodel/*.json`
  (ADR-040 D13): classes under `object` with their fields, keys, expiry and `desiredRecord`, and
  relation types. Class names carry the Stack (`home.library`, `home.person`, `ai.model`,
  `foundation.module`), so two Stacks cannot collide.
- **It lives in the manager's stack folder**, beside its executable:
  `/var/lib/tappaas/stack/<component>/cmdb-model.json`, named by the descriptor's `cmdbModel` field,
  and versioned with the manager (the descriptor's `version`): no second copy to keep in step.
- **Installed with the manager.** The Environment CMDB reads the models of the components in the
  stack folder, as the Environment Console finds the managers there (D7), and reloads when the
  folder changes. A class another Stack already declares is refused, naming the owner,
  as a component name is (ADR-035 D3).
- **Removed with the manager.** Its objects are retired; its classes stay, so their history can be
  read.
- **Updated with the manager.** A new version of the file is checked against the stored objects
  before it loads: a field may be added or loosened, never retyped (ADR-040 D13's rule).

**Discovery first, then drift.** Each Stack manager has two verbs the Environment CMDB's sweep runs
(ADR-040 D15's sweep, per Environment):

- **`report --discover`** writes what the modules it manages really hold into the CMDB. It runs from
  the first install, before the manager has any desired state: the CMDB shows the Environment as it
  is.
- **`drift --json`** compares the manager's desired state (`~tappaas/config/<stack>/`) with what it
  reported, once it has some (after an adopt, D2). An object of a class with `desiredRecord` that no
  desired state declares is shown as unmanaged, as on the mothership.

**A generic viewer.** Because the model is data, the Environment Console's CMDB pages need no code
per class: the classes installed (by Stack), the objects of a class, one object's attributes,
relations and history. They are the site console's CMDB views (the CI panel, history, trace),
reading the Environment Console's own `/api/v1/cmdb/*`, which answers from the Environment CMDB only.

**Cross-stack references: stubs and placeholders.** A Stack may refer to another Stack's objects
before that Stack's manager is installed (the AI stack and the workspaces of the productivity
stack):

- **A stub class.** Its model declares the other Stack's class as a stub: a name and its owner,
  `"productivity.workspace": {"stub": {"owner": "productivity"}}`, no fields of its own. The owner's model replaces
  the stub when its manager installs, and only the owner may.
- **A placeholder object.** A report that refers to an object no one has reported yet makes a
  name-only placeholder of that class (ADR-040, as built). When the owner's manager reports the real
  object, it merges into the placeholder: same id, and the referring Stack's relations kept.
- **Kept while referred to.** A placeholder is not retired for going unreported while something still
  relates to it; it goes when the last relation to it does. (On the mothership a placeholder that
  nothing reports within its class's expiry is retired; here the owner may not be installed for a
  long time, or ever.)

### D14. The foundation-manager: the foundation as a Stack, through a peer on the mothership

The foundation is to an Environment what any other Stack is: a **foundation-manager**, a Stack
manager module of the foundation stack on `env-control`, with its model, its verbs, its discovery
and its pages in the Environment Console. The overlap with the site is then no special case: it is
one more Stack.

**What it exposes, first:**

| Model (classes) | What it is | Verbs |
|---|---|---|
| `foundation.module` | each module installed in this Environment: its module, version, state, health, its VM's name; Stack modules refer to it | read; status and performance (below) |
| `foundation.user` | each user who is a member of one of this Environment's groups (`<environment>-admins`, `<environment>-users`, …) | read; add (in the owning organization), modify, remove, put in or take out of one of this Environment's groups |
| `foundation.role` | the Environment's roles (its administrators' group among them) | read |

Other Stacks refer to these (a `home.person` relates to a `foundation.user`, a `home.library` to the
`foundation.module` of its Jellyfin), so a Stack needs no copy of the foundation's facts.

**It talks only to its peer on the mothership.** Every verb of the foundation-manager is a call to
a REST API on the mothership, the **foundation peer**, which:

- authenticates the caller as one Environment by **mutual TLS**: ca-manager (ADR-043) issues
  `env-control-<environment>` a short-lived client certificate from the site CA, naming its
  Environment, at install, and the nightly run renews it. The peer accepts only site-CA client
  certificates and takes the Environment from the certificate, never from the request. No bearer
  secret exists to leak; an Environment that is deleted, or whose certificate is not renewed, is out;
- **belongs, for users, to the Environment's own groups**: a user is the Environment's when they are
  a member of one of its groups. Its administrators may create users in the organization that owns the
  Environment, change them, and add them to or take them out of the Environment's groups; a user who
  is in another Environment's groups as well is shown there by name only, and never changed from
  here. Two Environments of one organization stay apart;
- decides by that Environment alone: its own modules, the users and roles that belong to it, and no
  other's, whatever the request says;
- applies a change the foundation's way, through the foundation's own managers (identity-manager for
  a user), with their validation, and records it in the site's Activity and CMDB.

So a compromised `env-control`, or a compromised foundation-manager on it, can do no more than that
Environment's administrators may: the boundary is the peer, on the mothership, out of the
Environment's reach. No Stack manager, the foundation-manager included, holds a credential for the
mothership itself.

**Status and performance of the modules.** The Environment Console shows its modules' state and
performance as the site console does for the site. The peer serves them from the same code the site
console reads them with (its health and performance reads), scoped to the Environment's modules,
so the two cannot drift apart; the Environment Console draws them with the site console's
components. A gateway into the site console with limited credentials was the other way considered,
and is not taken: it would put the site console's whole API behind a filter that must never miss a
route.

The peer's API is versioned in its path (`/api/v1/…`); a foundation-manager states the version it
needs, and the peer answers the versions it still serves.

## Consequences

- A Stack becomes something that is installed, not only a grouping: ADR-007f and ADR-009 are
  amended to say so.
- An Environment with a Stack manager costs one more VM. One without it costs nothing.
- A Stack manager must cope with modules it did not configure, and with configuration changed
  while it was not installed: it discovers, it does not assume.
- No new foundation manager: module-manager installs and updates Stack managers as modules. It
  must be able to install an application module onto a VM in an Environment's zone, not only onto
  the mothership.
- A module that wants a Stack manager adds a credential hook; one without it stays unmanaged.
- The foundation gains two things it does not have: credentials handed to a component outside the
  mothership, and the foundation peer, which takes requests from an Environment (D14).
- Two consoles share one code base, and two CMDBs share one cmdb-controller.
- A Stack manager author writes against three contracts: the module's admin interface, the model file
  format, and (for the foundation's facts) the foundation-manager's model. Each needs a version, as
  `switch/1` has (ADR-035 D4).
- The mothership gains a REST API, the foundation peer, whose authorization per Environment is a
  security boundary of its own and is tested as one.
- A paid Stack manager is a module in a `TAPPaaSBiz` repository; the forge serves it with the
  site's token.

## Alternatives considered

| Alternative | Why not |
|---|---|
| Keep every manager on the mothership and scope it per Environment in code | No isolation: one process and one set of credentials for every Environment. The Environment's administrator would need access to the mothership |
| One control-plane VM per Stack per Environment | Isolates Stacks from each other inside one Environment, which nobody asked for, and multiplies VMs |
| Stack managers inside each module's own VM | A Stack's managers span several modules (vLLM and LiteLLM together), and the Environment Console would have no one place to read from |
| Ship paid managers as source under a licence only | Does not protect the IP the paid feed is meant to sell |

## Phases

No code before the 2.6 boundary (2026-12-07).

| Phase | What |
|---|---|
| P1 | The control-plane VM as a foundation module, installed and removed through `environment-manager`, updated by the nightly run; application modules installed onto it |
| P2 | The credential handover at module install |
| P3 | The home stack manager as the first Stack manager module on `env-control`; then Erik's AI stack managers |
| P4 | The Environment Console |
| P5 | Paid Stack manager modules: source in `TAPPaaSClosed`, a binary built by Woodpecker into Artifact Keeper, released in `TAPPaaSBiz/<solution>` (D8) |
| P6 | The Environment CMDB on `env-control` (D13): models from the managers, discovery and drift in its sweep, the CMDB pages of the Environment Console |
| P7 | The foundation-manager and its peer on the mothership (D14): modules, users, roles; user changes; status and performance |

### As built: P1 (branch `feat/adr054-p1-env-control`, not yet live)

- **`scope: environment`** for a foundation module: module-manager's scope derivation (bash, TypeScript,
  the update sweep's Python, the sizing lib) and both lints; only a foundation module may declare it,
  official-only and `--force` to delete stay; `schemas/module-fields.json` and `fields.json` carry it.
- **`env-control`** (`src/foundation/env-control/`, VMID block 160): a NixOS VM with
  `/var/lib/tappaas/stack/` and `~tappaas/config/`, and the service **`env-control:stackHost`**,
  which gives a Stack manager `/var/lib/tappaas/stack/<module>/` and `~tappaas/config/<stack>/` and
  refuses a manager from another Environment. Its delete keeps `config/<stack>/`.
- **module-manager install**: a dependency on a per-Environment foundation module installs that
  module's instance in the consumer's Environment first; an application module whose `node` names it
  runs on that instance (`node` and `vmname` become `env-control-<env>`). mgmt is refused.
- **environment-manager delete**: `env-control` does not hold a delete back, and is deleted first.
- Not yet: installing a Stack manager by default at `environment-manager add` (no subscriptions exist,
  D2); the Environment CMDB (D12); the console (P4). Sizing is a first guess (Q6).

### As built: P2, the credential handover (same branch, not yet live)

- **Fields.** A Stack manager declares `stackManager: {component, role, manages}`; a module it may
  manage declares `stackCredential: {kind: api-key | ssh-user, port, contract}` and ships
  `stack-credential.sh issue|revoke <instance> <manager>`, which prints the credential as JSON
  (`misc/00-Template/README-stack-credential.md`). Both lints check the shapes.
- **Handover** (`lib/stack-credentials.sh`): module-manager install, as its last step, issues a
  credential from every managed module in the manager's Environment, or from a new module to every
  manager already there; it goes straight over ssh to
  `/var/lib/tappaas/stack/<component>/credentials/<instance>.json` (0700, umask 077) and is never
  written on the mothership. A failed handover warns; the install stands.
- **Revoke.** module-manager delete, before anything is taken down, revokes at each module and removes
  the file on `env-control`.
- **Rebuild.** `env-control`'s install hands every manager on it its credentials again;
  `stack-credentials.sh reissue <env-control instance>` does the same by hand.
- **A user per manager.** `env-control:stackHost` makes a system user for each manager (named like its
  module, in the group `stack-<stack>`) and removes it with the manager. Its `credentials/` is that
  user's, mode 0700, and credentials are written as it; `~tappaas/config/<stack>/` is shared by the
  Stack's managers through the group (mode 2770); `~tappaas` and `~tappaas/config` can be passed
  through, not listed. No manager runs as `tappaas`, which has sudo; `env-control`'s test checks it.
- Not yet: the firewall rule from `env-control` to a module in another zone (a manager and its
  modules share the Environment's zone unless a module names its own, such as `dmz`); it comes when a
  Stack manager first manages such a module.

### As built: P4, the Environment Console, first slice (on main; live-tested up to the route)

- **Same code base.** `console environment` (ui `envmain.ts`, `envserver.ts`, `stack.ts`) is the site
  console's backend with less in it: the same gate and access decision (with the console's group as a
  setting), the same jobs and preview/apply contract, and the same jobs API, now one module
  (`jobroutes.ts`) both consoles serve. Its reads are only its own VM's: `GET /environment` (the Stack
  managers found and what could not be read), `/manifests`, `/activity`, `/jobs`, `/me`. Nothing of the
  site is served.
- **The registry is the stack directory** (D7): `descriptor.json` per component, its `bin` inside its
  own directory. The manifests come from the components' own `--help --json`, re-read when the
  directory changes. A verb runs as `sudo -n -u <component> -- <bin> …`: the console runs as
  `env-console`, which sudo lets run only `/var/lib/tappaas/stack/*/bin/*`, and only as a member of
  `stack-managers` (stackHost adds each manager's user to it).
- **Deployment.** `env-control`'s update copies the mothership's console build to the VM (`nix copy`),
  links it as `/var/lib/tappaas/env-console/current`, writes its settings and restarts the unit
  `env-control.nix` declares. The console holds no Authentik credentials: the mothership reads the gate's
  key for the route (`console gate-key <host>`) and passes it straight to the console's own file.
- **The route** is `env-control`'s `network:proxy` with the new field `proxyName: console`:
  `console.<environment domain>`, and `console-<environment>.<domain>` for a per-Environment foundation
  module in the default Environment. It is open to `internet`; its gate (`identity:accessControl`) binds
  `{environment}-admins`, a `gateGroups` name the module's environment fills in.
- **Decided (operator, 2026-11-24):** the Environment administrators' group is named `<environment>-admins`
  (`ectest-admins`). Module admin groups are `<module>-admins` without the environment, so one
  `env-control-admins` would have let every Environment's administrators into every console.
- **Its pages** (v0.21): the site console's web app, which asks `GET /me` which console it is in and
  then shows two pages: **Stack managers** (each manager with its Stack, version and repository, and
  every verb it declares as the shared operate flow: a read runs at once, a change previews and
  applies on one button, a removal needs the name typed; what could not be read listed under it) and
  **Activity** (the jobs run here). `env-fixture-server.sh` serves them on a laptop from fixture
  managers. The site console's pages are unchanged (visual loop: 0 of 102 routes differ).
- Not yet: MFA from the internet (an Authentik flow on the route); the route also open from
  the Environment's own zones (`proxyAllowedZones` names `internet` only); a live test.

### Live test of the Environment Console (2026-11-24, main)

An Environment `ectest` (domain shared with `tappaas`), a fixture Stack manager with a real
executable and descriptor, then everything removed.

| Step | Result |
|---|---|
| The site console runs the refactored build; its jobs API answers | passed |
| Installing the manager brings `env-control-ectest` and starts the Environment Console as `env-console`, with its settings | passed, after one fix (below) |
| The console finds the manager and its two verbs; nothing it cannot read | passed |
| `env-console` may run the manager's executable as `ectest-manager` only: refused as root, as `tappaas`, and a shell | passed |
| A request from the VM itself starts no job; the refusal names `ectest-admins` | passed (wording fixed) |
| The update sweep orders `env-control-ectest` before the manager | passed |
| Teardown: no config, VM, zone, CMDB object or host key left; `zones.json` as before | passed |
| The route `console.tappaas.hrossen.dk`, its gate and the gate key | **not tested**: the name has no public DNS record, so the proxy publishes no route and Authentik has no provider for it. It needs the record (or the DNS provider with an API, C1) |

Fixed on main: the console's closure was refused by `env-control` until it is signed with the site key
(ADR-033 D8); an application is pointed at its host before the host is installed, so a CMDB refresh in
between no longer leaves a second object (the leftover the P1 test retired by hand); a refused write
named the site's group.

Follow-ups: the cluster's port check warns about 9097 before the console is deployed; the CMDB knows an
application by its host, so a host change would still split an object.

### As built: P6, the Environment CMDB (on main since 5c9f5a98c, live-tested)

- **cmdb-controller's environment mode** (`CMDB_MODE=environment`): only the root `object` is built
  in; the models are the `cmdb-model.json` each descriptor names, taken in install order, each
  checked whole on top of the ones before. A model that claims a class of another Stack or of an
  earlier manager is left out and named in `/v1/health` (with `owners`, class → manager). Stubs are
  classes until their owner's model replaces them. A removed manager's classes stay for their
  history and its objects are retired; a manager that takes over a class starts clean. Placeholders
  are kept while referred to. It restarts when the stack folder or the tokens change. No socket;
  the site's config sweep and rescan answer 404.
- **Who writes.** A token per manager, which names the reporter (the report's `source` is ignored);
  a manager reports only its own classes and cannot retire. The console reads with a reader token.
- **On `env-control`**: `env-cmdb.service` as `env-cmdb`, its own PostgreSQL database by peer
  authentication, loopback `127.0.0.1:9098`; the build is the mothership's cmdb-controller, signed
  and copied by env-control's update, which also hands out tokens a manager installed earlier lacks.
  `stackHost` issues the token (`/var/lib/env-cmdb/tokens/<component>` and the manager's
  `credentials/cmdb-token`) and removes it with the manager; it names the folder after
  `stackManager.component`, as the delivery does.
- **The sweep** (`env-stack-sweep`, nightly 01:30 and after each delivery): each manager's
  `report --discover` and `drift --json`, as its own user, run by `env-console` through the sudo
  rule it already has; outcomes in `/var/lib/tappaas/env-console/sweep/`.
- **The viewer**: CMDB in the Environment Console's menu: the classes by Stack with owner and
  counts, the models left out, the last sweep; a class's objects (`/cmdb/<stack>/<class>`); an
  object in the site console's CI panel without the trace.
- **The template** reports with its token; its objects of `template.item` refer to `foundation.module`
  as a placeholder until the foundation-manager reports it.
- Tested offline: cmdb-controller 220 checks (with the template reporting to a real Environment
  CMDB), the console's unit suite and visual loop; `env-control`'s and stackHost's tests carry the
  live checks.

### As built: P7, the foundation-manager and its peer (on main since a4d7aa0c8, live-tested)

- **An Environment's groups** (decided 2026-11-26): a group belongs to an Environment by the
  `environment` field of its record (`schemas/group-fields.json`, identity-manager `--environment`,
  checked against `config/environments/` when written and by `validate`; a sync does not stop for a
  group whose Environment is gone). `environment-manager add` makes `<env>-admins` and `<env>-users`,
  owned by the Environment's organization; `reconcile --apply` makes them for an Environment that has
  none; `delete` removes them once no one is in them. A group of that name that is not the
  Environment's is left alone.
- **ca-manager**: `cert issue --days D` (the record keeps it; a renewal reissues for as long once a
  third is left) and `cert remove <name>` (forgets a certificate and its key; one on the firewall is
  refused). Every certificate it signs was already good for client authentication.
- **The foundation peer** (`ui/src/peer.ts`): a second, HTTPS listener of the site console on its mgmt
  address, port 9443, requiring a client certificate of the internal CA alone (not the site bundle,
  whose domain CAs it must not trust). The certificate's DNS name must be an `env-control` instance of
  the site's config, live and in that zone; the Environment is that record's. Routes `/api/v1/`:
  `versions`, `environment`, `modules` (the Modules page's summaries, `badges.ts`), `users`, `roles`;
  `POST users`, `POST users/<name>/groups`, `PATCH users/<name>`, `DELETE users/<name>`. A change is
  checked for the Environment, then run as a site job (`jobs.create … apply`) as `env:<environment>`,
  so identity-manager's own manifest, preview and Activity apply; a destructive one carries the typed
  name. Its certificate `foundation-peer` is issued by the mothership's pre-update.
- **The foundation-manager** (`src/foundation/foundation-manager/`): a Stack manager of the foundation
  stack, `scope: environment`, no `manages` (both lints allow exactly this one). Verbs `status`,
  `report`, `drift` (always empty), `module|user|role list`, `user add|groups|modify|remove` (a plan by
  default, exit 2; `--apply` asks the peer). It calls the peer with curl and env-control's
  certificate from `peer/`. Its model is `foundation.module`, `foundation.user`, `foundation.role` and
  `member-of`.
- **stackHost** lets the foundation Stack in for the foundation-manager only; on its install issues
  `env-control-<env>` (`--days 30 --if-absent`), delivers it into `peer/` (`root:foundation-manager`,
  key 0640) with the internal CA beside it, and on its delete removes the certificate.
- **env-control** declares an egress rule to `tappaas-cicd` on 9443. `mgmt` accepts pinholes from no
  zone, so rules-manager lets exactly this rule through (`is_foundation_peer_egress`: an official
  foundation module whose source is `env-control`, to `tappaas-cicd`, ports exactly `[9443]`);
  mgmt's `pinhole-allowed-from` is not changed (decided 2026-11-26, after the live test below).
- Tested offline: the peer's unit test (34) and a real mutual-TLS run in the console's test (the
  instance's certificate answered, none and another CA's refused in the handshake, a module's 403);
  the foundation-manager against the real peer over mutual TLS (15); identity-manager,
  environment-manager, ca-manager (95) and module-manager suites. Not yet: the live test (the egress
  rule against mgmt's pinhole policy is the first thing it will show); the Environment Console's
  module status and performance pages; the administrator's name carried to the site's Activity.

### Live test on hrossen: P7, second run (2026-11-26, main ca8563bef)

| Step | Result |
|---|---|
| `env-control-ectest`'s egress to `tappaas-cicd:9443` passes the zone policy (the exception), on ectest's interface | passed |
| stackHost issues `env-control-ectest` for 30 days and delivers it into `peer/`; its key is not readable by `tappaas`; stackHost's test checks it | passed |
| env-control reaches the peer | failed: the mothership's NixOS firewall did not open 9443; opened by hand for the run (operator), fixed in `tappaas-cicd.nix` |
| `status`, `role list`, `user list`, `module list`: ectest's own groups, users and modules only | passed |
| `user add` (a plan without `--apply`, exit 2), `user groups --join`, `user modify`, `user remove`: each a site job recorded as `env:ectest`, exit 0, in identity's record and Authentik | passed |
| The manager refuses a site group and a site user; the peer itself, called directly with the certificate, answers 403 and 404, and ignores an Environment in the request | passed |
| `report` reaches the Environment CMDB; the viewer shows `foundation.module`, `foundation.role`, `foundation.user`, owned by the foundation-manager; the sweep passes | passed |
| Deleting the manager removes its certificate from ca-manager, and keeps env-control's system build (the delete-module step 5c fix) | passed |
| Teardown: zones, the firewall's 80 rules (no env-control rule), alias tables, identity groups and users, certificates (`foundation-peer` kept) as before; no VM, config, DNS, CMDB object, host key, GC root or hand-made rule left | passed |

### Live test on hrossen: P7, first run (2026-11-26, main a4d7aa0c8), stopped

| Step | Result |
|---|---|
| The mothership's update issues `foundation-peer`; the console runs the peer on its mgmt address, 9443 | passed |
| A caller without a client certificate is refused in the handshake | passed |
| `environment-manager add ectest` makes `ectest-admins` and `ectest-users`, naming `ectest`, owned by its organization | passed |
| Installing the foundation-manager installs `env-control-ectest` | failed: its egress to `tappaas-cicd:9443` was refused by mgmt's empty `pinhole-allowed-from`; the install rolled back cleanly |
| `environment-manager delete ectest` removes its groups; teardown: zones, the firewall's 80 rules, identity groups and users as before; no VM, config, DNS, CMDB object or host key left | passed |

Fixed on the branch: the rules-manager exception above. The rest of P7 (the certificate's delivery,
the foundation-manager's reads and changes as site jobs, its report) waits for the next run.

### Live test on hrossen: P6 (2026-11-26, main 5c9f5a98c)

A throwaway Environment `ectest` with its own zone and the template Stack manager, then everything
removed again.

| Step | Result |
|---|---|
| Installing the template manager installs `env-control-ectest` with the Environment CMDB running as `env-cmdb`, on loopback only, its model loaded | passed |
| stackHost gives the manager its token, the CMDB's copy and its own the same; `tappaas` cannot read it | passed |
| A report with the manager's token: its class taken, the module it refers to a placeholder, the source the token's whatever the report says | passed |
| A class outside its model refused; retire 403; no token 401; the console's reader token reads | passed |
| The console's `/api/v1/cmdb`, a class's objects, an object's record and history, the sweep, the page route | passed |
| The sweep run by hand: `report --discover` and `drift --json` as the manager's user | passed |
| The sweep started at delivery | failed: it ran in the 3 s the CMDB restarts for the new model; fixed (it waits for the model) |
| Deleting the manager: token, folder and user gone; the CMDB restarts, retires its objects, keeps its class | passed |
| Teardown: Environment and zone deleted, `zones.json` equal to before, no VM, config, CMDB object, DNS, host key or GC root left | passed |

Defects found, fixed on the branch: the sweep's race with the CMDB's restart; `lib/stack-credentials.sh`
was not executable, so `env-control`'s install could not hand credentials out again; `env-control`'s
test skipped its console checks (the console's directory is not `tappaas`'s).

Follow-ups: deleting an application that runs on a host module drops that host's system build on the
mothership (delete-module step 5c); in an Environment CMDB nothing retires a placeholder once no live
object refers to it.

### Live test on hrossen (2026-11-24, main)

A throwaway Environment `ectest` with its own zone, a fixture Stack manager and a fixture module
with a credential hook, then everything removed again.

| Step | Result |
|---|---|
| Installing a Stack manager in `ectest` installs `env-control-ectest` first and places the manager on it | passed |
| The manager runs as its own user; `~tappaas/config/test` is the Stack group's | passed |
| Installing the managed module hands the manager its credential: the manager's user's, mode 600; another manager's user and plain `tappaas` cannot read it; no copy on the mothership | passed |
| `env-control`'s test, the stackHost test, `module-manager validate`; updates of both through the update unit's harness | passed |
| Deleting the manager revokes at the module, removes the file and the user, keeps `config/test` | passed |
| Deleting the Environment refuses while a Stack module is installed (naming only it, not `env-control`), then deletes `env-control-ectest` with it | passed |
| Teardown: zone deleted, `zones.json` equal to before, no VM, config, CMDB object or host key left | passed |

Defects the test found, fixed on main: the tmpfiles and stackHost named a group `tappaas` that does
not exist (it is `users`); `env-control` needs `network:rules` to ship its logs; copy-update-json moved
an application off its host module to a cluster node; the update sweep ordered a module before its
provider's `<provider>-<env>` instance.

Follow-ups, not blocking: `module-manager validate` warns that an application's `node` "has no
effect" when it names a host module; a rolled-back install leaves its module's CMDB object live
(retired by hand here); the cross-zone firewall rule for a managed module (above).

## Open questions

1. ~~**Names.**~~ Settled in v0.4: the module is `env-control`, instance `env-control-<env>`, a
   foundation module with `scope: environment` (D3); `environment-manager` drives it through
   module-manager (v0.2).
2. ~~**The component registry on the control-plane VM.**~~ Settled in v0.7: no registry file; the
   console discovers the managers from one directory on `env-control` (D7). Earlier (v0.3): Stack
   managers are application modules from the registered repositories; the module catalog is the
   announcement. Left: the directory's path and the descriptor's exact fields.
3. ~~**The callback.**~~ Settled in v0.22 (operator): there is no callback for Stack managers; the
   foundation-manager and its peer on the mothership are the one way up (D14). Left: Q11–Q13.
4. ~~**The credential handover.**~~ Settled in v0.8 (D5): the module issues a dedicated credential
   per Stack manager (API, or a dedicated SSH user with scoped sudo, never root); module-manager
   hands it over and revokes it. Left: the hook's name and the `<module>.json` field, and whether
   credentials rotate on a schedule.
5. ~~**State and backup.**~~ Settled in v0.9 (D12): config and desired state as JSON under
   `~tappaas/config/<stack>/`, actual state in an Environment CMDB whose model the managers bring.
   Left: how a Stack's classes are versioned when a manager updates them, and the CMDB's footprint
   on `env-control` (Q6).
6. **Sizing** (parked until there is test data). The control-plane VM's size per site size
   (ADR-044), including the Environment CMDB.
7. ~~**The Environment Console's route and gate.**~~ Settled in v0.10 (D7):
   `console.<env domain>`, from the Environment's zones and the internet with MFA; in the default
   Environment `console-<env>.<domain>` (v0.11).
8. ~~**Stack versions apart from the train.**~~ Settled in v0.12 (D9): a Stack may have its own
   cadence; install and update follow its repository's rhythm. Left: how a Stack manager released
   between foundation boundaries states the foundation it needs (the peer's version, Q11).
9. ~~**Erik's AI managers.**~~ Settled in v0.12 (D11): a small home stack manager comes first,
   designed separately; Erik's AI managers follow.
10. ~~**The switch for Stack management.**~~ Settled in v0.5: no switch; an installed Stack
    manager module is the switch (D2); `env-control` stays until the Environment is deleted (v0.6,
    D3). Left: how the default reads the subscription once D10 exists.
11. ~~**The peer's credential and API.**~~ Settled in v0.23 (D14): mutual TLS with a short-lived
    site-CA client certificate per `env-control`, renewed by the nightly run; the API versioned in
    its path.
12. ~~**Which users belong to an Environment.**~~ Settled in v0.23 (D14): the members of its own
    groups; its administrators create users in the owning organization and manage membership of the
    Environment's groups only.
13. ~~**Status and performance.**~~ Settled in v0.23 (D14): the peer serves them from the site
    console's read code, scoped to the Environment; no gateway.
14. ~~**Model file details.**~~ Settled in v0.23 (D13): `cmdb-model.json` in the manager's stack
    folder, named by the descriptor's `cmdbModel`, versioned with the manager; a stub is a class with
    `"stub": {"owner": "<stack>"}`.

## Documentation impact (ADR-013)

- Written (v0.24): `src/foundation/env-control/DESIGN.md` (the VM, users and folders, delivery,
  credentials, the Environment Console; the Environment CMDB and the foundation-manager as
  designed); `src/misc/00-Template/README-stack-manager.md` (how to write a Stack manager); the
  template `src/misc/00-Template-stack-manager/`, which builds and runs.

- ADR-007f and ADR-009: a Stack is installed and brings its management.
- ADR-022e: a foundation module may declare `scope: environment`.
- ADR-035: where an application controller runs.
- ADR-034: the Environment Console beside the site console.
- `GLOSSARY.md`: Stack, control-plane VM, stack manager, Environment Console.
- The ADR index in `docs/ADR/README.md`.
