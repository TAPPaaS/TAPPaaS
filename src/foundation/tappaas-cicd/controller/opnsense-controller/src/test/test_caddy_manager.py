"""Unit tests for caddy_manager — focused on the issue #254 CustomCertificate path.

The TAPPaaS proxy:install/update-service.sh reads ``tappaas.tlsCertRefid`` from
configuration.json and passes it to ``caddy-manager add-domain
--custom-certificate <refid>``, which must land on the OPNsense reverseproxy
entry's ``CustomCertificate`` field so Caddy serves the wildcard cert from
OPNsense Trust instead of fetching its own.
"""

from __future__ import annotations

import unittest
from unittest.mock import MagicMock

from opnsense_controller.caddy_manager import (
    CaddyAccessList,
    CaddyAccessListInfo,
    CaddyDomain,
    CaddyManager,
)


def _make_manager(captured: list) -> CaddyManager:
    mgr = CaddyManager(config=MagicMock())
    mgr._client = MagicMock()  # noqa: SLF001

    def run_module(_module, **kwargs):
        params = kwargs.get("params", {})
        captured.append({
            "controller": params.get("controller"),
            "command": params.get("command"),
            "data": params.get("data"),
            "url_params": params.get("params"),
        })
        return {"result": {"response": {"uuid": "REVUUID"}}}

    mgr._client.run_module.side_effect = run_module  # noqa: SLF001
    return mgr


class TestAddDomainCustomCertificate(unittest.TestCase):
    def test_custom_certificate_lands_on_body(self):
        captured: list = []
        mgr = _make_manager(captured)
        mgr.add_domain(CaddyDomain(
            domain="tenant1.test2.tapaas.org",
            description="PoC",
            custom_certificate="REFID123",
        ))
        body = captured[-1]["data"]
        self.assertEqual(captured[-1]["controller"], "ReverseProxy")
        self.assertEqual(captured[-1]["command"], "addReverseProxy")
        self.assertEqual(body["reverse"]["FromDomain"], "tenant1.test2.tapaas.org")
        self.assertEqual(body["reverse"]["CustomCertificate"], "REFID123")
        # http-01 path: when no refid is set, CustomCertificate is empty so
        # Caddy keeps auto-fetching via its built-in ACME.

    def test_empty_custom_certificate_means_caddy_acme(self):
        captured: list = []
        mgr = _make_manager(captured)
        mgr.add_domain(CaddyDomain(domain="public.example.org"))  # http01 path
        body = captured[-1]["data"]
        self.assertEqual(body["reverse"]["CustomCertificate"], "")

    def test_update_domain_propagates_custom_certificate(self):
        captured: list = []
        mgr = _make_manager(captured)
        mgr.update_domain("U1", CaddyDomain(
            domain="tenant1.test2.tapaas.org",
            custom_certificate="NEWREFID",
        ))
        self.assertEqual(captured[-1]["command"], "setReverseProxy")
        self.assertEqual(captured[-1]["url_params"], ["U1"])
        self.assertEqual(captured[-1]["data"]["reverse"]["CustomCertificate"], "NEWREFID")


class TestAddHandlerForwardAuth(unittest.TestCase):
    """The forward_auth flag must land on the handle body as ForwardAuth (issue #45)."""

    def test_forward_auth_true_lands_on_body(self):
        captured: list = []
        mgr = _make_manager(captured)
        from opnsense_controller.caddy_manager import CaddyHandler  # noqa: PLC0415
        mgr.add_handler(CaddyHandler(
            domain_uuid="DOMAIN-UUID",
            upstream_domain="openwebui.srvWork.internal",
            upstream_port="8080",
            description="TAPPaaS: openwebui",
            forward_auth=True,
        ))
        body = captured[-1]["data"]["handle"]
        self.assertEqual(body["ForwardAuth"], "1")
        self.assertEqual(captured[-1]["command"], "addHandle")

    def test_forward_auth_default_off(self):
        captured: list = []
        mgr = _make_manager(captured)
        from opnsense_controller.caddy_manager import CaddyHandler  # noqa: PLC0415
        mgr.add_handler(CaddyHandler(
            domain_uuid="D",
            upstream_domain="x", upstream_port="80",
            description="Plain handler",
        ))
        self.assertEqual(captured[-1]["data"]["handle"]["ForwardAuth"], "0")


