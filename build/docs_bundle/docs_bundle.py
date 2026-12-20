#!/usr/bin/env python3
"""Build the release docs bundle that core loads into CNPG for docs search.

A bundle is a tar with two members:

  manifest.json   source, version, commit, format, chunk_count and the sha256 of
                  chunks.ndjson.
  chunks.ndjson   one JSON object per chunk, sorted, one per line.

Page content comes from the docs directory given on the command line (docs/docs for
//docs:docs_bundle) and from nothing else. The sidebar (docs/sidebars.json) is read as
navigation metadata only. Every chunk, summary and sidebar label is checked against the
internal-content denylist, and any match fails the build and names the page.

The output is a pure function of the inputs: the same tree yields the same bytes, so the
core-elx image layer that carries it only changes when the docs do. That is also why the
manifest's commit is null unless --commit is passed: reading the commit from workspace
status would change the image on every commit (see docker/images/release_images.bzl).

`check-sitemap` compares the page URLs of a bundle with a built Docusaurus sitemap.xml, so
a docs pull request cannot ship a citation to a page the site does not publish.

Standard library only: docs-pages.yml runs this directly, outside Bazel.
"""

from __future__ import annotations

import argparse
import dataclasses
import hashlib
import io
import json
from pathlib import Path, PurePosixPath
import re
import sys
import tarfile
from typing import Iterable
from urllib.parse import urlsplit
import xml.etree.ElementTree as ET

FORMAT_VERSION = 1

# Chunks target roughly 300-500 tokens. Ordinary search hits are capped at 2,000
# characters, so a segment stays under that and is rarely truncated.
TARGET_SEGMENT_CHARS = 1600
MAX_SEGMENT_CHARS = 1900
SUMMARY_MAX_CHARS = 300

PAGE_SUFFIXES = (".md", ".mdx")


class BundleError(Exception):
    """A problem with the docs that must fail the build."""


# --------------------------------------------------------------------------------------
# Frontmatter


def split_frontmatter(text: str) -> tuple[dict[str, object], str]:
    """Return (frontmatter, body). Frontmatter values are scalars; lists are kept raw."""
    if not text.startswith("---\n") and not text.startswith("---\r\n"):
        return {}, text
    lines = text.splitlines(keepends=True)
    for index in range(1, len(lines)):
        if lines[index].rstrip("\r\n") == "---":
            front = _parse_frontmatter(lines[1:index])
            return front, "".join(lines[index + 1 :])
    return {}, text


def _parse_frontmatter(lines: Iterable[str]) -> dict[str, object]:
    out: dict[str, object] = {}
    for raw in lines:
        line = raw.rstrip("\r\n")
        if not line or line.startswith((" ", "\t", "#", "-")):
            continue
        key, sep, value = line.partition(":")
        if not sep:
            continue
        out[key.strip()] = _scalar(value.strip())
    return out


def _scalar(value: str) -> object:
    if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
        inner = value[1:-1]
        return inner.replace("''", "'") if value[0] == "'" else inner.replace('\\"', '"')
    lowered = value.lower()
    if lowered in ("true", "yes"):
        return True
    if lowered in ("false", "no"):
        return False
    return value


# --------------------------------------------------------------------------------------
# URL resolution (Docusaurus plugin-content-docs rules for the cases this repo uses)

_NUMBER_PREFIX = re.compile(r"^\d+[-_.]\s*")


def _strip_number_prefix(segment: str) -> str:
    stripped = _NUMBER_PREFIX.sub("", segment)
    return stripped or segment


def doc_id_and_path(relative: PurePosixPath, front: dict[str, object]) -> tuple[str, str]:
    """Return (doc id, URL path below the route base, without leading slash)."""
    dirs = [_strip_number_prefix(part) for part in relative.parent.parts]
    stem = relative.stem
    explicit_id = front.get("id")
    leaf = str(explicit_id) if explicit_id else _strip_number_prefix(stem)
    doc_id = "/".join([*dirs, leaf]) if dirs else leaf
    # index.md and README.md (and a file named like its directory) publish at the
    # directory URL, unless frontmatter gives an id.
    if not explicit_id and (stem.lower() in ("index", "readme") or (dirs and stem == relative.parent.name)):
        url_path = "/".join(dirs)
    else:
        url_path = doc_id
    return doc_id, url_path


