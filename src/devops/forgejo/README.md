# Forgejo — self-hosted Git service and DevOps platform

Forgejo is a FOSS Git hosting platform (Gitea fork). It provides Git repositories,
a web interface, a REST API, SSH access, and push webhooks — all running on your
own infrastructure with no external dependencies.

## What you get

| Capability | Access from | How |
|---|---|---|
| Git repository hosting | the internet and the `home`, `work`, `mgmt` networks, behind the site's sign-in | `https://forgejo.<domain>` via Caddy |
| Web UI (browse, review, settings) | Same as above | Same URL as above |
| REST API | Same as above | `https://forgejo.<domain>/api/v1` |
| SSH git clone / push | `work` network, LAN | `git@forgejo.<domain>:org/repo.git` |
| Incoming webhooks | Other services on `srvWork` | HTTP POST to `http://forgejo.srvWork.internal:3000` |

## What is not included

- Email notifications (requires SMTP configuration after install — see INSTALL.md §Post-install)
- External SSH NAT (port forwarding from internet to port 22 — architectural decision required)
- CI/CD runner (Forgejo Actions — install separately as a companion module)

## Requirements

- Proxmox node: `tappaas1` with `tanka1` storage pool
- Zone: `srvWork` (VLAN 220)
- Dependencies: `cluster:vm`, `templates:nixos`, `backup:vm`, `network:proxy`, `network:rules`, `identity:identity`

## Services offered (`provides`)

**`forgejo:repo`** — a repository a module's content lives in (`websites/<vmname>`), a read-only deploy key for the module's VM and write access for the people it names. Used by lazysite for its pages. See [services/repo/README.md](services/repo/README.md).

**`forgejo:oauth`** — sign in to a module with Forgejo (and so with Authentik): an OAuth2 application for the module and its client on the module's VM. Used by Woodpecker. See [services/oauth/README.md](services/oauth/README.md).

What Forgejo serves directly, without a service contract:

| What | Port | Used for |
|---|---|---|
| `git:hosting` | TCP 3000 | Repository storage, web browse |
| `ui:web` | TCP 3000 | Browser-based interface |
| `api:rest` | TCP 3000 | Automation, CI/CD integration |
| `git:ssh` | TCP 22 | `git clone/push` over SSH |
| `webhook:push` | TCP 3000 | Outbound push event delivery |

## Known limitations

- SQLite backend by default — sufficient for single-team use. Switch to PostgreSQL for > 50 concurrent users (see INSTALL.md §Customisation).
- SSH git access from outside the `work` VLAN requires an NAT port-forwarding rule (alternative port). Not configured by default.
- Forgejo Actions (CI/CD runners) are not included in this module.

## For a Stack manager

Forgejo offers a Stack manager of its Environment a credential (`stackCredential`,
`stack-credential.sh`): a dedicated account `stack-<manager>` with one token, handed straight to the
manager's `credentials/` on `env-control` and kept nowhere else. The token can only read
(`read:admin`, `read:organization`, `read:repository`, `read:user`). The account is a site
administrator all the same: only an administrator can list every account and organisation and read
the branch protections, push mirrors and webhooks of every repository. Its password is random and
never kept. Removing the manager, or Forgejo, deletes the account and its token.

**Writing, where the site says so.** The field `stackWriteOrganisations` names, per manager, the
organisations it may change (`module-manager modify <forgejo> --set 'stackWriteOrganisations={"devops-manager":["tappaas"]}'`,
then `stack-credentials.sh reissue <env-control instance>`). For a manager named there the
credential gains a `write` part: an account `stack-<manager>-write`, **no administrator**, an owner
of exactly those organisations, with a token of `write:organization,write:repository,read:organization,read:repository,read:user`.
It can make and change those organisations' teams, their repositories and members, and nothing
else; it cannot make accounts, so a person signs in once before a manager can put them in a team.
Making it an owner takes an administrator's token: a throwaway administrator is made on the VM for
that and deleted again at once, with its token, also when something fails. Removing the manager
deletes the write account too; being an owner, it is deleted with `--purge`, and a delete that did not
happen fails the issue or the revoke instead of passing unseen. A manager no longer named loses its
write account at the next issue. Tested offline by `test-stack-credential.sh`.