class TestPruneDomainsByDescription(unittest.TestCase):
    """Stale <svc>.<olddomain> cleanup on a domain change (#474)."""

    def _mgr(self, domains, handlers):
        from opnsense_controller.caddy_manager import (  # noqa: PLC0415
            CaddyDomainInfo,
            CaddyHandlerInfo,
        )
        mgr = CaddyManager(config=MagicMock())
        mgr._client = MagicMock()  # noqa: SLF001
        mgr.list_domains = MagicMock(  # noqa: SLF001
            return_value=[CaddyDomainInfo(*d) for d in domains]
        )
        mgr.list_handlers = MagicMock(  # noqa: SLF001
            return_value=[CaddyHandlerInfo(**h) for h in handlers]
        )
        mgr.delete_domain = MagicMock(return_value={"result": "deleted"})  # noqa: SLF001
        mgr.delete_handler = MagicMock(return_value={"result": "deleted"})  # noqa: SLF001
        return mgr

    def _handler(self, uuid, domain_uuid, description):
        return dict(
            uuid=uuid, domain_uuid=domain_uuid, upstream_domain="u",
            upstream_port="80", description=description, enabled=True,
        )

    def test_removes_only_stale_same_description(self):
        mgr = self._mgr(
            domains=[
                ("OLD", "app.old.example", "TAPPaaS: app", True),
                ("NEW", "app.new.example", "TAPPaaS: app", True),
                ("OTH", "other.new.example", "TAPPaaS: other", True),
            ],
            handlers=[
                self._handler("HOLD", "OLD", "TAPPaaS: app"),
                self._handler("HNEW", "NEW", "TAPPaaS: app"),
            ],
        )
        removed = mgr.prune_domains_by_description("TAPPaaS: app", "app.new.example")
        self.assertEqual(removed, ["app.old.example"])
        mgr.delete_domain.assert_called_once_with("OLD")   # not NEW, not OTH
        mgr.delete_handler.assert_called_once_with("HOLD")  # the old domain's handler

    def test_noop_when_only_current_present(self):
        mgr = self._mgr(
            domains=[("NEW", "app.new.example", "TAPPaaS: app", True)],
            handlers=[self._handler("HNEW", "NEW", "TAPPaaS: app")],
        )
        self.assertEqual(
            mgr.prune_domains_by_description("TAPPaaS: app", "app.new.example"), []
        )
        mgr.delete_domain.assert_not_called()
        mgr.delete_handler.assert_not_called()


class TestPruneDomainsByDescriptionPrefix(unittest.TestCase):
    """Sweep of removed proxyRoutes by description prefix (#597)."""

    def _mgr(self, domains, handlers):
        from opnsense_controller.caddy_manager import (  # noqa: PLC0415
            CaddyDomainInfo,
            CaddyHandlerInfo,
        )
        mgr = CaddyManager(config=MagicMock())
        mgr._client = MagicMock()  # noqa: SLF001
        mgr.list_domains = MagicMock(  # noqa: SLF001
            return_value=[CaddyDomainInfo(*d) for d in domains]
        )
        mgr.list_handlers = MagicMock(  # noqa: SLF001
            return_value=[CaddyHandlerInfo(**h) for h in handlers]
        )
        mgr.delete_domain = MagicMock(return_value={"result": "deleted"})  # noqa: SLF001
        mgr.delete_handler = MagicMock(return_value={"result": "deleted"})  # noqa: SLF001
        return mgr

    def _handler(self, uuid, domain_uuid, description):
        return dict(
            uuid=uuid, domain_uuid=domain_uuid, upstream_domain="u",
            upstream_port="80", description=description, enabled=True,
        )

    def test_removes_only_undeclared_routes(self):
        # app declares routes admin + metrics; a stale 'old' route lingers and
        # must go. The primary 'TAPPaaS: app' (no '#') is NOT matched by the
        # prefix, and another module's route is untouched.
        mgr = self._mgr(
            domains=[
                ("PRI", "app.example", "TAPPaaS: app", True),
                ("ADM", "admin.example", "TAPPaaS: app#admin", True),
                ("MET", "metrics.example", "TAPPaaS: app#metrics", True),
                ("OLD", "old.example", "TAPPaaS: app#old", True),
                ("OTH", "x.example", "TAPPaaS: other#admin", True),
            ],
            handlers=[
                self._handler("HOLD", "OLD", "TAPPaaS: app#old"),
                self._handler("HADM", "ADM", "TAPPaaS: app#admin"),
            ],
        )
        removed = mgr.prune_domains_by_description_prefix(
            "TAPPaaS: app#", ["admin.example", "metrics.example"]
        )
        self.assertEqual(removed, ["old.example"])
        mgr.delete_domain.assert_called_once_with("OLD")
        mgr.delete_handler.assert_called_once_with("HOLD")

    def test_removes_all_routes_when_keep_empty(self):
        # delete-service passes no keeps: every '#' route of the module goes,
        # the primary stays (not matched by the '#' prefix).
        mgr = self._mgr(
            domains=[
                ("PRI", "app.example", "TAPPaaS: app", True),
                ("ADM", "admin.example", "TAPPaaS: app#admin", True),
            ],
            handlers=[self._handler("HADM", "ADM", "TAPPaaS: app#admin")],
        )
        removed = mgr.prune_domains_by_description_prefix("TAPPaaS: app#", [])
        self.assertEqual(removed, ["admin.example"])
        mgr.delete_domain.assert_called_once_with("ADM")

    def test_noop_when_all_declared(self):
        mgr = self._mgr(
            domains=[("ADM", "admin.example", "TAPPaaS: app#admin", True)],
            handlers=[self._handler("HADM", "ADM", "TAPPaaS: app#admin")],
        )
        self.assertEqual(
            mgr.prune_domains_by_description_prefix("TAPPaaS: app#", ["admin.example"]),
            [],
        )
        mgr.delete_domain.assert_not_called()
        mgr.delete_handler.assert_not_called()