def resolve_url(base_url: str, route_base: str, relative: PurePosixPath, front: dict[str, object]) -> tuple[str, str]:
    """Return (doc id, absolute published URL) the way Docusaurus does: slug, id, path."""
    doc_id, url_path = doc_id_and_path(relative, front)
    route = "/" + route_base.strip("/") if route_base.strip("/") else ""
    slug = front.get("slug")
    if isinstance(slug, str) and slug:
        if slug.startswith("/"):
            path = route + slug
        else:
            dirs = "/".join(_strip_number_prefix(p) for p in relative.parent.parts)
            path = route + "/" + "/".join(p for p in (dirs, slug) if p)
    else:
        path = route + ("/" + url_path if url_path else "")
    path = re.sub(r"/+", "/", path)
    if len(path) > 1:
        path = path.rstrip("/")  # trailingSlash: false
    return doc_id, base_url.rstrip("/") + (path or "/")


# --------------------------------------------------------------------------------------
# Markdown to plain text

_FENCE = re.compile(r"^(\s*)(`{3,}|~{3,})")
_HEADING = re.compile(r"^(#{1,6})\s+(.*?)\s*#*\s*$")
_EXPLICIT_ID = re.compile(r"\s*\{#([^}\s]+)\}\s*$")
_MDX_IMPORT_EXPORT = re.compile(r"^(import|export)\s")
_JSX_LINE = re.compile(r"^\s*</?[A-Z][\w.]*(\s[^>]*)?/?>\s*$")
_JSX_INLINE = re.compile(r"</?[A-Z][\w.]*(?:\s[^<>]*)?/?>")
_HTML_COMMENT = re.compile(r"<!--.*?-->", re.S)
_MDX_COMMENT = re.compile(r"\{/\*.*?\*/\}", re.S)
_ADMONITION = re.compile(r"^\s*:::\s*(\w+)?(.*)$")
_IMAGE = re.compile(r"!\[([^\]]*)\]\([^)]*\)")
_LINK = re.compile(r"\[([^\]]+)\]\([^)]*\)")
_REF_LINK = re.compile(r"\[([^\]]+)\]\[[^\]]*\]")
_HTML_TAG = re.compile(r"</?(?:a|b|i|em|strong|br|span|div|p|sup|sub|kbd|code|img|details|summary)\b[^>]*>", re.I)


def clean_inline(line: str) -> str:
    line = _IMAGE.sub(lambda m: m.group(1), line)
    line = _LINK.sub(lambda m: m.group(1), line)
    line = _REF_LINK.sub(lambda m: m.group(1), line)
    line = _JSX_INLINE.sub("", line)
    line = _HTML_TAG.sub("", line)
    line = line.replace("**", "").replace("__", "")
    return line


_TEXT_DIRECTIVE = re.compile(r"(?<=\w):[A-Za-z][\w-]*(?:\[[^\]]*\])?(?:\{[^}]*\})?")


def strip_text_directives(text: str) -> str:
    """Drop MDX text directives (`:name`), which Docusaurus removes from headings.

    `JSON:API` renders as `JSON` and anchors as `json`. Inline code is not parsed.
    """
    parts = text.split("`")
    return "`".join(_TEXT_DIRECTIVE.sub("", part) if index % 2 == 0 else part for index, part in enumerate(parts))


def github_slug(text: str) -> str:
    """github-slugger, which Docusaurus uses for heading anchors."""
    text = clean_inline(strip_text_directives(text)).replace("`", "").lower()
    text = re.sub(r"[^\w\- ]", "", text, flags=re.UNICODE)
    return text.replace(" ", "-")


@dataclasses.dataclass
class Section:
    level: int  # 1 for the page node
    title: str
    anchor: str
    lines: list[str]


