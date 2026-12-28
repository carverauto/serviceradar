#!/usr/bin/env python3
"""Decide whether a BazelCI database action has any affected test on a pull request.

The BazelCI database actions (core integration, web-ng DB) each own a set of test
targets. On a pull request this script compares HEAD against its merge base with the
base branch, maps every changed file to its Bazel source label, and asks Bazel which of
the action's targets depend on any of them. When none do, it writes the action's skip
marker and the action's database lifecycle exits early.

It is conservative by construction. The action runs in full when:

  * the event is set and is not a pull request, or the merge base or diff cannot be
    resolved;
  * any changed path can change the build graph or the test fixture for every target
    (see RUN_ALL_*), or was deleted;
  * a Bazel query fails.

A docs-only change (build/ci/detect_docs_only.py) skips every action, and docs paths
are excluded before the rules above, as they are for the whole BazelCI docs-only skip.
Files inside directories listed in `.bazelignore` (outside `RUN_ALL_FILES` and
`RUN_ALL_PREFIXES`) are invisible to Bazel and cannot be inputs of any target, so they
are excluded before querying Bazel.
A changed file that no Bazel target references is not an input of any test, so it
affects none.
"""

from __future__ import annotations

import argparse
import os
from pathlib import Path
import subprocess
import sys
from typing import Callable, Iterable, Sequence

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from detect_docs_only import (
        already_merged_into_base,
        classify_paths,
        get_changed_paths,
        resolve_merge_base,
    )
else:
    from build.ci.detect_docs_only import (
        already_merged_into_base,
        classify_paths,
        get_changed_paths,
        resolve_merge_base,
    )


# Targets each action executes, as Bazel query expressions: the core action runs the
# ordinary integration wildcard, the web-ng action the web-ng database suites and the Dgraph
# schema lifecycle. Compile-only manual targets are built by the unit action on every run.
_TAG = r"[\[ ]{}[,\]]"
CORE_TARGETS = (
    "attr(tags, '{integration}', tests(//...)) except attr(tags, '{excluded}', //...)"
).format(
    integration=_TAG.format("integration_test"),
    excluded="|".join(_TAG.format(tag) for tag in ("large_ingestion_test", "acceptance_test", "manual")),
)
WEB_NG_TARGETS = (
    "tests(set(//elixir/web-ng:networks_live_db_test"
    " //elixir/web-ng:topology_atlas_db_test"
    " //elixir/web-ng:plugin_config_cli_db_test"
    " //rust/dgraph-topology:schema_lifecycle_test))"
)
GO_RACE_TARGETS = (
    "tests(//go/...) except attr(tags, '{excluded}', //go/...)"
).format(
    excluded="|".join(_TAG.format(tag) for tag in ("integration_test", "acceptance_test", "benchmark", "manual")),
)

ACTIONS = {
    "core": (CORE_TARGETS, "/tmp/serviceradar-skip-core-integration"),
    "web_ng": (WEB_NG_TARGETS, "/tmp/serviceradar-skip-web-ng-db"),
    "go_race": (GO_RACE_TARGETS, "/tmp/serviceradar-skip-go-race"),
}

# Paths that can change the build graph, external dependencies, or the shared test
# fixture of every target. Any of them runs every action.
RUN_ALL_FILES = frozenset(
    {
        ".bazelignore",
        ".bazelrc",
        ".bazelversion",
        "MODULE.bazel",
        "MODULE.bazel.lock",
        "WORKSPACE",
        "WORKSPACE.bazel",
        "WORKSPACE.bzlmod",
        "buildbuddy.yaml",
    }
)
RUN_ALL_PREFIXES = (
    "build/",
    "elixir/serviceradar_core/priv/repo/",
    "rust/integration-db/",
    "scripts/ci/",
    "third_party/",
    "tools/",
)
RUN_ALL_BASENAMES = frozenset(
    {
        "BUILD",
        "BUILD.bazel",
        "Cargo.lock",
        "bun.lock",
        "bun.lockb",
        "Cargo.toml",
        "go.mod",
        "go.sum",
        "mix.exs",
        "mix.lock",
        "package-lock.json",
        "package.json",
        "pnpm-lock.yaml",
        "pnpm-workspace.yaml",
        "yarn.lock",
    }
)

QueryRunner = Callable[[Sequence[str]], subprocess.CompletedProcess]


def load_bazelignore_prefixes(root: Path) -> tuple[str, ...]:
    """Return normalized workspace-relative directory prefixes listed in `.bazelignore`."""
    ignore_file = root / ".bazelignore"
    if not ignore_file.is_file():
        return ()
    prefixes: list[str] = []
    for raw_line in ignore_file.read_text(encoding="utf-8").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        while line.startswith("./"):
            line = line[2:]
        normalized = line.strip("/")
        if normalized and normalized != ".":
            prefixes.append(normalized)
    return tuple(prefixes)


def is_bazelignored(path: str, ignored_prefixes: Sequence[str]) -> bool:
    """Return True when path is inside a directory ignored by `.bazelignore`."""
    normalized = path.strip().lstrip("/")
    if not normalized:
        return False
    return any(normalized == prefix or normalized.startswith(f"{prefix}/") for prefix in ignored_prefixes)


def _global_run_all_reason(path: str) -> str | None:
    """Return why a path forces every action regardless of `.bazelignore`, or None."""
    if path in RUN_ALL_FILES:
        return "build or dependency definition"
    if path.startswith(RUN_ALL_PREFIXES):
        return "build tooling or shared fixture input"
    return None


def run_all_reason(path: str, root: Path) -> str | None:
    """Return why a changed path forces every action to run, or None."""
    if (reason := _global_run_all_reason(path)) is not None:
        return reason
    name = Path(path).name
    if name in RUN_ALL_BASENAMES:
        return "build or dependency definition"
    if name.endswith(".bzl"):
        return "Starlark definition"
    if not (root / path).is_file():
        return "deleted or not a regular file"
    return None