# ─────────────────────────────────────────────────────────────────────────────
# Access lists (issue #206 wiring, #696 message + read path)
# ─────────────────────────────────────────────────────────────────────────────
#
# None of this was covered, which is how a field serialised by the manager and
# accepted by OPNsense stayed empty on every list on every estate: nothing
# joined the CLI to the manager, and nothing read a list back to notice.


def _al_row(**over) -> dict:
    """A searchAccessList row in the shape a live os-caddy 2.1.0 returns."""
    row = {
        "uuid": "AL-UUID",
        "accesslistName": "tappaas-network",
        "clientIps": "10.0.0.0/24,10.2.10.0/24",
        "accesslistInvert": "0",
        "HttpResponseCode": "403",
        "HttpResponseMessage": "",
        "RequestMatcher": "remote_ip",
        "description": "TAPPaaS: network (allowed zones)",
    }
    row.update(over)
    return row


class TestPruneAccessLists(unittest.TestCase):
    """Per-route access lists no longer declared are pruned (ADR-023 D4, #643)."""

    def _mgr(self, names):
        mgr = CaddyManager(config=MagicMock())
        mgr._client = MagicMock()  # noqa: SLF001
        lists = []
        for i, n in enumerate(names):
            al = MagicMock()
            al.name, al.uuid = n, f"U{i}"
            lists.append(al)
        mgr.list_access_lists = MagicMock(return_value=lists)  # noqa: SLF001
        mgr.delete_access_list = MagicMock(return_value={"result": "deleted"})  # noqa: SLF001
        return mgr

    def test_prunes_only_undeclared_route_lists(self):
        from opnsense_controller.caddy_cli import prune_access_lists_cmd  # noqa: PLC0415
        mgr = self._mgr(["tappaas-hass", "tappaas-hass#hooks", "tappaas-hass#old", "tappaas-hass-x#a", "tappaas-other#b"])
        self.assertTrue(prune_access_lists_cmd(mgr, "tappaas-hass#", ["tappaas-hass#hooks"]))
        deleted = [c.args[0] for c in mgr.delete_access_list.call_args_list]
        self.assertEqual(deleted, ["U2"])  # only tappaas-hass#old: not the primary, not hass-x, not other

    def test_empty_prefix_is_refused(self):
        from opnsense_controller.caddy_cli import prune_access_lists_cmd  # noqa: PLC0415
        mgr = self._mgr(["tappaas-hass"])
        self.assertFalse(prune_access_lists_cmd(mgr, "", []))
        mgr.delete_access_list.assert_not_called()

    def test_check_mode_deletes_nothing(self):
        from opnsense_controller.caddy_cli import prune_access_lists_cmd  # noqa: PLC0415
        mgr = self._mgr(["tappaas-hass#old"])
        self.assertTrue(prune_access_lists_cmd(mgr, "tappaas-hass#", [], check_mode=True))
        mgr.delete_access_list.assert_not_called()


class TestAccessListMessage(unittest.TestCase):
    def test_message_reaches_the_api_body(self):
        captured: list = []
        mgr = _make_manager(captured)
        mgr.add_access_list(CaddyAccessList(
            name="tappaas-network", client_ips=["10.0.0.0/24"],
            response_code=403, response_message="Restricted to approved networks.",
        ))
        body = captured[-1]["data"]["accesslist"]
        self.assertEqual(body["HttpResponseMessage"], "Restricted to approved networks.")
        self.assertEqual(body["HttpResponseCode"], "403")

    def test_cli_passes_message_through(self):
        # The join that did not exist: add_access_list_cmd built a
        # CaddyAccessList without the field, so it was always "".
        from opnsense_controller.caddy_cli import add_access_list_cmd  # noqa: PLC0415
        mgr = MagicMock()
        mgr.get_access_list_by_name.return_value = None
        mgr.add_access_list.return_value = {"uuid": "NEW"}
        self.assertTrue(add_access_list_cmd(
            mgr, "tappaas-network", "10.0.0.0/24", response_code=403,
            message="Restricted to approved networks.",
        ))
        self.assertEqual(
            mgr.add_access_list.call_args[0][0].response_message,
            "Restricted to approved networks.",
        )

    def test_cli_keeps_the_message_on_update_too(self):
        # add-accesslist rewrites the whole object on every converge, so an
        # update that dropped the text would wipe it once a sweep.
        from opnsense_controller.caddy_cli import add_access_list_cmd  # noqa: PLC0415
        mgr = MagicMock()
        mgr.get_access_list_by_name.return_value = CaddyAccessListInfo(
            uuid="AL-UUID", name="tappaas-network", description="",
        )
        mgr.update_access_list.return_value = {"result": "saved"}
        self.assertTrue(add_access_list_cmd(
            mgr, "tappaas-network", "10.0.0.0/24", response_code=403, message="Explained.",
        ))
        self.assertEqual(mgr.update_access_list.call_args[0][0], "AL-UUID")
        self.assertEqual(mgr.update_access_list.call_args[0][1].response_message, "Explained.")

    def test_message_without_response_code_is_refused(self):
        # 'abort' closes the connection, so a body would be silently dropped.
        from opnsense_controller.caddy_cli import add_access_list_cmd  # noqa: PLC0415
        mgr = MagicMock()
        self.assertFalse(add_access_list_cmd(
            mgr, "al", "10.0.0.0/24", message="never delivered",
        ))
        mgr.add_access_list.assert_not_called()


