"""Project the release bundle's checked, public sections into the docs search index."""

import json
import sys
from itertools import groupby
from operator import itemgetter
from pathlib import Path

SITE = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(SITE.parent / "build" / "docs_bundle"))

from docs_bundle import BASE_URL, BuildConfig, build_chunks, clean_inline, fence_after


def passages(section):
    """Keep code examples, dropping diagram source even across chunk boundaries."""
    fence = None
    diagram = False
    for chunk in section:
        lines = []
        for line in (chunk["body"] or chunk["summary"] or "").splitlines():
            after = fence_after(fence, line)
            if after != fence:
                fence = after
                diagram = bool(fence and line.strip()[len(fence):].strip().lower() == "mermaid")
            elif not diagram:
                lines.append(line)
        text = " ".join(" ".join(lines).split())
        # Links whose labels wrap across lines can survive per-line cleanup.
        if "](" in text:
            text = clean_inline(text)
        yield chunk, text.replace("`", "")


def search_index(site):
    chunks = build_chunks(
        BuildConfig(
            docs_dir=site / "docs",
            sidebars=site / "sidebars.json",
            denylist=site / "assistant-denylist.txt",
            version="site",
            require_sidebar=True,
        )
    )
    for url, section in groupby(chunks, key=itemgetter("url")):
        for chunk, body in passages(section):
            yield {
                "path": url.removeprefix(BASE_URL),
                "page": chunk["heading_path"][0],
                "title": chunk["title"],
                "body": body,
            }


if __name__ == "__main__":
    json.dump(list(search_index(SITE)), sys.stdout, separators=(",", ":"))