def source_label(
    path: str,
    root: Path,
    ignored_prefixes: Sequence[str] | None = None,
) -> str | None:
    """Map a repository file to its source label: the nearest package that contains it."""
    if ignored_prefixes is None:
        ignored_prefixes = load_bazelignore_prefixes(root)
    if is_bazelignored(path, ignored_prefixes):
        return None
    parts = Path(path).parts
    for depth in range(len(parts) - 1, -1, -1):
        package = Path(*parts[:depth]) if depth else Path(".")
        if (root / package / "BUILD.bazel").is_file() or (root / package / "BUILD").is_file():
            package_name = "" if depth == 0 else package.as_posix()
            return f"//{package_name}:{Path(*parts[depth:]).as_posix()}"
    return None


def bazel_query(args: Sequence[str]) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["bazel", "query", "--output=label", *args],
        capture_output=True,
        text=True,
        check=False,
    )


def existing_labels(labels: Iterable[str], query: QueryRunner) -> list[str] | None:
    """Labels Bazel knows as targets. Unreferenced files are not targets and drop out.

    Exit 0 resolves every label. Exit 3 is accepted only when Bazel reports
    "no such target" for every label missing from the output; any other error
    returns None so the action runs in full.
    """
    labels = sorted(set(labels))
    if not labels:
        return []
    result = query(["--keep_going", "set({})".format(" ".join(labels))])
    if result.returncode not in (0, 3):
        return None
    known = sorted({line.strip() for line in result.stdout.splitlines() if line.strip()})
    if result.returncode == 3:
        missing = set(labels) - set(known)
        stderr = result.stderr or ""
        if not missing or any(f"no such target '{label}'" not in stderr for label in missing):
            return None
    return known


def affected_targets(action: str, labels: Sequence[str], query: QueryRunner) -> list[str] | None:
    targets, _marker = ACTIONS[action]
    if not labels:
        return []
    expression = "let t = ({}) in $t intersect rdeps(deps($t), set({}))".format(
        targets, " ".join(labels)
    )
    result = query([expression])
    if result.returncode != 0:
        return None
    return sorted({line.strip() for line in result.stdout.splitlines() if line.strip()})


def decide(action: str, changed_paths: Sequence[str], root: Path, query: QueryRunner) -> tuple[bool, list[str]]:
    """Return (run, reasons). run=False means the action has no affected target."""
    docs, code = classify_paths(changed_paths)
    if not code:
        return False, [f"docs-only change ({len(docs)} files)"]

    forced_global = [
        f"{path}: {reason}"
        for path in code
        if (reason := _global_run_all_reason(path)) is not None
    ]
    if forced_global:
        return True, forced_global

    ignored_prefixes = load_bazelignore_prefixes(root)
    ignored = [path for path in code if is_bazelignored(path, ignored_prefixes)]
    bazel_code = [path for path in code if not is_bazelignored(path, ignored_prefixes)]
    if not bazel_code:
        return False, [f"all {len(ignored)} non-docs changed file(s) are under .bazelignore"]

    forced = [
        f"{path}: {reason}"
        for path in bazel_code
        if (reason := run_all_reason(path, root)) is not None
    ]
    if forced:
        return True, forced

    labels = [
        label
        for path in bazel_code
        if (label := source_label(path, root, ignored_prefixes=ignored_prefixes)) is not None
    ]
    known = existing_labels(labels, query)
    if known is None:
        return True, ["bazel query could not resolve the changed files"]
    affected = affected_targets(action, known, query)
    if affected is None:
        return True, ["bazel query for affected targets failed"]
    if affected:
        return True, [f"affected: {target}" for target in affected]
    return False, [f"no {action} target depends on the {len(bazel_code)} changed file(s)"]


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--action", choices=sorted(ACTIONS), required=True)
    parser.add_argument("--base-branch", default=os.environ.get("GIT_BASE_BRANCH"))
    args = parser.parse_args(argv)

    _targets, default_marker = ACTIONS[args.action]
    marker = Path(os.environ.get("SERVICERADAR_SKIP_MARKER", default_marker))
    marker.unlink(missing_ok=True)
    prefix = f"[select_integration_actions:{args.action}]"

    event = os.environ.get("BUILDBUDDY_EVENT") or os.environ.get("CI_EVENT") or os.environ.get("GITHUB_EVENT_NAME")
    if event and event.lower() not in ("pull_request", "pr"):
        print(f"{prefix} event {event!r} is not a pull request; the action runs in full.")
        return 0
    merged_ref = already_merged_into_base(base_branch=args.base_branch, event_name=event)
    if merged_ref is not None:
        reason = f"already merged into {merged_ref}"
        print(f"{prefix} {reason}")
        marker.parent.mkdir(parents=True, exist_ok=True)
        marker.write_text(f"{reason}\n", encoding="utf-8")
        print(f"{prefix} skipping the action; wrote {marker}.")
        return 0
    base = resolve_merge_base(args.base_branch) if args.base_branch else None
    changed = get_changed_paths(base) if base else None
    if not changed:
        print(f"{prefix} no resolvable diff against {args.base_branch!r}; the action runs in full.")
        return 0

    run, reasons = decide(args.action, changed, Path.cwd(), bazel_query)
    for reason in reasons:
        print(f"{prefix} {reason}")
    if run:
        print(f"{prefix} the action runs in full.")
    else:
        marker.parent.mkdir(parents=True, exist_ok=True)
        marker.write_text("\n".join(reasons) + "\n", encoding="utf-8")
        print(f"{prefix} skipping the action; wrote {marker}.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
