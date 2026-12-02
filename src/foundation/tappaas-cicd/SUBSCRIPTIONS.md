# Subscriptions

A subscribed site gets urgent security, data and service fixes within two days, and the other
fixes, pin moves and CVE decisions weekly, all 14 days before the public line. It reads them from the subscriber repository on the TAPPaaS
forge with a read-only token issued for that site alone. Everything it receives is verified as
any release is: by the release signatures, not by where it came from.

| | Public line (`stable`) | Subscriber lines (`production`, `staging`) |
|---|---|---|
| Repository | `https://codeberg.org/TAPPaaS/TAPPaaS` | `https://forgejo.tappaas.org/TAPPaaSBiz/TAPPaaS` |
| Branch | `stable` | `production`; or `staging` for a site that runs the next release, patched, two weeks ahead |
| Releases | `vX.Y`, `vX.Y.N` | the same, plus `vX.Y.N+sK` (K patches still under embargo) |
| Access | anyone | one account and token per site |

## On the site

The site's operator receives an account name and a token, and enters them once:

```bash
site-manager subscription set --user <account> --switch
```

The token is read from the terminal, stored in `~/secrets/subscription.json` (readable by the
`tappaas` account only) and handed to git by a credential helper registered for the exact
repository URLs the token reads (`credential.https://<host>/<org>/<name>` and its `.git`
spelling, an empty reset first so no wider helper answers, with `useHttpPath`), and no other
(ADR-002 D7): another repository on the same forge is answered by no helper. It is never written
to `site.json`, to a URL or to the repository's git config. `--switch` points the TAPPaaS
repository at the subscriber line; without it, `set` prints the command that does.

A repository on the same forge that the subscription token also reads is added by name; one that
is read with an account of its own gets its own token, answered for that repository only:

```bash
site-manager subscription repo add TAPPaaSBiz/devops-manager
site-manager subscription repo-token set TAPPaaSBiz/TAPPaaSBiz --user <account>
```

Sites that had the older registration for the whole host are rewritten by migration 0030 on the
update: the line and every repository the site reads on that host keep their credential.

```bash
site-manager subscription show       # account, since when, whether the forge accepts the token
site-manager subscription clear --switch   # forget the token, back to the public line
```

Moving from the public line to the subscriber line, and back after a subscription ends, is
allowed by the update's verification when no patch the site already runs is lost: a site on a
subscriber tag moves to the public line once a public tag holds every patch it had.

## Closed solutions: the second token

A closed solution's release is read from the forge with the same forge token, and its binary is
fetched from the TAPPaaS Artifact Keeper with a second, read-only token, issued for that site
alone. Both come on the same hand-over sheet. The operator enters the second one once:

```bash
site-manager subscription set-artifact-keeper --user <account>
```

The token is read from the terminal and stored in `~/secrets/artifact-keeper.json` (readable by the
`tappaas` account only), beside the forge token. `site-manager subscription show` reports both, and
`site-manager subscription clear-artifact-keeper` forgets it. A site with no closed solution has no
Artifact Keeper token.

## Issuing a subscription (maintainers)

Subscriptions are issued by **subscriptions**, the TAPPaaS organisation's own application
(repository `TAPPaaSAdm/subscriptions`, for members of `tappaas-adm`). It keeps the customers,
their sites and what they subscribe to. It issues, rotates and revokes each site's forge account and
token, and the Artifact Keeper token of a closed solution. It shows the values once, on a hand-over
sheet the issuer sends the site's operator over a channel of its own. Every change and every call
to the forge or Artifact Keeper is in its audit.

Nothing is issued by hand on the forge any more. A site account made by hand shows up in
subscriptions' reconcile until it is recorded there.

**When a subscription ends**, its access stays for 14 days of grace. After that, subscriptions
proposes the lapse and a member of `tappaas-adm` confirms it. The site then leaves the
subscribers team. The site keeps the subscriber release it runs and moves to the public line by
itself when a public release holds all its patches. A renewal opens the same token again.

## Not yet built

- A forge answer that tells a site "subscription ended" apart from a refused token: today a site
  with a disabled account sees its fetch refused and says so.
- The signed decision feed: decisions reach subscribers as patches on the subscriber line.
