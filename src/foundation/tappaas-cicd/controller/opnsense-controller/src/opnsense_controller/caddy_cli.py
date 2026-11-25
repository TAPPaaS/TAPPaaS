#!/usr/bin/env python3
"""Caddy Reverse Proxy Management CLI for OPNsense.

This module provides a dedicated CLI for managing Caddy reverse proxy
domains and handlers on OPNsense.
"""

import argparse
import dataclasses
import json
import sys
import time
from urllib.parse import urlparse

from .caddy_manager import CaddyDomain, CaddyHandler, CaddyManager
from .cli_globals import StrictArgumentParser, parse_with_globals
from .config import Config


def add_domain(
    manager: CaddyManager,
    domain_name: str,
    description: str = "",
    dns_challenge: bool = False,
    custom_certificate: str = "",
    check_mode: bool = False,
) -> bool:
    """Add (or reconcile) a reverse proxy domain.

    Args:
        manager: CaddyManager instance.
        domain_name: Domain FQDN (e.g., "app.test.tapaas.org").
        description: Description for the entry.
        dns_challenge: If True, issue the certificate via ACME DNS-01
            (no inbound HTTP-01 validation needed). Requires the global
            os-caddy TLS DNS provider/API key to be configured.
        custom_certificate: Refid of an OPNsense Trust certificate to use
            (issue #254 — typically the wildcard issued by os-acme-client).
            When set, Caddy serves this cert and skips its own ACME for
            the domain. Mutually exclusive with ``dns_challenge``.
        check_mode: If True, perform dry-run.

    Returns:
        True if successful.
    """
    existing = manager.get_domain_by_name(domain_name)
    if existing:
        if check_mode:
            print(f"Domain '{domain_name}' exists; would reconcile (dns_challenge={dns_challenge}, custom_certificate={custom_certificate!r}) (dry-run)")
            return True
        # Reconcile the DNS-01 setting on the existing domain.
        domain = CaddyDomain(
            domain=domain_name,
            description=description or existing.description,
            enabled=existing.enabled,
            dns_challenge=dns_challenge,
            custom_certificate=custom_certificate,
        )
        result = manager.update_domain(existing.uuid, domain)
        if result.get("result") in ("saved", None) or result.get("uuid"):
            print(f"Domain '{domain_name}' reconciled (uuid={existing.uuid}, dns_challenge={dns_challenge}, custom_certificate={custom_certificate!r})")
            return True
        print(f"ERROR: Failed to reconcile domain: {result}", file=sys.stderr)
        return False

    if check_mode:
        print(f"Would create domain: {domain_name} (dns_challenge={dns_challenge}, custom_certificate={custom_certificate!r}) (dry-run)")
        return True

    print(f"Creating domain: {domain_name}")
    domain = CaddyDomain(
        domain=domain_name,
        description=description,
        dns_challenge=dns_challenge,
        custom_certificate=custom_certificate,
    )
    result = manager.add_domain(domain)

    uuid = result.get("uuid")
    if uuid:
        print(f"  Domain created successfully (uuid={uuid})")
        return True

    # Some API versions return result differently
    if result.get("result") == "saved":
        print(f"  Domain created successfully")
        return True

    print(f"ERROR: Failed to create domain: {result}", file=sys.stderr)
    return False


