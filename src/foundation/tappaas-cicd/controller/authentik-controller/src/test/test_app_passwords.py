"""User app passwords (#952): issue, list, revoke, prune — non-expiring tokens
that TAPPaaS revokes once older than the identity module's max age."""

from __future__ import annotations

import argparse
import contextlib
import io
import json
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import MagicMock, patch

from identity_controller import app_passwords as ap
from identity_controller import authentik_cli
from identity_controller.authentik_manager import AuthentikConfig, AuthentikManager

NOW = datetime(2026, 11, 21, 12, 0, 0, tzinfo=timezone.utc)

USERS = [
    {"pk": 1, "username": "lars", "type": "internal"},
    {"pk": 2, "username": "guest", "type": "external"},
    {"pk": 3, "username": "backup-bot", "type": "service_account"},
    {"pk": 4, "username": "ak-outpost", "type": "internal_service_account"},
]


def _tok(ident, user, description="", expiring=False, intent="app_password", **kw):
    return {"identifier": ident, "user": user, "description": description,
            "expiring": expiring, "intent": intent, **kw}


def _issued(days_ago, label="mail", **extra):
    return f"{label} [tappaas issued={ap.stamp(NOW - timedelta(**{'days': days_ago, **extra}))}]"


def _manager(tokens, users=USERS, token_detail=None):
    mgr = AuthentikManager(AuthentikConfig(base_url="http://x", token="t"))
    client = MagicMock()
    calls = []

    def resp(payload, status=200):
        r = MagicMock()
        r.json.return_value = payload
        r.status_code = status
        r.raise_for_status.return_value = None
        return r

    def get(path, params=None):
        calls.append(("GET", path, None))
        if path == "/core/users/":
            return resp({"results": users})
        if path == "/core/tokens/":
            return resp({"results": tokens})
        if path.endswith("/view_key/"):
            return resp({"key": "s3cret-key"})
        if path.startswith("/core/tokens/"):
            ident = path.split("/")[3]
            hit = (token_detail or {}).get(ident)
            return resp(hit or {}, 200 if hit else 404)
        return resp({})

    def post(path, json=None):
        calls.append(("POST", path, json))
        return resp(json or {})

    def patch_(path, json=None):
        calls.append(("PATCH", path, json))
        return resp(json or {})

    def delete(path):
        calls.append(("DELETE", path, None))
        return resp({}, 204)

    client.get.side_effect = get
    client.post.side_effect = post
    client.patch.side_effect = patch_
    client.delete.side_effect = delete
    mgr._client = client  # noqa: SLF001
    return mgr, calls


def _writes(calls):
    return [c for c in calls if c[0] != "GET"]


class TestMaxAge(unittest.TestCase):
    def test_days_are_accepted(self):
        self.assertEqual(ap.parse_max_age("180d"), 180)
        self.assertEqual(ap.parse_max_age(" 1d "), 1)
        self.assertEqual(ap.parse_max_age(None), 180)

    def test_anything_else_is_refused(self):
        for bad in ("180", "6m", "0d", "-5d", "3651d", "", "1.5d", "d"):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                ap.parse_max_age(bad)

    def test_configured_value_or_default(self):
        with TemporaryDirectory() as d:
            self.assertEqual(ap.configured_max_age(d), "180d")
            Path(d, "identity.json").write_text(json.dumps({"vmname": "identity"}))
            self.assertEqual(ap.configured_max_age(d), "180d")
            Path(d, "identity.json").write_text(json.dumps({"appPasswordMaxAge": "30d"}))
            self.assertEqual(ap.configured_max_age(d), "30d")


class TestIssuedAt(unittest.TestCase):
    def test_created_field_wins(self):
        dt, src = ap.issued_at({"created": "2026-01-01T00:00:00Z", "description": _issued(3)})
        self.assertEqual((dt.year, src), (2026, "created"))

    def test_issued_marker_before_seen(self):
        desc = f"mail [tappaas seen={ap.stamp(NOW)}] [tappaas issued={ap.stamp(NOW - timedelta(days=9))}]"
        dt, src = ap.issued_at({"description": desc})
        self.assertEqual(src, "issued")
        self.assertEqual((NOW - dt).days, 9)

    def test_no_marker_no_age(self):
        self.assertEqual(ap.issued_at({"description": "my phone"}), (None, ""))

    def test_label_strips_markers(self):
        self.assertEqual(ap.label_of({"description": _issued(1, "caldav")}), "caldav")


