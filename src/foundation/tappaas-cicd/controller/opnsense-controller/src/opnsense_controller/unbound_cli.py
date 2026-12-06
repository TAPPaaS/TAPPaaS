#!/usr/bin/env python3
"""unbound-manager — manage OPNsense Unbound host overrides (ADR-005 #316, #269).

Unbound is the resolver TAPPaaS clients query on 10.0.0.1:53. Split-horizon DNS
for PUBLIC domains (e.g. cloud.tappaas.org -> the DMZ gateway where Caddy
listens) must live in Unbound Host Overrides, NOT in Dnsmasq host entries (which
Unbound does not serve for public domains). Each published name has its own
override; every other name, and every other record type, is answered by public
DNS.

Commands:
  unbound-manager add <hostname> <domain> <ip> [--description ...]
  unbound-manager delete <hostname> <domain>
  unbound-manager list
  unbound-manager retire-wildcard <domain> [--name FQDN ...] [--from-caddy]

`*` is still accepted as a hostname (a wildcard, which hides the domain's other
record types); retire-wildcard replaces one with per-name records. Changes
reload Unbound automatically.
"""

import argparse
import ipaddress
import os
import sys

from .cli_globals import StrictArgumentParser, make_global_parent, parse_with_globals
from .config import Config
from .dhcp_manager import DhcpManager  # reused only as a connected-Client provider
from .dual_stack import AaaaPlan, aaaa_plan, read_interfaces
from .service_health import check_unbound_dns, unbound_checkconf, unbound_restart


def _config(args) -> Config:
    """The firewall connection settings from CLI args (same shape as dns-manager)."""
    config_kwargs = {
        "firewall": args.firewall,
        "ssl_verify": not args.no_ssl_verify,
        "debug": args.debug,
    }
    if args.port is not None:
        config_kwargs["port"] = args.port
    if args.credential_file:
        config_kwargs["credential_file"] = args.credential_file
    return Config(**config_kwargs)


def _client(args):
    """Build a connected oxl Client from CLI args (same shape as dns-manager)."""
    return DhcpManager(_config(args))


def _verify_resolver_after_write(firewall: str, what: str) -> bool:
    """Confirm Unbound still answers after a host-override write, else fail loud.

    An `unbound_host` write can return changed=True while leaving the resolver
    DEAD: a per-service override under a wildcard "redirect" zone permits
    local-data only at the apex, so it fails `unbound-checkconf` and stops the
    daemon — taking cluster DNS down (#474). OPNsense's API reports success
    anyway and the fatal line lands only in the firewall's /var/log/resolver, so
    the write silently returns 0 and the damage surfaces in later modules (#516).

    Probes the resolver (retries tolerate the normal post-write reload). On
    failure prints the service state + where to find the cause and returns False,
    so the caller exits non-zero at the write that broke DNS instead of much
    later. `firewall` is the OPNsense host we just wrote to; we probe its :53 by
    IP literal — probing a hostname would need the very resolver we are testing.
    """
    probe_ip = _resolver_probe_ip(firewall)
    if check_unbound_dns(host=probe_ip, label="POST-WRITE", retries=5, delay=2.0):
        return True
    # Resolver is down. Run the validator on the firewall to surface the exact
    # cause deterministically (#474: "local-data in redirect zone must reside at
    # top of zone") rather than leaving the operator to hunt the rotated log.
    valid, checkconf_out = unbound_checkconf(probe_ip)
    cause = (checkconf_out or "unbound-checkconf produced no output").strip()
    print(
        f"ERROR: {what} was applied but Unbound at {probe_ip}:53 stopped "
        f"answering — {_dns_down_hint(cause)}. Cluster DNS is DOWN.\n"
        f"  unbound-checkconf on the firewall reports:\n"
        f"    {cause}\n"
        f"  Recover via the firewall's mgmt IP ({probe_ip}), NOT by name — name "
        f"resolution is what just broke.",
        file=sys.stderr,
    )
    return False


def _dns_down_hint(cause: str) -> str:
    """The likely reason Unbound stopped, read from unbound-checkconf's output.
    A blocklist (Python) module that fails to load is a package problem on the
    firewall, not something the write did; anything else is the write's config."""
    if "pythonmod" in cause or "dnsbl_module" in cause:
        return ("its blocklist (Python) module did not load, which points at "
                "the firewall's packages being half updated, not at this write "
                "(on the firewall: opnsense-update -p, then configctl unbound restart)")
    return ("the write broke the resolver config (typically a per-service "
            "override colliding with a wildcard redirect zone: local-data must "
            "sit at the zone apex)")


def _resolver_probe_ip(firewall: str) -> str:
    """The IP to probe :53 on. If `firewall` is already an IP literal use it;
    otherwise fall back to the canonical resolver mgmt IP (10.0.0.1, the default
    firewall.mgmt.internal target) — a hostname would need the resolver first."""
    try:
        ipaddress.ip_address(firewall)
        return firewall
    except ValueError:
        return "10.0.0.1"