class TestAccessListInfoParse(unittest.TestCase):
    def test_every_stored_field_survives_the_parse(self):
        al = CaddyAccessListInfo.from_api_response(
            _al_row(HttpResponseMessage="Approved networks only.")
        )
        self.assertEqual(al.name, "tappaas-network")
        self.assertEqual(al.client_ips, ["10.0.0.0/24", "10.2.10.0/24"])
        self.assertFalse(al.invert)
        self.assertEqual(al.matcher, "remote_ip")
        self.assertEqual(al.response_code, 403)
        self.assertEqual(al.response_message, "Approved networks only.")

    def test_an_empty_message_parses_as_empty_not_missing(self):
        al = CaddyAccessListInfo.from_api_response(_al_row())
        self.assertEqual(al.response_message, "")
        self.assertEqual(al.response_code, 403)

    def test_abort_lists_have_no_response_code(self):
        al = CaddyAccessListInfo.from_api_response(_al_row(HttpResponseCode=""))
        self.assertIsNone(al.response_code)

    def test_invert_and_option_dict_matcher(self):
        al = CaddyAccessListInfo.from_api_response(_al_row(
            accesslistInvert="1",
            RequestMatcher={"client_ip": {"selected": 1}, "remote_ip": {"selected": 0}},
        ))
        self.assertTrue(al.invert)
        self.assertEqual(al.matcher, "client_ip")

    def test_round_trip_preserves_the_object(self):
        # Reading a list and writing it back unchanged must not lose a field —
        # that is what makes "amend one setting" possible at all.
        captured: list = []
        mgr = _make_manager(captured)
        info = CaddyAccessListInfo.from_api_response(_al_row(HttpResponseMessage="Keep me."))
        mgr.update_access_list(info.uuid, info.to_access_list())
        body = captured[-1]["data"]["accesslist"]
        self.assertEqual(body["clientIps"], "10.0.0.0/24,10.2.10.0/24")
        self.assertEqual(body["HttpResponseMessage"], "Keep me.")
        self.assertEqual(body["HttpResponseCode"], "403")
        self.assertEqual(body["RequestMatcher"], "remote_ip")
        self.assertEqual(body["accesslistInvert"], "0")


if __name__ == "__main__":
    unittest.main()


class TestHandlerInfoAppliedSettings(unittest.TestCase):
    """The search row carries the applied settings; the model used to drop them (#580).

    A handler on the right host:port can still be proxying to https:// a port
    that speaks plain HTTP — which serves an index fine and 404s the payload —
    and while CaddyHandlerInfo discarded HttpTls no verifier could see it.
    Field names/shapes below are the ones a live os-caddy 2.1.0 searchHandle
    returns.
    """

    def _row(self, **over):
        row = {
            "uuid": "u1", "reverse": "d1", "ToDomain": "app.srv.internal",
            "ToPort": "80", "description": "TAPPaaS: app", "enabled": "1",
            "HandleDirective": "reverse_proxy", "HttpTls": "0",
            "HttpVersion": "", "accesslist": "",
        }
        row.update(over)
        return row

    def test_http_tls_flag_is_read(self):
        from opnsense_controller.caddy_manager import CaddyHandlerInfo  # noqa: PLC0415
        self.assertTrue(CaddyHandlerInfo.from_api_response(self._row(HttpTls="1")).upstream_tls)
        self.assertFalse(CaddyHandlerInfo.from_api_response(self._row(HttpTls="0")).upstream_tls)

    def test_absent_http_tls_is_not_tls(self):
        from opnsense_controller.caddy_manager import CaddyHandlerInfo  # noqa: PLC0415
        row = self._row()
        del row["HttpTls"]
        self.assertFalse(CaddyHandlerInfo.from_api_response(row).upstream_tls)

    def test_option_dict_fields_are_unwrapped(self):
        # OPNsense returns SELECT fields either as a plain string or as an
        # option dict; HttpVersion and accesslist can arrive either way.
        from opnsense_controller.caddy_manager import CaddyHandlerInfo  # noqa: PLC0415
        info = CaddyHandlerInfo.from_api_response(
            self._row(HttpVersion={"http1": {"selected": 1}, "http2": {"selected": 0}})
        )
        self.assertEqual(info.upstream_http_version, "http1")

    def test_access_list_uuid_is_read(self):
        from opnsense_controller.caddy_manager import CaddyHandlerInfo  # noqa: PLC0415
        self.assertEqual(
            CaddyHandlerInfo.from_api_response(self._row(accesslist="acl-uuid")).access_list_uuid,
            "acl-uuid",
        )