class TestIssue(unittest.TestCase):
    def test_creates_a_non_expiring_app_password_and_reads_the_key(self):
        mgr, calls = _manager([])
        res = mgr.app_password_issue("lars", "mail", 180, now=NOW)
        post = [c for c in calls if c[0] == "POST"]
        self.assertEqual(len(post), 1)
        _, path, body = post[0]
        self.assertEqual(path, "/core/tokens/")
        self.assertEqual(body["intent"], "app_password")
        self.assertIs(body["expiring"], False)
        self.assertEqual(body["user"], 1)
        self.assertEqual(body["identifier"], "app-lars-mail-20261121120000")
        self.assertEqual(ap.issued_at(body)[0], NOW)
        self.assertEqual(res["password"], "s3cret-key")
        self.assertEqual(res["revokeAfter"], "2027-05-20T12:00:00Z")

    def test_service_accounts_are_refused(self):
        mgr, calls = _manager([])
        with self.assertRaises(RuntimeError):
            mgr.app_password_issue("backup-bot", "mail", 180, now=NOW)
        self.assertEqual(_writes(calls), [])

    def test_unknown_user_and_empty_label_are_refused(self):
        mgr, _ = _manager([])
        with self.assertRaises(RuntimeError):
            mgr.app_password_issue("nobody", "mail", 180)
        with self.assertRaises(RuntimeError):
            mgr.app_password_issue("lars", "  ", 180)

    def test_identifier_is_a_slug(self):
        self.assertEqual(ap.identifier_for("a.b@x.org", "My Phone!", NOW), "app-a-b-x-org-my-phone-20261121120000")


class TestList(unittest.TestCase):
    def setUp(self):
        self.mgr, _ = _manager([
            _tok("t-lars", 1, _issued(170)),
            _tok("t-ui", 1, "my phone"),
            _tok("t-bot", 3, ""),
            _tok("t-guest", 2, _issued(5, "caldav")),
            _tok("api", 1, "", intent="api"),
        ])

    def test_lists_app_passwords_with_age_and_days_left(self):
        rows = {r["identifier"]: r for r in self.mgr.app_password_list(max_age_days=180, now=NOW)}
        self.assertEqual(set(rows), {"t-lars", "t-ui", "t-bot", "t-guest"})
        self.assertEqual(rows["t-lars"]["ageDays"], 170)
        self.assertEqual(rows["t-lars"]["daysLeft"], 10)
        self.assertIsNone(rows["t-ui"]["ageDays"])
        self.assertTrue(rows["t-bot"]["kept"])
        self.assertFalse(rows["t-lars"]["kept"])

    def test_one_users(self):
        rows = self.mgr.app_password_list("guest", now=NOW)
        self.assertEqual([r["identifier"] for r in rows], ["t-guest"])


class TestRevoke(unittest.TestCase):
    def test_deletes_an_app_password(self):
        mgr, calls = _manager([], token_detail={"t1": _tok("t1", 1)})
        mgr.app_password_revoke("t1")
        self.assertEqual(_writes(calls), [("DELETE", "/core/tokens/t1/", None)])

    def test_refuses_another_kind_of_token(self):
        mgr, calls = _manager([], token_detail={"api1": _tok("api1", 1, intent="api")})
        with self.assertRaises(RuntimeError):
            mgr.app_password_revoke("api1")
        self.assertEqual(_writes(calls), [])

    def test_unknown(self):
        mgr, _ = _manager([])
        with self.assertRaises(RuntimeError):
            mgr.app_password_revoke("nope")


