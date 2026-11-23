# ADR-054 — Stack Control Planes in Environments

| | |
|---|---|
| **Status** | **Proposed** — direction agreed with the operator; open questions below |
| **Version** | 0.1 |
| **Date** | 2026-11-23 |
| **Author** | Lars Rossen |
| **Deciders** | @LarsRossen |
| **Closes / addresses** | Stack managers and the Environment Console. Amends ADR-007f and ADR-009 (a Stack is installed, and brings its own management), ADR-035 (where a component that serves an environment runs) and ADR-034 (a second console, per environment). Takes up the questions ADR-038 parked for the manager/controller redesign. Delivery builds on ADR-033 (signing) and ADR-048 (the private forge, tokens). |
| **Changelog** | v0.1 (2026-11-23): first draft, from the operator's direction. |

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

### D2. A Stack brings its management, and only where it is installed

A Stack declares its managers and controllers. There can be several per Stack. They are deployed
into an Environment when the Stack is installed there, and removed when it is removed. A site that
never installs the AI stack has no AI manager anywhere.

The foundation is the one Stack installed once per site. Its managers stay on the mothership as
today. Every other Stack is installed per Environment.

How a Stack declares its components, and what "installed in an Environment" means exactly, is open
question 2.

### D3. One control-plane VM per Environment, created with the Environment

Creating an Environment (`environment-manager add`) also creates its **control-plane VM**: a
foundation module instance in the Environment's service zone. Deleting the Environment removes it.
`mgmt` has none, because the mothership is its control plane.

The control-plane VM holds every manager and controller of every Stack installed in that
Environment, one or more per Stack. It holds nothing for any other Environment.

The foundation owns the VM like any other module: its declaration, sizing (ADR-044), firewall,
backup and updates. What runs on it belongs to the Stacks.

### D4. Isolation is between Environments

- A control-plane VM holds credentials only for its own Environment's modules, and can reach only
  its own zone and the narrow callback to the mothership (D5).
- Management of the AI stack in `foo` cannot see, reach or change the AI stack in `bar`.
- **What this does not protect against:** the site administrator. They own Proxmox, and can reach
  every VM. Isolation from the site administrator would need encryption or attestation, and is out
  of scope.

### D5. Down to the modules, up to the mothership

A stack manager has two connections.

- **Down: to its modules.** A stack manager talks to the modules it manages directly: their admin
  API, or the module's root where the API is not enough. The credential is handed over by the
  foundation when the module is installed in the Environment, and is scoped to that one module
  instance. It lives on the control-plane VM, never on the mothership.
- **Up: back to the mothership.** A narrow callback, authenticated as the Environment and limited
  to it:
  - read the Environment's module declarations and their state (installed, version, health);
  - be told when a module of the Environment is installed, updated or removed, so the managers
    reconcile;
  - ask the foundation for a change only the foundation may make. This is a request, which the
    foundation validates and applies by its own rules.

The firewall allows the control-plane VM to reach the mothership on the callback's port only. The
mothership reaches the control-plane VM over SSH for updates (D9), as it reaches every module.

The shape of the callback (reads, events, the requests allowed) is open question 3.

### D6. The Environment's administrator, through the console only

- Access to an Environment's stack managers belongs to the administrators of the organization that
  owns the Environment (`ownerOrg`), through an Authentik group of that organization.
- They work through the Environment Console (D7) and the managers' verbs. **There is no root shell
  on the control-plane VM** for them. That is also what makes compiled delivery (D8) worth
  something.
- The site administrator is not a member by default (see D4 for what that does and does not mean).

### D7. The Environment Console

Each control-plane VM serves an **Environment Console**. It works the way the site console does
(ADR-034): it reads the registry of the components on its VM, offers only the verbs their
`--help --json` declares, runs every change as a job with a preview, and keeps an Activity log. It
shows the Environment's modules and their state as read through the callback (D5), read-only. What
it can change is what the stack managers can change.

The site console stays the site administrator's. The Environment Console is the Environment
administrator's. Both are built from one code base.