def add_handler(
    manager: CaddyManager,
    domain_name: str,
    upstream: str | None = None,
    port: str = "80",
    description: str = "",
    access_list: str = "",
    upstream_tls: bool = False,
    forward_auth: bool = False,
    check_mode: bool = False,
    redir: str = "",
    redir_path: str = "",
    upstream_http1: bool = False,
    preserve_host: bool = False,
    path: str = "",
    forward_auth_like: str = "",
    no_forward_auth: bool = False,
) -> bool:
    """Add (or reconcile) a reverse-proxy OR redir handler for a domain.

    `path` makes it a path handle (ADR-023 D4). Its forward-auth is either
    copied from another handle (`forward_auth_like`, the route's catch-all — the
    identity gate the route has) or explicitly off (`no_forward_auth`, a rule
    with identityGate false, for machine callers that cannot log in).

    Exactly one of `upstream` (reverse_proxy) or `redir` (HTTP redirect) is used.

    For `redir`, os-caddy 2.1.0 renders ``redir <target>{uri}`` with no status
    code, so Caddy's default (302) applies — the redirect code is not
    configurable via the plugin (issue #270). The target scheme is taken from
    the URL (https → TLS), and the request path/query is preserved unless
    `redir_path` is given.

    Args:
        manager: CaddyManager instance.
        domain_name: Domain FQDN to attach the handler to.
        upstream: Reverse-proxy upstream hostname (e.g., "app.srv.internal").
        port: Upstream port.
        description: Description for the handler.
        access_list: Optional access-list NAME to attach (issue #206). Restricts
            which client networks may reach the service. Empty = unrestricted.
        upstream_tls: Reverse-proxy to an HTTPS upstream.
        forward_auth: Enable per-handle Authentik forward_auth (issue #45).
        check_mode: If True, perform dry-run.
        redir: Redirect target URL (e.g. "https://identity.example.com").
        redir_path: For redir, a fixed target path (Caddy ToPath); empty
            preserves the request path/query.

    Returns:
        True if successful.
    """
    # Find the domain UUID. Retry: a domain/access-list created moments earlier
    # (same installer run, separate CLI invocation) can lag the OPNsense search
    # API — seen on a virgin install, where the freshly created access list was
    # "not found" by the immediately following handler creation.
    def _lookup_with_retry(fn, name, attempts=4, delay=2.0):
        item = fn(name)
        for _ in range(attempts - 1):
            if item:
                return item
            time.sleep(delay)
            item = fn(name)
        return item

    domain_info = _lookup_with_retry(manager.get_domain_by_name, domain_name)
    if not domain_info:
        print(f"ERROR: Domain '{domain_name}' not found. Add it first.", file=sys.stderr)
        return False

    # Resolve the access-list name to a UUID, if requested.
    access_list_uuid = ""
    if access_list:
        al = _lookup_with_retry(manager.get_access_list_by_name, access_list)
        if not al:
            print(f"ERROR: Access list '{access_list}' not found. Add it first.", file=sys.stderr)
            return False
        access_list_uuid = al.uuid

    if redir:
        # Parse the redirect target URL → scheme (TLS), host (ToDomain),
        # optional port (ToPort), optional path (ToPath). A bare host defaults
        # to https.
        target = redir if "://" in redir else f"https://{redir}"
        parsed = urlparse(target)
        if not parsed.hostname:
            print(f"ERROR: Could not parse redirect target '{redir}'", file=sys.stderr)
            return False
        # An explicit --redir-path wins; otherwise use the URL path unless it is
        # empty/root, in which case leave it blank so os-caddy preserves {uri}.
        to_path = redir_path or (parsed.path if parsed.path not in ("", "/") else "")
        handler = CaddyHandler(
            domain_uuid=domain_info.uuid,
            upstream_domain=parsed.hostname,
            upstream_port=str(parsed.port) if parsed.port else "",
            description=description,
            access_list_uuid=access_list_uuid,
            upstream_tls=(parsed.scheme == "https"),
            forward_auth=forward_auth,
            directive="redir",
            to_path=to_path,
        )
        scheme = "https" if parsed.scheme == "https" else "http"
        port_part = f":{parsed.port}" if parsed.port else ""
        target_desc = f"redir {scheme}://{parsed.hostname}{port_part}{to_path or '{uri}'}"
    else:
        handler = CaddyHandler(
            domain_uuid=domain_info.uuid,
            upstream_domain=upstream,
            upstream_port=str(port),
            description=description,
            access_list_uuid=access_list_uuid,
            upstream_tls=upstream_tls,
            upstream_http_version=("http1" if upstream_http1 else ""),
            host_header=(domain_name if preserve_host else ""),
            forward_auth=forward_auth,
            path=path,
        )
        target_desc = f"{upstream}:{port}{path}"

    # A path handle's gate is decided, not kept: the route's (copied from its
    # catch-all), or off on purpose.
    gate_decided = False
    if no_forward_auth:
        handler.forward_auth, gate_decided = False, True
    elif forward_auth_like:
        ref = manager.get_handler_by_description(forward_auth_like)
        handler.forward_auth, gate_decided = bool(ref and ref.forward_auth), True

    # Reconcile an existing handler (so the access list / upstream stay current)
    # rather than skipping — important for applying #206 restriction changes.
    existing = manager.get_handler_by_description(description) if description else None
    if existing:
        # Forward-auth belongs to identity:accessControl, not to this caller:
        # a reconcile that does not ask for it keeps what the handle has. Writing
        # "0" here opened every gated module to the internet from network:proxy's
        # reconfigure until accessControl re-ran in the same update (#806).
        # Turning it off is the gate owner's call (or the route's removal).
        if not gate_decided:
            handler.forward_auth = forward_auth or existing.forward_auth
        if check_mode:
            print(f"Would update handler: {domain_name} -> {target_desc} "
                  f"(access_list={access_list or 'none'}) (dry-run)")
            return True
        print(f"Updating handler: {domain_name} -> {target_desc} "
              f"(access_list={access_list or 'none'})")
        result = manager.update_handler(existing.uuid, handler)
        if result.get("result") in ("saved", "ok") or result.get("uuid"):
            print("  Handler updated successfully")
            return True
        print(f"ERROR: Failed to update handler: {result}", file=sys.stderr)
        return False

    if check_mode:
        print(f"Would create handler: {domain_name} -> {target_desc} "
              f"(access_list={access_list or 'none'}) (dry-run)")
        return True

    print(f"Creating handler: {domain_name} -> {target_desc} "
          f"(access_list={access_list or 'none'})")
    result = manager.add_handler(handler)

    uuid = result.get("uuid")
    if uuid:
        print(f"  Handler created successfully (uuid={uuid})")
        return True
    if result.get("result") == "saved":
        print("  Handler created successfully")
        return True

    print(f"ERROR: Failed to create handler: {result}", file=sys.stderr)
    return False