def parse_sections(body: str, page_title_hint: str | None) -> tuple[str, list[Section]]:
    """Split a page into its page node and heading sections, outside code fences."""
    body = _HTML_COMMENT.sub("", body)
    body = _MDX_COMMENT.sub("", body)
    sections = [Section(level=1, title="", anchor="", lines=[])]
    page_title = page_title_hint
    seen_first_h1 = False
    slug_counts: dict[str, int] = {}
    fence: str | None = None
    for raw in body.splitlines():
        line = raw.rstrip()
        fence_match = _FENCE.match(line)
        if fence is not None:
            sections[-1].lines.append(line)
            if fence_match and fence_match.group(2)[0] == fence[0] and len(fence_match.group(2)) >= len(fence):
                fence = None
            continue
        if fence_match:
            fence = fence_match.group(2)
            sections[-1].lines.append(line)
            continue
        if _MDX_IMPORT_EXPORT.match(line) or _JSX_LINE.match(line):
            continue
        admonition = _ADMONITION.match(line)
        if admonition:
            label = admonition.group(2).strip()
            if label:
                sections[-1].lines.append(clean_inline(label))
            continue
        heading = _HEADING.match(line)
        if heading:
            level = len(heading.group(1))
            text = heading.group(2)
            explicit = _EXPLICIT_ID.search(text)
            if explicit:
                text = text[: explicit.start()]
            title = clean_inline(text).replace("`", "").strip()
            if level == 1 and not seen_first_h1 and len(sections) == 1:
                seen_first_h1 = True
                if not page_title:
                    page_title = title
                continue
            anchor = explicit.group(1) if explicit else github_slug(text)
            count = slug_counts.get(anchor, 0)
            slug_counts[anchor] = count + 1
            if count and not explicit:
                anchor = f"{anchor}-{count}"
            sections.append(Section(level=max(level, 2), title=title, anchor=anchor, lines=[]))
            continue
        sections[-1].lines.append(clean_inline(line))
    return page_title or "", sections


def first_paragraph(lines: list[str]) -> str:
    paragraph: list[str] = []
    in_fence = False
    for line in lines:
        if _FENCE.match(line):
            in_fence = not in_fence
            if paragraph:
                break
            continue
        if in_fence:
            continue
        stripped = line.strip()
        if not stripped:
            if paragraph:
                break
            continue
        if stripped.startswith(("|", ">", "<", "---", "```")):
            if paragraph:
                break
            continue
        paragraph.append(stripped.lstrip("-* ").strip() if stripped[:2] in ("- ", "* ") else stripped)
    return " ".join(paragraph)


def truncate_words(text: str, limit: int) -> str:
    text = " ".join(text.split())
    if len(text) <= limit:
        return text
    cut = text[:limit].rsplit(" ", 1)[0]
    return cut.rstrip(",;:") + "…"


# --------------------------------------------------------------------------------------
# Segmenting


def _blocks(lines: list[str]) -> list[str]:
    """Paragraph blocks split at blank lines; a fenced code block stays one block."""
    blocks: list[list[str]] = []
    current: list[str] = []
    fence: str | None = None
    for line in lines:
        fence_match = _FENCE.match(line)
        if fence is not None:
            current.append(line)
            if fence_match and fence_match.group(2)[0] == fence[0]:
                fence = None
            continue
        if fence_match:
            fence = fence_match.group(2)
            current.append(line)
            continue
        if not line.strip():
            if current:
                blocks.append(current)
                current = []
            continue
        current.append(line)
    if current:
        blocks.append(current)
    return ["\n".join(block).strip("\n") for block in blocks]


def _hard_split(block: str) -> list[str]:
    pieces: list[str] = []
    current = ""
    for line in block.split("\n"):
        while len(line) > MAX_SEGMENT_CHARS:
            if current:
                pieces.append(current)
                current = ""
            cut = line[:MAX_SEGMENT_CHARS].rsplit(" ", 1)[0] or line[:MAX_SEGMENT_CHARS]
            pieces.append(cut)
            line = line[len(cut) :].lstrip()
        candidate = f"{current}\n{line}" if current else line
        if len(candidate) > MAX_SEGMENT_CHARS and current:
            pieces.append(current)
            current = line
        else:
            current = candidate
    if current:
        pieces.append(current)
    return pieces


def segment(lines: list[str]) -> list[str]:
    """Split a section body at paragraph boundaries into numbered segments."""
    segments: list[str] = []
    current = ""
    for block in _blocks(lines):
        parts = [block] if len(block) <= MAX_SEGMENT_CHARS else _hard_split(block)
        for part in parts:
            candidate = f"{current}\n\n{part}" if current else part
            if current and len(candidate) > TARGET_SEGMENT_CHARS:
                segments.append(current)
                current = part
            else:
                current = candidate
    if current:
        segments.append(current)
    return segments or [""]


