"""public_signin.py — sign-up for people outside the organisation (P1, C + S1).

Outsiders sign in with their Codeberg or GitHub account. Authentik makes an
account for them at the first sign-in and puts it in ONE group (the public
group, e.g. ``tappaas-public``), never in ``users``. Every application stays
behind its own group binding, so the public group reaches only what binds it
(the forge, as a restricted user there).

What this reconciles, every object by name or slug, so it can run on every
identity update:

  - the public group;
  - an enrolment flow: a prompt for the user name (pre-filled from the source,
    refused if taken), a user_write stage that creates the account as an
    *external* user in the public group, a login stage;
  - one OAuth source per provider whose credentials file exists, matching
    returning users by their identity at the provider ONLY
    (``user_matching_mode: identifier``): an e-mail address is never used to
    link an existing account, or anyone who registers a team member's address
    at Codeberg or GitHub could take that account over;
  - the sources shown on the site's login page (the identification stage of
    the brand's authentication flow).

Credentials files hold ``CLIENT_ID=…`` and ``CLIENT_SECRET=…``; their values
are sent to Authentik and never printed.
"""

from __future__ import annotations

import os

PUBLIC_ENROLL_FLOW_SLUG = "tappaas-public-enrollment"
PUBLIC_ENROLL_FLOW_NAME = "TAPPaaS public sign-up"
PUBLIC_ENROLL_FLOW_TITLE = "Join TAPPaaS"
PUBLIC_PROMPT_USERNAME = "TAPPaaS public: user name"
PUBLIC_PROMPT_STAGE_NAME = "TAPPaaS public: choose a user name"
PUBLIC_WRITE_STAGE_NAME = "TAPPaaS public: create the account"
PUBLIC_LOGIN_STAGE_NAME = "TAPPaaS public: sign in"
SOURCE_AUTH_FLOW_SLUG = "default-source-authentication"
# Groups that gate the site's own applications: outsiders never join one.
FORBIDDEN_GROUPS = {"users", "admin", "authentik admins"}

# What each provider needs beyond its credentials. Codeberg is a Forgejo,
# and Forgejo is an OpenID Connect provider; GitHub is Authentik's own type.
PROVIDERS: dict[str, dict] = {
    "codeberg": {
        "name": "Codeberg",
        "provider_type": "openidconnect",
        "authorization_url": "https://codeberg.org/login/oauth/authorize",
        "access_token_url": "https://codeberg.org/login/oauth/access_token",
        "profile_url": "https://codeberg.org/login/oauth/userinfo",
        "oidc_well_known_url": "https://codeberg.org/.well-known/openid-configuration",
        "oidc_jwks_url": "https://codeberg.org/login/oauth/keys",
    },
    "github": {
        "name": "GitHub",
        "provider_type": "github",
    },
}


def read_credentials(path: str) -> tuple[str, str]:
    """(client id, client secret) from a ``KEY=value`` file. Raises on a gap."""
    vals: dict[str, str] = {}
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            vals[k.strip()] = v.strip().strip('"').strip("'")
    cid, secret = vals.get("CLIENT_ID", ""), vals.get("CLIENT_SECRET", "")
    if not cid or not secret:
        raise ValueError(f"{path}: needs CLIENT_ID and CLIENT_SECRET")
    return cid, secret


def _rows(mgr, path: str) -> list[dict]:
    return mgr._get_json(path, page_size=1000).get("results", [])  # noqa: SLF001


def _username_prompt_ensure(mgr) -> str:
    """A prompt of type ``username``: Authentik refuses a name already taken.
    The prompt stage fills it from the source's ``prompt_data`` (the user name
    at Codeberg or GitHub), so most people only confirm it."""
    rows = _rows(mgr, "/stages/prompt/prompts/")
    existing = mgr._find_by_name(rows, PUBLIC_PROMPT_USERNAME)  # noqa: SLF001
    body = {
        "name": PUBLIC_PROMPT_USERNAME,
        "field_key": "username",
        "label": "User name",
        "type": "username",
        "required": True,
        "placeholder": "User name",
        "order": 100,
        "sub_text": "Your name on the TAPPaaS forge. Taken from your account; change it if it is taken here.",
    }
    if existing:
        mgr._patch_json(f"/stages/prompt/prompts/{existing['pk']}/", body)  # noqa: SLF001
        return existing["pk"]
    return mgr._post_json("/stages/prompt/prompts/", body)["pk"]  # noqa: SLF001


def _flow_ensure(mgr, slug: str) -> str:
    rows = _rows(mgr, "/flows/instances/")
    existing = mgr._find_by_field(rows, "slug", slug)  # noqa: SLF001
    body = {
        "name": PUBLIC_ENROLL_FLOW_NAME,
        "slug": slug,
        "title": PUBLIC_ENROLL_FLOW_TITLE,
        "designation": "enrollment",
        "authentication": "require_unauthenticated",
        "denied_action": "message_continue",
        "layout": "stacked",
        "policy_engine_mode": "any",
        "compatibility_mode": False,
    }
    if existing:
        mgr._patch_json(f"/flows/instances/{slug}/", body)  # noqa: SLF001
        return existing["pk"]
    return mgr._post_json("/flows/instances/", body)["pk"]  # noqa: SLF001