def _search_overrides(mgr) -> list:
    """Every Unbound host-override row, newest API shape."""
    result = mgr.client.run_module(
        "raw",
        params={
            "module": "unbound",
            "controller": "settings",
            "command": "searchHostOverride",
            "action": "get",
        },
    )
    return result.get("result", {}).get("response", {}).get("rows", []) or []


def _norm(name: str) -> str:
    return (name or "").strip().rstrip(".").lower()


def _fqdn(row: dict) -> str:
    host, domain = _norm(row.get("hostname", "")), _norm(row.get("domain", ""))
    return f"{host}.{domain}" if host else domain


def _is_below(name: str, zone: str) -> bool:
    """True when `name` is strictly below `zone` (a descendant, not the apex)."""
    zone = _norm(zone)
    return bool(zone) and _norm(name).endswith("." + zone)


# A `*` override is rendered as `local-zone: "<domain>" redirect`, and a redirect
# zone permits local-data ONLY at its apex. So any other record anywhere below
# that domain — not just one label down — fails unbound-checkconf and stops the
# resolver, taking cluster DNS down (#474, #649). These two checks refuse such a
# write before it happens, in whichever order the records arrive.

def _covering_wildcard(rows: list, hostname: str, domain: str):
    """The deepest `*` override whose redirect zone contains <hostname>.<domain>."""
    name = f"{hostname}.{domain}"
    hits = [r for r in rows
            if r.get("hostname") == "*" and str(r.get("rr", "A")) == "A"
            and _is_below(name, r.get("domain", ""))]
    return max(hits, key=lambda r: len(_norm(r.get("domain", ""))), default=None)


def _records_below(rows: list, domain: str) -> list:
    """Non-wildcard overrides strictly below `domain` (would sit in its redirect zone)."""
    return [r for r in rows
            if r.get("hostname") != "*" and _is_below(_fqdn(r), domain)]


def _find_a_overrides(mgr, hostname: str, domain: str) -> list:
    """Existing A host-overrides for <hostname>.<domain>, newest API shape."""
    rows = _search_overrides(mgr)
    return [
        r for r in rows
        if r.get("hostname") == hostname
        and r.get("domain") == domain
        and str(r.get("rr", "")) == "A"     # not AAAA: that is the IPv6 counterpart
    ]


def _delete_all_a_overrides(mgr, args, hostname: str, domain: str) -> int:
    """Remove every A override for <hostname>.<domain>. Returns how many went.

    `unbound_host` state=absent removes ONE row per call, so duplicates need a
    loop. Bounded so a delete that silently fails cannot spin forever.
    """
    removed = 0
    for _ in range(20):
        if not _find_a_overrides(mgr, hostname, domain):
            break
        res = mgr.client.run_module(
            "unbound_host",
            check_mode=args.check_mode,
            params={
                "hostname": hostname,
                "domain": domain,
                "record_type": "A",
                "state": "absent",
                "match_fields": ["hostname", "domain", "record_type"],
            },
        )
        if res.get("error") or not (res.get("result") or {}).get("changed"):
            break
        removed += 1
    return removed


def _unbound_api(mgr, controller: str, command: str, action: str, data=None, params=None) -> dict:
    p = {"module": "unbound", "controller": controller, "command": command, "action": action}
    if data is not None:
        p["data"] = data
    if params:
        p["params"] = params
    return (mgr.client.run_module("raw", params=p).get("result") or {}).get("response") or {}


def apply_aaaa(mgr, plan: AaaaPlan) -> None:
    """Carry out an AAAA plan (dual_stack.aaaa_plan), then reload Unbound once."""
    for r in plan.delete:
        res = _unbound_api(mgr, "settings", "delHostOverride", "post", params=[r.get("uuid")])
        if res.get("result") != "deleted":
            raise RuntimeError(f"AAAA {r.get('hostname')}.{r.get('domain')}: delete returned {res}")
    for a in plan.add:
        res = _unbound_api(mgr, "settings", "addHostOverride", "post", {"host": {
            "enabled": "1", "hostname": a["hostname"], "domain": a["domain"],
            "rr": "AAAA", "server": a["server"], "description": a["description"]}})
        if res.get("result") != "saved":
            raise RuntimeError(f"AAAA {a['hostname']}.{a['domain']}: add returned {res}")
    if plan:
        _unbound_api(mgr, "service", "reconfigure", "post")


def describe_aaaa(plan: AaaaPlan) -> list[str]:
    def n(r):
        return f"{r.get('hostname')}.{r.get('domain')}"
    return ([f"AAAA {n(a)} -> {a['server']}" for a in plan.add]
            + [f"remove AAAA {n(r)} ({r.get('server')})" for r in plan.delete])