# --------------------------------------------------------------------------------------
# Sidebar


@dataclasses.dataclass(frozen=True)
class Placement:
    path: tuple[str, ...]  # category labels then the item label
    order: int  # position of this placement in a depth-first walk of the sidebar

    def as_json(self) -> dict[str, object]:
        return {"path": list(self.path), "order": self.order}


def sidebar_placements(sidebars: dict[str, object]) -> tuple[dict[str, list[Placement]], list[tuple[str, str]]]:
    """Map doc id -> placements, and list every (label, where) for the denylist."""
    placements: dict[str, list[Placement]] = {}
    labels: list[tuple[str, str]] = []
    counter = 0

    def walk(items: object, trail: tuple[str, ...], sidebar: str) -> None:
        nonlocal counter
        if isinstance(items, dict):  # {"Category": [...]} shorthand
            items = [{"type": "category", "label": k, "items": v} for k, v in items.items()]
        for item in items or []:
            if isinstance(item, str):
                counter += 1
                placements.setdefault(item, []).append(Placement(trail + (item,), counter))
                continue
            if not isinstance(item, dict):
                continue
            kind = item.get("type", "doc")
            label = item.get("label")
            if label:
                labels.append((str(label), f"sidebar {sidebar}: {' > '.join(trail + (str(label),))}"))
            if kind == "category":
                category = str(label or "")
                link = item.get("link")
                if isinstance(link, dict) and link.get("type") == "doc" and link.get("id"):
                    counter += 1
                    placements.setdefault(str(link["id"]), []).append(Placement(trail + (category,), counter))
                walk(item.get("items", []), trail + (category,), sidebar)
            elif kind in ("doc", "ref") and item.get("id"):
                counter += 1
                doc_id = str(item["id"])
                placements.setdefault(doc_id, []).append(Placement(trail + (str(label or doc_id),), counter))

    for name in sorted(sidebars) if isinstance(sidebars, dict) else []:
        walk(sidebars[name], (), name)
    return placements, labels


# --------------------------------------------------------------------------------------
# Denylist


@dataclasses.dataclass(frozen=True)
class DenyRule:
    pattern: str
    regex: re.Pattern[str]


def load_denylist(path: Path) -> list[DenyRule]:
    rules = []
    for number, raw in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        try:
            rules.append(DenyRule(line, re.compile(line, re.IGNORECASE)))
        except re.error as err:
            raise BundleError(f"{path}:{number}: invalid denylist pattern {line!r}: {err}") from err
    return rules


def denylist_hits(rules: list[DenyRule], text: str) -> list[tuple[str, str]]:
    hits = []
    for rule in rules:
        match = rule.regex.search(text)
        if match:
            hits.append((rule.pattern, match.group(0)))
    return hits


# --------------------------------------------------------------------------------------
# Build


@dataclasses.dataclass
class BuildConfig:
    docs_dir: Path
    sidebars: Path | None
    denylist: Path
    source: str
    version: str
    commit: str | None
    base_url: str
    route_base: str


def _page_files(docs_dir: Path) -> list[Path]:
    files = []
    for path in sorted(docs_dir.rglob("*")):
        if not path.is_file() or path.suffix not in PAGE_SUFFIXES:
            continue
        relative = path.relative_to(docs_dir)
        # Docusaurus treats files and directories starting with "_" as partials.
        if any(part.startswith("_") for part in relative.parts):
            continue
        files.append(path)
    return files


