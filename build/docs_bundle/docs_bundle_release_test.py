"""Checks the docs bundle the release ships, built from the real docs tree."""

from __future__ import annotations

from pathlib import Path
import sys
import unittest

from build.docs_bundle import docs_bundle

BUNDLE, VERSION_FILE = (Path(arg) for arg in sys.argv[1:3])
BASE = "https://docs.serviceradar.cloud/docs/"


class ReleaseDocsBundleTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.manifest, cls.chunks = docs_bundle.read_bundle(BUNDLE)
        cls.pages = {str(c["url"]).split("#", 1)[0]: c for c in cls.chunks if c["parent_id"] == ""}

    def test_manifest_identifies_this_release(self) -> None:
        self.assertEqual(self.manifest["source"], "serviceradar-docs")
        self.assertEqual(self.manifest["version"], VERSION_FILE.read_text(encoding="utf-8").strip())
        self.assertEqual(self.manifest["format"], 1)

    def test_only_published_pages_are_bundled(self) -> None:
        # Pages under docs/docs publish at /docs/<id>; internal runbooks beside them
        # (docs/spire-migration-runbook.md and the like) never reach the bundle.
        self.assertTrue(all(url.startswith(BASE) for url in self.pages))
        for page in (
            "spire-migration-runbook",
            "causal-engine-integration-points",
            "Integration-assessment",
            "unblock-capabilities",
            "armis-dire-e2e",
            "arrow-swift-verification",
            "ci-schema-templates",
        ):
            with self.subTest(page=page):
                self.assertNotIn(BASE + page, self.pages)
        self.assertIn(BASE + "rum-instrumentation", self.pages)
        # The builder runs with --require-sidebar: every bundled page is in the sidebar.
        self.assertEqual([url for url, page in self.pages.items() if not page["sidebar_placements"]], [])

    def test_pages_carry_their_sidebar_placements(self) -> None:
        # The navigation readers see on the site, written out by hand: a page listed twice
        # and pages inside nested categories.
        expected = {
            "cloud-quickstart": [["Start Here", "Cloud Quickstart"], ["Deploy", "Cloud Quickstart"]],
            "visibility-profiles": [
                ["Edge & Agents", "Native Add-ons", "Visibility Profiles"],
                ["Edge & Agents", "Visibility Profiles"],
            ],
            "rum-instrumentation": [["Get Data In", "Real User Monitoring (RUM)", "Instrumenting Websites"]],
        }
        for page, paths in expected.items():
            with self.subTest(page=page):
                self.assertEqual([p["path"] for p in self.pages[BASE + page]["sidebar_placements"]], paths)

    def test_placement_order_follows_the_sidebar(self) -> None:
        def order(page: str, placement: int = 0) -> int:
            return self.pages[BASE + page]["sidebar_placements"][placement]["order"]

        walk = [
            order("intro"),
            order("cloud-quickstart"),
            order("quickstart"),
            order("cloud-quickstart", 1),
            order("native-addons"),
            order("visibility-profiles"),
            order("discovery"),
            order("visibility-profiles", 1),
            order("troubleshooting-guide"),
        ]
        self.assertEqual(walk, sorted(set(walk)))
        self.assertEqual(walk[:3], [1, 2, 3])

    def test_keys_are_unique_and_every_chunk_has_a_node(self) -> None:
        keys = [c["chunk_key"] for c in self.chunks]
        self.assertEqual(len(keys), len(set(keys)))
        nodes = {c["node_id"] for c in self.chunks}
        self.assertTrue(all(c["parent_id"] == "" or c["parent_id"] in nodes for c in self.chunks))


if __name__ == "__main__":
    unittest.main(argv=sys.argv[:1])
