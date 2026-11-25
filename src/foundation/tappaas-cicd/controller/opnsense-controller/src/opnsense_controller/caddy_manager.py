"""Caddy reverse proxy management operations for OPNsense."""

from dataclasses import dataclass, field
from oxl_opnsense_client import Client

from .config import Config
from .log import quiet


@dataclass
class CaddyDomain:
    """Caddy reverse proxy domain configuration."""

    domain: str
    description: str = ""
    enabled: bool = True
    # Use the ACME DNS-01 challenge (needs a global os-caddy DNS provider + key).
    # Lets an internal/access-restricted domain obtain a trusted cert without any
    # inbound HTTP/TLS-ALPN validation. False = default ACME (HTTP-01/TLS-ALPN).
    # NOTE: os-caddy >= 2.0.0 only ships the Cloudflare provider, so this path is
    # of limited use. The TAPPaaS pattern (issue #254) is to use ``custom_certificate``
    # below to bind a refid from os-acme-client → OPNsense Trust, bypassing Caddy's
    # built-in ACME entirely for the DNS-01 case.
    dns_challenge: bool = False
    # Refid of an existing OPNsense Trust certificate (e.g. the wildcard issued by
    # os-acme-client) to use for this domain instead of letting Caddy fetch one.
    # Empty = Caddy auto-fetches via its built-in ACME (HTTP-01 path).
    custom_certificate: str = ""


@dataclass
class CaddyHandler:
    """Caddy reverse proxy handler configuration."""

    domain_uuid: str
    upstream_domain: str
    upstream_port: str = "80"
    description: str = ""
    enabled: bool = True
    # UUID of an os-caddy access list to attach (issue #206). Empty = unrestricted.
    access_list_uuid: str = ""
    # Reverse-proxy to an HTTPS upstream (e.g. the OPNsense GUI on :8443).
    upstream_tls: bool = False
    # Skip verification of the upstream's TLS cert (internal/self-signed backends).
    upstream_tls_skip_verify: bool = True
    # Force a specific HTTP version to the upstream (os-caddy "HttpVersion" field):
    # "" = default (offers HTTP/1.1 + HTTP/2); "http1"/"http2"/"http3". Use
    # "http1" for WebSocket apps behind a TLS upstream — otherwise Caddy
    # negotiates HTTP/2 with the upstream, which cannot carry a WebSocket Upgrade
    # and returns 500 (e.g. the UniFi OS console). (#339)
    upstream_http_version: str = ""
    # Force the upstream Host header to this value via a `header_up Host <value>`
    # os-caddy header attached to the handle. Empty = leave Caddy's default. Set
    # to the public domain so an app that validates a WebSocket's Origin against
    # the Host header (e.g. the UniFi OS console) sees Host == Origin instead of
    # the upstream's own hostname, which it 500s on. (#339)
    host_header: str = ""
    # Enable Caddy's per-handle forward_auth (issue #45). When the global
    # AuthProvider is set to Authentik (via identity install at Phase B), this
    # makes Caddy redirect unauthenticated requests through the Authentik
    # outpost before reverse-proxying to the upstream.
    forward_auth: bool = False
    # os-caddy handler directive: "reverse_proxy" (proxy to upstream_domain) or
    # "redir" (HTTP redirect to upstream_domain). For redir, the target scheme
    # comes from upstream_tls (https/http) and the path from to_path (issue #270).
    directive: str = "reverse_proxy"
    # ToPath: for redir, a fixed target path (empty → os-caddy uses "{uri}",
    # preserving the request path/query). For reverse_proxy, a rewrite path.
    to_path: str = ""
    # The request path this handle serves (os-caddy HandlePath, ADR-023 D4): a
    # Caddy path matcher such as /api/webhook/*. Empty: the catch-all handle.
    # HandleType stays `handle`, which keeps the path for the upstream.
    path: str = ""


@dataclass
class CaddyAccessList:
    """Caddy reverse-proxy access list (client-IP allow/deny, issue #206).

    With invert=False (default) os-caddy renders 'not <matcher> <clientIps>' →
    only the listed networks pass; every other source is aborted (allow-list).
    With invert=True the listed networks are blocked (deny-list).
    """

    name: str
    client_ips: list[str]
    invert: bool = False
    matcher: str = "remote_ip"          # remote_ip (direct peer) | client_ip
    response_code: int | None = None    # None → 'abort'; else 'respond <code>'
    response_message: str = ""
    description: str = ""


