# licence-manager

The site's key, its licence from TAPPaaS, and the tokens it reads the paid modules with.

| | |
|---|---|
| Owns | `~/secrets/licence/` (mode 700): `site-key.pem`, `licence.json`, `tokens.json`, `state.json` |
| Writes | `~/secrets/artifact-keeper.json` (the site's Artifact Keeper token, once it has one); git's per-repository credential helper; `config/platform-move.json` (a site moving off Codeberg main) |
| Calls | home, `https://licence.tappaas.org/api/licence/v1/`: register, sync, rotate-key, leave, and name-available (unsigned: is a name free?). Nothing else, and never from a site that did not register, except a name check the operator asks for |
| Runs | `curl` and `git`, on its PATH from its nix build |

## How it works

1. On the console's Licence page, **Ask for a licence…**: a site name (prefilled with this site's
   name; **Check** asks home whether it is free), a contact e-mail (prefilled with the site
   owner's, `site.json` `email`), and **Submit licence request**. That runs `subscribe --name <n>
   --email <addr> --apply`. On the command line, `licence-manager name-available <name>` and
   `licence-manager register --name <name> [--email <addr>]`. Either makes the site key (Ed25519;
   it never leaves the mothership) and sends home the name, the key's public part and the e-mail.
   A name another site holds is refused.
2. TAPPaaS attaches the request to your customer record.
3. `licence-manager sync` (the nightly update runs it before it fetches) brings the licence: a
   document signed by TAPPaaS listing the paid modules this site may install, each with the date
   it is paid until and whether it is active or in grace, and the repository they come from. With
   it come the tokens: each new token is stored, tested and acknowledged, and only then is the old
   one deleted at home.
4. `module-manager install` of a paid module asks `licence-manager check <module>` first.

Every call is signed with the site key, with a time and a number used once, so a copied call
cannot be replayed. `show --last-call` prints exactly what the last call sent: the site's name,
its TAPPaaS version and line, the paid modules installed and their versions, a fingerprint of
the cluster, and the names (never the values) of the tokens it holds.

## A site on Codeberg main moves to the forge

TAPPaaS main on Codeberg no longer changes. A site whose TAPPaaS repository follows
`codeberg.org/TAPPaaS/TAPPaaS` branch `main` moves itself to the TAPPaaS forge:

1. The nightly update (and, the night the code arrives, migration 0032) registers the site with
   home under its own site name (`site.json` `name`), as `register --name` does.
2. TAPPaaS approves it. Until then the site stays where it is.
3. Once the licence names the platform's repository on the forge (`tappaas/TAPPaaS`, branch
   `main`), the nightly `sync` makes this manager that repository's credential helper and runs
   `site-manager repository modify TAPPaaS --url <forge>/tappaas/TAPPaaS --branch main`. The
   update that follows pulls from the forge.

A site on staging or stable, a fork, or a site already on the forge is never touched, and the
`check` verb never moves anything. Pending, refused, a taken name or a failed switch leave the
site on Codeberg main and write `config/platform-move.json`, which the Health page shows as a
plain notice (`platform-move`); none of them fails an update. A taken name: `licence-manager
register --name <another>`, and the next night does the rest.

## Subscribe: the licence, and the repositories onto it

`subscribe --apply` (the Licence page's Submit licence request) registers the site under its own name if it is
not registered yet (`--name` when that name cannot be used or is taken; `--email` the contact,
by default the site owner's; a new address while the request is pending is sent again), syncs, and
moves the
repositories TAPPaaS controls onto what the licence gives, with the licence's credential:

| The site's repository | Moves to |
|---|---|
| TAPPaaS, from Codeberg or the forge (`tappaas/TAPPaaS`, `TAPPaaSBiz/TAPPaaS`) | the licence's platform line: with the platform subscription `TAPPaaSBiz/TAPPaaS` on the site's line (staging, canary, production); on unstable `tappaas/TAPPaaS` main |
| another repository of TAPPaaS on Codeberg (Community, …) | `tappaas/<name>` on the forge, same branch |
| any other: the operator's own, other forges, other organisations | stays |

Without `--apply` it changes nothing and does not call home: it lists what would move where, and what
stays, from the licence held (exit 2 when something would change). While TAPPaaS has not approved the
site nothing moves; the request is kept, and the nightly sync makes the move once the licence is in.
A repository that cannot move is named, and the nightly tries again. A site that never asked is
never moved this way.

## Two dates: the licence and its signed copy

The licence's date is the subscription's: each paid module is **paid until** a date, and is
**active**, or **in grace** once that date has passed and the subscription waits to be renewed.
TAPPaaS extends the date when the subscription is paid. This is the date `show` and the console's
Licence page lead with.

The signed copy of the licence on the site is renewed every night, like a token. Each copy is
needed again within 21 days of being signed, and the site works offline until then. A copy that
has not been renewed in time (no contact with TAPPaaS for 21 days) stops new installs of paid
modules; updates go on.

```
licence: 2 subscriptions, paid until 2027-03-31 or later
  ledger                 active, paid until 2027-03-31
  tool                   active, paid until 2027-06-30
signed copy renewed nightly, last on 2026-12-05; needed again by 2026-12-26, works offline until then
```

## The rules

| | |
|---|---|
| Install | A paid module installs only when the licence lists it, active or in grace, and its signed copy was renewed in the last 21 days |
| Update | Refused only when the licence leaves the module out, or the key is revoked. A signed copy not renewed (home out of reach) does not stop updates |
| Lapse | An installed module the licence leaves out keeps running at its version, without updates, shown as unlicensed. Nothing is uninstalled |
| Home out of reach | The nightly update goes on; the signed copy held works until it is needed again, 21 days after it was signed |
| Revoked key | Home answers with a signed notice; the site stops calling and fetches nothing more. `leave --confirm`, then register again |

A paid module is one whose JSON says `"licence": "tappaas"`, or one from a repository of paid
modules under `TAPPaaSBiz/`.

## Trust

The release carries home's public keys (`src/home.ts`, a list so a new key can overlap the old
one) and the release signers of the paid modules' repository. A licence can only say what a
site may run: what a repository holds is still decided by its release signatures, and those
signers come with the platform, never in a licence.

Git is told to ask this manager for exactly the repositories in the licence
(`credential.<url>.helper` with `useHttpPath`, after an empty entry that resets any wider
helper), never for a whole host. From then on the entry is this manager's: `site-manager
subscription repo add` and `repo-token set` refuse such a repository. The platform's own line
(TAPPaaSBiz/TAPPaaS) keeps the subscription's credential.

A repository the licence stops naming loses its helper at the next sync. If sync registered
it, sync unregisters it too. If its operator added it, it stays in `site.json`: its nightly pull
then fails. Every sync warns, until it is removed, with `site-manager repository delete <name>`.

## Verbs

```
licence-manager register --name <name> [--email <addr>]
licence-manager subscribe [--name <name>] [--email <addr>] [--apply]
licence-manager name-available <name> [--json]
licence-manager sync [--nightly] [--no-repositories] [--no-switch]
licence-manager show [--json] [--last-call]
licence-manager check <module> [--for install|update] [--no-sync]
licence-manager rotate-key
licence-manager leave --confirm
licence-manager credential <get|store|erase>     (git's credential helper)
```

Exit codes: 0 ok, 1 refused or failed.

## The wire contract with home

| Call | Body | Since |
|---|---|---|
| `register` (signed by the new key) | `{name, publicKey, email?}`: the e-mail is optional, so a 2.6 site that sends none keeps working; an older home ignores it. The same key sent again with a new e-mail while pending updates it | e-mail from licence-manager 0.2.0 (TAPPaaS 2.7) |
| `name-available` (unsigned, rate-limited at home) | `{name}` → `{name, available}`; taken = a key not revoked holds it, or a retired site had it, the rule register refuses by. A home without it answers 404: the check says it cannot tell and Submit finds out | licence-manager 0.2.0 |

## Tests

`./test.sh`: the unit suite (the rules, the signatures, the helper), then the CLI against a
fake home on 127.0.0.1 with a temporary secrets directory and git config.
