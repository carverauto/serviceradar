"""Checks the docs bundle the release ships, built from the real docs tree."""

from __future__ import annotations

import json
from pathlib import Path
import sys
import unittest

from build.docs_bundle import docs_bundle

BUNDLE, VERSION_FILE, SIDEBARS = (Path(arg) for arg in sys.argv[1:4])
BASE = "https://docs.serviceradar.cloud/docs/"


class ReleaseDocsBundleTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.manifest, cls.chunks = docs_bundle.read_bundle(BUNDLE)
        cls.pages = {str(c["url"]).split("#", 1)[0]: c for c in cls.chunks if c["parent_id"] == ""}

    def test_manifest_identifies_this_release(self) -> None:
        self.assertEqual(self.manifest["source"], "serviceradar-docs")
        self.assertEqual(self.manifest["version"], VERSION_FILE.read_text(encoding="utf-8").strip())
        self.assertEqual(self.manifest["format"], docs_bundle.FORMAT_VERSION)

    def test_only_published_pages_are_bundled(self) -> None:
        # Pages under docs/docs publish at /docs/<id>; internal runbooks beside them
        # (docs/spire-migration-runbook.md and the like) never reach the bundle.
        self.assertTrue(all(url.startswith(BASE) for url in self.pages))
        self.assertNotIn(BASE + "spire-migration-runbook", self.pages)
        self.assertIn(BASE + "rum-instrumentation", self.pages)

    def test_every_sidebar_doc_is_bundled(self) -> None:
        placements, _ = docs_bundle.sidebar_placements(json.loads(SIDEBARS.read_text(encoding="utf-8")))
        bundled_ids = {url.removeprefix(BASE) for url in self.pages}
        self.assertEqual(sorted(set(placements) - bundled_ids), [])

    def test_keys_are_unique_and_every_chunk_has_a_node(self) -> None:
        keys = [c["chunk_key"] for c in self.chunks]
        self.assertEqual(len(keys), len(set(keys)))
        nodes = {c["node_id"] for c in self.chunks}
        self.assertTrue(all(c["parent_id"] == "" or c["parent_id"] in nodes for c in self.chunks))


if __name__ == "__main__":
    unittest.main(argv=sys.argv[:1])