@dataclass
class CaddyDomainInfo:
    """Information about an existing Caddy domain."""

    uuid: str
    domain: str
    description: str
    enabled: bool

    @classmethod
    def from_api_response(cls, data: dict) -> "CaddyDomainInfo":
        """Create from OPNsense API search response row."""
        return cls(
            uuid=data.get("uuid", ""),
            domain=data.get("FromDomain", ""),
            description=data.get("description", ""),
            enabled=data.get("enabled") == "1",
        )


# OPNsense search endpoints return SELECT fields either as a plain string or as
# an option dict ({"http1": {"selected": 1}, ...}). HandleDirective already had
# to cope with both; HttpVersion and accesslist can arrive the same way, so the
# unwrapping lives in one place rather than three.
def _option_str(v: object) -> str:
    if isinstance(v, dict):
        return next(
            (k for k, o in v.items() if isinstance(o, dict) and o.get("selected") == 1),
            "",
        )
    return str(v) if v is not None else ""


@dataclass
class CaddyHandlerInfo:
    """Information about an existing Caddy handler."""

    uuid: str
    domain_uuid: str
    upstream_domain: str
    upstream_port: str
    description: str
    enabled: bool
    # "reverse_proxy" or "redir" (issue #270).
    directive: str = "reverse_proxy"
    # Applied settings the search response carries and this model used to drop,
    # so nothing downstream could verify them (#580). A handler reachable at the
    # right host:port can still be wrong in three ways — proxying to https:// a
    # port that speaks plain HTTP, negotiating an HTTP version the backend
    # cannot carry a WebSocket over (#339), or having lost the access list that
    # restricts it (#206) — and every one of those was invisible to the caller.
    upstream_tls: bool = False
    upstream_http_version: str = ""
    access_list_uuid: str = ""
    # Authentik forward-auth on this handle (identity:accessControl, #45).
    # Read so a reconcile can keep it: network:proxy rebuilt the handle without
    # it and left the module ungated until accessControl ran again (#806).
    forward_auth: bool = False
    # The handle's request path (ADR-023); empty for a catch-all.
    path: str = ""

    @classmethod
    def from_api_response(cls, data: dict) -> "CaddyHandlerInfo":
        """Create from OPNsense API search response row."""
        directive = data.get("HandleDirective", "")
        # The search endpoint may return the field as an OPNsense option dict
        # ({value: {selected: 1}, ...}) rather than a plain string.
        if isinstance(directive, dict):
            directive = next(
                (k for k, v in directive.items() if isinstance(v, dict) and v.get("selected") == 1),
                "reverse_proxy",
            )
        # searchHandle returns HttpTls as "0"/"1" and HttpVersion as a plain
        # string (verified against a live os-caddy 2.1.0). accesslist is the
        # UUID, empty when unrestricted.
        return cls(
            uuid=data.get("uuid", ""),
            domain_uuid=data.get("reverse", ""),
            upstream_domain=data.get("ToDomain", ""),
            upstream_port=data.get("ToPort", ""),
            description=data.get("description", ""),
            enabled=data.get("enabled") == "1",
            directive=directive or "reverse_proxy",
            upstream_tls=str(data.get("HttpTls", "")) == "1",
            upstream_http_version=_option_str(data.get("HttpVersion", "")),
            access_list_uuid=_option_str(data.get("accesslist", "")),
            forward_auth=str(data.get("ForwardAuth", "")) == "1",
            path=str(data.get("HandlePath", "") or ""),
        )