def add_access_list_cmd(
    manager: CaddyManager,
    name: str,
    clients: str,
    matcher: str = "remote_ip",
    invert: bool = False,
    response_code: int | None = None,
    description: str = "",
    message: str = "",
    check_mode: bool = False,
) -> bool:
    """Create or update a Caddy access list (issue #206).

    Args:
        manager: CaddyManager instance.
        name: Access-list name (unique key).
        clients: Comma-separated client IPs/CIDRs (e.g. "10.0.0.0/24,10.2.10.0/24").
        matcher: 'remote_ip' (direct peer) or 'client_ip' (honours trusted proxies).
        invert: False (default) = allow-list (only these pass); True = deny-list.
        response_code: HTTP code to return to blocked clients (None → abort).
        description: Description for the access list.
        message: Body served with response_code. Without it a blocked client
            gets the status and an empty page, which is indistinguishable from
            the service being down (#696). Ignored when response_code is None,
            since an aborted connection carries no body.
        check_mode: If True, perform dry-run.
    """
    from .caddy_manager import CaddyAccessList

    client_ips = [c.strip() for c in clients.split(",") if c.strip()]
    if not client_ips:
        print("ERROR: --clients must contain at least one IP/CIDR", file=sys.stderr)
        return False

    if message and response_code is None:
        print("ERROR: --message needs --response-code; an aborted connection has no body",
              file=sys.stderr)
        return False

    # A zone named by its IPv4 network is let in over IPv6 too (ADR-030 D9): a
    # client in it reaches Caddy by the name's AAAA, from its IPv6 address.
    try:
        from .dual_stack import read_interfaces, with_v6
        expanded = with_v6(client_ips, read_interfaces(manager.client))
    except Exception as exc:  # noqa: BLE001
        print(f"WARNING: IPv6 networks of the zones not added: {exc} "
              f"(ipv6-manager apply adds them on the next network update)", file=sys.stderr)
        expanded = client_ips
    client_ips = expanded

    al = CaddyAccessList(
        name=name, client_ips=client_ips, invert=invert, matcher=matcher,
        response_code=response_code, description=description,
        response_message=message,
    )

    existing = manager.get_access_list_by_name(name)
    verb = "update" if existing else "create"
    if check_mode:
        print(f"Would {verb} access list '{name}': {('block' if invert else 'allow')} "
              f"{matcher} {client_ips} (dry-run)")
        return True

    print(f"{verb.capitalize()} access list '{name}': "
          f"{('block' if invert else 'allow only')} {matcher} {client_ips}")
    if existing:
        result = manager.update_access_list(existing.uuid, al)
    else:
        result = manager.add_access_list(al)

    if result.get("uuid") or result.get("result") in ("saved", "ok"):
        print(f"  Access list '{name}' {verb}d successfully")
        return True
    print(f"ERROR: Failed to {verb} access list: {result}", file=sys.stderr)
    return False


def delete_access_list_cmd(
    manager: CaddyManager,
    name: str,
    check_mode: bool = False,
) -> bool:
    """Delete a Caddy access list by name (issue #206)."""
    existing = manager.get_access_list_by_name(name)
    if not existing:
        print(f"Access list '{name}' not found — nothing to delete")
        return True
    if check_mode:
        print(f"Would delete access list '{name}' (uuid={existing.uuid}) (dry-run)")
        return True
    result = manager.delete_access_list(existing.uuid)
    if result.get("result") in ("deleted", "ok"):
        print(f"  Access list '{name}' deleted")
        return True
    print(f"ERROR: Failed to delete access list: {result}", file=sys.stderr)
    return False


def set_gate_cmd(
    manager: CaddyManager,
    on: bool,
    descriptions: list[str],
    description_prefix: str = "",
    check_mode: bool = False,
) -> bool:
    """Turn Authentik forward-auth on or off on handles (identity:accessControl,
    ADR-032 D1), keeping each handle's strip-Authorization header in step:
    --description names handles exactly (repeatable — the catch-all and the
    gated path handles, never a path served without the gate), and
    --description-prefix takes the handle and every '<prefix> <path>' handle.
    Reconfigures Caddy when anything changed."""
    if not descriptions and not description_prefix.strip():
        print("ERROR: set-gate needs --description or --description-prefix", file=sys.stderr)
        return False
    state = "on" if on else "off"
    if check_mode:
        print(f"Would turn forward-auth {state} on {descriptions or [description_prefix + ' …']} (dry-run)")
        return True
    try:
        n = manager.set_gate(on, descriptions, description_prefix)
    except RuntimeError as e:
        print(f"ERROR: {e}", file=sys.stderr)
        return False
    print(f"  forward-auth {state} on {n} handle(s)")
    return reconfigure_cmd(manager) if n else True


def prune_handlers_cmd(
    manager: CaddyManager,
    description_prefix: str,
    keep: list[str],
    check_mode: bool = False,
) -> bool:
    """Delete handlers whose description starts with ``description_prefix`` and
    is not in ``keep`` (ADR-023 D4): the path handles of rules no longer
    declared. The prefix carries the trailing space ('TAPPaaS: hass '), so it
    never matches the catch-all ('TAPPaaS: hass') nor another module's."""
    if not description_prefix.strip():
        print("ERROR: --description-prefix must not be empty", file=sys.stderr)
        return False
    keep_set = set(keep or [])
    stale = [h for h in manager.list_handlers()
             if h.description.startswith(description_prefix) and h.description not in keep_set]
    ok = True
    for h in stale:
        if check_mode:
            print(f"Would delete handler '{h.description}' (dry-run)")
            continue
        result = manager.delete_handler(h.uuid)
        if result.get("result") in ("deleted", "ok"):
            print(f"  Handler '{h.description}' deleted (no longer declared)")
        else:
            print(f"ERROR: Failed to delete handler '{h.description}': {result}", file=sys.stderr)
            ok = False
    return ok


