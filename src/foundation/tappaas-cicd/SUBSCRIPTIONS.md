# Subscriptions

A subscribed site gets urgent security, data and service fixes within two days, and the other
fixes, pin moves and CVE decisions weekly, all 14 days before the public line. It reads them from the subscriber repository on the TAPPaaS
forge with a read-only token issued for that site alone. Everything it receives is verified as
any release is: by the release signatures, not by where it came from.

| | Public line (`stable`) | Subscriber lines (`production`, `staging`) |
|---|---|---|
| Repository | `https://codeberg.org/TAPPaaS/TAPPaaS` | `https://forgejo.tappaas.org/TAPPaaSBiz/production` |
| Branch | `stable` | `production`; or `staging` for a site that runs the next release, patched, two weeks ahead |
| Releases | `vX.Y`, `vX.Y.N` | the same, plus `vX.Y.N+sK` (K patches still under embargo) |
| Access | anyone | one account and token per site |

## On the site

The site's operator receives an account name and a token, and enters them once:

```bash
site-manager subscription set --user <account> --switch
```

The token is read from the terminal, stored in `~/secrets/subscription.json` (readable by the
`tappaas` account only) and handed to git by a credential helper that answers for the forge's host
and no other. It is never written to `site.json`, to a URL or to the repository's git config.
`--switch` points the TAPPaaS repository at the subscriber line; without it, `set` prints the
command that does.

```bash
site-manager subscription show       # account, since when, whether the forge accepts the token
site-manager subscription clear --switch   # forget the token, back to the public line
```

Moving from the public line to the subscriber line, and back after a subscription ends, is
allowed by the update's verification when no patch the site already runs is lost: a site on a
subscriber tag moves to the public line once a public tag holds every patch it had.

## Issuing a subscription (maintainers)

Subscriptions are issued by hand. Billing is outside TAPPaaS; keep the record of
`site → account → paid until` with it.

On the forge, as a site administrator, once:

- Organisation `TAPPaaSBiz` (private), repository `production`, team `subscribers` with **read**
  access to `production` and nothing else.

For each site:

```bash
# on the forge's VM
forgejo admin user create --username site-<code> --email <operator's address> \
    --random-password --must-change-password=false
forgejo admin user generate-access-token --username site-<code> \
    --token-name tappaas-site --scopes read:repository --raw
```

Then add `site-<code>` to the `subscribers` team (web UI: TAPPaaSBiz → Teams → subscribers →
Add member). Send the operator the account name and the token by a channel of its own; the
password is never used and need not be sent.

**When a subscription ends**, the account keeps its access for 14 days. Then disable it: web UI
Site administration → User accounts → `site-<code>` → *Disable sign-in*, or remove it from the
`subscribers` team. The site keeps the subscriber release it runs and moves to the public line by
itself when a public release holds all its patches. Renewing is enabling the account again.

**Who reads what.** The forge's access log shows, per account, when it last fetched and what.
A site that has not fetched for days is behind.

## Not yet built

- A licence service that disables an account 14 days after its subscription ended.
- A forge answer that tells a site "subscription ended" apart from a refused token: today a site
  with a disabled account sees its fetch refused and says so.
- The signed decision feed: decisions reach subscribers as patches on the subscriber line.