class TestPrune(unittest.TestCase):
    def test_revokes_only_peoples_app_passwords_over_the_max_age(self):
        tokens = [
            _tok("old-lars", 1, _issued(181)),
            _tok("old-guest", 2, _issued(400, "caldav")),
            _tok("young", 1, _issued(10)),
            _tok("bot", 3, _issued(900)),               # service account: by design
            _tok("outpost", 4, _issued(900)),           # internal service account
            _tok("managed", 1, _issued(900), managed="goauthentik.io/x"),
            _tok("short", 1, _issued(900), expiring=True),  # Authentik expires it
            _tok("api", 1, _issued(900), intent="api"),
        ]
        mgr, calls = _manager(tokens)
        res = mgr.app_password_prune(180, now=NOW)
        self.assertEqual(sorted(r["identifier"] for r in res["revoked"]), ["old-guest", "old-lars"])
        self.assertEqual(res["kept"], 1)
        self.assertEqual(sorted(_writes(calls)), [("DELETE", "/core/tokens/old-guest/", None),
                                                  ("DELETE", "/core/tokens/old-lars/", None)])

    def test_age_boundary(self):
        tokens = [
            _tok("exactly", 1, _issued(180)),
            _tok("one-second-over", 1, _issued(180, seconds=1)),
        ]
        mgr, _ = _manager(tokens)
        res = mgr.app_password_prune(180, now=NOW)
        self.assertEqual([r["identifier"] for r in res["revoked"]], ["one-second-over"])
        self.assertEqual(res["kept"], 1)

    def test_one_without_a_date_is_stamped_and_kept(self):
        mgr, calls = _manager([_tok("ui-made", 1, "my phone")])
        res = mgr.app_password_prune(180, now=NOW)
        self.assertEqual([r["identifier"] for r in res["stamped"]], ["ui-made"])
        self.assertEqual(res["revoked"], [])
        (method, path, body), = _writes(calls)
        self.assertEqual((method, path), ("PATCH", "/core/tokens/ui-made/"))
        self.assertEqual(body["description"], f"my phone [tappaas seen={ap.stamp(NOW)}]")
        # Authentik fills a PATCH's missing fields with defaults (owner = caller,
        # intent = api), so the stamp must carry them.
        self.assertEqual((body["user"], body["intent"], body["expiring"], body["expires"]),
                         (1, "app_password", False, None))
        # Next prune, max age later: revoked, counted from the first sighting.
        later = NOW + timedelta(days=181)
        mgr2, _ = _manager([_tok("ui-made", 1, body["description"])])
        self.assertEqual([r["identifier"] for r in mgr2.app_password_prune(180, now=later)["revoked"]],
                         ["ui-made"])

    def test_a_token_that_comes_back_changed_is_deleted(self):
        mgr, calls = _manager([_tok("ui-made", 1, "my phone")])
        real_patch = mgr.client.patch.side_effect

        def bad_patch(path, json=None):
            r = real_patch(path, json=json)
            r.json.return_value = {**json, "user": 6, "intent": "api"}
            return r
        mgr.client.patch.side_effect = bad_patch
        with self.assertRaises(RuntimeError):
            mgr.app_password_prune(180, now=NOW)
        self.assertIn(("DELETE", "/core/tokens/ui-made/", None), _writes(calls))

    def test_dry_run_writes_nothing(self):
        mgr, calls = _manager([_tok("old", 1, _issued(400)), _tok("ui", 1, "x")])
        res = mgr.app_password_prune(180, dry_run=True, now=NOW)
        self.assertEqual(len(res["revoked"]), 1)
        self.assertEqual(len(res["stamped"]), 1)
        self.assertEqual(_writes(calls), [])


class TestCli(unittest.TestCase):
    def _run(self, handler, mgr, **kw):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = handler(mgr, argparse.Namespace(**kw))
        return rc, out.getvalue()

    def test_issue_prints_the_password_once(self):
        mgr = MagicMock()
        mgr.app_password_issue.return_value = {"username": "lars", "identifier": "app-lars-mail-1",
                                               "label": "mail", "password": "pw", "issued": "x",
                                               "revokeAfter": "2027-05-20T12:00:00Z"}
        rc, out = self._run(authentik_cli.cmd_app_password_issue, mgr,
                            username="lars", label="mail", max_age="30d", json=False)
        self.assertEqual(rc, 0)
        self.assertEqual(out.count("pw"), 1)
        mgr.app_password_issue.assert_called_once_with("lars", "mail", 30)

    def test_max_age_comes_from_identity_config(self):
        with TemporaryDirectory() as d, patch.dict("os.environ", {"TAPPAAS_CONFIG": d}):
            Path(d, "identity.json").write_text(json.dumps({"appPasswordMaxAge": "7d"}))
            mgr = MagicMock()
            mgr.app_password_prune.return_value = {"maxAgeDays": 7, "dryRun": True, "revoked": [],
                                                   "stamped": [], "kept": 0}
            rc, out = self._run(authentik_cli.cmd_app_password_prune, mgr,
                                max_age="", dry_run=True, json=False)
        self.assertEqual(rc, 0)
        mgr.app_password_prune.assert_called_once_with(7, dry_run=True)
        self.assertIn("older than 7 days", out)

    def test_a_bad_configured_max_age_stops_the_prune(self):
        with TemporaryDirectory() as d, patch.dict("os.environ", {"TAPPAAS_CONFIG": d}):
            Path(d, "identity.json").write_text(json.dumps({"appPasswordMaxAge": "6 months"}))
            mgr = MagicMock()
            with self.assertRaises(SystemExit):
                self._run(authentik_cli.cmd_app_password_prune, mgr, max_age="", dry_run=False, json=False)
        mgr.app_password_prune.assert_not_called()

    def test_parser_knows_the_verbs(self):
        with patch.object(authentik_cli, "_make_manager") as mk:
            mgr = MagicMock()
            mgr.app_password_prune.return_value = {"maxAgeDays": 180, "dryRun": True, "revoked": [],
                                                   "stamped": [], "kept": 0}
            mk.return_value.__enter__.return_value = mgr
            with contextlib.redirect_stdout(io.StringIO()):
                rc = authentik_cli.main(["app-password-prune", "--max-age", "180d", "--dry-run"])
        self.assertEqual(rc, 0)
        mgr.app_password_prune.assert_called_once_with(180, dry_run=True)


if __name__ == "__main__":
    unittest.main()
