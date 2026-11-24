# identity:identity service

Wires a module into **single sign-on** — the OIDC client, its redirect URIs and
the groups allowed to use it. Changes are applied at the provider and reloaded;
sessions already issued keep working until they expire.

## Who may sign in

The application admits the team group `users`, plus `<module>-admins` when the
module declares an admin role. A module that sets `gateGroups` (the field
`identity:accessControl` declares) admits exactly those groups instead: any other
group bound to the application is removed, a service account's user binding
stays. An environment for one organisation sets it on its instances, for example
`gateGroups: ["tappaas-developers"]`.

## A module that is not published gets no SSO

The redirect URI is built from the module's public domain: `proxyDomain` if it
names one, otherwise `<vmname>.<environment domain>`. An environment need not
have a domain — `mgmt` is the standard internal-only case, its modules reached at
`<vmname>.<zone>.internal` and published nowhere — and then there is no URL a
browser could be redirected back to. The service says so and **skips**, leaving
the module on its own login; it does not fail the update of the module that
depends on it (#698). `identity:accessControl` skips on the same fact, and
`network:proxy` has done so since #438.

"Published" deliberately includes a domain the module does not spell out: the
proxy publishes an app at `<vmname>.<environment domain>` whether or not the
module sets `proxyDomain`, so treating a derived domain as "unpublished" would
leave a reachable app with forward-auth switched off.

To give an internal module SSO, publish it: set `proxyDomain` on the module, or
give its environment a `domains.primary`.

## One field carrying a whole subsystem

`identity` is a single object holding the module's entire SSO configuration —
client id, redirect URIs, group mappings, the lot. Changing any part of it is one
drift record on one field, so the converge cannot say *what* changed and an
operator cannot `--set` one piece without restating the whole object.

It is `in-place` because the reconcile rewrites the OIDC client at the provider
and reloads; sessions already issued keep working until they expire.
Recommendation 5 proposes breaking the object into declared sub-fields so drift
is legible.

<!-- BEGIN GENERATED FIELDS -- edit the manifest, not this block -->

## Fields

`identity:identity` owns **2** declared field(s). Each table below carries the field's full definition and, where the service applies it, what a change to it does (in place, a restart, a rebuild).

### `identity`

OIDC integration contract for a module that dependsOn identity:identity. Consumed by services/identity/install-service.sh. Omit for forward-auth modules (those use identity:accessControl).

| Attribute | Value |
|---|---|
| Type | `object` |
| Default |  |
| Required by | *(none)* |
| Used by | `identity:identity` |
| Change class | `in-place` |
| Apply mode | `reconcile` |

**Why this change class.** The whole SSO block — provider type, redirect URIs, the groups bound to the application. Re-applying it updates Authentik; sessions already issued keep working, so there is no downtime to authorize.

### `gateGroups`

The Authentik groups whose members may sign in to the module: through its gate (identity:accessControl) or its own single sign-on (identity:identity). Unset: the team group `users` is bound, and other bindings an operator made on the application are left as they are. Set: exactly these groups are bound (with identity:identity, plus <module>-admins when the module declares an admin role) — a binding to any other group is removed, a binding to a user (a service account) stays.

| Attribute | Value |
|---|---|
| Type | `array` |
| Default | `<unset: users, additive>` |
| Example | `admin` |
| Required by | *(none)* |
| Used by | `identity:accessControl`, `identity:identity` |
| Change class | `in-place` |
| Apply mode | `reconcile` |

**About the field.** A role reaches Authentik as a group of the same name (identity/USERS.md), so `admin` is everyone with the admin role. Use it for a module whose UI can change the machine it runs on (NOMAD's Command Center starts containers). With identity:accessControl, `{environment}` in a name is the module's environment: env-control gates each environment's console on `{environment}-admins`.

**Why this change class.** Defined by identity:accessControl. Here it sets which groups are bound to the module's own single sign-on application; install-service.sh re-applies the bindings live.

<!-- END GENERATED FIELDS -->
