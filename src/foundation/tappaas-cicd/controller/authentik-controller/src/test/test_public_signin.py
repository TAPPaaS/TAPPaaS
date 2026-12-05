"""Unit tests for public_signin (public sign-up with Codeberg/GitHub, P1 C + S1)."""

from __future__ import annotations

import os
import unittest
from tempfile import TemporaryDirectory
from unittest.mock import MagicMock

from identity_controller import public_signin as ps
from identity_controller.authentik_manager import AuthentikConfig, AuthentikManager


class Fake:
    """A tiny in-memory Authentik: lists per path, POST appends with a pk."""

    def __init__(self):
        self.rows = {
            "/flows/instances/": [{"pk": "f-auth", "slug": ps.SOURCE_AUTH_FLOW_SLUG},
                                  {"pk": "f-login", "slug": "default-authentication-flow"}],
            "/core/brands/": [{"brand_uuid": "b1", "default": True, "domain": "authentik-default",
                               "flow_authentication": "f-login"}],
            "/stages/identification/": [{"pk": "s-ident", "name": "default-authentication-identification",
                                         "sources": ["builtin"]}],
            "/flows/bindings/": [{"pk": "fb0", "target": "f-login", "stage": "s-ident", "order": 10}],
            "/core/groups/": [],
            "/sources/oauth/": [],
        }
        self.calls = []
        self.n = 0

    def _resp(self, payload):
        r = MagicMock()
        r.json.return_value = payload
        r.status_code = 200
        r.raise_for_status.return_value = None
        return r

    def get(self, path, params=None):
        self.calls.append(("GET", path, None))
        return self._resp({"results": list(self.rows.get(path, [])), "pagination": {"next": 0}})

    def post(self, path, json=None):
        self.calls.append(("POST", path, json))
        self.n += 1
        row = {**(json or {}), "pk": f"pk{self.n}"}
        self.rows.setdefault(path, []).append(row)
        return self._resp(row)

    def patch(self, path, json=None):
        self.calls.append(("PATCH", path, json))
        base, key = path.rstrip("/").rsplit("/", 1)
        for row in self.rows.get(base + "/", []):
            if key in (str(row.get("pk")), row.get("slug")):
                row.update(json or {})
                return self._resp(row)
        return self._resp(json or {})

    def delete(self, path):
        self.calls.append(("DELETE", path, None))
        return self._resp({})


def _mgr():
    mgr = AuthentikManager(AuthentikConfig(base_url="http://x", token="t"))
    fake = Fake()
    client = MagicMock()
    client.get.side_effect = fake.get
    client.post.side_effect = fake.post
    client.patch.side_effect = fake.patch
    client.delete.side_effect = fake.delete
    mgr._client = client  # noqa: SLF001
    mgr.group_ensure = lambda name, **kw: {"pk": "g-public", "name": name}  # type: ignore[method-assign]
    mgr.brand_default = lambda: fake.rows["/core/brands/"][0]  # type: ignore[method-assign]
    return mgr, fake


class PublicSignin(unittest.TestCase):
    def setUp(self):
        self.tmp = TemporaryDirectory()
        self.cb = os.path.join(self.tmp.name, "codeberg.env")
        with open(self.cb, "w") as f:
            f.write("CLIENT_ID=abc\nCLIENT_SECRET=s3cret\n")

    def tearDown(self):
        self.tmp.cleanup()

    def test_first_run_builds_everything(self):
        mgr, fake = _mgr()
        res = ps.public_signin_ensure(mgr, group="tappaas-public",
                                      sources={"codeberg": self.cb, "github": "/nonexistent"})
        self.assertEqual(res["sources_created"], ["codeberg"])
        self.assertEqual(res["sources_skipped"], ["github"])
        self.assertEqual(res["bindings_created"], 3)
        src = fake.rows["/sources/oauth/"][0]
        self.assertEqual(src["user_matching_mode"], "identifier")
        self.assertEqual(src["provider_type"], "openidconnect")
        self.assertEqual(src["authentication_flow"], "f-auth")
        flow = [f for f in fake.rows["/flows/instances/"] if f.get("slug") == ps.PUBLIC_ENROLL_FLOW_SLUG][0]
        self.assertEqual(src["enrollment_flow"], flow["pk"])
        self.assertEqual(flow["designation"], "enrollment")
        write = fake.rows["/stages/user_write/"][0]
        self.assertEqual(write["create_users_group"], "g-public")
        self.assertEqual(write["user_type"], "external")
        self.assertEqual(fake.rows["/stages/prompt/prompts/"][0]["type"], "username")
        self.assertIn(src["pk"], fake.rows["/stages/identification/"][0]["sources"])
        self.assertIn("builtin", fake.rows["/stages/identification/"][0]["sources"])

    def test_second_run_changes_nothing_new(self):
        mgr, fake = _mgr()
        ps.public_signin_ensure(mgr, group="tappaas-public", sources={"codeberg": self.cb})
        res = ps.public_signin_ensure(mgr, group="tappaas-public", sources={"codeberg": self.cb})
        self.assertEqual(res["sources_created"], [])
        self.assertEqual(res["sources_reconciled"], ["codeberg"])
        self.assertEqual(res["bindings_created"], 0)
        self.assertEqual(res["login_stages_changed"], [])
        self.assertEqual(len(fake.rows["/sources/oauth/"]), 1)

    def test_refuses_member_groups(self):
        mgr, _ = _mgr()
        for g in ("users", "admin", "Users"):
            with self.assertRaises(ValueError):
                ps.public_signin_ensure(mgr, group=g, sources={})

    def test_unknown_provider(self):
        mgr, _ = _mgr()
        with self.assertRaises(ValueError):
            ps.public_signin_ensure(mgr, group="tappaas-public", sources={"gitlab": self.cb})

    def test_credentials_need_both(self):
        p = os.path.join(self.tmp.name, "bad.env")
        with open(p, "w") as f:
            f.write("CLIENT_ID=only\n")
        with self.assertRaises(ValueError):
            ps.read_credentials(p)


if __name__ == "__main__":
    unittest.main()