class TestReconcileKeepsForwardAuth(unittest.TestCase):
    """A handle reconcile must not switch Authentik forward-auth off (#806).

    network:proxy re-applies the handle on every update without --forward-auth;
    writing ForwardAuth=0 left the module ungated from that reconfigure until
    identity:accessControl turned it back on later in the same update.
    """

    def _reconcile(self, existing_fa: bool, flag: bool):
        from opnsense_controller import caddy_cli  # noqa: PLC0415
        from opnsense_controller.caddy_manager import CaddyHandlerInfo  # noqa: PLC0415
        mgr = MagicMock()
        mgr.get_domain_by_name.return_value = MagicMock(uuid="d1")
        mgr.get_handler_by_description.return_value = CaddyHandlerInfo(
            uuid="h1", domain_uuid="d1", upstream_domain="jellyfin.srv.internal",
            upstream_port="8096", description="TAPPaaS: jellyfin", enabled=True,
            forward_auth=existing_fa)
        mgr.update_handler.return_value = {"result": "saved"}
        self.assertTrue(caddy_cli.add_handler(
            mgr, "jellyfin.example.org", upstream="jellyfin.srv.internal", port="8096",
            description="TAPPaaS: jellyfin", forward_auth=flag, preserve_host=True))
        return mgr.update_handler.call_args[0][1]

    def test_reconcile_keeps_an_existing_gate(self):
        self.assertTrue(self._reconcile(existing_fa=True, flag=False).forward_auth)

    def test_reconcile_of_an_ungated_handle_stays_ungated(self):
        self.assertFalse(self._reconcile(existing_fa=False, flag=False).forward_auth)

    def test_flag_turns_the_gate_on(self):
        self.assertTrue(self._reconcile(existing_fa=False, flag=True).forward_auth)

    def test_preserve_host_reaches_the_handle(self):
        self.assertEqual(self._reconcile(existing_fa=True, flag=False).host_header,
                         "jellyfin.example.org")

    def test_forward_auth_is_read_from_the_search_row(self):
        from opnsense_controller.caddy_manager import CaddyHandlerInfo  # noqa: PLC0415
        row = {"uuid": "u", "reverse": "d", "ToDomain": "x", "ToPort": "1",
               "description": "TAPPaaS: x", "enabled": "1", "ForwardAuth": "1"}
        self.assertTrue(CaddyHandlerInfo.from_api_response(row).forward_auth)
        row["ForwardAuth"] = "0"
        self.assertFalse(CaddyHandlerInfo.from_api_response(row).forward_auth)


class TestPathHandles(unittest.TestCase):
    """ADR-023 D4: a path handle carries HandlePath; its gate is the route's,
    copied from the catch-all, or off on purpose (identityGate false)."""

    def _run(self, *, existing_fa=None, catchall_fa=False, **kw):
        from opnsense_controller import caddy_cli  # noqa: PLC0415
        mgr = MagicMock()
        mgr.get_domain_by_name.return_value = MagicMock(uuid="D1")
        mgr.get_access_list_by_name.return_value = MagicMock(uuid="AL")
        catchall = MagicMock(forward_auth=catchall_fa)
        path_handle = None if existing_fa is None else MagicMock(uuid="H2", forward_auth=existing_fa)
        mgr.get_handler_by_description.side_effect = (
            lambda d: catchall if d == "TAPPaaS: hass" else path_handle)
        mgr.add_handler.return_value = {"uuid": "NEW"}
        mgr.update_handler.return_value = {"result": "saved"}
        self.assertTrue(caddy_cli.add_handler(mgr, "hass.example", "hass.srv.internal", "8123",
                                              "TAPPaaS: hass /api/webhook/*", **kw))
        call = mgr.add_handler.call_args or mgr.update_handler.call_args
        return call.args[-1]

    def test_path_is_sent(self):
        h = self._run(path="/api/webhook/*")
        self.assertEqual(h.path, "/api/webhook/*")

    def test_gate_copied_from_the_catch_all(self):
        self.assertTrue(self._run(path="/a", forward_auth_like="TAPPaaS: hass", catchall_fa=True).forward_auth)
        self.assertFalse(self._run(path="/a", forward_auth_like="TAPPaaS: hass", catchall_fa=False).forward_auth)

    def test_copy_overrides_a_stale_gate_on_update(self):
        # The route was ungated since: the path handle must follow, not keep its old "on".
        h = self._run(path="/a", forward_auth_like="TAPPaaS: hass", catchall_fa=False, existing_fa=True)
        self.assertFalse(h.forward_auth)

    def test_no_forward_auth_turns_it_off_even_if_on(self):
        self.assertFalse(self._run(path="/a", no_forward_auth=True, existing_fa=True).forward_auth)

    def test_payload_carries_handle_path(self):
        from opnsense_controller.caddy_manager import CaddyHandler  # noqa: PLC0415
        mgr = CaddyManager(config=MagicMock())
        mgr._api_post = MagicMock(return_value={"uuid": "X"})  # noqa: SLF001
        mgr.add_handler(CaddyHandler(domain_uuid="D", upstream_domain="u", upstream_port="80", path="/hook/*"))
        data = mgr._api_post.call_args.args[2]  # noqa: SLF001
        self.assertEqual(data["handle"]["HandlePath"], "/hook/*")
        self.assertEqual(data["handle"]["HandleType"], "handle")


