"""TAPPaaS authentik-controller CLI — automate Authentik integration (issue #45).

Drives a running Authentik over its REST API. Used by:

  * ``identity/install.sh`` at install time (sets the embedded outpost's
    authentik_host, registers the identity self-app).
  * ``identity/services/accessControl/install-service.sh`` for every consumer
    that ``dependsOn: [identity:accessControl]`` — creates the per-app Proxy
    Provider + Application and attaches it to the embedded outpost.

Credentials are read from ``~/.authentik-credentials.txt`` (mode 600),
populated at identity install time. The file format mirrors
``~/.opnsense-credentials.txt``:

    url=http://identity.mgmt.internal:9000
    token=<AUTHENTIK_BOOTSTRAP_TOKEN>

Subcommands:
  test                                     — confirm token + reachability
  proxy-app-ensure <slug> --name … --external-host …
                                            — idempotent Proxy app for forward-auth
                                            (--mfa: the gate asks for a second factor)
  app-mfa-check <slug>                      — does the gate ask for a second factor? (exit 1: no)
  app-delete <slug> [--only-proxy]          — remove an app + its provider
  outpost-attach <slug>                     — attach the app's provider to the embedded outpost
  outpost-set-authentik-host <url>          — set the public URL the outpost redirects to
  recovery-flow-ensure                      — create/reconcile the password-recovery flow
  public-signin-ensure --group G --source codeberg=F …
                                            — sign-up with Codeberg/GitHub into one group
  brand-ensure --site-name N [--logo F]     — the login page shows the site (#479)
                                              and point the default brand at it
  user-set-password <user> [--password …]   — set a password directly
  user-recovery-link <user> [--valid-for 3d] [--json]
                                            — one-time password-reset link (needs the flow above)
  app-password-issue <user> --label L       — a person's app password (mail, CalDAV, WebDAV), shown once
  app-password-list [<user>]                — app passwords with their age
  app-password-revoke <identifier>          — revoke one
  app-password-prune [--max-age 180d] [--dry-run]
                                            — revoke people's app passwords older than the max age

People PRIMITIVES (S2b-2 — JSON to stdout, for the TypeScript identity-manager):
  list-users | list-groups | list-roles    — JSON arrays
  discover                                 — JSON: flows, providers, applications, outposts
  get-user --name                           — one user object (or null)
  ensure-user --name --email --display [--inactive]
  disable-user --name | delete-user --name
  ensure-group --name --display | ensure-role --name --display
  delete-group --name | delete-role --name
  add-member --user --group | remove-member --user --group
  assign-role --user --role | unassign-role --user --role
See ``people_primitives.py`` for the Authentik role-mapping decision.
"""

from __future__ import annotations

import argparse
import functools
import json
import os
import sys
from datetime import timezone
from pathlib import Path

import secrets

import httpx

from . import app_passwords as ap
from . import people_primitives as pp
from . import public_signin as ps
from . import simulate
from .authentik_manager import (
    AuthentikConfig,
    AuthentikManager,
    OidcApp,
    GATE_SESSION_VALIDITY,
    ProxyApp,
    gate_session_duration,
    RECOVERY_FLOW_SLUG,
    RECOVERY_FLOW_TITLE,
)


DEFAULT_CRED_FILE = Path.home() / ".authentik-credentials.txt"


def _read_creds(path: Path) -> tuple[str, str]:
    """Return (url, token) from a key=value credentials file."""
    if not path.is_file():
        raise SystemExit(
            f"credentials file not found: {path} (created by identity/install.sh; "
            "format: url=...\\ntoken=...)"
        )
    url = token = ""
    for line in path.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        if k.strip() == "url":
            url = v.strip()
        elif k.strip() == "token":
            token = v.strip()
    if not url or not token:
        raise SystemExit(f"{path} must define both url= and token=")
    return url, token


def _make_manager(args: argparse.Namespace) -> AuthentikManager:
    if args.url and args.token:
        url, token = args.url, args.token
    else:
        url, token = _read_creds(Path(args.credential_file))
    return AuthentikManager(AuthentikConfig(
        base_url=url, token=token, verify_tls=not args.no_tls_verify,
    ))


def cmd_test(mgr: AuthentikManager, _args: argparse.Namespace) -> int:
    print(f"==> {mgr.config.base_url}")
    if mgr.test_connection():
        print("    ✓ token accepted, API reachable")
        return 0
    print("    ✗ unable to authenticate (wrong token or Authentik unreachable)", file=sys.stderr)
    return 1


def _icon_arg(value: str):
    """--icon: a file, "auto" (generated), or empty (leave the icon alone)."""
    if not value:
        return None
    if value == "auto":
        return "auto"
    from .authentik_manager import read_logo
    return read_logo(value)