@dataclass
class CaddyAccessListInfo:
    """Information about an existing Caddy access list (issue #206).

    Every field `searchAccessList` returns (#696). This used to keep three of
    them, which left no way to read a list back: `add-accesslist` writes the
    whole object, so amending one meant knowing contents no command revealed —
    and the empty deny message nobody could see stayed empty because nobody
    could see it. The API hands all of this over in the search response, so
    keeping it costs nothing but the attributes.
    """

    uuid: str
    name: str
    description: str
    client_ips: list[str] = field(default_factory=list)
    invert: bool = False
    matcher: str = ""
    response_code: int | None = None
    response_message: str = ""

    @classmethod
    def from_api_response(cls, data: dict) -> "CaddyAccessListInfo":
        """Create from OPNsense API search response row."""
        raw_ips = data.get("clientIps", "") or ""
        raw_code = str(data.get("HttpResponseCode", "") or "").strip()
        return cls(
            uuid=data.get("uuid", ""),
            name=data.get("accesslistName", ""),
            description=data.get("description", ""),
            client_ips=[c.strip() for c in raw_ips.split(",") if c.strip()],
            invert=str(data.get("accesslistInvert", "")) in ("1", "true", "True"),
            # RequestMatcher comes back as a plain string here, unlike the
            # selected-option dicts some other Caddy fields use.
            matcher=_option_str(data.get("RequestMatcher", "")),
            response_code=int(raw_code) if raw_code.isdigit() else None,
            response_message=data.get("HttpResponseMessage", "") or "",
        )

    def to_access_list(self) -> "CaddyAccessList":
        """The writable form of this list, so a caller can amend one field.

        `setAccessList` replaces the whole object; without this a caller had to
        rebuild every field from somewhere else, which is how they got lost.
        """
        return CaddyAccessList(
            name=self.name,
            client_ips=list(self.client_ips),
            invert=self.invert,
            matcher=self.matcher or "remote_ip",
            response_code=self.response_code,
            response_message=self.response_message,
            description=self.description,
        )