Its route, its gate and its pages are open question 7.

### D8. Delivered compiled, built upstream

- Stack managers and controllers are built by the release train, not on the site. They are signed
  and fetched like every other release artefact (ADR-033).
- A paid component is delivered as a **single binary built from its TypeScript**, without its
  source. Rust is a possible later step, for everything.
- Paid components are fetched from the private forge with the site's token (ADR-048 D7).
- The foundation managers stay open source, and keep being built as today until a later change
  moves them to the same upstream build.

### D9. Updates come from the foundation's nightly run

The control-plane VM is updated by the foundation's nightly run, as part of that Environment's
update: its OS, and the Stack components on it, to the release the site runs. Stack components
move with the release train, at the boundary, as everything else does.

### D10. Licensing is designed separately

A subscription will be per Environment or per registered user of that Environment. It will be
designed together with the licence model, probably as a foundation licence manager handing out
virtual tokens. Not in this ADR.

### D11. What moves first

- **Erik's AI stack managers** are the first Stack components to move onto a control-plane VM.
- **ADR-035 application controllers that serve one Environment's modules** (the planned LiteLLM
  controller) move to the control-plane VM.
- **Components that plug into a foundation manager** stay on the mothership as ADR-035 says:
  `unifi-controller` serves `switch-manager` and `ap-manager`, which manage the site's network.
- ADR-038's parked questions (hosting) are taken up against this model.

## Consequences

- A Stack becomes something that is installed, not only a grouping: ADR-007f and ADR-009 are
  amended to say so.
- Every Environment costs one more VM, small sites included (open question 10).
- The foundation gains two things it does not have: credentials handed to a component outside the
  mothership, and a callback that takes requests from an Environment.
- Two consoles share one code base.
- A Stack manager author writes against two contracts: the module's admin interface, and the
  callback. Both need versions, as `switch/1` has (ADR-035 D4).
- The train builds and signs artefacts for Stack components, and the private forge serves the
  paid ones.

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
| P1 | The control-plane VM as a foundation module, created and removed with the Environment, updated by the nightly run |
| P2 | The callback (reads, events, requests) and the credential handover at module install |
| P3 | Erik's AI stack managers on the control-plane VM, built by the train |
| P4 | The Environment Console |
| P5 | Compiled delivery of paid components from the private forge |

## Open questions

1. **Names.** The control-plane VM's module name and instance name (`<module>-<env>`, ADR-007b),
   and what to call the component that the operator called "the environment manager": the
   foundation already has an `environment-manager`, which owns the Environment files.
2. **When is a Stack installed in an Environment?** An explicit `stack install <stack> <env>`, or
   implicitly with the first module of that Stack? Where does a Stack declare its components
   (`src/<stack>/stack.json`)?
3. **The callback.** Which reads, which events, which requests; how the Environment authenticates;
   its version.
4. **The credential handover.** The module's admin API token or an SSH user on the module; a
   module hook that issues it; rotation; what happens on reinstall.
5. **State and backup.** Where the stack managers keep their own state and declarations (ADR-038),
   and how the foundation backs up the control-plane VM.
6. **Sizing.** The control-plane VM's size per site size (ADR-044).
7. **The Environment Console's route and gate.** `console.<env domain>` through Caddy and
   Authentik, and from which zones.
8. **Stack versions apart from the train.** Later, if a Stack needs its own cadence; it would need
   a versioned foundation contract.
9. **Erik's AI managers.** Where they are today and what they manage, as input to P3.
10. **Environments with no Stack but foundation.** D3 creates the VM with the Environment. Should a
    small site pay for it before any Stack is installed?

## Documentation impact (ADR-013)

- ADR-007f and ADR-009: a Stack is installed and brings its management.
- ADR-035: where an application controller runs.
- ADR-034: the Environment Console beside the site console.
- `GLOSSARY.md`: Stack, control-plane VM, stack manager, Environment Console.
- The ADR index in `docs/ADR/README.md`.