class TestPruneHandlers(unittest.TestCase):
    """Path handles no longer declared are pruned; never the catch-all (ADR-023 D4)."""

    def test_prunes_only_undeclared_path_handles(self):
        from opnsense_controller.caddy_cli import prune_handlers_cmd  # noqa: PLC0415
        mgr = MagicMock()
        rows = []
        for i, d in enumerate(["TAPPaaS: hass", "TAPPaaS: hass /api/webhook/*", "TAPPaaS: hass /old",
                               "TAPPaaS: hass#r /x", "TAPPaaS: hassx /y"]):
            m = MagicMock(); m.description, m.uuid = d, f"H{i}"; rows.append(m)
        mgr.list_handlers.return_value = rows
        mgr.delete_handler.return_value = {"result": "deleted"}
        self.assertTrue(prune_handlers_cmd(mgr, "TAPPaaS: hass ", ["TAPPaaS: hass /api/webhook/*"]))
        self.assertEqual([c.args[0] for c in mgr.delete_handler.call_args_list], ["H2"])

    def test_blank_prefix_is_refused(self):
        from opnsense_controller.caddy_cli import prune_handlers_cmd  # noqa: PLC0415
        mgr = MagicMock()
        self.assertFalse(prune_handlers_cmd(mgr, "  ", []))
        mgr.delete_handler.assert_not_called()


class TestListAllRendersScheme(unittest.TestCase):
    """`list` is the state source every verifier greps, so it must show the scheme."""

    def _mgr(self, handlers, access_lists=None):
        from opnsense_controller.caddy_manager import (  # noqa: PLC0415
            CaddyDomainInfo,
            CaddyHandlerInfo,
        )
        mgr = CaddyManager(config=MagicMock())
        mgr._client = MagicMock()  # noqa: SLF001
        mgr.list_domains = MagicMock(  # noqa: SLF001
            return_value=[CaddyDomainInfo("d1", "app.example.org", "TAPPaaS: app", True)]
        )
        mgr.list_handlers = MagicMock(return_value=handlers)  # noqa: SLF001
        mgr.list_access_lists = MagicMock(return_value=access_lists or [])  # noqa: SLF001
        return mgr

    def _handler(self, **over):
        from opnsense_controller.caddy_manager import CaddyHandlerInfo  # noqa: PLC0415
        kw = dict(
            uuid="u1", domain_uuid="d1", upstream_domain="app.srv.internal",
            upstream_port="80", description="TAPPaaS: app", enabled=True,
        )
        kw.update(over)
        return CaddyHandlerInfo(**kw)

    def _render(self, handler, access_lists=None):
        from opnsense_controller.caddy_cli import list_all  # noqa: PLC0415
        import io as _io, contextlib  # noqa: PLC0415
        buf = _io.StringIO()
        with contextlib.redirect_stdout(buf):
            list_all(self._mgr([handler], access_lists))
        return buf.getvalue()

    def test_json_carries_every_field(self):
        # network-manager report (ADR-040) reads the routes from `list --json`.
        import json as _json, io as _io, contextlib  # noqa: PLC0415
        from opnsense_controller.caddy_cli import list_all  # noqa: PLC0415
        buf = _io.StringIO()
        with contextlib.redirect_stdout(buf):
            list_all(self._mgr([self._handler(forward_auth=True, path="/api")]), as_json=True)
        doc = _json.loads(buf.getvalue())
        self.assertEqual(doc["domains"][0]["domain"], "app.example.org")
        self.assertTrue(doc["handlers"][0]["forward_auth"])
        self.assertEqual(doc["handlers"][0]["path"], "/api")
        self.assertEqual(doc["accessLists"], [])

    def test_plain_upstream_renders_http(self):
        self.assertIn("-> http://app.srv.internal:80", self._render(self._handler()))

    def test_tls_upstream_renders_https(self):
        self.assertIn(
            "-> https://app.srv.internal:80",
            self._render(self._handler(upstream_tls=True)),
        )

    def test_flags_mark_http_version_and_access_list(self):
        # The flag NAMES the list (#696): "acl" alone said access was
        # restricted but not to what, and nothing else printed the list at all.
        out = self._render(
            self._handler(upstream_http_version="http1", access_list_uuid="acl-uuid"),
            [CaddyAccessListInfo(uuid="acl-uuid", name="tappaas-app", description="",
                                 client_ips=["10.0.0.0/24"], matcher="remote_ip",
                                 response_code=403, response_message="Explained.")],
        )
        self.assertIn("[http1 acl:tappaas-app]", out)

    def test_an_attached_list_that_no_longer_exists_is_marked(self):
        out = self._render(self._handler(access_list_uuid="ghost"))
        self.assertIn("acl:<unknown>", out)

    def test_access_lists_are_printed_with_their_networks(self):
        out = self._render(
            self._handler(access_list_uuid="acl-uuid"),
            [CaddyAccessListInfo(uuid="acl-uuid", name="tappaas-app", description="",
                                 client_ips=["10.0.0.0/24", "10.2.10.0/24"],
                                 matcher="remote_ip", response_code=403,
                                 response_message="Explained.")],
        )
        self.assertIn("Access lists (1):", out)
        self.assertIn("10.0.0.0/24,10.2.10.0/24", out)
        self.assertIn("message: Explained.", out)

    def test_an_empty_message_is_called_out_as_a_blank_page(self):
        # The whole point: an operator must be able to SEE that a list denies
        # with nothing in the body.
        out = self._render(
            self._handler(access_list_uuid="acl-uuid"),
            [CaddyAccessListInfo(uuid="acl-uuid", name="tappaas-app", description="",
                                 client_ips=["10.0.0.0/24"], matcher="remote_ip",
                                 response_code=403, response_message="")],
        )
        self.assertIn("blank page", out)