def _follow_with_aaaa(args, hostname: str, domain: str) -> bool:
    """Give <hostname>.<domain> the AAAA its A record calls for (ADR-030 D9): an A
    that points at a firewall interface gets that interface's IPv6 address, or
    none when the site has no IPv6. Best effort — the A record is what matters."""
    try:
        with _client(args) as mgr:
            plan = aaaa_plan(_search_overrides(mgr), read_interfaces(mgr.client),
                             only=(hostname, domain))
            for line in describe_aaaa(plan):
                print(f"{'Would ' if args.check_mode else ''}{line}")
            if plan and not args.check_mode:
                apply_aaaa(mgr, plan)
    except Exception as exc:  # noqa: BLE001
        print(f"WARNING: IPv6 counterpart of {hostname}.{domain} not written: {exc} "
              f"(ipv6-manager apply writes it on the next network update)", file=sys.stderr)
        return True
    if plan and not args.check_mode:
        return _verify_resolver_after_write(args.firewall, f"AAAA for {hostname}.{domain}")
    return True


def _check_redirect_zone(rows: list, args):
    """Pre-write guard against a redirect-zone collision (#474, #649).

    Returns None when the write is safe, True when a wildcard already answers
    for the name with the same IP (nothing to write), False when refused.
    """
    if args.hostname == "*":
        below = _records_below(rows, args.domain)
        if not below:
            return None
        print(f"ERROR: refusing *.{args.domain}: its redirect zone would contain "
              f"{len(below)} existing record(s), which Unbound rejects. "
              f"Delete them first:", file=sys.stderr)
        for r in below:
            print(f"    unbound-manager delete '{r.get('hostname', '')}' "
                  f"'{r.get('domain', '')}'", file=sys.stderr)
        return False
    wc = _covering_wildcard(rows, args.hostname, args.domain)
    if wc is None:
        return None
    name = f"{args.hostname}.{args.domain}"
    if wc.get("server") == args.ip:
        print(f"Covered by wildcard *.{wc.get('domain')} -> {args.ip}: "
              f"{name} resolves already, no override written")
        return True
    print(f"ERROR: refusing {name} -> {args.ip}: it lies inside the redirect zone "
          f"of *.{wc.get('domain')} -> {wc.get('server')}, and Unbound cannot hold "
          f"a different answer below a wildcard.", file=sys.stderr)
    return False


def _rollback_add(args) -> None:
    """Undo an add that stopped the resolver, so a rejected record costs one
    failed call instead of a cluster-wide DNS outage (#649)."""
    probe_ip = _resolver_probe_ip(args.firewall)
    with _client(args) as mgr:
        n = _delete_all_a_overrides(mgr, args, args.hostname, args.domain)
    if not check_unbound_dns(host=probe_ip, label="ROLLBACK", retries=5, delay=2.0):
        unbound_restart(probe_ip)
    if check_unbound_dns(host=probe_ip, label="ROLLBACK", retries=5, delay=2.0):
        print(f"ROLLED BACK: removed {args.hostname}.{args.domain} ({n} row(s)); "
              f"Unbound answers again.", file=sys.stderr)
    else:
        print(f"ROLLBACK FAILED: removed {n} row(s) for {args.hostname}.{args.domain} "
              f"but Unbound still does not answer — recover on {probe_ip}.",
              file=sys.stderr)


def add_override(args) -> bool:
    desc = args.description or f"{args.hostname}.{args.domain}"
    with _client(args) as mgr:
        verdict = _check_redirect_zone(_search_overrides(mgr), args)
        if verdict is not None:
            return verdict
        # Only roll back a write that broke a resolver which was answering.
        was_up = check_unbound_dns(host=_resolver_probe_ip(args.firewall),
                                   label="PRE-WRITE", retries=2)
        # Converge, do not accumulate. The underlying `unbound_host` module does
        # NOT reliably match an existing row on re-add — two identical calls
        # produce two rows with different uuids — so a caller that runs on every
        # reconcile (network:proxy's update-service.sh) would add one duplicate
        # per run, without bound. state=absent also removes only one row per
        # call, so duplicates never self-heal either.
        #
        # Decide here, where the match is explicit, rather than relying on the
        # module's default match_fields (which the delete path already had to
        # override for the same reason): exactly-right is a no-op, anything else
        # is flattened to a single correct row.
        existing = _find_a_overrides(mgr, args.hostname, args.domain)
        if len(existing) == 1 and existing[0].get("server") == args.ip:
            print(f"Already up to date: {args.hostname}.{args.domain} -> "
                  f"{args.ip} (Unbound host override)")
            return _follow_with_aaaa(args, args.hostname, args.domain)
        if existing:
            n = _delete_all_a_overrides(mgr, args, args.hostname, args.domain)
            if n:
                print(f"Removed {n} stale/duplicate A override(s) for "
                      f"{args.hostname}.{args.domain}")
        result = mgr.client.run_module(
            "unbound_host",
            check_mode=args.check_mode,
            params={
                "hostname": args.hostname,
                "domain": args.domain,
                "record_type": "A",
                "value": args.ip,
                "description": desc,
                "state": "present",
            },
        )
    if result.get("error"):
        print(f"ERROR: {result['error']}", file=sys.stderr)
        return False
    changed = (result.get("result") or {}).get("changed")
    print(f"{'Created/updated' if changed else 'Already up to date'}: "
          f"{args.hostname}.{args.domain} -> {args.ip} (Unbound host override)")
    # Only a real change can have broken the resolver; a no-op skips the probe.
    if changed and not _verify_resolver_after_write(
            args.firewall, f"host override {args.hostname}.{args.domain} -> {args.ip}"):
        if was_up and not args.check_mode:
            _rollback_add(args)
        return False
    return _follow_with_aaaa(args, args.hostname, args.domain)