def prune_access_lists_cmd(
    manager: CaddyManager,
    name_prefix: str,
    keep: list[str],
    check_mode: bool = False,
) -> bool:
    """Delete every access list whose name starts with ``name_prefix`` and is not
    in ``keep`` (ADR-023 D4): a proxyRoutes entry that stopped declaring its own
    zones, or was removed, leaves its `tappaas-<module>#<route>` list behind.
    Idempotent; the caller re-points the handlers first, so nothing still uses
    what is deleted."""
    if not name_prefix:
        print("ERROR: --name-prefix must not be empty (it would match every list)", file=sys.stderr)
        return False
    keep_set = set(keep or [])
    stale = [a for a in manager.list_access_lists() if a.name.startswith(name_prefix) and a.name not in keep_set]
    ok = True
    for a in stale:
        if check_mode:
            print(f"Would delete access list '{a.name}' (dry-run)")
            continue
        result = manager.delete_access_list(a.uuid)
        if result.get("result") in ("deleted", "ok"):
            print(f"  Access list '{a.name}' deleted (no longer declared)")
        else:
            print(f"ERROR: Failed to delete access list '{a.name}': {result}", file=sys.stderr)
            ok = False
    return ok


def delete_domain_cmd(
    manager: CaddyManager,
    domain_name: str,
    check_mode: bool = False,
) -> bool:
    """Delete a reverse proxy domain.

    Args:
        manager: CaddyManager instance.
        domain_name: Domain FQDN to delete.
        check_mode: If True, perform dry-run.

    Returns:
        True if successful.
    """
    domain_info = manager.get_domain_by_name(domain_name)
    if not domain_info:
        print(f"Domain '{domain_name}' not found — nothing to delete")
        return True

    if check_mode:
        print(f"Would delete domain: {domain_name} (uuid={domain_info.uuid}) (dry-run)")
        return True

    print(f"Deleting domain: {domain_name} (uuid={domain_info.uuid})")
    result = manager.delete_domain(domain_info.uuid)

    if result.get("result") == "deleted":
        print(f"  Domain deleted successfully")
        return True

    # Treat any non-error response as success
    if "error" not in str(result).lower():
        print(f"  Domain deleted")
        return True

    print(f"ERROR: Failed to delete domain: {result}", file=sys.stderr)
    return False


def delete_handler_cmd(
    manager: CaddyManager,
    description: str | None = None,
    uuid: str | None = None,
    check_mode: bool = False,
) -> bool:
    """Delete a reverse proxy handler.

    Args:
        manager: CaddyManager instance.
        description: Handler description to find and delete.
        uuid: Handler UUID to delete directly.
        check_mode: If True, perform dry-run.

    Returns:
        True if successful.
    """
    if uuid:
        handler_uuid = uuid
    elif description:
        handler_info = manager.get_handler_by_description(description)
        if not handler_info:
            print(f"Handler '{description}' not found — nothing to delete")
            return True
        handler_uuid = handler_info.uuid
        print(f"Found handler: {description} (uuid={handler_uuid})")
    else:
        print("ERROR: Provide either --description or --uuid", file=sys.stderr)
        return False

    if check_mode:
        print(f"Would delete handler (uuid={handler_uuid}) (dry-run)")
        return True

    print(f"Deleting handler (uuid={handler_uuid})")
    result = manager.delete_handler(handler_uuid)

    if result.get("result") == "deleted":
        print(f"  Handler deleted successfully")
        return True

    if "error" not in str(result).lower():
        print(f"  Handler deleted")
        return True

    print(f"ERROR: Failed to delete handler: {result}", file=sys.stderr)
    return False


def list_all(manager: CaddyManager, as_json: bool = False) -> bool:
    """List all domains and handlers.

    Args:
        manager: CaddyManager instance.
        as_json: print {domains, handlers, accessLists} as JSON, every field of
            each (network-manager report, ADR-040).

    Returns:
        True if successful.
    """
    domains = manager.list_domains()
    handlers = manager.list_handlers()
    access_lists = manager.list_access_lists()

    if as_json:
        print(json.dumps({
            "domains": [dataclasses.asdict(d) for d in domains],
            "handlers": [dataclasses.asdict(h) for h in handlers],
            "accessLists": [dataclasses.asdict(a) for a in access_lists],
        }, indent=2))
        return True

    if not domains and not handlers:
        print("No Caddy reverse proxy entries configured")
        return True

    acl_by_uuid = {al.uuid: al for al in access_lists}

    print(f"Domains ({len(domains)}):")
    for d in domains:
        status = "enabled" if d.enabled else "disabled"
        print(f"  {d.domain:40} [{status}]  ({d.description})  uuid={d.uuid}")

    # The upstream is rendered WITH its scheme (#580). A handler on the right
    # host:port can still be proxying to https:// a port that speaks plain HTTP —
    # which serves an index fine and fails the payload — and while this line
    # showed only "host:port" no verifier could tell the two apart. Trailing
    # flags mark the other applied settings that were equally invisible: a forced
    # HTTP version (#339) and an attached access list (#206).
    print(f"\nHandlers ({len(handlers)}):")
    for h in handlers:
        status = "enabled" if h.enabled else "disabled"
        scheme = "https" if h.upstream_tls else "http"
        flags = []
        if h.directive != "reverse_proxy":
            flags.append(h.directive)
        if h.upstream_http_version:
            flags.append(h.upstream_http_version)
        if h.access_list_uuid:
            # Name the list rather than saying only that one is attached: "acl"
            # told a reader that access is restricted but not to what (#696).
            attached = acl_by_uuid.get(h.access_list_uuid)
            flags.append(f"acl:{attached.name}" if attached else "acl:<unknown>")
        flag_s = f"  [{' '.join(flags)}]" if flags else ""
        print(
            f"  -> {scheme}://{h.upstream_domain}:{h.upstream_port:5}  [{status}]  "
            f"({h.description}){flag_s}  uuid={h.uuid}"
        )

    # The whole stored object (#696). `add-accesslist` replaces a list wholesale,
    # so amending one means knowing what is in it; and an empty deny message —
    # the blank page a blocked client gets — is only visible if it is printed.
    if access_lists:
        print(f"\nAccess lists ({len(access_lists)}):")
        for al in access_lists:
            mode = "block" if al.invert else "allow only"
            deny = f"{al.response_code}" if al.response_code else "abort"
            print(f"  {al.name:30} {mode} {al.matcher or 'remote_ip'} "
                  f"{','.join(al.client_ips) or '(none)'}  -> {deny}  uuid={al.uuid}")
            if al.response_code:
                shown = al.response_message or "(empty — blocked clients get a blank page)"
                print(f"  {'':30} message: {shown}")

    return True