def _source_ensure(mgr, slug: str, cid: str, secret: str, auth_pk: str, enroll_pk: str) -> bool:
    """Create or reconcile one OAuth source. True if it was created."""
    spec = PROVIDERS[slug]
    body = {
        **spec,
        "slug": slug,
        "enabled": True,
        "consumer_key": cid,
        "consumer_secret": secret,
        "authentication_flow": auth_pk,
        "enrollment_flow": enroll_pk,
        "user_matching_mode": "identifier",
        "policy_engine_mode": "any",
        "user_path_template": "goauthentik.io/sources/%(slug)s",
    }
    existing = mgr._find_by_field(_rows(mgr, "/sources/oauth/"), "slug", slug)  # noqa: SLF001
    if existing:
        mgr._patch_json(f"/sources/oauth/{slug}/", body)  # noqa: SLF001
        return False
    mgr._post_json("/sources/oauth/", body)  # noqa: SLF001
    return True


def _login_page_sources_ensure(mgr, source_pks: list[str]) -> list[str]:
    """Add the sources to the identification stage(s) of the brand's login.
    Sources already listed there are kept. Returns the stages changed."""
    flow_pk = mgr.brand_default().get("flow_authentication")
    if not flow_pk:
        raise RuntimeError("the default brand names no authentication flow to show the sources on")
    ident = {s["pk"]: s for s in _rows(mgr, "/stages/identification/")}
    changed = []
    for b in _rows(mgr, "/flows/bindings/"):
        if b.get("target") != flow_pk or b.get("stage") not in ident:
            continue
        st = ident[b["stage"]]
        have = list(st.get("sources") or [])
        want = have + [pk for pk in source_pks if pk not in have]
        if want != have:
            mgr._patch_json(f"/stages/identification/{st['pk']}/", {"sources": want})  # noqa: SLF001
            changed.append(st["name"])
    return changed


def public_signin_ensure(mgr, *, group: str, sources: dict[str, str],
                         flow_slug: str = PUBLIC_ENROLL_FLOW_SLUG) -> dict:
    """Reconcile the public sign-up. ``sources`` maps a provider slug
    (``codeberg``, ``github``) to its credentials file; a missing file skips
    that provider (reported), so the other can go live first."""
    if group.strip().lower() in FORBIDDEN_GROUPS:
        raise ValueError(f"group {group!r} would let outsiders in where members go; name a group of their own")
    unknown = sorted(set(sources) - set(PROVIDERS))
    if unknown:
        raise ValueError(f"unknown source(s) {', '.join(unknown)}; known: {', '.join(sorted(PROVIDERS))}")
    group_pk = mgr.group_ensure(group)["pk"]

    flow_pk = _flow_ensure(mgr, flow_slug)
    prompt_stage_pk = mgr._prompt_stage_ensure(  # noqa: SLF001
        PUBLIC_PROMPT_STAGE_NAME, [_username_prompt_ensure(mgr)])
    write_stage_pk = mgr._named_stage_ensure("/stages/user_write/", {  # noqa: SLF001
        "name": PUBLIC_WRITE_STAGE_NAME,
        "user_creation_mode": "always_create",
        "create_users_as_inactive": False,
        "create_users_group": group_pk,
        "user_type": "external",
        "user_path_template": group,
    })
    login_stage_pk = mgr._named_stage_ensure("/stages/user_login/", {  # noqa: SLF001
        "name": PUBLIC_LOGIN_STAGE_NAME,
    })
    bindings = 0
    for stage_pk, order in ((prompt_stage_pk, 10), (write_stage_pk, 20), (login_stage_pk, 30)):
        bindings += mgr._flow_binding_ensure(flow_pk, stage_pk, order)[0]  # noqa: SLF001

    auth = mgr._find_by_field(_rows(mgr, "/flows/instances/"), "slug", SOURCE_AUTH_FLOW_SLUG)  # noqa: SLF001
    if not auth:
        raise RuntimeError(f"Authentik's flow {SOURCE_AUTH_FLOW_SLUG!r} is missing; it ships with Authentik")

    made, kept, skipped = [], [], []
    for slug, path in sorted(sources.items()):
        if not path or not os.path.isfile(path):
            skipped.append(slug)
            continue
        cid, secret = read_credentials(path)
        (made if _source_ensure(mgr, slug, cid, secret, auth["pk"], flow_pk) else kept).append(slug)

    live = [s for s in _rows(mgr, "/sources/oauth/") if s.get("slug") in set(made + kept)]
    stages_changed = _login_page_sources_ensure(mgr, [s["pk"] for s in live]) if live else []
    return {
        "group": group, "flow": flow_slug, "bindings_created": bindings,
        "sources_created": made, "sources_reconciled": kept, "sources_skipped": skipped,
        "login_stages_changed": stages_changed,
    }