def delete_override(args) -> bool:
    with _client(args) as mgr:
        result = mgr.client.run_module(
            "unbound_host",
            check_mode=args.check_mode,
            params={
                "hostname": args.hostname,
                "domain": args.domain,
                "record_type": "A",
                "state": "absent",
                # Match without `value` (we don't know the IP at delete time);
                # the default match_fields includes value, which would never match.
                "match_fields": ["hostname", "domain", "record_type"],
            },
        )
        # The name's AAAA (ours, ADR-030 D9) goes with it: with no A left the
        # plan for this name is "remove ours".
        if not result.get("error"):
            plan = aaaa_plan(_search_overrides(mgr) if not args.check_mode else [], [],
                             only=(args.hostname, args.domain))
            if plan and not args.check_mode:
                apply_aaaa(mgr, plan)
    if result.get("error"):
        print(f"ERROR: {result['error']}", file=sys.stderr)
        return False
    changed = (result.get("result") or {}).get("changed")
    print(f"{'Deleted' if changed else 'Not present'}: {args.hostname}.{args.domain}")
    # A delete reloads Unbound too; verify it came back (a no-op skips the probe).
    if changed:
        return _verify_resolver_after_write(
            args.firewall, f"host override delete {args.hostname}.{args.domain}")
    return True


# ── Retiring a `*` override: one record per published name ───────────────────
#
# A `*` override answers every name below its domain, for every record type,
# with one A record: the names point at Caddy, and MX, TXT and SOA come back
# empty. An ordinary override is rendered as bare `local-data` for its own name,
# which leaves every other name and the domain itself to public DNS. Retiring a
# wildcard writes one ordinary override per published name and deletes the `*`
# rows, then reloads Unbound ONCE: the old and the new records never coexist in a
# running resolver (a record below a `*` is fatal to it), and there is no moment
# in which a published name stops resolving.

def retire_plan(rows: list, domain: str, names: list) -> dict:
    """What retiring `*.<domain>` writes. Pure.

    `names` are (fqdn, description) pairs, typically Caddy's domains. A name gets
    a record when it lies strictly below <domain> (the domain itself is left to
    public DNS: a record there would hide its MX and TXT records), has no A
    override of its own yet, and lies under no other `*` that stays. Each record
    points where the `*` pointed.

    Returns {"wildcards": [rows], "target": ip|None, "add": [records], "kept":
    [fqdns already present], "apex": bool (the domain itself was among names)}.
    """
    d = _norm(domain)
    wildcards = [r for r in rows if r.get("hostname") == "*" and _norm(r.get("domain", "")) == d]
    target = next((r.get("server") for r in wildcards if str(r.get("rr", "A")) == "A"), None)
    staying = [r for r in rows if r not in wildcards]
    have = {_fqdn(r) for r in rows if r.get("hostname") != "*" and str(r.get("rr", "A")) == "A"}
    out = {"wildcards": wildcards, "target": target, "add": [], "kept": [], "apex": False}
    seen = set()
    for fqdn, description in names:
        n = _norm(fqdn)
        if not n or n in seen or n.startswith("*"):
            continue
        seen.add(n)
        if n == d:
            out["apex"] = True
            continue
        if not _is_below(n, d):
            continue
        if n in have:
            out["kept"].append(n)
            continue
        host, zone = n.split(".", 1)
        if _covering_wildcard(staying, host, zone) is not None:
            continue
        if target:
            out["add"].append({"hostname": host, "domain": zone, "server": target,
                               "description": description or f"TAPPaaS: {n}"})
    return out


def _caddy_names(args) -> list:
    """(fqdn, description) for every Caddy reverse-proxy domain on the firewall."""
    from .caddy_manager import CaddyManager
    with CaddyManager(_config(args)) as cm:
        return [(d.domain, d.description) for d in cm.list_domains()]


def _host_override(row: dict) -> dict:
    return {"host": {"enabled": "1", "hostname": row.get("hostname", ""),
                     "domain": row.get("domain", ""), "rr": str(row.get("rr", "A")),
                     "server": row.get("server", ""),
                     "description": row.get("description", "")}}