def prune_domains_cmd(
    manager: CaddyManager,
    description: str | None,
    keep: list[str],
    check_mode: bool = False,
    description_prefix: str | None = None,
) -> bool:
    """Delete stale routes for a module. Idempotent.

    Two match modes:
      * ``description`` (exact) — the old `<svc>.<olddomain>` left behind when
        network:proxy re-adds `<svc>.<newdomain>` after a domain change (#474).
      * ``description_prefix`` — sweep every `TAPPaaS: <module>#*` extra route
        (proxyRoutes, #597) whose FQDN is no longer declared.

    In both modes, a domain (and its handler) is removed when its description
    matches and its FQDN is not among ``keep``.
    """
    keep = keep or []
    if description_prefix is None and not keep:
        # Exact-description prune with no --keep would delete the module's only
        # route — refuse it so a forgotten flag can't wipe a live service (#474).
        print("ERROR: --description requires at least one --keep", file=sys.stderr)
        return False
    keep_set = set(keep)
    if description_prefix is not None:
        match_desc = f"prefix '{description_prefix}'"
        stale = [
            d
            for d in manager.list_domains()
            if d.description.startswith(description_prefix) and d.domain not in keep_set
        ]
    else:
        match_desc = f"'{description}'"
        stale = [
            d
            for d in manager.list_domains()
            if d.description == description and d.domain not in keep_set
        ]
    if not stale:
        print(f"No stale domains for {match_desc} (keeping {sorted(keep_set)})")
        return True
    if check_mode:
        for d in stale:
            print(f"Would delete stale domain: {d.domain} (uuid={d.uuid}) (dry-run)")
        return True
    if description_prefix is not None:
        removed = manager.prune_domains_by_description_prefix(description_prefix, keep)
    else:
        removed = manager.prune_domains_by_description(description, keep[0])
    for r in removed:
        print(f"Deleted stale domain: {r}")
    return True


def _wait_service_running(
    manager: CaddyManager, attempts: int = 5, delay: float = 2.0,
) -> str:
    """Poll the caddy service status until 'running', tolerating the restart a
    reconfigure triggers (same reason the DNS post-write guard retries, #516).

    Returns the last observed state (lowercased), e.g. "running" or "stopped",
    or "unknown" if the status endpoint returned nothing.
    """
    state = "unknown"
    for attempt in range(max(1, attempts)):
        state = str(manager.service_status().get("status", "unknown")).lower()
        if state == "running":
            return state
        if attempt < attempts - 1:
            time.sleep(delay)
    return state


def status_cmd(manager: CaddyManager) -> bool:
    """Report the caddy service runtime state on demand (#589).

    Returns True (exit 0) only when the service is running, so it is scriptable.
    """
    state = str(manager.service_status().get("status", "unknown")).lower()
    print(f"Caddy service: {state}")
    return state == "running"


def reconfigure_cmd(manager: CaddyManager, check_mode: bool = False) -> bool:
    """Reconfigure Caddy, then verify the service actually came back up (#589).

    Args:
        manager: CaddyManager instance.
        check_mode: If True, perform dry-run.

    Returns:
        True only if the API accepted the reconfigure AND the caddy service is
        running afterwards.
    """
    if check_mode:
        print("Would reconfigure Caddy (dry-run)")
        return True

    print("Reconfiguring Caddy...")
    result = manager.reconfigure()

    # The API response only tells us the request was ACCEPTED — it says nothing
    # about whether caddy actually reloaded. Bail early if even that failed.
    if result.get("status") != "ok" and "error" in str(result).lower():
        print(f"ERROR: Reconfigure failed: {result}", file=sys.stderr)
        return False

    # A refused Caddyfile leaves the daemon STOPPED while the API still reports
    # success, taking EVERY proxied domain offline at once (#589 — the #516
    # failure class: a write to a shared service returns 0 while it is dead).
    # Probe the real service state and fail loud if it is not running.
    state = _wait_service_running(manager)
    if state == "running":
        print("  Caddy reconfigured successfully (service running)")
        return True

    print(
        f"ERROR: Caddy reconfigure was accepted but the service is '{state}', "
        f"not running — the generated configuration was refused and EVERY "
        f"proxied domain is now offline.\n"
        f"  Inspect on the firewall: configctl caddy status ; "
        f"tail -n50 /var/log/caddy/caddy.log\n"
        f"  Re-check state via tooling: caddy-manager status",
        file=sys.stderr,
    )
    return False


