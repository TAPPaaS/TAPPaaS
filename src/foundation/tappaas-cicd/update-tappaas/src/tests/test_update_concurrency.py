"""update_concurrency(): 4 by default, a site's setting or the env override 1–8."""

import os
import sys
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
from update_tappaas import main  # noqa: E402


class Concurrency(unittest.TestCase):
    def setUp(self):
        self.env = mock.patch.dict(os.environ, {}, clear=False)
        self.env.start()
        os.environ.pop("TAPPAAS_UPDATE_CONCURRENCY", None)

    def tearDown(self):
        self.env.stop()

    def test_unset_is_four(self):
        self.assertEqual(main.update_concurrency({}), 4)
        self.assertEqual(main.DEFAULT_UPDATE_CONCURRENCY, 4)

    def test_a_site_can_lower_it(self):
        self.assertEqual(main.update_concurrency({"updateConcurrency": 1}), 1)
        self.assertEqual(main.update_concurrency({"updateConcurrency": 2}), 2)

    def test_bounds(self):
        self.assertEqual(main.update_concurrency({"updateConcurrency": 0}), 1)
        self.assertEqual(main.update_concurrency({"updateConcurrency": 20}), 8)

    def test_not_a_number_falls_back_to_the_default(self):
        self.assertEqual(main.update_concurrency({"updateConcurrency": "many"}), 4)

    def test_the_environment_overrides_the_site(self):
        os.environ["TAPPAAS_UPDATE_CONCURRENCY"] = "1"
        self.assertEqual(main.update_concurrency({"updateConcurrency": 6}), 1)


if __name__ == "__main__":
    unittest.main()