def _retire_rollback(args, added: list, wildcards: list) -> None:
    """Put the `*` rows back and take the new records out, so a reload Unbound
    refused costs one failed call instead of the site's DNS."""
    probe_ip = _resolver_probe_ip(args.firewall)
    with _client(args) as mgr:
        for uuid in added:
            _unbound_api(mgr, "settings", "delHostOverride", "post", params=[uuid])
        for w in wildcards:
            _unbound_api(mgr, "settings", "addHostOverride", "post", _host_override(w))
        _unbound_api(mgr, "service", "reconfigure", "post")
    if not check_unbound_dns(host=probe_ip, label="ROLLBACK", retries=5, delay=2.0):
        unbound_restart(probe_ip)
    if check_unbound_dns(host=probe_ip, label="ROLLBACK", retries=5, delay=2.0):
        print("ROLLED BACK: the wildcard is back and Unbound answers again.", file=sys.stderr)
    else:
        print(f"ROLLBACK FAILED: Unbound still does not answer — recover on {probe_ip}.",
              file=sys.stderr)


def retire_wildcard(args) -> bool:
    names = [(n, "") for n in (args.name or [])]
    if args.from_caddy:
        names += _caddy_names(args)
    with _client(args) as mgr:
        plan = retire_plan(_search_overrides(mgr), args.domain, names)
        if not plan["wildcards"]:
            print(f"No wildcard for {args.domain}: inside DNS already has one record per name")
            return True
        verb = "Would retire" if args.check_mode else "Retiring"
        print(f"{verb} *.{args.domain} ({len(plan['wildcards'])} row(s)): "
              f"{len(plan['add'])} published name(s) get their own record")
        for a in plan["add"]:
            print(f"  {a['hostname']}.{a['domain']} -> {a['server']}  ({a['description']})")
        for n in plan["kept"]:
            print(f"  {n}: has its own record already")
        if plan["apex"]:
            print(f"  {args.domain} itself gets no record: it resolves publicly, with its MX and TXT records")
        if args.check_mode:
            return True
        was_up = check_unbound_dns(host=_resolver_probe_ip(args.firewall),
                                   label="PRE-WRITE", retries=2)
        added = []
        try:
            for a in plan["add"]:
                res = _unbound_api(mgr, "settings", "addHostOverride", "post",
                                   _host_override({**a, "rr": "A"}))
                if res.get("result") != "saved":
                    raise RuntimeError(f"{a['hostname']}.{a['domain']}: add returned {res}")
                added.append(res.get("uuid"))
            for w in plan["wildcards"]:
                res = _unbound_api(mgr, "settings", "delHostOverride", "post", params=[w.get("uuid")])
                if res.get("result") != "deleted":
                    raise RuntimeError(f"*.{args.domain}: delete returned {res}")
        except RuntimeError as exc:
            # Nothing is live yet (no reload has happened): undo the saved rows.
            print(f"ERROR: {exc} — undoing", file=sys.stderr)
            for uuid in added:
                _unbound_api(mgr, "settings", "delHostOverride", "post", params=[uuid])
            live = {r.get("uuid") for r in _search_overrides(mgr)}
            for w in plan["wildcards"]:
                if w.get("uuid") not in live:
                    _unbound_api(mgr, "settings", "addHostOverride", "post", _host_override(w))
            return False
        _unbound_api(mgr, "service", "reconfigure", "post")
    if not _verify_resolver_after_write(args.firewall, f"retiring *.{args.domain}"):
        if was_up:
            _retire_rollback(args, added, plan["wildcards"])
        return False
    print(f"Retired *.{args.domain}: {len(plan['add'])} record(s) written")
    # The AAAA counterparts (ADR-030 D9) of the new records; the `*` AAAA went above.
    try:
        with _client(args) as mgr:
            rows, ifaces = _search_overrides(mgr), read_interfaces(mgr.client)
            six = AaaaPlan()
            for a in plan["add"]:
                p = aaaa_plan(rows, ifaces, only=(a["hostname"], a["domain"]))
                six.add += p.add
                six.delete += p.delete
            if six:
                apply_aaaa(mgr, six)
    except Exception as exc:  # noqa: BLE001
        print(f"WARNING: IPv6 counterparts not written: {exc} "
              f"(ipv6-manager apply writes them on the next network update)", file=sys.stderr)
        return True
    if six:
        return _verify_resolver_after_write(args.firewall, f"AAAA records after retiring *.{args.domain}")
    return True


def list_overrides(args) -> bool:
    with _client(args) as mgr:
        result = mgr.client.run_module(
            "raw",
            params={
                "module": "unbound",
                "controller": "settings",
                "command": "searchHostOverride",
                "action": "get",
            },
        )
    rows = result.get("result", {}).get("response", {}).get("rows", [])
    if not rows:
        print("No Unbound host overrides.")
        return True
    print(f"{'HOST':<20} {'DOMAIN':<28} {'TYPE':<6} {'VALUE':<16} DESCRIPTION")
    for r in rows:
        print(f"{r.get('hostname',''):<20} {r.get('domain',''):<28} "
              f"{r.get('rr',''):<6} {r.get('server',''):<16} {r.get('description','')}")
    return True


