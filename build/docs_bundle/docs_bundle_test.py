from __future__ import annotations

import dataclasses
import json
from pathlib import Path
import re
import tempfile
import textwrap
import unittest

from build.docs_bundle import docs_bundle
from build.docs_bundle.docs_bundle import BuildConfig, BundleError

BASE = "https://docs.serviceradar.cloud"

DENYLIST = textwrap.dedent(
    r"""
    # test denylist
    \binternal\.corp\.example\b
    \blabhost01\b
    """
)


class Tree:
    """A throwaway docs tree: pages under docs/, a sidebar and a denylist beside it."""

    def __init__(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        self.docs = self.root / "docs"
        self.docs.mkdir()
        (self.root / "denylist.txt").write_text(DENYLIST, encoding="utf-8")
        self.sidebar({"main": []})

    def close(self) -> None:
        self._tmp.cleanup()

    def page(self, relative: str, text: str) -> None:
        path = self.docs / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(textwrap.dedent(text).lstrip("\n"), encoding="utf-8")

    def sidebar(self, data: object) -> None:
        (self.root / "sidebars.json").write_text(json.dumps(data), encoding="utf-8")

    def config(self) -> BuildConfig:
        return BuildConfig(
            docs_dir=self.docs,
            sidebars=self.root / "sidebars.json",
            denylist=self.root / "denylist.txt",
            version="9.9.9",
        )

    def chunks(self) -> list[dict[str, object]]:
        return docs_bundle.build_chunks(self.config())

    def bundle_bytes(self) -> bytes:
        config = self.config()
        return docs_bundle.render_bundle(config, docs_bundle.build_chunks(config))

    def write_bundle(self) -> Path:
        out = self.root / "bundle.tar"
        out.write_bytes(self.bundle_bytes())
        return out


class DocsBundleTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tree = Tree()
        self.addCleanup(self.tree.close)

    def pages(self) -> dict[str, list[dict[str, object]]]:
        out: dict[str, list[dict[str, object]]] = {}
        for chunk in self.tree.chunks():
            out.setdefault(str(chunk["url"]).split("#", 1)[0], []).append(chunk)
        return out

    def test_urls_resolve_like_docusaurus(self) -> None:
        self.tree.page("plain.md", "# Plain\n\nBody.\n")
        self.tree.page("renamed.md", "---\nid: other-id\n---\n# Renamed\n\nBody.\n")
        self.tree.page("absolute.md", "---\nslug: /custom/place\n---\n# Abs\n\nBody.\n")
        self.tree.page("guides/relative.md", "---\nslug: moved\n---\n# Rel\n\nBody.\n")
        self.tree.page("guides/02-numbered.md", "# Numbered\n\nBody.\n")
        self.tree.page("guides/index.md", "# Guides\n\nBody.\n")
        self.assertEqual(
            sorted(self.pages()),
            sorted(
                [
                    f"{BASE}/docs/plain",
                    f"{BASE}/docs/other-id",
                    f"{BASE}/docs/custom/place",
                    f"{BASE}/docs/guides/moved",
                    f"{BASE}/docs/guides/numbered",
                    f"{BASE}/docs/guides",
                ]
            ),
        )

    def test_draft_unlisted_and_partial_pages_are_skipped(self) -> None:
        self.tree.page("shown.md", "# Shown\n\nBody.\n")
        self.tree.page("draft.md", "---\ndraft: true\n---\n# Draft\n\nBody.\n")
        self.tree.page("unlisted.md", "---\nunlisted: true\n---\n# Unlisted\n\nBody.\n")
        self.tree.page("draft-comment.md", "---\ndraft: true # awaiting review\n---\n# Draft\n\nBody.\n")
        self.tree.page("unlisted-comment.md", "---\nunlisted: 'true'  # internal\n---\n# Unlisted\n\nBody.\n")
        self.tree.page("_partial.md", "Included elsewhere.\n")
        self.assertEqual(list(self.pages()), [f"{BASE}/docs/shown"])

    def test_unreadable_publication_flags_fail_and_name_the_page(self) -> None:
        for front in ("draft: yes", "unlisted: !!bool true", "{draft: true}", 'title: "open'):
            with self.subTest(front=front):
                self.tree.page("odd.md", f"---\n{front}\n---\n# Odd\n\nBody.\n")
                with self.assertRaisesRegex(BundleError, r"docs/odd\.md"):
                    self.tree.chunks()

    def test_frontmatter_scalars_follow_yaml(self) -> None:
        self.tree.page(
            "a.md",
            """
            ---
            slug: /moved # old path
            title: "Ports: #1 choice"   # shown in search
            description: >-
              Folded over
              two lines.
            tags:
              - one
            ---
            Body.
            """,
        )
        page = self.pages()[f"{BASE}/docs/moved"][0]
        self.assertEqual(page["title"], "Ports: #1 choice")
        self.assertEqual(page["summary"], "Folded over two lines.")

    def test_denylisted_body_fails_and_names_the_page(self) -> None:
        self.tree.page("ok.md", "# Fine\n\nNothing to see.\n")
        self.tree.page("leaky.md", "# Leaky\n\n## Setup\n\nSSH to labhost01 first.\n")
        with self.assertRaises(BundleError) as caught:
            self.tree.chunks()
        message = str(caught.exception)
        self.assertIn("docs/leaky.md", message)
        self.assertIn("labhost01", message)
        self.assertNotIn("docs/ok.md", message)

    def test_denylisted_summary_and_url_fail(self) -> None:
        self.tree.page("described.md", "---\ndescription: Runs on internal.corp.example\n---\n# D\n\nBody.\n")
        with self.assertRaisesRegex(BundleError, r"docs/described\.md.*summary"):
            self.tree.chunks()

    def test_denylisted_heading_anchor_fails(self) -> None:
        self.tree.page("p.md", "# Page\n\n## Setup {#labhost01}\n\nBody.\n")
        with self.assertRaisesRegex(BundleError, r"docs/p\.md.*labhost01.*URL"):
            self.tree.chunks()

    def test_denylisted_doc_id_in_a_placement_fails(self) -> None:
        self.tree.page("p.md", "---\nid: labhost01\nslug: /clean\n---\n# Page\n\nBody.\n")
        for item in ("labhost01", {"type": "doc", "id": "labhost01"}):
            with self.subTest(item=item):
                self.tree.sidebar({"main": [item]})
                with self.assertRaisesRegex(BundleError, r"docs/p\.md.*labhost01.*sidebar placement"):
                    self.tree.chunks()

    def test_required_sidebar_rejects_unplaced_published_pages(self) -> None:
        self.tree.page("listed.md", "# Listed\n\nBody.\n")
        self.tree.page("notes.md", "# Engineering notes\n\nBody.\n")
        self.tree.page("hidden.md", "---\nunlisted: true\n---\n# Hidden\n\nBody.\n")
        self.tree.sidebar({"main": ["listed"]})
        config = dataclasses.replace(self.tree.config(), require_sidebar=True)
        with self.assertRaises(BundleError) as caught:
            docs_bundle.build_chunks(config)
        message = str(caught.exception)
        self.assertIn("docs/notes.md", message)
        self.assertNotIn("docs/listed.md", message)
        self.assertNotIn("docs/hidden.md", message)
        self.tree.page("notes.md", "---\ndraft: true\n---\n# Engineering notes\n\nBody.\n")
        urls = {str(c["url"]) for c in docs_bundle.build_chunks(config)}
        self.assertEqual(urls, {f"{BASE}/docs/listed"})

    def test_denylisted_sidebar_label_fails(self) -> None:
        self.tree.page("intro.md", "# Intro\n\nBody.\n")
        self.tree.sidebar({"main": [{"type": "category", "label": "labhost01 notes", "items": ["intro"]}]})
        with self.assertRaisesRegex(BundleError, r"sidebar main: labhost01 notes"):
            self.tree.chunks()

    def test_long_section_splits_into_unique_stable_keys(self) -> None:
        paragraphs = "\n\n".join(f"Paragraph {n} " + ("word " * 120) for n in range(36))
        self.tree.page("long.md", f"# Long\n\nIntro.\n\n## Big section\n\n{paragraphs}\n")
        chunks = [c for c in self.tree.chunks() if c["node_id"] == f"{BASE}/docs/long#big-section"]
        self.assertGreaterEqual(len(chunks), 10)
        keys = [c["chunk_key"] for c in chunks]
        self.assertEqual(keys, [f"{BASE}/docs/long#big-section:{n}" for n in range(1, len(chunks) + 1)])
        # Every paragraph lands in exactly one segment, in order.
        text = "\n\n".join(str(c["body"]) for c in chunks)
        self.assertEqual([int(n) for n in re.findall(r"Paragraph (\d+) ", text)], list(range(36)))
        self.assertTrue(all(len(str(c["body"])) <= docs_bundle.MAX_SEGMENT_CHARS for c in chunks))
        self.assertEqual(self.tree.bundle_bytes(), self.tree.bundle_bytes())

    def test_text_before_first_heading_has_empty_anchor(self) -> None:
        self.tree.page("p.md", "# Page\n\nLead text.\n\n## Next\n\nMore.\n")
        first = self.pages()[f"{BASE}/docs/p"][0]
        self.assertEqual(first["chunk_key"], f"{BASE}/docs/p#:1")
        self.assertEqual(first["body"], "Lead text.")
        self.assertEqual(first["parent_id"], "")

    def test_node_ids_survive_text_edits_and_hashes_track_content(self) -> None:
        self.tree.page("p.md", "# Page\n\n## Install\n\nOld words.\n\n### Linux\n\nSteps.\n")
        before = {c["chunk_key"]: c for c in self.tree.chunks()}
        self.tree.page("p.md", "# Page\n\n## Install\n\nNew words entirely.\n\n### Linux\n\nSteps.\n")
        after = {c["chunk_key"]: c for c in self.tree.chunks()}
        self.assertEqual(sorted(before), sorted(after))
        install = f"{BASE}/docs/p#install:1"
        linux = f"{BASE}/docs/p#linux:1"
        self.assertEqual(before[install]["node_id"], after[install]["node_id"])
        self.assertNotEqual(before[install]["content_hash"], after[install]["content_hash"])
        self.assertEqual(before[linux]["content_hash"], after[linux]["content_hash"])
        self.assertEqual(after[linux]["parent_id"], f"{BASE}/docs/p#install")
        self.assertEqual(after[linux]["heading_path"], ["Page", "Install", "Linux"])

    def test_duplicate_and_explicit_heading_anchors(self) -> None:
        self.tree.page(
            "p.md",
            "# Page\n\n## Setup\n\nA\n\n## Setup\n\nB\n\n## Custom {#my-id}\n\nC\n\n"
            "## Rules via JSON:API\n\nD\n\n## The `in:rum` entity\n\nE\n",
        )
        nodes = [c["node_id"] for c in self.pages()[f"{BASE}/docs/p"]]
        self.assertEqual(
            nodes,
            [
                f"{BASE}/docs/p",
                f"{BASE}/docs/p#setup",
                f"{BASE}/docs/p#setup-1",
                f"{BASE}/docs/p#my-id",
                # Docusaurus parses `:API` as a text directive and drops it; code is literal.
                f"{BASE}/docs/p#rules-via-json",
                f"{BASE}/docs/p#the-inrum-entity",
            ],
        )

    def test_summary_prefers_description_then_first_paragraph(self) -> None:
        self.tree.page("described.md", "---\ndescription: The short version.\n---\n# D\n\nLong lead.\n")
        self.tree.page(
            "plain.md",
            "# P\n\n```bash\necho skip\n```\n\nFirst real paragraph\nwraps here.\n\nSecond.\n\n## Section\n\nSection text.\n",
        )
        pages = self.pages()
        self.assertEqual(pages[f"{BASE}/docs/described"][0]["summary"], "The short version.")
        self.assertEqual(pages[f"{BASE}/docs/plain"][0]["summary"], "First real paragraph wraps here.")
        sections = {c["url"]: c["summary"] for c in pages[f"{BASE}/docs/plain"] if c["parent_id"]}
        self.assertEqual(sections, {f"{BASE}/docs/plain#section": None})

    def test_long_summaries_are_kept_in_full(self) -> None:
        text = " ".join(f"word{n}" for n in range(200)) + " end."
        self.tree.page("described.md", f"---\ndescription: {text}\n---\n# D\n\nLead.\n")
        self.tree.page("plain.md", f"# P\n\n{text}\n\nSecond.\n")
        pages = self.pages()
        self.assertEqual(pages[f"{BASE}/docs/described"][0]["summary"], text)
        self.assertEqual(pages[f"{BASE}/docs/plain"][0]["summary"], text)

    def test_page_in_two_sidebar_places_yields_one_set_of_chunks(self) -> None:
        self.tree.page("quick.md", "# Quick\n\nStart.\n\n## Step\n\nGo.\n")
        self.tree.page("other.md", "# Other\n\nBody.\n")
        self.tree.sidebar(
            {
                "main": [
                    {"type": "category", "label": "Start Here", "items": [{"type": "doc", "id": "quick", "label": "Quickstart"}]},
                    {"type": "category", "label": "Deploy", "items": ["other", {"type": "doc", "id": "quick", "label": "Quick"}]},
                ]
            }
        )
        quick = self.pages()[f"{BASE}/docs/quick"]
        self.assertEqual(len(quick), 2)  # page node + one section, not doubled
        placements = quick[0]["sidebar_placements"]
        self.assertEqual([p["path"] for p in placements], [["Start Here", "Quickstart"], ["Deploy", "Quick"]])
        self.assertTrue(all(c["sidebar_placements"] == placements for c in quick))
        self.assertEqual(self.pages()[f"{BASE}/docs/other"][0]["sidebar_placements"], [{"path": ["Deploy", "other"], "order": 2}])

    def test_mdx_components_are_removed_and_code_is_kept(self) -> None:
        self.tree.page(
            "m.mdx",
            """
            import Tabs from '@theme/Tabs';

            # M

            <Tabs>
            Use the [web UI](./ui.md) or the **CLI**:
            </Tabs>

            ```bash
            # not a heading
            serviceradar-cli status
            ```
            """,
        )
        body = self.pages()[f"{BASE}/docs/m"][0]["body"]
        self.assertNotIn("import Tabs", body)
        self.assertNotIn("<Tabs>", body)
        self.assertIn("Use the web UI or the CLI:", body)
        self.assertIn("# not a heading\nserviceradar-cli status", body)

    def test_code_content_stays_literal(self) -> None:
        self.tree.page(
            "c.md",
            """
            # C

            <!-- dropped `note` -->
            Send to `<COLLECTOR_ADDRESS>:2055/UDP` or <b>call</b> `__init__`, then
            import the `<br/>
            <Widget>` result.

            ````xml
            ```
            <!-- kept -->

            {/* kept too */}
            ```
            ````

            {/* dropped */}
            ## The `<HOST>` flag

            Text.
            """,
        )
        page, flag = self.pages()[f"{BASE}/docs/c"]
        self.assertEqual(
            page["body"],
            "Send to `<COLLECTOR_ADDRESS>:2055/UDP` or call `__init__`, then\n"
            "import the `<br/> <Widget>` result.\n\n"
            "````xml\n```\n<!-- kept -->\n\n{/* kept too */}\n```\n````",
        )
        self.assertEqual(flag["title"], "The <HOST> flag")
        self.assertEqual(flag["url"], f"{BASE}/docs/c#the-host-flag")

    def test_bundle_manifest_matches_chunks(self) -> None:
        self.tree.page("p.md", "# P\n\nBody.\n")
        manifest, chunks = docs_bundle.read_bundle(self.tree.write_bundle())
        self.assertEqual(manifest["source"], "serviceradar-docs")
        self.assertEqual(manifest["version"], "9.9.9")
        self.assertIsNone(manifest["commit"])
        self.assertEqual(manifest["format"], 1)
        self.assertEqual(manifest["chunk_count"], len(chunks))

    def test_check_sitemap_reports_missing_pages(self) -> None:
        self.tree.page("a.md", "# A\n\n## Sub\n\nBody.\n")
        self.tree.page("b.md", "# B\n\nBody.\n")
        bundle = self.tree.write_bundle()
        sitemap = self.tree.root / "sitemap.xml"
        sitemap.write_text(
            '<?xml version="1.0"?><urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">'
            f"<url><loc>{BASE}/docs/a</loc></url></urlset>",
            encoding="utf-8",
        )
        self.assertEqual(docs_bundle.missing_from_sitemap(bundle, sitemap), [f"{BASE}/docs/b"])
        self.assertEqual(docs_bundle.main(["check-sitemap", "--bundle", str(bundle), "--sitemap", str(sitemap)]), 1)


if __name__ == "__main__":
    unittest.main()