class TestServiceStatusProbe(unittest.TestCase):
    """#589 — a reconfigure that leaves the service stopped must fail, not
    report success, and the service state must be queryable on demand."""

    def test_service_status_reads_get_service_status(self):
        captured: list = []
        mgr = CaddyManager(config=MagicMock())
        mgr._client = MagicMock()  # noqa: SLF001

        def run_module(_module, **kwargs):
            params = kwargs.get("params", {})
            captured.append({
                "controller": params.get("controller"),
                "command": params.get("command"),
                "action": params.get("action"),
            })
            return {"result": {"response": {"status": "running"}}}

        mgr._client.run_module.side_effect = run_module  # noqa: SLF001
        self.assertTrue(mgr.is_running())
        self.assertEqual(captured[-1]["controller"], "service")
        self.assertEqual(captured[-1]["command"], "status")
        self.assertEqual(captured[-1]["action"], "get")

    def test_is_running_false_when_stopped(self):
        mgr = CaddyManager(config=MagicMock())
        mgr._client = MagicMock()  # noqa: SLF001
        mgr._client.run_module.return_value = {  # noqa: SLF001
            "result": {"response": {"status": "stopped"}}}
        self.assertFalse(mgr.is_running())


class TestReconfigureVerifiesService(unittest.TestCase):
    """#589 — reconfigure_cmd must probe the real service state afterwards."""

    def _mgr(self, reconfigure_result, status_states):
        mgr = MagicMock()
        mgr.reconfigure.return_value = reconfigure_result
        mgr.service_status.side_effect = [{"status": s} for s in status_states]
        return mgr

    def test_reconfigure_fails_when_service_stopped(self):
        from opnsense_controller.caddy_cli import reconfigure_cmd  # noqa: PLC0415
        from unittest.mock import patch  # noqa: PLC0415
        # API says ok, but the service is stopped on every probe → must fail.
        mgr = self._mgr({"status": "ok"}, ["stopped"] * 5)
        with patch("opnsense_controller.caddy_cli.time.sleep"):
            self.assertFalse(reconfigure_cmd(mgr))

    def test_reconfigure_succeeds_when_service_running(self):
        from opnsense_controller.caddy_cli import reconfigure_cmd  # noqa: PLC0415
        mgr = self._mgr({"status": "ok"}, ["running"])
        self.assertTrue(reconfigure_cmd(mgr))

    def test_reconfigure_tolerates_restart_then_running(self):
        from opnsense_controller.caddy_cli import reconfigure_cmd  # noqa: PLC0415
        from unittest.mock import patch  # noqa: PLC0415
        # Stopped on first probe (mid-restart), running on the second → success.
        mgr = self._mgr({"status": "ok"}, ["stopped", "running"])
        with patch("opnsense_controller.caddy_cli.time.sleep"):
            self.assertTrue(reconfigure_cmd(mgr))

    def test_reconfigure_bails_when_api_rejects(self):
        from opnsense_controller.caddy_cli import reconfigure_cmd  # noqa: PLC0415
        mgr = MagicMock()
        mgr.reconfigure.return_value = {"status": "failed", "error": "bad config"}
        self.assertFalse(reconfigure_cmd(mgr))
        mgr.service_status.assert_not_called()

    def test_check_mode_does_not_touch_the_service(self):
        from opnsense_controller.caddy_cli import reconfigure_cmd  # noqa: PLC0415
        mgr = MagicMock()
        self.assertTrue(reconfigure_cmd(mgr, check_mode=True))
        mgr.reconfigure.assert_not_called()
        mgr.service_status.assert_not_called()