def build_chunks(config: BuildConfig) -> list[dict[str, object]]:
    rules = load_denylist(config.denylist)
    sidebars = json.loads(config.sidebars.read_text(encoding="utf-8")) if config.sidebars else {}
    placements_by_id, sidebar_labels = sidebar_placements(sidebars)

    problems: list[str] = []
    for label, where in sidebar_labels:
        for pattern, match in denylist_hits(rules, label):
            problems.append(f"{where}: denylisted {match!r} (pattern {pattern})")

    chunks: list[dict[str, object]] = []
    seen_keys: dict[str, str] = {}
    for path in _page_files(config.docs_dir):
        relative = PurePosixPath(path.relative_to(config.docs_dir).as_posix())
        page_name = f"{config.docs_dir.name}/{relative}"
        front, body = split_frontmatter(path.read_text(encoding="utf-8"))
        if front.get("draft") is True or front.get("unlisted") is True:
            continue
        doc_id, page_url = resolve_url(config.base_url, config.route_base, relative, front)
        title_hint = front.get("title") if isinstance(front.get("title"), str) else None
        page_title, sections = parse_sections(body, title_hint)
        page_title = page_title or doc_id
        summary = truncate_words(_page_summary(front, sections), SUMMARY_MAX_CHARS)
        placements = [p.as_json() for p in placements_by_id.get(doc_id, [])]

        for pattern, match in denylist_hits(rules, page_url):
            problems.append(f"{page_name}: denylisted {match!r} in URL (pattern {pattern})")

        page_chunks = _page_chunks(page_url, page_title, summary, sections, placements)
        for chunk in page_chunks:
            for field in ("title", "body", "summary"):
                value = chunk.get(field) or ""
                for pattern, match in denylist_hits(rules, str(value)):
                    problems.append(f"{page_name}: denylisted {match!r} in {field} of {chunk['chunk_key']} (pattern {pattern})")
            for pattern, match in denylist_hits(rules, " / ".join(chunk["heading_path"])):
                problems.append(f"{page_name}: denylisted {match!r} in headings of {chunk['chunk_key']} (pattern {pattern})")
            key = str(chunk["chunk_key"])
            if key in seen_keys:
                problems.append(f"{page_name}: chunk key {key} duplicates one from {seen_keys[key]}")
            seen_keys[key] = page_name
        chunks.extend(page_chunks)

    if problems:
        raise BundleError("docs bundle rejected:\n  " + "\n  ".join(sorted(set(problems))))
    chunks.sort(key=lambda c: (c["url"].split("#", 1)[0], c["position"], c["chunk_key"]))
    return chunks


def _page_summary(front: dict[str, object], sections: list[Section]) -> str:
    """Frontmatter description, else the page's first paragraph."""
    description = front.get("description")
    if isinstance(description, str) and description.strip():
        return description
    for section in sections:
        paragraph = first_paragraph(section.lines)
        if paragraph:
            return paragraph
    return ""


def _page_chunks(
    page_url: str,
    page_title: str,
    summary: str,
    sections: list[Section],
    placements: list[dict[str, object]],
) -> list[dict[str, object]]:
    chunks = []
    stack: list[tuple[int, str, str]] = [(1, page_url, page_title)]  # (level, node_id, title)
    for position, section in enumerate(sections):
        if position == 0:
            node_id, parent_id, title, heading_path = page_url, "", page_title, [page_title]
            url = page_url
        else:
            while stack and stack[-1][0] >= section.level:
                stack.pop()
            parent_id = stack[-1][1] if stack else page_url
            node_id = f"{page_url}#{section.anchor}"
            title = section.title
            heading_path = [t for _, _, t in stack] + [title]
            stack.append((section.level, node_id, title))
            url = node_id
        # A heading with no text of its own still gets one (empty) chunk, so the tree
        # has every node.
        segments = segment(section.lines)
        for number, body in enumerate(segments, start=1):
            chunk = {
                "chunk_key": f"{page_url}#{section.anchor}:{number}",
                "url": url,
                "title": title,
                "heading_path": heading_path,
                "body": body,
                "node_id": node_id,
                "parent_id": parent_id,
                "position": position,
                "sidebar_placements": placements,
                "summary": summary if position == 0 else None,
            }
            chunk["content_hash"] = _content_hash(chunk)
            chunks.append(chunk)
    return chunks


def _content_hash(chunk: dict[str, object]) -> str:
    # What an embedding is computed from: a changed hash means a stale embedding.
    material = json.dumps([chunk["title"], chunk["heading_path"], chunk["body"]], ensure_ascii=False, separators=(",", ":"))
    return hashlib.sha256(material.encode("utf-8")).hexdigest()