**Repositories, where the site says so.** The field `stackWriteRepositories` names, per manager,
repositories it may administer without owning their organisation
(`module-manager modify <forgejo> --set 'stackWriteRepositories={"devops-manager":["tappaas/TAPPaaS"]}'`,
then `stack-credentials.sh reissue <env-control instance>`). The write account becomes an **admin
collaborator** on each, through the same throwaway administrator. Whenever the write account has
organisations or repositories, its token also carries `write:repository` (branch and tag
protections). The write part lists both, `organisations` and `repositories`. The account is made
again on every issue, so a repository no longer listed loses it at the next one; revoking deletes it.

**Every token, for the manager's inventory.** Forgejo's API lists only an account's own tokens.
So the credential also carries an `inventory` part: an ssh key for the VM's user `stack-inventory`,
whose line forces one command, `forgejo-token-inventory`, which prints every token's account, name,
scopes, when it was made and when it was last used, read-only from Forgejo's database. It never
prints a token's hash, salt or last eight characters (the columns are named one by one; the fast
tier checks it). The user may run that one command through sudo and nothing else. `revoke` removes
the manager's line. A VM without the user (an older forgejo) gives no inventory part, and says so.

**The credential file holds secrets.** On `env-control` it is
`/var/lib/tappaas/stack/<manager>/credentials/<instance>.json`, readable by the manager's user only.
The read token is its `value` (`"token …"`), the write token `write.value`, the inventory's private
key `inventory.key`: print the file with those left out, for example
`jq 'del(.value, .write.value, .inventory.key)'`, never `cat`.

## Dependencies

| Depends on | Purpose |
|---|---|
| `cluster:vm` | Creates and manages the NixOS VM |
| `backup:vm` | PBS backup of the VM (daily snapshot) |
| `network:proxy` | Caddy reverse proxy — HTTPS endpoint for the internet and `home`/`work`/`mgmt` (`proxyAllowedZones`) |
| `network:rules` | Firewall pinholes (dmz → srvWork TCP 3000) |
| `identity:identity` | Single sign-on with the site's Authentik (#282) — see below |

Optional (`integratesWith`): `logging:logs` — the journal to the site's Loki.

## Authentication & SSO

Accounts come from the site's Authentik. `identity:identity` registers Forgejo, and
`forgejo-configure-oidc` keeps one Forgejo login source, `authentik`, in step with that
client. A first SSO login creates the Forgejo account (named after the Authentik username);
local sign-up is off. Members of Authentik's `forgejo-admins` group are Forgejo site admins
(the groups claim carries `admin` for them, nothing for anyone else). Authentik's application
list opens Forgejo at its SSO entry point (`/user/oauth2/authentik`).

There is no standing local admin. When one is needed — Authentik down, the name unpublished,
no `forgejo-admins` member yet — the operator creates it over SSH from tappaas-cicd
([INSTALL.md → Local admin](INSTALL.md#local-admin)) and deletes it afterwards. While
`forgejo.<domain>` has no public DNS record there is no route and no SSO (#778): the source is
removed and only local accounts work.

## Forge-wide settings

Three module fields decide what a visitor who is not signed in may see and how people sign in.
Their defaults are Forgejo's own, so an update changes nothing until one is set:

| Field | Default | Set to change |
|---|---|---|
| `forgejoExploreRequireSignin` | `false` | `true`: only signed-in users may list the forge's accounts, organisations and repositories (the explore pages and the API's account search). Public repositories stay readable and clonable without signing in. |
| `forgejoDefaultUserVisibility` | `public` | `limited` (only signed-in users see a new account and its repositories) or `private` (only the account itself and admins). Existing accounts keep theirs. |
| `forgejoPasswordSignin` | `true` | `false`: people sign in with Authentik only. No password form, and basic auth on git and the API accepts tokens only. |

Access tokens and OAuth tokens keep working with every combination, so neither the services' accounts
(`tappaas-sites`, `push-<vmname>`, `stack-<manager>`) nor Woodpecker are affected. How to set them,
and what each one means for the people and services using the forge:
[INSTALL.md → Forge-wide settings](INSTALL.md#forge-wide-settings).

For installation steps see [INSTALL.md](./INSTALL.md).