class TestStatusCommand(unittest.TestCase):
    """#589 — `caddy-manager status` reports state and exits accordingly."""

    def test_status_cmd_true_when_running(self):
        from opnsense_controller.caddy_cli import status_cmd  # noqa: PLC0415
        mgr = MagicMock()
        mgr.service_status.return_value = {"status": "running"}
        self.assertTrue(status_cmd(mgr))

    def test_status_cmd_false_when_stopped(self):
        from opnsense_controller.caddy_cli import status_cmd  # noqa: PLC0415
        mgr = MagicMock()
        mgr.service_status.return_value = {"status": "stopped"}
        self.assertFalse(status_cmd(mgr))


if __name__ == "__main__":
    unittest.main()


class TestRebindCertificate(unittest.TestCase):
    """ADR-043: every domain on a replaced wildcard moves to the new one together."""

    def _mgr(self, rows):
        sets = []
        mgr = CaddyManager(config=MagicMock())
        mgr._client = MagicMock()  # noqa: SLF001

        def run_module(_module, **kwargs):
            p = kwargs.get("params", {})
            if p.get("command") == "searchReverseProxy":
                return {"result": {"response": {"rows": rows}}}
            sets.append((p.get("params"), p.get("data")))
            return {"result": {"response": {"result": "saved"}}}

        mgr._client.run_module.side_effect = run_module  # noqa: SLF001
        return mgr, sets

    def test_moves_only_the_old_refids_domains(self):
        rows = [
            {"uuid": "a", "FromDomain": "console.lab9.org", "description": "TAPPaaS: console", "enabled": "1", "DnsChallenge": "0", "CustomCertificate": "OLD"},
            {"uuid": "b", "FromDomain": "network.lab9.org", "description": "TAPPaaS: network", "enabled": "1", "DnsChallenge": "0", "CustomCertificate": "OLD"},
            {"uuid": "c", "FromDomain": "other.example.org", "description": "TAPPaaS: other", "enabled": "1", "DnsChallenge": "0", "CustomCertificate": "ELSE"},
        ]
        mgr, sets = self._mgr(rows)
        self.assertEqual(mgr.rebind_certificate("OLD", "NEW"), ["console.lab9.org", "network.lab9.org"])
        self.assertEqual([s[0] for s in sets], [["a"], ["b"]])
        self.assertTrue(all(s[1]["reverse"]["CustomCertificate"] == "NEW" for s in sets))
        self.assertEqual(sets[0][1]["reverse"]["FromDomain"], "console.lab9.org")

    def test_nothing_on_the_old_refid_moves_nothing(self):
        mgr, sets = self._mgr([{"uuid": "c", "FromDomain": "x", "CustomCertificate": "ELSE"}])
        self.assertEqual(mgr.rebind_certificate("OLD", "NEW"), [])
        self.assertEqual(sets, [])


class TestDomainCertificate(unittest.TestCase):
    """get_domain_certificate reads the bound refid from the domain's own record
    (network:proxy test-service checks the binding update-service applies)."""

    def _mgr(self, rows: list, record: dict):
        mgr = CaddyManager(config=MagicMock())
        mgr._client = MagicMock()  # noqa: SLF001
        gets: list = []

        def run_module(_module, **kwargs):
            params = kwargs.get("params", {})
            if params.get("command") == "searchReverseProxy":
                return {"result": {"response": {"rows": rows}}}
            gets.append((params.get("command"), params.get("params")))
            return {"result": {"response": record}}

        mgr._client.run_module.side_effect = run_module  # noqa: SLF001
        return mgr, gets

    ROWS = [{"uuid": "u1", "FromDomain": "app.example.org", "description": "TAPPaaS: app", "enabled": "1"}]

    def test_selected_refid_from_option_list(self):
        mgr, gets = self._mgr(self.ROWS, {"reverse": {"CustomCertificate": {
            "": {"value": "none", "selected": 0},
            "abc123": {"value": "*.example.org (ACME)", "selected": 1},
            "def456": {"value": "other", "selected": 0}}}})
        self.assertEqual(mgr.get_domain_certificate("app.example.org"), "abc123")
        self.assertEqual(gets, [("getReverseProxy", ["u1"])])

    def test_none_selected_is_empty(self):
        mgr, _ = self._mgr(self.ROWS, {"reverse": {"CustomCertificate": {
            "": {"value": "none", "selected": 1}, "abc123": {"value": "x", "selected": 0}}}})
        self.assertEqual(mgr.get_domain_certificate("app.example.org"), "")

    def test_plain_string_value(self):
        mgr, _ = self._mgr(self.ROWS, {"reverse": {"CustomCertificate": "abc123"}})
        self.assertEqual(mgr.get_domain_certificate("app.example.org"), "abc123")

    def test_no_such_domain_is_none(self):
        mgr, gets = self._mgr(self.ROWS, {})
        self.assertIsNone(mgr.get_domain_certificate("other.example.org"))
        self.assertEqual(gets, [])