def render_bundle(config: BuildConfig, chunks: list[dict[str, object]]) -> bytes:
    ndjson = "".join(json.dumps(chunk, ensure_ascii=False, sort_keys=True, separators=(",", ":")) + "\n" for chunk in chunks)
    ndjson_bytes = ndjson.encode("utf-8")
    manifest = {
        "source": config.source,
        "version": config.version,
        "commit": config.commit,
        "format": FORMAT_VERSION,
        "chunk_count": len(chunks),
        "sha256": hashlib.sha256(ndjson_bytes).hexdigest(),
    }
    manifest_bytes = (json.dumps(manifest, sort_keys=True, indent=2) + "\n").encode("utf-8")
    out = io.BytesIO()
    with tarfile.open(fileobj=out, mode="w", format=tarfile.USTAR_FORMAT) as tar:
        for name, data in (("manifest.json", manifest_bytes), ("chunks.ndjson", ndjson_bytes)):
            info = tarfile.TarInfo(name)
            info.size = len(data)
            info.mode = 0o644
            info.mtime = 0
            info.uid = info.gid = 0
            info.uname = info.gname = ""
            tar.addfile(info, io.BytesIO(data))
    return out.getvalue()


def read_bundle(path: Path) -> tuple[dict[str, object], list[dict[str, object]]]:
    with tarfile.open(path, mode="r") as tar:
        manifest = json.load(tar.extractfile("manifest.json"))
        raw = tar.extractfile("chunks.ndjson").read()
    if hashlib.sha256(raw).hexdigest() != manifest.get("sha256"):
        raise BundleError(f"{path}: chunks.ndjson does not match the manifest sha256")
    chunks = [json.loads(line) for line in raw.decode("utf-8").splitlines() if line.strip()]
    if len(chunks) != manifest.get("chunk_count"):
        raise BundleError(f"{path}: manifest chunk_count {manifest.get('chunk_count')} != {len(chunks)} chunks")
    return manifest, chunks


def missing_from_sitemap(bundle: Path, sitemap: Path) -> list[str]:
    _, chunks = read_bundle(bundle)
    tree = ET.parse(sitemap)
    published = set()
    for element in tree.iter():
        if element.tag.endswith("loc") and element.text:
            published.add(_normalize_url(element.text.strip()))
    pages = sorted({_normalize_url(str(chunk["url"])) for chunk in chunks})
    return [page for page in pages if page not in published]


def _normalize_url(url: str) -> str:
    parts = urlsplit(url)
    path = parts.path.rstrip("/") or "/"
    return f"{parts.scheme}://{parts.netloc}{path}"


# --------------------------------------------------------------------------------------
# CLI


def _cmd_build(args: argparse.Namespace) -> int:
    version = args.version
    if args.version_file:
        version = Path(args.version_file).read_text(encoding="utf-8").strip()
    if not version:
        raise BundleError("a version is required (--version or --version-file)")
    config = BuildConfig(
        docs_dir=Path(args.docs_dir),
        sidebars=Path(args.sidebars) if args.sidebars else None,
        denylist=Path(args.denylist),
        source=args.source,
        version=version,
        commit=args.commit or None,
        base_url=args.base_url,
        route_base=args.route_base,
    )
    chunks = build_chunks(config)
    data = render_bundle(config, chunks)
    Path(args.out).write_bytes(data)
    return 0


def _cmd_check_sitemap(args: argparse.Namespace) -> int:
    missing = missing_from_sitemap(Path(args.bundle), Path(args.sitemap))
    if missing:
        print("Docs bundle URLs missing from the built sitemap.xml:", file=sys.stderr)
        for url in missing:
            print(f"  {url}", file=sys.stderr)
        return 1
    print(f"All docs bundle URLs are in {args.sitemap}.")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)

    build = sub.add_parser("build", help="build a bundle tar")
    build.add_argument("--docs-dir", required=True)
    build.add_argument("--sidebars")
    build.add_argument("--denylist", required=True)
    build.add_argument("--source", default="serviceradar-docs")
    build.add_argument("--version")
    build.add_argument("--version-file")
    build.add_argument("--commit")
    build.add_argument("--base-url", default="https://docs.serviceradar.cloud")
    build.add_argument("--route-base", default="docs")
    build.add_argument("--out", required=True)
    build.set_defaults(func=_cmd_build)

    check = sub.add_parser("check-sitemap", help="fail when a bundle URL is missing from sitemap.xml")
    check.add_argument("--bundle", required=True)
    check.add_argument("--sitemap", required=True)
    check.set_defaults(func=_cmd_check_sitemap)

    args = parser.parse_args(argv)
    try:
        return args.func(args)
    except BundleError as err:
        print(str(err), file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
