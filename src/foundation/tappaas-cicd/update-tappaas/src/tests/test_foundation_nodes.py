"""The cluster nodes run side by side in the foundation phase, and only while a
node's update does not patch its OS (python3 -m unittest)."""

import os
import re
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
from update_tappaas.main import split_foundation  # noqa: E402

REPO = os.path.normpath(os.path.join(os.path.dirname(__file__), "..", "..", "..", "..", "..", ".."))


class Split(unittest.TestCase):
    ORDER = ["cluster", "tappaas1", "tappaas2", "tappaas3", "dh-pbs", "tappaas-cicd", "network"]

    def test_the_node_group_after_cluster(self):
        self.assertEqual(split_foundation(self.ORDER, ["tappaas1", "tappaas2", "tappaas3"]),
                         (["cluster"], ["tappaas1", "tappaas2", "tappaas3"],
                          ["dh-pbs", "tappaas-cicd", "network"]))

    def test_one_node_is_no_group(self):
        self.assertEqual(split_foundation(self.ORDER, ["tappaas1"]), (self.ORDER, [], []))

    def test_no_nodes(self):
        self.assertEqual(split_foundation(self.ORDER, []), (self.ORDER, [], []))

    def test_nodes_not_together_stay_serial(self):
        order = ["cluster", "tappaas1", "dh-pbs", "tappaas2"]
        self.assertEqual(split_foundation(order, ["tappaas1", "tappaas2"]), (order, [], []))


class NodeUpdateDoesNotPatchTheOs(unittest.TestCase):
    """Tripwire: nodes update side by side only because a node's update.sh does
    not patch its OS. If it starts to (apt upgrades, update-os.sh), corosync could
    restart on most nodes at once and the cluster lose quorum: put the node group
    back to one at a time in main.py before removing this test."""

    def test_pvehost_update_has_no_os_patching(self):
        root = os.path.join(REPO, "src", "foundation", "pvehost")
        files = [os.path.join(root, "update.sh")]
        for d, _, fs in os.walk(os.path.join(root, "lib")):
            files += [os.path.join(d, f) for f in fs if f.endswith(".sh") and not f.startswith("test-")]
        pat = re.compile(r"(apt(-get)?\s+(-\S+\s+)*(upgrade|full-upgrade|dist-upgrade))|update-os\.sh|pveupgrade")
        hits = []
        # Log lines may name update-os.sh (to say it is not run here); commands
        # are what count, quoted ssh commands included.
        said = re.compile(r"^\s*(debug|info|warn|error|echo|printf)\b")
        for f in files:
            with open(f) as fh:
                for n, line in enumerate(fh, 1):
                    if line.lstrip().startswith("#") or said.match(line):
                        continue
                    if pat.search(line):
                        hits.append(f"{os.path.relpath(f, REPO)}:{n}")
        self.assertEqual(hits, [], "node update patches the OS — see the docstring")


if __name__ == "__main__":
    unittest.main()