def _session_validity_arg(value: str) -> str:
    """--session-validity: refused here, before anything is changed."""
    try:
        return gate_session_duration(value)
    except ValueError as e:
        raise argparse.ArgumentTypeError(str(e)) from None


def cmd_proxy_app_ensure(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    res = mgr.proxy_app_ensure(ProxyApp(
        name=args.name or args.slug,
        slug=args.slug,
        external_host=args.external_host,
        description=args.description,
        launch_url=args.launch_url,
        icon=_icon_arg(args.icon),
        group=args.group,
        mfa=args.mfa,
        session_validity=args.session_validity,
    ))
    print(f"==> proxy app '{res.slug}': provider_pk={res.provider_pk} application_pk={res.application_pk}"
          + (" (second factor)" if args.mfa else ""))
    if args.attach_outpost:
        mgr.outpost_attach_provider(res.provider_pk)
        print("    ✓ attached to embedded outpost")
    return 0


def cmd_app_mfa_check(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    problems = mgr.app_mfa_problems(args.slug)
    if not problems:
        print(f"'{args.slug}' asks for a second factor (authenticator app or security key)")
        return 0
    for p in problems:
        print(f"'{args.slug}': {p}")
    return 1


def cmd_app_delete(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    # --only-proxy: a forward-auth gate moving to <module>-gate removes the old
    # <module> app only if it is the old proxy app, never the OIDC app (#806).
    if args.only_proxy and not mgr.app_is_proxy(args.slug):
        print(f"==> '{args.slug}' is not a proxy app — kept")
        return 0
    # Detach from the outpost first so we leave the outpost provider list clean.
    # Looked up client-side: Authentik ignores ?slug=, and filtering on it
    # detached EVERY app's provider from the outpost (#806).
    provider_pk = mgr.app_provider_pk(args.slug)
    if provider_pk:
        mgr.outpost_detach_provider(provider_pk)
    mgr.app_delete(args.slug)
    print(f"==> deleted app/provider '{args.slug}' (idempotent)")
    return 0


def cmd_outpost_attach(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    # Looked up client-side, as app-delete does (#806): Authentik ignores
    # ?slug= and answers from a per-user cache, so the first row of a
    # ?slug=<x> list can be any application.
    app = mgr._find_by_field(mgr._applications(), "slug", args.slug)  # noqa: SLF001
    if not app:
        print(f"no application with slug {args.slug!r}", file=sys.stderr)
        return 1
    provider_pk = app.get("provider")
    if not provider_pk:
        print(f"application {args.slug!r} has no provider", file=sys.stderr)
        return 1
    mgr.outpost_attach_provider(provider_pk)
    print(f"==> attached provider_pk={provider_pk} to embedded outpost")
    return 0


def cmd_outpost_set_authentik_host(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    mgr.outpost_set_authentik_host(args.host)
    print(f"==> embedded outpost authentik_host = {args.host}")
    return 0


def _parse_attrs(pairs: list[str]) -> dict:
    """Turn ['k=v', 'a.b=c'] into a nested dict (dotted keys → nesting)."""
    out: dict = {}
    for pair in pairs or []:
        if "=" not in pair:
            raise SystemExit(f"--attr expects key=value, got {pair!r}")
        key, value = pair.split("=", 1)
        node = out
        parts = key.split(".")
        for p in parts[:-1]:
            node = node.setdefault(p, {})
        node[parts[-1]] = value
    return out


def cmd_group_ensure(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    g = mgr.group_ensure(
        args.name,
        parent_name=args.parent or None,
        is_superuser=args.superuser,
        attributes=_parse_attrs(args.attr) or None,
    )
    print(f"==> group '{g['name']}' pk={g['pk']} superuser={g.get('is_superuser')} parent={g.get('parent') or ','.join(map(str, g.get('parents') or [])) or '-'}")
    return 0


def cmd_scope_mapping_ensure(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    m = mgr.scope_mapping_ensure(args.name, args.scope_name, args.expression, args.description)
    print(f"==> scope mapping '{m['name']}' pk={m['pk']} scope={m['scope_name']}")
    return 0


def cmd_user_ensure(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    u = mgr.user_ensure(
        args.username,
        email=args.email,
        name=args.name or None,
        group_names=args.group or [],
        attributes=_parse_attrs(args.attr) or None,
    )
    print(f"==> user '{u['username']}' pk={u['pk']} groups={len(u.get('groups', []))} email={u.get('email')}")
    return 0


def cmd_user_add_to_groups(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    u = mgr.user_add_to_groups(args.username, args.group)
    print(f"==> user '{u['username']}' now in {len(u.get('groups', []))} group(s)")
    return 0


def cmd_user_remove_from_groups(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    u = mgr.user_remove_from_groups(args.username, args.group)
    print(f"==> user '{u['username']}' now in {len(u.get('groups', []))} group(s)")
    return 0


def cmd_user_delete(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    if mgr.user_delete(args.username):
        print(f"==> deleted user '{args.username}'")
    else:
        print(f"==> user '{args.username}' not found (already gone)")
    return 0


def cmd_user_set_password(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    if getattr(args, "password_stdin", False):
        # The first line of stdin, once: the console hands a password this way,
        # so it is never in a command line or a job log.
        password = sys.stdin.readline().rstrip("\r\n")
        if not password:
            print("user-set-password --password-stdin: no password on stdin", file=sys.stderr)
            return 2
    else:
        password = args.password or secrets.token_urlsafe(16)
    mgr.user_set_password(args.username, password)
    print(f"==> password set for '{args.username}'")
    if not args.password and not getattr(args, "password_stdin", False):
        print(f"    generated password: {password}")
    return 0


def cmd_user_recovery_link(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    try:
        res = mgr.user_recovery_link(args.username, args.valid_for)
    except ValueError as e:
        print(f"user-recovery-link: {e}", file=sys.stderr)
        return 1
    if res:
        expires = res["expires"].astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        if args.json:
            print(json.dumps({"link": res["link"], "expires": expires}))
        else:
            print(res["link"])
            print(f"valid until {expires}; one-time", file=sys.stderr)
        return 0
    print("no recovery flow configured on the brand — run "
          "'authentik-controller recovery-flow-ensure' (identity/update.sh does this "
          "for you), or use 'user-set-password' as a fallback", file=sys.stderr)
    return 2


def cmd_recovery_flow_ensure(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    """Create/reconcile the TAPPaaS password-recovery flow (idempotent)."""
    res = mgr.recovery_flow_ensure(
        slug=args.slug,
        title=args.title,
        authentication=args.authentication,
        attach_to_brand=not args.no_brand,
    )
    verb = "created" if res["created"] else "reconciled"
    print(f"==> recovery flow '{res['slug']}' {verb} "
          f"({res['bindings_created']} new stage binding(s))")
    if res["attached_to_brand"]:
        state = "→ set" if res["brand_changed"] else "already set"
        print(f"    ✓ brand '{res['brand_domain']}' flow_recovery {state} to '{res['slug']}'")
        print("    'user-recovery-link <username>' now returns a one-time reset link")
    else:
        print("    brand left untouched (--no-brand); 'user-recovery-link' still exits 2")
    return 0


def cmd_public_signin_ensure(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    """Create/reconcile the public sign-up (sources, enrolment flow, group)."""
    sources: dict[str, str] = {}
    for item in args.source or []:
        slug, sep, path = item.partition("=")
        if not sep:
            print(f"--source {item!r}: expected <provider>=<credentials file>", file=sys.stderr)
            return 2
        sources[slug.strip()] = os.path.expanduser(path.strip())
    try:
        res = ps.public_signin_ensure(mgr, group=args.group, sources=sources, flow_slug=args.flow_slug)
    except ValueError as e:
        print(str(e), file=sys.stderr)
        return 2
    print(f"==> public sign-up into group '{res['group']}', flow '{res['flow']}' "
          f"({res['bindings_created']} new stage binding(s))")
    for slug in res["sources_created"]:
        print(f"    ✓ source '{slug}' created")
    for slug in res["sources_reconciled"]:
        print(f"    ✓ source '{slug}' reconciled")
    for slug in res["sources_skipped"]:
        print(f"    - source '{slug}' skipped: no credentials file", file=sys.stderr)
    for st in res["login_stages_changed"]:
        print(f"    ✓ login page '{st}' shows the sources")
    return 0


def cmd_brand_ensure(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    """The login page shows the site: logo, page title, flow heading (#479)."""
    from .authentik_manager import read_logo
    logo = read_logo(args.logo) if args.logo else None
    logo_dark = read_logo(args.logo_dark) if args.logo_dark else None
    if logo_dark and not logo:
        raise SystemExit("--logo-dark needs --logo (the light-theme logo)")
    changed = mgr.brand_ensure(args.site_name, flow_title=args.flow_title, logo=logo, logo_dark=logo_dark)
    if changed:
        for c in changed:
            print(f"==> {c}")
    else:
        print(f"==> brand already shows '{args.site_name}'")
    return 0


def cmd_app_bind_groups(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    created = mgr.app_bind_groups(args.slug, args.group, exact=args.exact)
    print(f"==> app '{args.slug}': {created} new group binding(s); {len(args.group)} requested")
    return 0


def cmd_service_account_ensure(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    import json, os
    sa = mgr.service_account_ensure(args.name, args.app)
    out = os.path.expanduser(args.out or f"~/.tappaas-service-accounts/{args.name}.json")
    if simulate.simulating():
        print(f"[simulate] write {out}", file=sys.stderr)
        return 0
    os.makedirs(os.path.dirname(out), mode=0o700, exist_ok=True)
    fd = os.open(out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(sa, f, indent=2)
    print(f"==> service account '{sa['username']}' for '{args.app}' ({sa['external_host']})")
    print(f"    client_id {sa['client_id']}, token endpoint {sa['token_url']}")
    print(f"    credentials (username, password) in {out} (0600) — hand them to the caller, not to a log")
    return 0


def _max_age_days(args: argparse.Namespace) -> int:
    """--max-age, else the identity module's appPasswordMaxAge, else 180d."""
    raw = getattr(args, "max_age", "") or ap.configured_max_age()
    try:
        return ap.parse_max_age(raw)
    except ValueError as e:
        raise SystemExit(f"error: {e}")


def cmd_app_password_issue(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    res = mgr.app_password_issue(args.username, args.label, _max_age_days(args))
    if args.json:
        return _emit(res)
    print(f"==> app password '{res['identifier']}' for '{res['username']}' ({res['label']})")
    print(f"    revoked after {res['revokeAfter'][:10]}; issue a new one before then")
    print(f"    password (shown once): {res['password']}")
    return 0


def cmd_app_password_list(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    rows = mgr.app_password_list(args.username or None, _max_age_days(args))
    if args.json:
        return _emit(rows)
    if not rows:
        print("==> no app passwords")
        return 0
    for r in rows:
        age = f"{r['ageDays']}d old" if r["ageDays"] is not None else "age unknown until the next prune"
        if r["kept"]:
            fate = "kept (service account)" if r["userType"] not in ap.REAL_USER_TYPES else "kept (managed)"
        elif r["expiring"]:
            fate = "expires by itself"
        elif "daysLeft" in r:
            fate = f"revoked in {max(r['daysLeft'], 0)}d"
        else:
            fate = ""
        print(f"{r['username']:<20} {r['identifier']:<50} {r['label'] or '-':<20} {age}; {fate}".rstrip("; "))
    return 0


def cmd_app_password_revoke(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    mgr.app_password_revoke(args.identifier)
    print(f"==> revoked app password '{args.identifier}'")
    return 0


def cmd_app_password_prune(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    res = mgr.app_password_prune(_max_age_days(args), dry_run=args.dry_run)
    if args.json:
        return _emit(res)
    verb = "would revoke" if args.dry_run else "revoked"
    for r in res["revoked"]:
        print(f"==> {verb} app password '{r['identifier']}' of {r['username']} "
              f"({r['label'] or 'no label'}), {r['ageDays']} days old")
    for r in res["stamped"]:
        print(f"==> app password '{r['identifier']}' of {r['username']} has no issue date: "
              f"{'would count' if args.dry_run else 'counting'} its age from today")
    days = f"{res['maxAgeDays']} day{'s' if res['maxAgeDays'] != 1 else ''}"
    print(f"==> app passwords older than {days}: {len(res['revoked'])} {verb}, "
          f"{res['kept']} kept, {len(res['stamped'])} first seen")
    return 0


def cmd_oidc_email_verified_ensure(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    n = mgr.oidc_email_verified_ensure()
    print(f"==> OIDC providers: email_verified=true mapping in place ({n} changed)")
    return 0


def cmd_oidc_app_ensure(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    res = mgr.oidc_app_ensure(OidcApp(
        name=args.name or args.slug,
        slug=args.slug,
        redirect_uris=args.redirect_uri,
        scopes=args.scope or None,
        description=args.description,
        launch_url=args.launch_url,
        icon=_icon_arg(args.icon),
        group=args.group,
    ))
    print(f"==> oidc app '{res.slug}': provider_pk={res.provider_pk} application_pk={res.application_pk}")
    if args.show_secret:
        print(f"    client_id={res.client_id}")
        print(f"    client_secret={res.client_secret}")
    else:
        print(f"    client_id={res.client_id}  (client_secret hidden; use --show-secret)")
    return 0


# ── People PRIMITIVES (S2b-2) — machine-readable JSON to stdout ──────────
# Each does ONE thing and prints JSON the TypeScript identity-manager parses.
# No reconcile/managed-set/lifecycle policy lives here.

def _emit(obj) -> int:
    print(json.dumps(obj))
    return 0


def cmd_check_self_config(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    """Report drift of the identity self-config vs the expected public host (#474)."""
    findings = mgr.check_self_config(args.external_host)
    drift = [f for f in findings if not f["in_sync"]]
    for f in findings:
        mark = "ok" if f["in_sync"] else "DRIFT"
        print(f"  [{mark}] {f['field']}: expected={f['expected']!r} actual={f['actual']!r}")
    if drift:
        print(
            f"{len(drift)} identity self-config object(s) drifted from "
            f"{args.external_host} — run: module reconcile identity --apply",
            file=sys.stderr,
        )
        return 1
    print(f"identity self-config in sync with {args.external_host}")
    return 0


def cmd_list_users(mgr: AuthentikManager, _args: argparse.Namespace) -> int:
    return _emit(pp.list_users(mgr))


def cmd_list_groups(mgr: AuthentikManager, _args: argparse.Namespace) -> int:
    return _emit(pp.list_groups(mgr))


def cmd_list_roles(mgr: AuthentikManager, _args: argparse.Namespace) -> int:
    return _emit(pp.list_roles(mgr))


def cmd_discover(mgr: AuthentikManager, _args: argparse.Namespace) -> int:
    return _emit(pp.discover(mgr))


def cmd_get_user(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    return _emit(pp.get_user(mgr, args.name))


def cmd_ensure_user(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    return _emit(pp.ensure_user(
        mgr, name=args.name, email=args.email, display=args.display,
        inactive=args.inactive,
    ))


def cmd_disable_user(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    return _emit(pp.disable_user(mgr, args.name))


def cmd_delete_user(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    return _emit({"name": args.name, "deleted": pp.delete_user(mgr, args.name)})


def cmd_ensure_group(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    return _emit(pp.ensure_group(mgr, name=args.name, display=args.display))


def cmd_ensure_role(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    return _emit(pp.ensure_role(mgr, name=args.name, display=args.display))


def cmd_delete_group(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    return _emit({"name": args.name, "deleted": pp.delete_group(mgr, name=args.name)})


def cmd_delete_role(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    return _emit({"name": args.name, "deleted": pp.delete_role(mgr, name=args.name)})


def cmd_add_member(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    return _emit(pp.add_member(mgr, user=args.user, group=args.group))


def cmd_remove_member(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    return _emit(pp.remove_member(mgr, user=args.user, group=args.group))


def cmd_assign_role(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    return _emit(pp.assign_role(mgr, user=args.user, role=args.role))


def cmd_unassign_role(mgr: AuthentikManager, args: argparse.Namespace) -> int:
    return _emit(pp.unassign_role(mgr, user=args.user, role=args.role))


def main(argv: list[str] | None = None) -> int:
    # allow_abbrev=False: an option is taken only by its full name (#644).
    p = argparse.ArgumentParser(
        prog="authentik-controller",
        allow_abbrev=False,
        description="Drive Authentik over its REST API for TAPPaaS.",
    )
    p.add_argument("--credential-file", default=str(DEFAULT_CRED_FILE),
                   help=f"path to credentials file (default: {DEFAULT_CRED_FILE})")
    p.add_argument("--url", default=os.environ.get("AUTHENTIK_URL", ""),
                   help="override the URL from the credentials file")
    p.add_argument("--token", default=os.environ.get("AUTHENTIK_TOKEN", ""),
                   help="override the token from the credentials file")
    p.add_argument("--no-tls-verify", action="store_true",
                   help="skip TLS certificate verification")

    sub = p.add_subparsers(
        dest="command", required=True,
        parser_class=functools.partial(argparse.ArgumentParser, allow_abbrev=False),
    )

    sub.add_parser("test", help="verify the token + connectivity")\
       .set_defaults(handler=cmd_test)

    pa = sub.add_parser("proxy-app-ensure",
                        help="create/update a forward-auth Proxy Provider + Application")
    pa.add_argument("slug", help="immutable URL slug (also used to match existing)")
    pa.add_argument("--name", default="", help="human-readable name (default: slug)")
    pa.add_argument("--external-host", required=True,
                    help="public URL of the protected service (e.g. https://app.example.org)")
    pa.add_argument("--description", default="")
    pa.add_argument("--launch-url", default="",
                    help="where Authentik's app list opens it (default: --external-host; blank://blank hides it)")
    pa.add_argument("--icon", default="",
                    help="the start-page tile's icon: an svg/png file, or 'auto' for a generated one")
    pa.add_argument("--group", default=None,
                    help="the heading the tile is listed under on the start page (the environment); default: unchanged")
    pa.add_argument("--attach-outpost", action="store_true",
                    help="also attach the new provider to the embedded outpost")
    pa.add_argument("--session-validity", default=GATE_SESSION_VALIDITY, metavar="DURATION",
                    type=_session_validity_arg,
                    help=f"how long a sign-in to the gate lasts, e.g. hours=12 (default: {GATE_SESSION_VALIDITY})")
    pa.add_argument("--mfa", action="store_true",
                    help="the gate asks for a second factor (authenticator app or security key) and refuses header auth;"
                         " without it the gate is set back to the default flow")
    pa.set_defaults(handler=cmd_proxy_app_ensure)

    mc = sub.add_parser("app-mfa-check",
                        help="does the forward-auth gate ask for a second factor? exit 1 with the reasons if not")
    mc.add_argument("slug")
    mc.set_defaults(handler=cmd_app_mfa_check)

    ad = sub.add_parser("app-delete", help="remove an application + its provider")
    ad.add_argument("slug")
    ad.add_argument("--only-proxy", action="store_true",
                    help="delete only if the app is backed by a Proxy Provider (forward-auth)")
    ad.set_defaults(handler=cmd_app_delete)

    oa = sub.add_parser("outpost-attach",
                        help="attach an application's provider to the embedded outpost")
    oa.add_argument("slug")
    oa.set_defaults(handler=cmd_outpost_attach)

    oh = sub.add_parser("outpost-set-authentik-host",
                        help="set the embedded outpost's authentik_host (public URL for redirects)")
    oh.add_argument("host", help="full URL, e.g. https://identity.example.org")
    oh.set_defaults(handler=cmd_outpost_set_authentik_host)

    cs = sub.add_parser("check-self-config",
                        help="report drift of the identity self-config vs the expected public host")
    cs.add_argument("--external-host", required=True,
                    help="expected public URL, e.g. https://identity.<domain>")
    cs.set_defaults(handler=cmd_check_self_config)

    rf = sub.add_parser("recovery-flow-ensure",
                        help="create/reconcile the password-recovery flow + point the brand at it")
    rf.add_argument("--slug", default=RECOVERY_FLOW_SLUG,
                    help=f"flow slug (default: {RECOVERY_FLOW_SLUG})")
    rf.add_argument("--title", default=RECOVERY_FLOW_TITLE,
                    help="heading shown above the password prompt")
    rf.add_argument("--authentication", default="none",
                    choices=["none", "require_unauthenticated"],
                    help="flow entry requirement; 'require_unauthenticated' makes a "
                         "recovery link work only in a logged-out browser (default: none)")
    rf.add_argument("--no-brand", action="store_true",
                    help="create the flow but leave brand.flow_recovery alone")
    rf.set_defaults(handler=cmd_recovery_flow_ensure)

    pse = sub.add_parser("public-signin-ensure",
                         help="sign-up with Codeberg/GitHub into one group (outsiders)")
    pse.add_argument("--group", required=True,
                     help="the one group new accounts join (e.g. tappaas-public); never 'users'")
    pse.add_argument("--source", action="append", metavar="PROVIDER=FILE",
                     help="codeberg=<file> or github=<file>, the file holding CLIENT_ID and "
                          "CLIENT_SECRET; repeat for each. A missing file skips that provider")
    pse.add_argument("--flow-slug", default=ps.PUBLIC_ENROLL_FLOW_SLUG,
                     help=f"the enrolment flow's slug (default: {ps.PUBLIC_ENROLL_FLOW_SLUG})")
    pse.set_defaults(handler=cmd_public_signin_ensure)

    be = sub.add_parser("brand-ensure",
                        help="brand the login page for the site: its name, 'powered by TAPPaaS', no Authentik logo")
    be.add_argument("--site-name", required=True, help="the name shown on the login page")
    be.add_argument("--flow-title", default="Sign in", help="heading above the login form (default: Sign in)")
    be.add_argument("--logo", help="the site's own logo (svg, png, jpg, webp); default: generated from the name")
    be.add_argument("--logo-dark", help="a variant for the dark theme (same type as --logo)")
    be.set_defaults(handler=cmd_brand_ensure)

    # ── Groups / Users / Roles (ADR-006) ────────────────────────────────
    ge = sub.add_parser("group-ensure", help="create/update a group (role)")
    ge.add_argument("name")
    ge.add_argument("--parent", default="", help="parent group name (must already exist)")
    ge.add_argument("--superuser", action="store_true", help="mark group is_superuser (Installer)")
    ge.add_argument("--attr", action="append", default=[], metavar="k=v",
                    help="group attribute (dotted keys nest, e.g. tappaas.variant=acme); repeatable")
    ge.set_defaults(handler=cmd_group_ensure)

    sm = sub.add_parser("scope-mapping-ensure", help="create/update an OIDC scope mapping by name")
    sm.add_argument("name")
    sm.add_argument("--scope-name", required=True, help="the OIDC scope it answers, e.g. groups")
    sm.add_argument("--expression", required=True, help="Authentik property-mapping Python expression")
    sm.add_argument("--description", default="")
    sm.set_defaults(handler=cmd_scope_mapping_ensure)

    ue = sub.add_parser("user-ensure", help="create/update a user (additive group membership)")
    ue.add_argument("username")
    ue.add_argument("--email", default="")
    ue.add_argument("--name", default="", help="display name (default: username)")
    ue.add_argument("--group", action="append", default=[], help="group to add the user to; repeatable")
    ue.add_argument("--attr", action="append", default=[], metavar="k=v", help="user attribute; repeatable")
    ue.set_defaults(handler=cmd_user_ensure)

    ug = sub.add_parser("user-add-to-groups", help="add an existing user to groups (additive)")
    ug.add_argument("username")
    ug.add_argument("--group", action="append", required=True, default=[], help="group name; repeatable")
    ug.set_defaults(handler=cmd_user_add_to_groups)

    ur2 = sub.add_parser("user-remove-from-groups", help="remove a user from groups (idempotent)")
    ur2.add_argument("username")
    ur2.add_argument("--group", action="append", required=True, default=[], help="group name; repeatable")
    ur2.set_defaults(handler=cmd_user_remove_from_groups)

    ud = sub.add_parser("user-delete", help="delete a user entirely")
    ud.add_argument("username")
    ud.set_defaults(handler=cmd_user_delete)

    up = sub.add_parser("user-set-password", help="set a user's password (prints generated one if omitted)")
    up.add_argument("username")
    up.add_argument("--password", default="", help="explicit password (default: generate + print)")
    up.add_argument("--password-stdin", action="store_true",
                    help="the password is the first line of stdin (never on a command line)")
    up.set_defaults(handler=cmd_user_set_password)

    ur = sub.add_parser("user-recovery-link", help="print a one-time recovery/enrollment link")
    ur.add_argument("username")
    ur.add_argument("--valid-for", default=None,
                    help="how long the link works: 3d, 12h, 90m, 1w or Authentik's "
                         "days=3;hours=2 (default 3 days; 1 minute to 30 days)")
    ur.add_argument("--json", action="store_true",
                    help='print {"link", "expires"} (expires in UTC, ISO 8601)')
    ur.set_defaults(handler=cmd_user_recovery_link)

    bg = sub.add_parser("app-bind-groups",
                        help="bind groups to an application (the access gate; additive)")
    bg.add_argument("slug")
    bg.add_argument("--group", action="append", required=True, default=[], help="group name; repeatable")
    bg.add_argument("--exact", action="store_true",
                    help="also remove the app's bindings to groups not named (user bindings stay)")
    bg.set_defaults(handler=cmd_app_bind_groups)

    sa = sub.add_parser("service-account-ensure",
                        help="a service account for a machine caller of one gated app (client credentials)")
    sa.add_argument("name", help="the account's username, e.g. the calling system's name")
    sa.add_argument("--app", required=True, help="the gated application's slug (identity:accessControl, e.g. <module> or <module>-gate)")
    sa.add_argument("--out", default="", help="where to write the credentials (default ~/.tappaas-service-accounts/<name>.json, 0600)")
    sa.set_defaults(handler=cmd_service_account_ensure)

    apl = sub.add_parser("app-password-issue",
                         help="a person's app password for one client (mail, CalDAV, WebDAV); prints it once")
    apl.add_argument("username")
    apl.add_argument("--label", required=True, help="the app or module it is for, e.g. mail or caldav-phone")
    apl.add_argument("--max-age", default="", help="report the revoke date for this age (default: identity's appPasswordMaxAge, 180d)")
    apl.add_argument("--json", action="store_true", help="the result as JSON (includes the password)")
    apl.set_defaults(handler=cmd_app_password_issue)

    apls = sub.add_parser("app-password-list", help="app passwords with their age: one user's, or everyone's")
    apls.add_argument("username", nargs="?", default="")
    apls.add_argument("--max-age", default="", help="default: identity's appPasswordMaxAge, 180d")
    apls.add_argument("--json", action="store_true")
    apls.set_defaults(handler=cmd_app_password_list)

    apr = sub.add_parser("app-password-revoke", help="revoke one app password by its identifier")
    apr.add_argument("identifier")
    apr.set_defaults(handler=cmd_app_password_revoke)

    app_ = sub.add_parser("app-password-prune",
                          help="revoke people's app passwords older than the max age (never a service account's)")
    app_.add_argument("--max-age", default="", help="e.g. 180d (default: identity's appPasswordMaxAge, 180d)")
    app_.add_argument("--dry-run", action="store_true", help="say what would be revoked; change nothing")
    app_.add_argument("--json", action="store_true")
    app_.set_defaults(handler=cmd_app_password_prune)

    ev = sub.add_parser("oidc-email-verified-ensure",
                        help="put the TAPPaaS email mapping (email_verified=true) on every OIDC provider")
    ev.set_defaults(handler=cmd_oidc_email_verified_ensure)

    oe = sub.add_parser("oidc-app-ensure",
                        help="create/update an OIDC (OAuth2/OpenID) Provider + Application")
    oe.add_argument("slug", help="immutable URL slug (also used to match existing)")
    oe.add_argument("--name", default="", help="human-readable name (default: slug)")
    oe.add_argument("--redirect-uri", action="append", required=True, default=[],
                    help="exact redirect URI (strict match); repeatable")
    oe.add_argument("--scope", action="append", default=[],
                    help="OIDC scope-mapping name (default: openid email profile); repeatable")
    oe.add_argument("--description", default="")
    oe.add_argument("--launch-url", default="",
                    help="where Authentik's app list opens the app (its SSO entry point); default: unchanged")
    oe.add_argument("--icon", default="",
                    help="the start-page tile's icon: an svg/png file, or 'auto' for a generated one")
    oe.add_argument("--group", default=None,
                    help="the heading the tile is listed under on the start page (the environment); default: unchanged")
    oe.add_argument("--show-secret", action="store_true", help="print the client_secret (sensitive)")
    oe.set_defaults(handler=cmd_oidc_app_ensure)

    # ── People PRIMITIVES (S2b-2) — JSON to stdout for the TS identity-manager ─
    sub.add_parser("list-users", help="JSON array of users (name/uuid/active/email/displayName/groups/roles)")\
       .set_defaults(handler=cmd_list_users)
    sub.add_parser("discover", help="JSON of the flows, providers, applications and outposts")\
       .set_defaults(handler=cmd_discover)
    sub.add_parser("list-groups", help="JSON array of {name, uuid, displayName} (excludes roles)")\
       .set_defaults(handler=cmd_list_groups)
    sub.add_parser("list-roles", help="JSON array of {name, uuid, displayName} (role-marked groups)")\
       .set_defaults(handler=cmd_list_roles)

    gu = sub.add_parser("get-user", help="JSON of one user object, or null if absent")
    gu.add_argument("--name", required=True)
    gu.set_defaults(handler=cmd_get_user)

    eu = sub.add_parser("ensure-user", help="create user if missing (idempotent); reconciles only active flag")
    eu.add_argument("--name", required=True)
    eu.add_argument("--email", required=True)
    eu.add_argument("--display", required=True)
    eu.add_argument("--inactive", action="store_true", help="create/keep the user inactive")
    eu.set_defaults(handler=cmd_ensure_user)

    du = sub.add_parser("disable-user", help="set is_active=false (idempotent)")
    du.add_argument("--name", required=True)
    du.set_defaults(handler=cmd_disable_user)

    dl = sub.add_parser("delete-user", help="delete a user (idempotent; no-op if absent)")
    dl.add_argument("--name", required=True)
    dl.set_defaults(handler=cmd_delete_user)

    eg = sub.add_parser("ensure-group", help="create a group if missing (idempotent)")
    eg.add_argument("--name", required=True)
    eg.add_argument("--display", required=True)
    eg.set_defaults(handler=cmd_ensure_group)

    er = sub.add_parser("ensure-role", help="create a role (marked group) if missing (idempotent)")
    er.add_argument("--name", required=True)
    er.add_argument("--display", required=True)
    er.set_defaults(handler=cmd_ensure_role)

    dg = sub.add_parser("delete-group", help="delete a group (idempotent; no-op if absent)")
    dg.add_argument("--name", required=True)
    dg.set_defaults(handler=cmd_delete_group)

    dr = sub.add_parser("delete-role", help="delete a role/marked group (idempotent; no-op if absent)")
    dr.add_argument("--name", required=True)
    dr.set_defaults(handler=cmd_delete_role)

    am = sub.add_parser("add-member", help="add a user to a group (idempotent)")
    am.add_argument("--user", required=True)
    am.add_argument("--group", required=True)
    am.set_defaults(handler=cmd_add_member)

    rm = sub.add_parser("remove-member", help="remove a user from a group (idempotent)")
    rm.add_argument("--user", required=True)
    rm.add_argument("--group", required=True)
    rm.set_defaults(handler=cmd_remove_member)

    ar = sub.add_parser("assign-role", help="assign a role to a user directly (idempotent)")
    ar.add_argument("--user", required=True)
    ar.add_argument("--role", required=True)
    ar.set_defaults(handler=cmd_assign_role)

    uar = sub.add_parser("unassign-role", help="remove a role from a user (idempotent)")
    uar.add_argument("--user", required=True)
    uar.add_argument("--role", required=True)
    uar.set_defaults(handler=cmd_unassign_role)

    args = p.parse_args(argv)
    try:
        with _make_manager(args) as mgr:
            return args.handler(mgr, args)
    except httpx.HTTPStatusError as e:
        body = ""
        try:
            body = e.response.text
        except Exception:  # noqa: BLE001
            pass
        print(f"Authentik API error: {e} {body}".strip(), file=sys.stderr)
        return 1
    except (httpx.HTTPError, RuntimeError) as e:
        print(f"error: {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
