"""Exercise the public search projection with synthetic Docusaurus inputs."""

import tempfile
import unittest
from pathlib import Path

from src.plugins.search_index import search_index


class SiteSearchTest(unittest.TestCase):
    def test_searchable_prose_and_commands_survive_split_diagrams(self):
        with tempfile.TemporaryDirectory() as directory:
            site = Path(directory)
            docs = site / "docs"
            docs.mkdir()
            (site / "sidebars.json").write_text('{"manual": ["guide"]}')
            (site / "assistant-denylist.txt").write_text("")
            (docs / "guide.md").write_text(
                "# Kite guide\n\nSee [folding\nsteps](#folding). Use `paper`.\n\n"
                "## Folding\n\n```mermaid\nflowchart LR\n"
                + "  A --> B\n" * 250
                + "```\n\n```bash\nkite --fold twice\n```\n"
            )

            rows = list(search_index(site))
            self.assertEqual(rows[0]["body"], "See folding steps. Use paper.")
            folding = [row["body"] for row in rows if row["path"] == "/docs/guide#folding"]
            self.assertEqual(" ".join(filter(None, folding)), "kite --fold twice")