def checkconf(args) -> bool:
    """Validate the firewall's live Unbound config (unbound-checkconf over ssh).

    Prints the validator output and exits 0 when valid, non-zero when the config
    is broken or the validator could not be run. update-tappaas's between-module
    health check calls this to capture the deterministic cause of a resolver
    outage into the sweep artifact (#516/#517). No OPNsense API — pure ssh — so
    it still works when the API is up but the resolver daemon is dead.
    """
    probe_ip = _resolver_probe_ip(args.firewall)
    valid, out = unbound_checkconf(probe_ip)
    if out:
        print(out)
    if valid:
        print(f"unbound-checkconf: config on {probe_ip} is valid")
    else:
        print(f"unbound-checkconf: config on {probe_ip} is INVALID or the "
              f"validator could not run", file=sys.stderr)
    return valid


def read_dnssec(mgr) -> bool:
    """Does Unbound validate DNSSEC now (Services > Unbound DNS > General)?"""
    g = ((_unbound_api(mgr, "settings", "get", "get").get("unbound") or {}).get("general") or {})
    v = g.get("dnssec")
    if v not in ("0", "1"):
        raise RuntimeError(f"unbound general.dnssec is {v!r}, neither 0 nor 1 — not guessing")
    return v == "1"


def dnssec(args) -> bool:
    """Bring Unbound's DNSSEC validation to `site.json` `dnssec` (#263).

    Split horizon needs nothing extra: OPNsense marks its private domains
    (`internal`, the private reverse zones) `domain-insecure` itself, and host
    overrides are local data, which the validator does not judge. A change
    reloads Unbound once; the resolver must answer afterwards.
    """
    with _client(args) as mgr:
        current = read_dnssec(mgr)
        if current == args.set:
            print(f"dnssec: validation {'on' if current else 'off'} — matches site.json")
            return True
        what = f"validation {'on' if current else 'off'} -> {'on' if args.set else 'off'}"
        if args.check_mode:
            print(f"dnssec: would change {what}")
            return True
        print(f"dnssec: changing {what}")
        r = _unbound_api(mgr, "settings", "set", "post",
                         {"unbound": {"general": {"dnssec": "1" if args.set else "0"}}})
        if r.get("result") != "saved":
            print(f"ERROR: dnssec: set returned {r}", file=sys.stderr)
            return False
        _unbound_api(mgr, "service", "reconfigure", "post")
        if read_dnssec(mgr) != args.set:
            print("ERROR: dnssec: the firewall still reports the old value", file=sys.stderr)
            return False
    return _verify_resolver_after_write(args.firewall, f"DNSSEC {what}")


def _dnsbl_entries(mgr) -> list[dict]:
    return (_unbound_api(mgr, "settings", "searchDnsbl", "get") or {}).get("rows") or []


def _known_lists(mgr) -> set[str]:
    """The blocklist codes this firewall's DNSBL model offers."""
    item = (_unbound_api(mgr, "settings", "getDnsbl", "get") or {}).get("blocklist") or {}
    return {k for k in (item.get("type") or {}) if k}


def _cron_api(mgr, command: str, action: str, data=None, params=None) -> dict:
    p = {"module": "cron", "controller": "settings", "command": command, "action": action}
    if data is not None:
        p["data"] = data
    if params:
        p["params"] = params
    return (mgr.client.run_module("raw", params=p).get("result") or {}).get("response") or {}


def dnsbl_cron(mgr, want: bool, check_mode: bool) -> bool:
    """Keep OPNsense's daily "Update Unbound DNSBLs" job while any blocklist
    entry exists (#923); without it the lists stay as first downloaded."""
    from .dnsbl_plan import cron_job, cron_plan

    jobs = (_cron_api(mgr, "searchJobs", "get") or {}).get("rows") or []
    add, drop = cron_plan(jobs, want)
    if not add and not drop:
        return True
    verb = "would " if check_mode else ""
    if add:
        print(f"dnsbl: {verb}refresh the lists daily (cron)")
    elif not want:
        print(f"dnsbl: {verb}remove the daily refresh (no blocklists)")
    if check_mode:
        return True
    for uuid in drop:
        res = _cron_api(mgr, "delJob", "post", params=[uuid])
        if res.get("result") != "deleted":
            print(f"ERROR: dnsbl: deleting cron job {uuid} returned {res}", file=sys.stderr)
            return False
    if add:
        res = _cron_api(mgr, "addJob", "post", {"job": cron_job()})
        if res.get("result") != "saved":
            print(f"ERROR: dnsbl: adding the refresh cron job returned {res}", file=sys.stderr)
            return False
    mgr.client.run_module("raw", params={"module": "cron", "controller": "service",
                                         "command": "reconfigure", "action": "post"})
    return True