def main():
    """Main entry point for caddy-manager CLI."""
    # Shared global options available in both positions (before or after subcommand)
    global_parser = argparse.ArgumentParser(add_help=False,
                                        argument_default=argparse.SUPPRESS)
    global_parser.add_argument(
        "--firewall",
        help="Firewall IP/hostname (default: firewall.mgmt.internal)",
    )
    global_parser.add_argument(
        "--api-port",
        type=int,
        dest="api_port",
        help="OPNsense API port (default: auto-detect by probing 443, then 8443)",
    )
    global_parser.add_argument(
        "--credential-file",
        help="Path to credential file (default: $HOME/.opnsense-credentials.txt)",
    )
    global_parser.add_argument(
        "--no-ssl-verify",
        action="store_true",
        help="Disable SSL certificate verification",
    )
    global_parser.add_argument(
        "--debug",
        action="store_true",
        help="Enable debug logging",
    )
    global_parser.add_argument(
        "--check-mode",
        action="store_true",
        help="Dry-run mode (don't make actual changes)",
    )

    parser = StrictArgumentParser(
        description="Caddy Reverse Proxy Management for OPNsense",
        parents=[global_parser],
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""
Examples:
  # List all domains and handlers
  caddy-manager list

  # Add a domain (global options can go before or after the subcommand)
  caddy-manager add-domain app.test.tapaas.org --description "TAPPaaS: myapp" --no-ssl-verify
  caddy-manager --no-ssl-verify add-domain app.test.tapaas.org --description "TAPPaaS: myapp"

  # Add a reverse-proxy handler for a domain
  caddy-manager add-handler app.test.tapaas.org --upstream myapp.srv.internal --port 8080 --description "TAPPaaS: myapp"

  # Add a redirect handler: www.example.com -> https://identity.example.com (preserves path; 302)
  caddy-manager add-handler www.example.com --redir https://identity.example.com --description "TAPPaaS: www-redir"

  # Delete a handler by description
  caddy-manager delete-handler --description "TAPPaaS: myapp"

  # Delete a domain
  caddy-manager delete-domain app.test.tapaas.org

  # Reconfigure Caddy (apply pending changes)
  caddy-manager reconfigure

  # Dry-run mode
  caddy-manager add-domain app.test.tapaas.org --check-mode
        """,
    )

    # Subcommands (each inherits global options so they work after the subcommand too)
    subparsers = parser.add_subparsers(dest="command", help="Command to execute")

    # add-domain
    add_domain_parser = subparsers.add_parser("add-domain", parents=[global_parser], help="Add a reverse proxy domain")
    add_domain_parser.add_argument("domain", help="Domain FQDN (e.g., app.test.tapaas.org)")
    add_domain_parser.add_argument("--description", default="", help="Description for the domain")
    add_domain_parser.add_argument(
        "--dns-challenge",
        action="store_true",
        help="Issue the TLS certificate via ACME DNS-01 (no inbound validation; "
        "requires the global os-caddy TLS DNS provider/API key)",
    )
    add_domain_parser.add_argument(
        "--custom-certificate",
        default="",
        metavar="REFID",
        help="Use an existing OPNsense Trust certificate (refid) instead of "
        "letting Caddy fetch one via ACME. Typically the wildcard refid issued "
        "by os-acme-client. Mutually exclusive with --dns-challenge.",
    )

    # add-handler
    add_handler_parser = subparsers.add_parser("add-handler", parents=[global_parser], help="Add a reverse proxy or redirect handler")
    add_handler_parser.add_argument("domain", help="Domain FQDN to attach the handler to")
    # Exactly one of --upstream (reverse_proxy) or --redir (HTTP redirect).
    handler_target = add_handler_parser.add_mutually_exclusive_group(required=True)
    handler_target.add_argument("--upstream", help="Reverse-proxy upstream server (e.g., app.srv.internal)")
    handler_target.add_argument(
        "--redir",
        help="Redirect target URL (e.g. https://identity.example.com) — configures a Caddy "
        "'redir' handler instead of reverse_proxy. The request path/query is "
        "preserved unless --redir-path is given. NOTE: os-caddy emits no status code, so "
        "Caddy's default (302) applies — the redirect code is not configurable via the plugin.",
    )
    add_handler_parser.add_argument("--redir-path", default="", help="For --redir: fixed target path (e.g. /ui/); omit to preserve the request path/query")
    add_handler_parser.add_argument("--port", default="80", help="Upstream port (default: 80; reverse_proxy only)")
    add_handler_parser.add_argument("--description", default="", help="Description for the handler")
    add_handler_parser.add_argument("--access-list", default="", help="Name of an access list to attach — restrict client networks")
    add_handler_parser.add_argument("--upstream-tls", action="store_true", help="Reverse-proxy to an HTTPS upstream (e.g. the OPNsense GUI on :8443); skips upstream cert verification")
    add_handler_parser.add_argument("--upstream-http1", action="store_true", help="Force HTTP/1.1 to the upstream (os-caddy HttpVersion=http1). Required for WebSocket apps behind a TLS upstream (e.g. the UniFi OS console), which otherwise 500 on the WS over HTTP/2")
    add_handler_parser.add_argument("--preserve-host", action="store_true", help="Force the upstream Host header to the public domain (header_up Host <domain>). Needed for apps that validate a WebSocket's Origin against the Host header (e.g. UniFi OS), which otherwise 500 because Caddy sends the upstream's own hostname")
    add_handler_parser.add_argument("--forward-auth", action="store_true",
                                    help="Enable Caddy per-handle forward_auth — redirects unauthenticated "
                                    "requests through the global Authentik outpost. Requires "
                                    "the global AuthProvider to be configured (done by identity install).")

    add_handler_parser.add_argument("--path", default="",
                                    help="Serve only this request path (a Caddy matcher, e.g. /api/webhook/*) — a path handle beside the domain's own")
    gate = add_handler_parser.add_mutually_exclusive_group()
    gate.add_argument("--forward-auth-like", default="",
                      help="Copy forward-auth from the handler with this description (the route's catch-all)")
    gate.add_argument("--no-forward-auth", action="store_true",
                      help="Forward-auth off on this handle, also if it was on (a path for machine callers)")

    # set-gate (ADR-032 D1): forward-auth on/off, with its strip-Authorization header
    set_gate_parser = subparsers.add_parser(
        "set-gate", parents=[global_parser],
        help="Turn Authentik forward-auth on or off on handles; a gated handle drops the caller's Authorization header")
    sg_state = set_gate_parser.add_mutually_exclusive_group(required=True)
    sg_state.add_argument("--on", action="store_true", help="Gate the handles")
    sg_state.add_argument("--off", action="store_true", help="Serve the handles without the gate")
    set_gate_parser.add_argument("--description", action="append", default=[],
                                 help="A handle's exact description (repeatable)")
    set_gate_parser.add_argument("--description-prefix", default="",
                                 help="The handle 'TAPPaaS: <module>' and its '<prefix> <path>' handles")

    # prune-handlers (ADR-023 D4): path handles no longer declared
    prune_h_parser = subparsers.add_parser(
        "prune-handlers", parents=[global_parser],
        help="Delete handlers whose description starts with a prefix, except the --keep ones")
    prune_h_parser.add_argument("--description-prefix", required=True, help="e.g. 'TAPPaaS: hass ' (with the space)")
    prune_h_parser.add_argument("--keep", action="append", default=[], help="A handler description to keep (repeatable)")

    # add-accesslist (issue #206)
    add_al_parser = subparsers.add_parser("add-accesslist", parents=[global_parser], help="Create/update an access list (client-IP allow/deny)")
    add_al_parser.add_argument("name", help="Access list name (unique key)")
    add_al_parser.add_argument("--clients", required=True, help="Comma-separated IPs/CIDRs, e.g. 10.0.0.0/24,10.2.10.0/24")
    add_al_parser.add_argument("--matcher", default="remote_ip", choices=["remote_ip", "client_ip"], help="Match the direct peer (remote_ip, default) or honour trusted proxies (client_ip)")
    add_al_parser.add_argument("--invert", action="store_true", help="Make it a deny-list (block the listed networks) instead of an allow-list")
    add_al_parser.add_argument("--response-code", type=int, default=None, help="HTTP code returned to blocked clients (default: abort the connection)")
    add_al_parser.add_argument("--description", default="", help="Description for the access list")
    add_al_parser.add_argument("--message", default="",
                                help="Body served to blocked clients with --response-code (default: empty, which renders a blank page)")

    # delete-accesslist (issue #206)
    del_al_parser = subparsers.add_parser("delete-accesslist", parents=[global_parser], help="Delete an access list by name")
    del_al_parser.add_argument("name", help="Access list name to delete")

    # prune-accesslists (ADR-023 D4): per-route lists no longer declared
    prune_al_parser = subparsers.add_parser(
        "prune-accesslists", parents=[global_parser],
        help="Delete access lists whose name starts with a prefix, except the --keep ones")
    prune_al_parser.add_argument("--name-prefix", required=True, help="e.g. 'tappaas-hass#'")
    prune_al_parser.add_argument("--keep", action="append", default=[], help="A list name to keep (repeatable)")

    # delete-domain
    delete_domain_parser = subparsers.add_parser("delete-domain", parents=[global_parser], help="Delete a reverse proxy domain")
    delete_domain_parser.add_argument("domain", help="Domain FQDN to delete")

    # delete-handler
    delete_handler_parser = subparsers.add_parser("delete-handler", parents=[global_parser], help="Delete a reverse proxy handler")
    delete_handler_group = delete_handler_parser.add_mutually_exclusive_group(required=True)
    delete_handler_group.add_argument("--description", help="Handler description to match")
    delete_handler_group.add_argument("--uuid", help="Handler UUID to delete directly")

    # prune-domains (remove stale <svc>.<olddomain> routes after a domain change, #474)
    prune_parser = subparsers.add_parser(
        "prune-domains", parents=[global_parser],
        help="Delete domains+handlers matching a description whose FQDN is not in --keep",
    )
    prune_match = prune_parser.add_mutually_exclusive_group(required=True)
    prune_match.add_argument("--description", default=None, help="Exact module description to match (e.g. 'TAPPaaS: nextcloud')")
    prune_match.add_argument("--description-prefix", dest="description_prefix", default=None,
                             help="Match every description with this prefix (e.g. 'TAPPaaS: nextcloud#' — every proxyRoutes handle of a module)")
    prune_parser.add_argument("--keep", action="append", default=None, metavar="FQDN",
                              help="An FQDN to keep; repeat for several (e.g. --keep a.example.com --keep b.example.com). "
                                   "Required with --description; may be omitted with --description-prefix to sweep every matching route.")

    # list
    list_parser = subparsers.add_parser("list", parents=[global_parser], help="List all domains and handlers")
    list_parser.add_argument("--json", action="store_true", help="Emit {domains, handlers, accessLists} as JSON")

    # reconfigure
    subparsers.add_parser("reconfigure", parents=[global_parser], help="Reconfigure Caddy (apply changes)")

    # domain-certificate: which certificate a domain is bound to (network:proxy test)
    dc_parser = subparsers.add_parser(
        "domain-certificate", parents=[global_parser],
        help="Print the refid of the certificate a domain is bound to (empty: Caddy's own ACME); exit 1 when there is no such domain")
    dc_parser.add_argument("domain", help="The domain (FQDN)")

    # rebind-certificate (ADR-043): every domain on one certificate onto another
    rebind_parser = subparsers.add_parser(
        "rebind-certificate", parents=[global_parser],
        help="Move every domain bound to one Trust refid onto another, then reconfigure",
    )
    rebind_parser.add_argument("--from", dest="from_refid", required=True, help="The refid the domains are bound to now")
    rebind_parser.add_argument("--to", dest="to_refid", required=True, help="The refid to bind them to")

    # status (#589)
    subparsers.add_parser("status", parents=[global_parser], help="Report whether the Caddy service is running")

    # Seed the global-option defaults into the namespace before parsing. The
    # shared parent uses argument_default=SUPPRESS, so a global flag given on
    # EITHER side of the subcommand survives (argparse parents gotcha #379 —
    # set_defaults here was clobbered by the subparser merge, silently dropping
    # e.g. `caddy-manager --no-ssl-verify list`). See cli_globals.py.
    args = parse_with_globals(parser, {
        "firewall": "firewall.mgmt.internal", "api_port": None,
        "credential_file": None, "no_ssl_verify": False,
        "debug": False, "check_mode": False,
    })

    if not args.command:
        parser.print_help()
        sys.exit(1)

    # Build configuration
    config_kwargs = {
        "firewall": args.firewall,
        "ssl_verify": not args.no_ssl_verify,
        "debug": args.debug,
    }
    if args.api_port is not None:
        config_kwargs["port"] = args.api_port
    if args.credential_file:
        config_kwargs["credential_file"] = args.credential_file

    try:
        config = Config(**config_kwargs)
    except ValueError as e:
        print(f"Configuration error: {e}", file=sys.stderr)
        sys.exit(1)

    # Execute command
    try:
        with CaddyManager(config) as manager:
            if not manager.test_connection():
                print("ERROR: Cannot connect to OPNsense firewall", file=sys.stderr)
                sys.exit(1)

            if args.debug:
                print(f"Connected to OPNsense at {config.firewall}")

            success = False
            if args.command == "add-domain":
                success = add_domain(
                    manager, args.domain, args.description,
                    args.dns_challenge, args.custom_certificate, args.check_mode,
                )
            elif args.command == "add-handler":
                success = add_handler(
                    manager, args.domain, args.upstream, args.port,
                    args.description, args.access_list, args.upstream_tls,
                    args.forward_auth, args.check_mode,
                    redir=args.redir, redir_path=args.redir_path,
                    upstream_http1=args.upstream_http1,
                    preserve_host=args.preserve_host,
                    path=args.path,
                    forward_auth_like=args.forward_auth_like,
                    no_forward_auth=args.no_forward_auth,
                )
            elif args.command == "add-accesslist":
                success = add_access_list_cmd(
                    manager, args.name, args.clients, args.matcher,
                    args.invert, args.response_code, args.description,
                    args.message, args.check_mode,
                )
            elif args.command == "delete-accesslist":
                success = delete_access_list_cmd(manager, args.name, args.check_mode)
            elif args.command == "set-gate":
                success = set_gate_cmd(manager, args.on, args.description, args.description_prefix, args.check_mode)
            elif args.command == "prune-handlers":
                success = prune_handlers_cmd(manager, args.description_prefix, args.keep, args.check_mode)
            elif args.command == "prune-accesslists":
                success = prune_access_lists_cmd(manager, args.name_prefix, args.keep, args.check_mode)
            elif args.command == "delete-domain":
                success = delete_domain_cmd(manager, args.domain, args.check_mode)
            elif args.command == "prune-domains":
                success = prune_domains_cmd(
                    manager, args.description, args.keep, args.check_mode,
                    description_prefix=getattr(args, "description_prefix", None),
                )
            elif args.command == "delete-handler":
                success = delete_handler_cmd(
                    manager,
                    description=getattr(args, "description", None),
                    uuid=getattr(args, "uuid", None),
                    check_mode=args.check_mode,
                )
            elif args.command == "list":
                success = list_all(manager, as_json=args.json)
            elif args.command == "reconfigure":
                success = reconfigure_cmd(manager, args.check_mode)
            elif args.command == "domain-certificate":
                refid = manager.get_domain_certificate(args.domain)
                if refid is None:
                    print(f"ERROR: no domain {args.domain}", file=sys.stderr)
                    success = False
                else:
                    print(refid)
                    success = True
            elif args.command == "rebind-certificate":
                if args.check_mode:
                    print(f"would move the domains on {args.from_refid} to {args.to_refid}")
                    success = True
                else:
                    moved = manager.rebind_certificate(args.from_refid, args.to_refid)
                    for d in moved:
                        print(f"moved: {d}")
                    success = not moved or reconfigure_cmd(manager, False)
            elif args.command == "status":
                success = status_cmd(manager)

            sys.exit(0 if success else 1)

    except KeyboardInterrupt:
        print("\nInterrupted by user", file=sys.stderr)
        sys.exit(130)
    except Exception as e:
        print(f"ERROR: {e}", file=sys.stderr)
        if args.debug:
            import traceback
            traceback.print_exc()
        sys.exit(1)


if __name__ == "__main__":
    main()