class CaddyManager:
    """Manage Caddy reverse proxy on OPNsense."""

    def __init__(self, config: Config):
        self.config = config
        self._client: Client | None = None

    def _get_client_kwargs(self) -> dict:
        """Build client connection kwargs from config."""
        kwargs = {
            "firewall": self.config.firewall,
            "port": self.config.resolve_port(),
            "ssl_verify": self.config.ssl_verify,
            "debug": self.config.debug,
            "api_timeout": self.config.api_timeout,
            "api_retries": self.config.api_retries,
        }

        if self.config.credential_file:
            kwargs["credential_file"] = self.config.credential_file
        elif self.config.token and self.config.secret:
            kwargs["token"] = self.config.token
            kwargs["secret"] = self.config.secret

        if self.config.ssl_ca_file:
            kwargs["ssl_ca_file"] = self.config.ssl_ca_file

        return kwargs

    def connect(self) -> "CaddyManager":
        """Establish connection to OPNsense."""
        self._client = Client(**self._get_client_kwargs())
        return self

    def disconnect(self):
        """Close connection to OPNsense."""
        self._client = None

    def __enter__(self) -> "CaddyManager":
        return self.connect()

    def __exit__(self, exc_type, exc_val, exc_tb):
        self.disconnect()

    @property
    def client(self) -> Client:
        """Get the active client, raising if not connected."""
        if not self._client:
            raise RuntimeError("Not connected. Use connect() or context manager.")
        return self._client

    def test_connection(self) -> bool:
        """Test the connection to OPNsense."""
        return quiet(self.client.test)

    # =========================================================================
    # Raw API helpers
    # =========================================================================

    def _api_get(self, controller: str, command: str, url_params: list[str] | None = None) -> dict:
        """Execute a GET API call against the Caddy module."""
        params: dict = {
            "module": "caddy",
            "controller": controller,
            "command": command,
            "action": "get",
        }
        if url_params:
            params["params"] = url_params
        result = self.client.run_module("raw", params=params)
        return result.get("result", {}).get("response", {})

    def _api_post(
        self,
        controller: str,
        command: str,
        data: dict | None = None,
        url_params: list[str] | None = None,
    ) -> dict:
        """Execute a POST API call against the Caddy module."""
        params: dict = {
            "module": "caddy",
            "controller": controller,
            "command": command,
            "action": "post",
        }
        if data:
            params["data"] = data
        if url_params:
            params["params"] = url_params
        result = self.client.run_module("raw", params=params)
        return result.get("result", {}).get("response", {})

    # =========================================================================
    # Domain Operations
    # =========================================================================

    def list_domains(self, search: str = "") -> list[CaddyDomainInfo]:
        """List all Caddy reverse proxy domains.

        Args:
            search: Optional search string to filter results.

        Returns:
            List of CaddyDomainInfo objects.
        """
        response = self._api_get("ReverseProxy", "searchReverseProxy")
        rows = response.get("rows", [])

        domains = [CaddyDomainInfo.from_api_response(row) for row in rows]

        if search:
            search_lower = search.lower()
            domains = [
                d for d in domains
                if search_lower in d.domain.lower() or search_lower in d.description.lower()
            ]

        return domains

    def get_domain_by_name(self, domain_name: str) -> CaddyDomainInfo | None:
        """Find a domain by its FQDN.

        Args:
            domain_name: The domain name (e.g., "app.test.tapaas.org").

        Returns:
            CaddyDomainInfo if found, None otherwise.
        """
        for domain in self.list_domains():
            if domain.domain == domain_name:
                return domain
        return None

    def get_domain_certificate(self, domain_name: str) -> str | None:
        """The refid of the certificate ``domain_name`` is bound to: '' when it
        has none (Caddy gets its own over ACME), None when there is no such
        domain. Read from the domain's own record, where the field is an option
        list keyed by refid; the search listing renders it for display."""
        domain = self.get_domain_by_name(domain_name)
        if domain is None:
            return None
        response = self._api_get("ReverseProxy", "getReverseProxy", url_params=[domain.uuid])
        return _option_str((response.get("reverse") or {}).get("CustomCertificate", ""))

    def get_domain_by_description(self, description: str) -> CaddyDomainInfo | None:
        """Find a domain by its description.

        Args:
            description: The description to match exactly.

        Returns:
            CaddyDomainInfo if found, None otherwise.
        """
        for domain in self.list_domains():
            if domain.description == description:
                return domain
        return None

    def add_domain(self, domain: CaddyDomain) -> dict:
        """Add a new reverse proxy domain.

        Args:
            domain: Domain configuration.

        Returns:
            API response dict (contains 'uuid' on success).
        """
        data = {
            "reverse": {
                "enabled": "1" if domain.enabled else "0",
                "FromDomain": domain.domain,
                "description": domain.description,
                "DnsChallenge": "1" if domain.dns_challenge else "0",
                "CustomCertificate": domain.custom_certificate,
                # One access log per published name: CrowdSec on the firewall
                # reads them (#851).
                "AccessLog": "1",
            }
        }
        return self._api_post("ReverseProxy", "addReverseProxy", data)

    def rebind_certificate(self, old_refid: str, new_refid: str) -> list[str]:
        """Move every domain bound to ``old_refid`` onto ``new_refid`` (ADR-043).

        A domain's certificate changes when its environment's wildcard is replaced
        by another (a domain CA's for an ACME one, or a new issuer): all of the
        routes on it move together, or two certificates for one name are served.
        Returns the domains moved; the caller reconfigures and reloads Caddy."""
        moved: list[str] = []
        for row in self._api_get("ReverseProxy", "searchReverseProxy").get("rows", []):
            if row.get("CustomCertificate") != old_refid:
                continue
            data = {
                "reverse": {
                    "enabled": row.get("enabled", "1"),
                    "FromDomain": row.get("FromDomain", ""),
                    "description": row.get("description", ""),
                    "DnsChallenge": row.get("DnsChallenge", "0") if isinstance(row.get("DnsChallenge"), str) else "0",
                    "CustomCertificate": new_refid,
                    "AccessLog": "1",
                }
            }
            r = self._api_post("ReverseProxy", "setReverseProxy", data, url_params=[row.get("uuid", "")])
            if r.get("result") != "saved":
                raise RuntimeError(f"rebind {row.get('FromDomain')}: {r}")
            moved.append(row.get("FromDomain", ""))
        return moved

    def update_domain(self, uuid: str, domain: CaddyDomain) -> dict:
        """Update an existing reverse proxy domain.

        Args:
            uuid: UUID of the domain to update.
            domain: New domain configuration.

        Returns:
            API response dict.
        """
        data = {
            "reverse": {
                "enabled": "1" if domain.enabled else "0",
                "FromDomain": domain.domain,
                "description": domain.description,
                "DnsChallenge": "1" if domain.dns_challenge else "0",
                "CustomCertificate": domain.custom_certificate,
                "AccessLog": "1",
            }
        }
        return self._api_post("ReverseProxy", "setReverseProxy", data, url_params=[uuid])

    def delete_domain(self, uuid: str) -> dict:
        """Delete a reverse proxy domain.

        Args:
            uuid: UUID of the domain to delete.

        Returns:
            API response dict.
        """
        return self._api_post("ReverseProxy", "delReverseProxy", url_params=[uuid])

    # =========================================================================
    # Handler Operations
    # =========================================================================

    def list_handlers(self, search: str = "") -> list[CaddyHandlerInfo]:
        """List all Caddy reverse proxy handlers.

        Args:
            search: Optional search string to filter results.

        Returns:
            List of CaddyHandlerInfo objects.
        """
        response = self._api_get("ReverseProxy", "searchHandle")
        rows = response.get("rows", [])

        handlers = [CaddyHandlerInfo.from_api_response(row) for row in rows]

        if search:
            search_lower = search.lower()
            handlers = [
                h for h in handlers
                if search_lower in h.description.lower()
                or search_lower in h.upstream_domain.lower()
            ]

        return handlers

    def get_handler_by_description(self, description: str) -> CaddyHandlerInfo | None:
        """Find a handler by its description.

        Args:
            description: The description to match exactly.

        Returns:
            CaddyHandlerInfo if found, None otherwise.
        """
        for handler in self.list_handlers():
            if handler.description == description:
                return handler
        return None

    def _get_or_create_header(self, updown: str, htype: str, hvalue: str, description: str) -> str:
        """Return the uuid of a reverseproxy.header matching `description`,
        creating it (header_up/header_down <htype> <hvalue>) if absent. Headers
        are reusable objects referenced by a handle's `header` field."""
        resp = self._api_get("ReverseProxy", "searchHeader")
        for row in resp.get("rows", []):
            if row.get("description") == description:
                return row.get("uuid", "")
        data = {"header": {"HeaderUpDown": updown, "HeaderType": htype,
                           "HeaderValue": hvalue, "HeaderReplace": "", "description": description}}
        return self._api_post("ReverseProxy", "addHeader", data).get("uuid", "")

    # The header a gated handle carries (ADR-032 D1): Caddy removes the caller's
    # Authorization header before the app, so an app behind the Authentik gate
    # never sees the Authentik credential a machine caller sent to pass it. Only
    # the proxied request loses it — forward_auth still reads it.
    STRIP_AUTHORIZATION = "tappaas-strip-authorization"

    def _strip_authorization_header(self) -> str:
        return self._get_or_create_header("header_up", "-Authorization", "", self.STRIP_AUTHORIZATION)

    def _handle_header_field(self, handler: "CaddyHandler") -> str:
        """Comma-separated header-uuid list for the handle's `header` field: the
        optional host_header (`header_up Host <value>`), and on a gated handle
        (forward_auth) `header_up -Authorization`."""
        parts = []
        if handler.host_header:
            parts.append(self._get_or_create_header(
                "header_up", "Host", handler.host_header,
                f"tappaas-host-header:{handler.host_header}"))
        if handler.forward_auth:
            parts.append(self._strip_authorization_header())
        return ",".join(p for p in parts if p)

    def _handle_header_uuids(self, uuid: str) -> list[str]:
        """The header uuids a handle carries now (getHandle returns the field as
        an option dict, {uuid: {value, selected}})."""
        result = self.client.run_module("raw", params={
            "module": "caddy", "controller": "ReverseProxy", "command": "getHandle",
            "action": "get", "params": [uuid]})
        field = result.get("result", {}).get("response", {}).get("handle", {}).get("header", {})
        if isinstance(field, dict):
            return [k for k, v in field.items() if isinstance(v, dict) and v.get("selected") in (1, "1", True)]
        return [x for x in str(field or "").split(",") if x]

    def set_gate(self, on: bool, descriptions: list[str], prefix: str = "") -> int:
        """Turn Authentik forward-auth on or off on the handles named exactly in
        `descriptions`, or (with `prefix`) on the handle `prefix` and every
        `prefix <path>` handle. The handle's strip-Authorization header follows
        the gate; its other headers are kept. Returns how many handles changed.
        The caller reconfigures."""
        targets = [h for h in self.list_handlers()
                   if h.description in descriptions
                   or (prefix and (h.description == prefix or h.description.startswith(prefix + " ")))]
        if not targets:
            return 0
        strip = self._strip_authorization_header()
        changed = 0
        for h in targets:
            headers = [u for u in self._handle_header_uuids(h.uuid) if u != strip]
            if on:
                headers.append(strip)
            resp = self._api_post("ReverseProxy", "setHandle",
                                  {"handle": {"ForwardAuth": "1" if on else "0", "header": ",".join(headers)}},
                                  url_params=[h.uuid])
            if resp.get("result") not in ("saved", "ok"):
                raise RuntimeError(f"setHandle {h.description}: {resp}")
            changed += 1
        return changed

    def add_handler(self, handler: CaddyHandler) -> dict:
        """Add a new reverse proxy handler.

        Args:
            handler: Handler configuration.

        Returns:
            API response dict (contains 'uuid' on success).
        """
        data = {
            "handle": {
                "enabled": "1" if handler.enabled else "0",
                "reverse": handler.domain_uuid,
                "HandleType": "handle",
                "HandlePath": handler.path,
                "HandleDirective": handler.directive,
                "ToDomain": handler.upstream_domain,
                "ToPort": str(handler.upstream_port),
                "ToPath": handler.to_path,
                "HttpTls": "1" if handler.upstream_tls else "0",
                "HttpTlsInsecureSkipVerify": "1" if (handler.upstream_tls and handler.upstream_tls_skip_verify) else "0",
                "HttpVersion": handler.upstream_http_version,
                "header": self._handle_header_field(handler),
                "accesslist": handler.access_list_uuid,
                "description": handler.description,
                "ForwardAuth": "1" if handler.forward_auth else "0",
            }
        }
        return self._api_post("ReverseProxy", "addHandle", data)

    def update_handler(self, uuid: str, handler: CaddyHandler) -> dict:
        """Update an existing reverse proxy handler.

        Args:
            uuid: UUID of the handler to update.
            handler: New handler configuration.

        Returns:
            API response dict.
        """
        data = {
            "handle": {
                "enabled": "1" if handler.enabled else "0",
                "reverse": handler.domain_uuid,
                "HandleType": "handle",
                "HandlePath": handler.path,
                "HandleDirective": handler.directive,
                "ToDomain": handler.upstream_domain,
                "ToPort": str(handler.upstream_port),
                "ToPath": handler.to_path,
                "HttpTls": "1" if handler.upstream_tls else "0",
                "HttpTlsInsecureSkipVerify": "1" if (handler.upstream_tls and handler.upstream_tls_skip_verify) else "0",
                "HttpVersion": handler.upstream_http_version,
                "header": self._handle_header_field(handler),
                "accesslist": handler.access_list_uuid,
                "description": handler.description,
                "ForwardAuth": "1" if handler.forward_auth else "0",
            }
        }
        return self._api_post("ReverseProxy", "setHandle", data, url_params=[uuid])

    def delete_handler(self, uuid: str) -> dict:
        """Delete a reverse proxy handler.

        Args:
            uuid: UUID of the handler to delete.

        Returns:
            API response dict.
        """
        return self._api_post("ReverseProxy", "delHandle", url_params=[uuid])

    def prune_domains_by_description(
        self, description: str, keep_domain: str
    ) -> list[str]:
        """Delete stale routes sharing a description but not the kept FQDN.

        Both the domain and its handler carry the module description
        (``TAPPaaS: <module>``). On a domain change, network:proxy re-adds
        ``<svc>.<newdomain>`` but the old ``<svc>.<olddomain>`` route (same
        description, old FQDN) is otherwise orphaned (#474). This removes every
        domain with ``description`` whose FQDN != ``keep_domain``, along with any
        handler bound to it. Idempotent: returns the FQDNs removed (empty = none).
        """
        stale = [
            d
            for d in self.list_domains()
            if d.description == description and d.domain != keep_domain
        ]
        return self._delete_domains(stale)

    def prune_domains_by_description_prefix(
        self, description_prefix: str, keep_domains: list[str]
    ) -> list[str]:
        """Delete stale routes whose description starts with a prefix (#597).

        A module that publishes several hostnames (proxyRoutes) gives each extra
        route its own description ``TAPPaaS: <module>#<name>``. When a route is
        removed from the module JSON — or the whole module is deleted — its
        domain/handler must be swept even though no single exact description
        identifies "all of this module's routes". This removes every domain whose
        description starts with ``description_prefix`` and whose FQDN is not in
        ``keep_domains`` (the routes still declared), along with any handler bound
        to it. Idempotent: returns the FQDNs removed (empty = none).
        """
        keep = set(keep_domains)
        stale = [
            d
            for d in self.list_domains()
            if d.description.startswith(description_prefix) and d.domain not in keep
        ]
        return self._delete_domains(stale)

    def _delete_domains(self, stale: list["CaddyDomainInfo"]) -> list[str]:
        """Delete the given domains and any handler bound to them. Returns the
        FQDNs removed. Shared by the prune-by-description and -prefix paths."""
        if not stale:
            return []
        handlers = self.list_handlers()
        removed: list[str] = []
        for d in stale:
            for h in handlers:
                if h.domain_uuid == d.uuid:
                    self.delete_handler(h.uuid)
            self.delete_domain(d.uuid)
            removed.append(d.domain)
        return removed

    # =========================================================================
    # Access List Operations (issue #206)
    # =========================================================================

    def list_access_lists(self) -> list[CaddyAccessListInfo]:
        """List all Caddy reverse-proxy access lists."""
        response = self._api_get("ReverseProxy", "searchAccessList")
        rows = response.get("rows", [])
        return [CaddyAccessListInfo.from_api_response(row) for row in rows]

    def get_access_list_by_name(self, name: str) -> CaddyAccessListInfo | None:
        """Find an access list by its name (exact match)."""
        for al in self.list_access_lists():
            if al.name == name:
                return al
        return None

    def _access_list_data(self, al: CaddyAccessList) -> dict:
        return {
            "accesslist": {
                "accesslistName": al.name,
                "clientIps": ",".join(al.client_ips),
                "accesslistInvert": "1" if al.invert else "0",
                "RequestMatcher": al.matcher,
                "HttpResponseCode": str(al.response_code) if al.response_code else "",
                "HttpResponseMessage": al.response_message,
                "description": al.description,
            }
        }

    def add_access_list(self, al: CaddyAccessList) -> dict:
        """Create a new access list. Returns API response (contains 'uuid')."""
        return self._api_post("ReverseProxy", "addAccessList", self._access_list_data(al))

    def update_access_list(self, uuid: str, al: CaddyAccessList) -> dict:
        """Update an existing access list."""
        return self._api_post("ReverseProxy", "setAccessList", self._access_list_data(al), url_params=[uuid])

    def delete_access_list(self, uuid: str) -> dict:
        """Delete an access list by UUID."""
        return self._api_post("ReverseProxy", "delAccessList", url_params=[uuid])

    # =========================================================================
    # Service Operations
    # =========================================================================

    def reconfigure(self) -> dict:
        """Reconfigure Caddy (regenerate Caddyfile and reload).

        Returns:
            API response dict.
        """
        return self._api_post("service", "reconfigure")

    def service_status(self) -> dict:
        """Return the caddy service runtime status, e.g. ``{"status": "running"}``.

        Unlike reconfigure()'s response — which reports only that the API
        ACCEPTED the request — this reflects whether the caddy daemon is actually
        up. A refused Caddyfile leaves reconfigure returning ok while the service
        stays stopped, taking every proxied vhost offline (#589). Reads
        ``GET /api/caddy/service/status``.
        """
        return self._api_get("service", "status")

    def is_running(self) -> bool:
        """True iff the caddy service reports status 'running'."""
        return str(self.service_status().get("status", "")).lower() == "running"