def dnsbl(args) -> bool:
    """Bring Unbound's DNS blocklists to `site.json` `dnsBlocklists` (#157).

    TAPPaaS-owned entries; absent from site.json, they are removed. A change
    downloads the lists and reloads Unbound once; the resolver must answer
    afterwards. A daily cron job refreshes the lists while any entry exists.
    """
    import json
    from pathlib import Path

    from .dnsbl_plan import desired, is_ours, needs_change
    from .dual_stack import read_interfaces, with_v6
    from .ipv6_cli import load_site_and_zones

    site, zones = load_site_and_zones(Path(args.config_dir))
    with _client(args) as mgr:
        ifaces = read_interfaces(mgr.client)
        want = desired(site, zones, _known_lists(mgr), lambda cidr: with_v6([cidr], ifaces))
        items = want.items() if want else {}
        entries = _dnsbl_entries(mgr)
        ours = {r.get("description"): r for r in entries if is_ours(r.get("description") or "")}
        theirs = [r for r in entries if not is_ours(r.get("description") or "")
                  and str(r.get("enabled", "1")) == "1"]
        for w in (want.warnings if want else []):
            print(f"dnsbl: {w}")
        verb = "would " if args.check_mode else ""
        drop = [d for d in ours if d not in items]
        put = {}
        for d, item in items.items():
            have = None
            if d in ours:
                have = ((_unbound_api(mgr, "settings", "getDnsbl", "get", params=[ours[d].get("uuid")])
                         or {}).get("blocklist") or {})
            if have is None or needs_change(item, have):
                put[d] = item
        if not drop and not put:
            print("dnsbl: " + (f"{', '.join(want.lists)} for {', '.join(want.source_nets) or 'every client'} — matches site.json"
                               if want else "no blocklists — matches site.json"))
            return dnsbl_cron(mgr, bool(items or theirs), args.check_mode)
        if want and put:
            print(f"dnsbl: {verb}set {', '.join(want.lists)} for "
                  f"{', '.join(want.source_nets) or 'every client'}"
                  + (f", allowing {', '.join(want.allow)}" if want.allow else ""))
        for d in drop:
            print(f"dnsbl: {verb}remove '{d}'")
        if args.check_mode:
            return dnsbl_cron(mgr, bool(items or theirs), True)
        for d in drop:
            res = _unbound_api(mgr, "settings", "delDnsbl", "post", params=[ours[d].get("uuid")])
            if res.get("result") != "deleted":
                print(f"ERROR: dnsbl: delete of '{d}' returned {res}", file=sys.stderr)
                return False
        for d, item in put.items():
            if d in ours:
                res = _unbound_api(mgr, "settings", "setDnsbl", "post", {"blocklist": item},
                                   params=[ours[d].get("uuid")])
            else:
                res = _unbound_api(mgr, "settings", "addDnsbl", "post", {"blocklist": item})
            if res.get("result") != "saved":
                print(f"ERROR: dnsbl: saving '{d}' returned {json.dumps(res)}", file=sys.stderr)
                return False
        # Fetch the lists and reload: OPNsense's own dnsbl action, then the
        # configuration (the entry set) itself.
        _unbound_api(mgr, "service", "dnsbl", "post")
        _unbound_api(mgr, "service", "reconfigure", "post")
        if not dnsbl_cron(mgr, bool(items or theirs), False):
            return False
        if not _verify_resolver_after_write(args.firewall, "DNS blocklists"):
            return False
        settle = getattr(args, "settle", DNSBL_SETTLE_SECONDS)
        if put and settle > 0:
            return _dnsbl_settled(mgr, args.firewall, settle, bool(theirs))
    return True


# Unbound loads the lists into memory after it answers again: a list too big
# for the firewall gets it killed minutes later (hgz011, 1.5 million names, on a
# 4 GB firewall: 3.5 minutes). Look again after this long.
DNSBL_SETTLE_SECONDS = 300


def _dnsbl_settled(mgr, firewall: str, settle: int, theirs: bool) -> bool:
    """After a blocklist write: is Unbound still answering `settle` seconds on?
    If not, take TAPPaaS's entries out again, so the site keeps its resolver."""
    import time

    from .dnsbl_plan import is_ours

    print(f"dnsbl: checking the resolver again in {settle} s (the lists load into memory)")
    time.sleep(settle)
    probe_ip = _resolver_probe_ip(firewall)
    if check_unbound_dns(host=probe_ip, label="SETTLED", retries=3, delay=5.0):
        print("dnsbl: the resolver still answers with the lists loaded")
        return True
    print(f"ERROR: dnsbl: Unbound stopped answering {settle} s after the blocklists were loaded — "
          "most likely out of memory (a list too big for this firewall). Removing TAPPaaS's "
          "blocklist entries; choose a smaller list (hgz013 rather than hgz011).", file=sys.stderr)
    for r in _dnsbl_entries(mgr):
        if is_ours(r.get("description") or ""):
            _unbound_api(mgr, "settings", "delDnsbl", "post", params=[r.get("uuid")])
    _unbound_api(mgr, "service", "reconfigure", "post")
    dnsbl_cron(mgr, theirs, False)
    if _verify_resolver_after_write(firewall, "removing the DNS blocklists"):
        print("dnsbl: blocklists removed, the resolver answers again", file=sys.stderr)
    return False


def _parse_bool(v: str) -> bool:
    if str(v).lower() in ("true", "1", "yes", "on"):
        return True
    if str(v).lower() in ("false", "0", "no", "off"):
        return False
    raise argparse.ArgumentTypeError(f"expected true or false, got {v!r}")


def main():
    # Global options work on either side of the subcommand (#379); see cli_globals.py.
    gp = make_global_parent()
    gp.add_argument("--firewall", help="Firewall IP/hostname (default: firewall.mgmt.internal)")
    gp.add_argument("--port", type=int, help="API port (default: probe 443/8443)")
    gp.add_argument("--credential-file", help="Path to credential file")
    gp.add_argument("--no-ssl-verify", action="store_true", help="Disable SSL verification")
    gp.add_argument("--debug", action="store_true", help="Enable debug logging")
    gp.add_argument("--check-mode", action="store_true", help="Dry-run (no changes)")

    parser = StrictArgumentParser(
        description="OPNsense Unbound host-override management (split-horizon DNS)",
        parents=[gp],
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""
Examples:
  unbound-manager add '*' tappaas.org 10.6.0.1 --description "wildcard -> Caddy (DMZ)"
  unbound-manager add nextcloud tappaas.org 10.6.0.1
  unbound-manager delete nextcloud tappaas.org
  unbound-manager list
  unbound-manager retire-wildcard tappaas.org --from-caddy
  unbound-manager dnssec --set "$(jq -r '.dnssec // true' ~/config/site.json)"
""",
    )

    sub = parser.add_subparsers(dest="command", help="Command")

    p_add = sub.add_parser("add", parents=[gp], help="Add/update an Unbound host override")
    p_add.add_argument("hostname", help="Hostname (use '*' for a wildcard)")
    p_add.add_argument("domain", help="Domain (e.g., tappaas.org)")
    p_add.add_argument("ip", help="IP address (A record target)")
    p_add.add_argument("--description", help="Description (default: hostname.domain)")

    p_del = sub.add_parser("delete", parents=[gp], help="Delete an Unbound host override")
    p_del.add_argument("hostname", help="Hostname (use '*' for a wildcard)")
    p_del.add_argument("domain", help="Domain")

    sub.add_parser("list", parents=[gp], help="List Unbound host overrides")

    p_ret = sub.add_parser("retire-wildcard", parents=[gp],
                           help="Replace a '*' override with one record per published name")
    p_ret.add_argument("domain", help="Domain of the '*' override (e.g., tappaas.org)")
    p_ret.add_argument("--name", action="append", metavar="FQDN",
                       help="A name below the domain that gets its own record (repeatable)")
    p_ret.add_argument("--from-caddy", action="store_true",
                       help="Also every name the reverse proxy (Caddy) serves below the domain")

    sub.add_parser("checkconf", parents=[gp],
                   help="Validate the firewall's live Unbound config (unbound-checkconf)")

    p_sec = sub.add_parser("dnssec", parents=[gp],
                           help="Turn DNSSEC validation on or off (site.json dnssec, default true)")
    p_sec.add_argument("--set", type=_parse_bool, required=True, help="true or false")

    p_bl = sub.add_parser("dnsbl", parents=[gp],
                          help="DNS blocklists from site.json dnsBlocklists (absent: none)")
    p_bl.add_argument("--config-dir", default=os.environ.get("CONFIG_DIR", "/home/tappaas/config"),
                      help="where site.json and zones.json are (default: /home/tappaas/config)")
    p_bl.add_argument("--settle", type=int, default=DNSBL_SETTLE_SECONDS,
                      help="after a change, check the resolver again this many seconds later and "
                           f"remove the blocklists if Unbound died (default {DNSBL_SETTLE_SECONDS}; 0: no check)")

    args = parse_with_globals(parser, {
        "firewall": "firewall.mgmt.internal", "port": None,
        "credential_file": None, "no_ssl_verify": False,
        "debug": False, "check_mode": False,
    })
    if not args.command:
        parser.print_help()
        sys.exit(1)

    try:
        if args.command == "add":
            ok = add_override(args)
        elif args.command == "delete":
            ok = delete_override(args)
        elif args.command == "list":
            ok = list_overrides(args)
        elif args.command == "retire-wildcard":
            ok = retire_wildcard(args)
        elif args.command == "checkconf":
            ok = checkconf(args)
        elif args.command == "dnssec":
            ok = dnssec(args)
        elif args.command == "dnsbl":
            ok = dnsbl(args)
        else:
            parser.print_help()
            ok = False
    except Exception as exc:  # noqa: BLE001
        print(f"ERROR: {exc}", file=sys.stderr)
        if args.debug:
            raise
        sys.exit(1)

    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
