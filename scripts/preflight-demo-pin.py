#!/usr/bin/env python3
"""Preflight validator for signed demo digest-pin pull requests into demo/prod-release.

Validates a candidate pin PR against:
1. The exact signed commit recorded in the Harbor promotion receipt.
2. The reviewed commit's newest Ecto migration
   (`elixir/serviceradar_core/priv/repo/migrations/`), and agreement with its
   chart default (`values.yaml`) when that names a version.
3. Unmodified `Chart.yaml`, `values.yaml`, `global.imageTag`, and unrelated
   Argo parameters compared to the deployment branch, with no Argo source keys
   outside `helm.parameters`.
4. The deployment branch's effective `core.migrations.expectedVersion` guard
   (existing `.argocd-source-serviceradar-demo-prod.yaml` parameter if present,
   otherwise the deployment branch's chart default, otherwise the newest
   migration on that branch, which its tools image lists).
   - If the effective guard is older than the reviewed schema version, the PR
     must add or raise `core.migrations.expectedVersion` (with
     `forcestring: true`) to match, and pin `image.digests.core` to the
     promoted digest.
   - If the effective guard matches, it must remain unchanged (neither adding
     a redundant pin nor clearing an existing pin).
   - Downgrades (effective guard newer than the reviewed schema version, or
     lowering/clearing the guard) are always rejected.
5. Protected digest parity between every changed or required `image.digests.*`
   pin and the promotion receipt's verified `published` entries, with
   `image.digests.core` always pinned.
6. Rendered Helm manifests (with required `values-demo.yaml` and all Argo
   parameters): both `wait-migrations` init containers (`serviceradar-core` and
   `serviceradar-web-ng`) must carry `MIGRATIONS_EXPECTED_VERSION` equal to the
   reviewed schema version, or empty when the tools image supplies the
   guard, and `Job/serviceradar-core-migrations` must
   reference the pinned protected `core` digest.
"""

from __future__ import annotations

import argparse
import ast
from collections.abc import Sequence
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from typing import Any

import yaml

REGISTRY = "registry.carverauto.dev"
PROTECTED_PROJECT = "serviceradar"
ARGOCD_SOURCE_REL = Path("helm/serviceradar/.argocd-source-serviceradar-demo-prod.yaml")
CHART_REL = Path("helm/serviceradar")
VALUES_REL = Path("helm/serviceradar/values.yaml")
VALUES_DEMO_REL = Path("helm/serviceradar/values-demo.yaml")
CHART_YAML_REL = Path("helm/serviceradar/Chart.yaml")
MIGRATIONS_REL = Path("elixir/serviceradar_core/priv/repo/migrations")
IMAGE_INVENTORY_REL = Path("docker/images/image_inventory.bzl")

SHA40_RE = re.compile(r"^[0-9a-f]{40}$")
SHA_TAG_RE = re.compile(r"^sha-([0-9a-f]{40})$")
DIGEST_RE = re.compile(r"^sha256:[0-9a-f]{64}$")
MIGRATION_VERSION_RE = re.compile(r"^(\d{14})_.*\.exs$")
VERSION_RE = re.compile(r"^\d{14}$")


class PreflightError(ValueError):
    """Raised when a demo pin PR violates a schema-guard or digest invariant."""


class TreeSource:
    """Read-only abstraction over either a filesystem worktree or a git ref."""

    def __init__(self, *, repo: Path | None = None, ref: str | None = None, directory: Path | None = None):
        if directory is not None:
            self.directory = directory.resolve()
            self.repo = None
            self.ref = None
        elif repo is not None and ref is not None:
            self.directory = None
            self.repo = repo.resolve()
            self.ref = ref
        else:
            raise PreflightError("TreeSource requires either directory or (repo, ref)")

    def read_text(self, relpath: Path) -> str:
        rel = relpath.as_posix()
        if self.directory is not None:
            path = self.directory / relpath
            if not path.is_file():
                raise PreflightError(f"missing required file: {path}")
            return path.read_text(encoding="utf-8")
        proc = subprocess.run(
            ["git", "-C", str(self.repo), "show", f"{self.ref}:{rel}"],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode != 0:
            raise PreflightError(
                f"unable to read {rel} at git ref {self.ref}: {proc.stderr.strip()}"
            )
        return proc.stdout

    def list_dir(self, relpath: Path) -> list[str]:
        rel = relpath.as_posix()
        if self.directory is not None:
            path = self.directory / relpath
            if not path.is_dir():
                raise PreflightError(f"missing required directory: {path}")
            return sorted(entry.name for entry in path.iterdir())
        proc = subprocess.run(
            ["git", "-C", str(self.repo), "ls-tree", "--name-only", self.ref, f"{rel}/"],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode != 0:
            raise PreflightError(
                f"unable to list {rel} at git ref {self.ref}: {proc.stderr.strip()}"
            )
        names = []
        prefix = f"{rel}/"
        for line in proc.stdout.splitlines():
            line = line.strip()
            if not line:
                continue
            names.append(line[len(prefix):] if line.startswith(prefix) else Path(line).name)
        return sorted(names)

    def materialize_chart(self, dest: Path) -> Path:
        if self.directory is None:
            raise PreflightError("candidate pin PR chart must be materialized from a worktree directory")
        src_chart = self.directory / CHART_REL
        if not src_chart.is_dir():
            raise PreflightError(f"missing chart directory: {src_chart}")
        chart_dest = dest / "chart"
        shutil.copytree(
            src_chart,
            chart_dest,
            ignore=shutil.ignore_patterns("tests", "__snapshot__", "__pycache__"),
        )
        return chart_dest


def parse_promotion_receipt(
    receipt_data: dict[str, Any],
    *,
    expected_commit: str | None = None,
) -> tuple[str, dict[str, str]]:
    """Return `(commit_sha, {repository: digest})` from a verified Harbor promotion receipt."""
    if not isinstance(receipt_data, dict):
        raise PreflightError("promotion receipt must be a JSON object")

    artifacts = receipt_data.get("artifacts")
    published = receipt_data.get("published")
    if not isinstance(artifacts, list) or not artifacts:
        raise PreflightError("promotion receipt is missing non-empty 'artifacts'")
    if not isinstance(published, list) or not published:
        raise PreflightError("promotion receipt is missing non-empty 'published'")

    artifact_refs = {
        entry.get("reference")
        for entry in artifacts
        if isinstance(entry, dict) and isinstance(entry.get("reference"), str)
    }

    commit_shas: set[str] = set()
    repo_digests: dict[str, str] = {}
    for entry in published:
        if not isinstance(entry, dict):
            raise PreflightError("promotion receipt 'published' entries must be objects")
        repo = entry.get("repository")
        digest = entry.get("digest")
        tags = entry.get("tags")
        if not isinstance(repo, str) or not repo:
            raise PreflightError("promotion receipt entry missing repository name")
        if not isinstance(digest, str) or not DIGEST_RE.fullmatch(digest):
            raise PreflightError(f"promotion receipt has invalid digest for {repo}: {digest!r}")
        expected_ref = f"{REGISTRY}/{PROTECTED_PROJECT}/{repo}@{digest}"
        if expected_ref not in artifact_refs:
            raise PreflightError(
                f"promotion receipt missing verified artifact reference for {expected_ref}"
            )
        if repo in repo_digests and repo_digests[repo] != digest:
            raise PreflightError(f"promotion receipt has conflicting digests for {repo}")
        repo_digests[repo] = digest

        if not isinstance(tags, list):
            raise PreflightError(f"promotion receipt entry for {repo} missing tags list")
        entry_shas = [
            match.group(1)
            for tag in tags
            if isinstance(tag, str) and (match := SHA_TAG_RE.fullmatch(tag))
        ]
        if not entry_shas:
            raise PreflightError(
                f"promotion receipt entry for {repo} has no immutable sha-<40-hex> commit tag"
            )
        if len(set(entry_shas)) != 1:
            raise PreflightError(
                f"promotion receipt entry for {repo} carries multiple commit tags: {sorted(set(entry_shas))}"
            )
        commit_shas.add(entry_shas[0])

    if len(commit_shas) != 1:
        raise PreflightError(
            f"promotion receipt mixes multiple commits across published images: {sorted(commit_shas)}"
        )
    receipt_sha = next(iter(commit_shas))

    if expected_commit is not None:
        if not SHA40_RE.fullmatch(expected_commit):
            raise PreflightError(
                f"--reviewed-commit must be a full 40-character lowercase SHA, got {expected_commit!r}"
            )
        if expected_commit != receipt_sha:
            raise PreflightError(
                f"reviewed commit {expected_commit} does not match signed promotion receipt commit {receipt_sha}"
            )

    return receipt_sha, repo_digests


def parse_service_repositories(inventory_text: str) -> dict[str, str]:
    """Parse `{chart_service: repository_basename}` from docker/images/image_inventory.bzl."""
    tree = ast.parse(inventory_text)
    for node in tree.body:
        if isinstance(node, ast.Assign) and any(
            isinstance(target, ast.Name) and target.id == "PUBLISHABLE_IMAGES"
            for target in node.targets
        ):
            entries = ast.literal_eval(node.value)
            mapping: dict[str, str] = {}
            for entry in entries:
                if "chart_service" in entry and "repository" in entry:
                    mapping[entry["chart_service"]] = entry["repository"].split("/", 2)[-1]
            if not mapping:
                raise PreflightError("PUBLISHABLE_IMAGES contained no chart_service mappings")
            return mapping
    raise PreflightError("PUBLISHABLE_IMAGES not found in docker/images/image_inventory.bzl")


def newest_migration_version(source: TreeSource) -> str:
    versions = sorted(
        match.group(1)
        for name in source.list_dir(MIGRATIONS_REL)
        if (match := MIGRATION_VERSION_RE.match(name))
    )
    if not versions:
        raise PreflightError(f"no Ecto migrations found under {MIGRATIONS_REL}")
    return versions[-1]


def require_mapping(node: Any, label: str) -> dict[str, Any]:
    if not isinstance(node, dict):
        raise PreflightError(f"{label} must be a YAML mapping, got {type(node).__name__}")
    return node


def chart_expected_version(source: TreeSource) -> str | None:
    """Return the chart's own schema guard, or None when the tools image supplies it."""
    values = require_mapping(yaml.safe_load(source.read_text(VALUES_REL)), str(VALUES_REL))
    core = require_mapping(values.get("core"), f"{VALUES_REL} core")
    migrations = require_mapping(core.get("migrations"), f"{VALUES_REL} core.migrations")
    expected = migrations.get("expectedVersion")
    if expected == "":
        return None
    if not isinstance(expected, str) or not VERSION_RE.fullmatch(expected):
        raise PreflightError(
            f"{VALUES_REL} core.migrations.expectedVersion must be empty or a 14-digit string, "
            f"got {expected!r}"
        )
    return expected


def parse_argocd_parameters(source: TreeSource) -> dict[str, dict[str, Any]]:
    raw = require_mapping(
        yaml.safe_load(source.read_text(ARGOCD_SOURCE_REL)), str(ARGOCD_SOURCE_REL)
    )
    helm = require_mapping(raw.get("helm"), f"{ARGOCD_SOURCE_REL} helm")
    unsupported = [str(key) for key in raw if key != "helm"]
    unsupported += [f"helm.{key}" for key in helm if key != "parameters"]
    if unsupported:
        raise PreflightError(
            f"{ARGOCD_SOURCE_REL} may only set helm.parameters; "
            f"unsupported keys: {sorted(unsupported)}"
        )
    params = helm.get("parameters")
    if not isinstance(params, list):
        raise PreflightError(f"{ARGOCD_SOURCE_REL} missing helm.parameters list")
    parsed: dict[str, dict[str, Any]] = {}
    for entry in params:
        if not isinstance(entry, dict) or not isinstance(entry.get("name"), str):
            raise PreflightError(f"invalid Argo parameter entry in {ARGOCD_SOURCE_REL}: {entry!r}")
        name = entry["name"]
        if name in parsed:
            raise PreflightError(f"duplicate Argo parameter {name!r} in {ARGOCD_SOURCE_REL}")
        if "forcestring" in entry and not isinstance(entry["forcestring"], bool):
            raise PreflightError(
                f"Argo parameter {name!r} in {ARGOCD_SOURCE_REL} has non-boolean forcestring: "
                f"{entry['forcestring']!r}"
            )
        parsed[name] = entry
    return parsed


def require_forcestring_true(entry: dict[str, Any], name: str) -> None:
    if entry.get("forcestring") is not True:
        raise PreflightError(
            f"{name} in {ARGOCD_SOURCE_REL} must set forcestring: true (boolean), "
            f"got {entry.get('forcestring')!r}"
        )


def effective_migration_guard(
    params: dict[str, dict[str, Any]],
    source: TreeSource,
    *,
    label: str,
) -> tuple[str, str]:
    """Return `(version, source)` where source is `'pin'`, `'chart-default'` or `'tools-image'`.

    Without a pin or a chart value, `wait-migrations` requires every migration listed in the
    tools image, which is built from the same commit as the tree.
    """
    chart_version = chart_expected_version(source)
    entry = params.get("core.migrations.expectedVersion")
    if entry is None:
        if chart_version is not None:
            return chart_version, "chart-default"
        return newest_migration_version(source), "tools-image"
    value = entry.get("value")
    if not isinstance(value, str) or not VERSION_RE.fullmatch(value):
        raise PreflightError(
            f"{label} sets invalid core.migrations.expectedVersion pin: {value!r} "
            "(must be a 14-digit migration version string)"
        )
    return value, "pin"


def render_with_helm(
    chart_dir: Path,
    params: dict[str, dict[str, Any]],
    helm_binary: str | None = None,
) -> list[dict[str, Any]]:
    demo_values = chart_dir / "values-demo.yaml"
    if not demo_values.is_file():
        raise PreflightError(f"missing required demo values overlay: {VALUES_DEMO_REL}")
    helm = helm_binary or shutil.which("helm")
    if not helm:
        raise PreflightError("no Helm renderer available: install 'helm' or pass --helm-binary")
    cmd = [helm, "template", "serviceradar", str(chart_dir), "-n", "demo", "-f", str(demo_values)]
    for name, entry in params.items():
        flag = "--set-string" if entry.get("forcestring") is True else "--set"
        val = "" if entry.get("value") is None else str(entry.get("value"))
        cmd.extend([flag, f"{name}={val}"])
    proc = subprocess.run(cmd, capture_output=True, text=True, timeout=120, check=False)
    if proc.returncode != 0:
        raise PreflightError(f"helm template failed:\n{proc.stdout}\n{proc.stderr}")
    docs = []
    for doc in yaml.safe_load_all(proc.stdout):
        if isinstance(doc, dict) and doc.get("kind"):
            docs.append(doc)
    return docs


def render_demo_manifests(
    pr_source: TreeSource,
    pr_params: dict[str, dict[str, Any]],
    *,
    helm_binary: str | None = None,
) -> list[dict[str, Any]]:
    with tempfile.TemporaryDirectory(dir=os.environ.get("TEST_TMPDIR")) as tmp:
        chart_dir = pr_source.materialize_chart(Path(tmp))
        return render_with_helm(chart_dir, pr_params, helm_binary=helm_binary)


def find_workload(docs: list[dict[str, Any]], kind: str, name: str) -> dict[str, Any]:
    matches = [
        doc for doc in docs
        if doc.get("kind") == kind and (doc.get("metadata") or {}).get("name") == name
    ]
    if len(matches) != 1:
        raise PreflightError(
            f"expected exactly one rendered {kind}/{name}, found {len(matches)}"
        )
    return matches[0]


def verify_rendered_wait_migrations(
    docs: list[dict[str, Any]],
    expected_version: str,
) -> dict[str, str]:
    verified: dict[str, str] = {}
    for deployment_name in ("serviceradar-core", "serviceradar-web-ng"):
        doc = find_workload(docs, "Deployment", deployment_name)
        init_containers = (
            ((doc.get("spec") or {}).get("template") or {}).get("spec") or {}
        ).get("initContainers") or []
        waits = [c for c in init_containers if c.get("name") == "wait-migrations"]
        if len(waits) != 1:
            raise PreflightError(
                f"Deployment/{deployment_name} must render exactly one wait-migrations initContainer, "
                f"found {len(waits)}"
            )
        env_map = {
            entry["name"]: entry.get("value")
            for entry in (waits[0].get("env") or [])
            if isinstance(entry, dict) and "name" in entry
        }
        actual = env_map.get("MIGRATIONS_EXPECTED_VERSION")
        if actual != expected_version:
            raise PreflightError(
                f"Deployment/{deployment_name} wait-migrations rendered "
                f"MIGRATIONS_EXPECTED_VERSION={actual!r}, expected {expected_version!r}"
            )
        verified[deployment_name] = actual
    return verified


def verify_rendered_core_migrations_job(
    docs: list[dict[str, Any]],
    core_digest: str,
    service_repos: dict[str, str],
) -> str:
    repo = service_repos.get("core")
    if not repo:
        raise PreflightError("missing 'core' service mapping in docker/images/image_inventory.bzl")
    expected_image = f"{REGISTRY}/{PROTECTED_PROJECT}/{repo}@{core_digest}"
    doc = find_workload(docs, "Job", "serviceradar-core-migrations")
    pod_spec = ((doc.get("spec") or {}).get("template") or {}).get("spec") or {}
    containers = pod_spec.get("containers") or []
    images = [c.get("image") for c in containers if isinstance(c, dict)]
    if expected_image not in images:
        raise PreflightError(
            f"Job/serviceradar-core-migrations did not render pinned core digest {expected_image}; "
            f"rendered containers: {images}"
        )
    return expected_image


def run_preflight(
    *,
    receipt_data: dict[str, Any],
    reviewed_source: TreeSource,
    base_source: TreeSource,
    pr_source: TreeSource,
    expected_commit: str | None = None,
    require_services: Sequence[str] = (),
    helm_binary: str | None = None,
) -> dict[str, Any]:
    receipt_sha, receipt_digests = parse_promotion_receipt(
        receipt_data,
        expected_commit=expected_commit,
    )

    reviewed_newest = newest_migration_version(reviewed_source)
    reviewed_chart_default = chart_expected_version(reviewed_source)
    if reviewed_chart_default not in (None, reviewed_newest):
        raise PreflightError(
            f"reviewed commit {receipt_sha} has mismatched chart default "
            f"core.migrations.expectedVersion={reviewed_chart_default!r} vs newest migration "
            f"{reviewed_newest!r}"
        )
    reviewed_version = reviewed_newest

    service_repos = parse_service_repositories(reviewed_source.read_text(IMAGE_INVENTORY_REL))

    if pr_source.read_text(CHART_YAML_REL) != base_source.read_text(CHART_YAML_REL):
        raise PreflightError(
            f"digest-pin PR must not modify {CHART_YAML_REL}"
        )

    base_values_text = base_source.read_text(VALUES_REL)
    pr_values_text = pr_source.read_text(VALUES_REL)
    if pr_values_text != base_values_text:
        raise PreflightError(
            f"digest-pin PR must not modify {VALUES_REL}; pin core.migrations.expectedVersion "
            f"in {ARGOCD_SOURCE_REL} instead"
        )

    base_params = parse_argocd_parameters(base_source)
    pr_params = parse_argocd_parameters(pr_source)

    base_tag = (base_params.get("global.imageTag") or {}).get("value")
    pr_tag = (pr_params.get("global.imageTag") or {}).get("value")
    if pr_tag != base_tag:
        raise PreflightError(
            f"digest-pin PR must preserve global.imageTag ({base_tag!r} -> {pr_tag!r})"
        )

    for key in sorted(set(base_params) | set(pr_params)):
        if key == "core.migrations.expectedVersion" or key.startswith("image.digests."):
            continue
        if base_params.get(key) != pr_params.get(key):
            raise PreflightError(
                f"digest-pin PR must preserve unrelated Argo parameter {key!r} "
                f"({base_params.get(key)!r} -> {pr_params.get(key)!r})"
            )

    base_effective, base_guard_source = effective_migration_guard(
        base_params, base_source, label="deployment branch"
    )
    pr_effective, pr_guard_source = effective_migration_guard(
        pr_params, pr_source, label="pin PR"
    )

    if int(reviewed_version) < int(base_effective):
        raise PreflightError(
            f"downgrade disallowed: reviewed commit {receipt_sha} schema version "
            f"{reviewed_version} is older than deployment branch effective guard "
            f"{base_effective} ({base_guard_source})"
        )

    if int(pr_effective) < int(base_effective):
        raise PreflightError(
            f"downgrade disallowed: pin PR lowered effective migration guard "
            f"from {base_effective} to {pr_effective}"
        )

    advances_schema = int(reviewed_version) > int(base_effective)
    if advances_schema:
        pin_entry = pr_params.get("core.migrations.expectedVersion")
        if pin_entry is None or pr_effective != reviewed_version:
            raise PreflightError(
                f"reviewed commit {receipt_sha} advances schema version to {reviewed_version} "
                f"(deployment branch effective guard is {base_effective} from {base_guard_source}); "
                f"set parameter core.migrations.expectedVersion={reviewed_version!r} with "
                f"forcestring: true in {ARGOCD_SOURCE_REL}"
            )
        require_forcestring_true(pin_entry, "core.migrations.expectedVersion")
    else:
        if pr_effective != reviewed_version:
            raise PreflightError(
                f"pin PR effective migration guard {pr_effective} must match reviewed version "
                f"{reviewed_version}"
            )
        if pr_guard_source != base_guard_source:
            raise PreflightError(
                "pin PR must leave the core.migrations.expectedVersion guard unchanged when the "
                f"schema version does not advance ({base_guard_source} -> {pr_guard_source})"
            )
        if pr_guard_source == "pin":
            require_forcestring_true(
                pr_params["core.migrations.expectedVersion"],
                "core.migrations.expectedVersion",
            )

    base_digests = {
        k[len("image.digests."):]: v
        for k, v in base_params.items()
        if k.startswith("image.digests.")
    }
    pr_digests = {
        k[len("image.digests."):]: v
        for k, v in pr_params.items()
        if k.startswith("image.digests.")
    }

    for svc in sorted(base_digests):
        if svc not in pr_digests:
            raise PreflightError(
                f"digest-pin PR dropped existing digest pin image.digests.{svc}"
            )

    if "core" not in pr_digests:
        raise PreflightError(
            f"required service pin image.digests.core missing from {ARGOCD_SOURCE_REL}"
        )

    effective_required = set(require_services)
    if advances_schema:
        effective_required.add("core")

    verified_digests: dict[str, str] = {}
    for svc, entry in pr_digests.items():
        digest = entry.get("value")
        if not isinstance(digest, str) or not DIGEST_RE.fullmatch(digest):
            raise PreflightError(f"invalid digest value for image.digests.{svc}: {digest!r}")
        require_forcestring_true(entry, f"image.digests.{svc}")
        base_val = (base_digests.get(svc) or {}).get("value")
        if digest != base_val or svc in effective_required:
            repo = service_repos.get(svc)
            if not repo:
                raise PreflightError(
                    f"unknown chart service {svc!r} in image.digests.{svc}"
                )
            expected_digest = receipt_digests.get(repo)
            if expected_digest is None:
                raise PreflightError(
                    f"image.digests.{svc} ({repo}) is not present in promotion receipt published entries"
                )
            if digest != expected_digest:
                raise PreflightError(
                    f"image.digests.{svc} ({digest}) does not match promoted digest "
                    f"{expected_digest} for {repo}"
                )
            verified_digests[svc] = digest

    for svc in sorted(effective_required):
        if svc not in pr_digests:
            raise PreflightError(
                f"required service pin image.digests.{svc} missing from {ARGOCD_SOURCE_REL}"
            )

    docs = render_demo_manifests(
        pr_source,
        pr_params,
        helm_binary=helm_binary,
    )
    rendered_waits = verify_rendered_wait_migrations(
        docs, "" if pr_guard_source == "tools-image" else reviewed_version
    )
    core_migrations_image = verify_rendered_core_migrations_job(
        docs,
        pr_digests["core"]["value"],
        service_repos,
    )

    return {
        "reviewed_commit": receipt_sha,
        "reviewed_migration_version": reviewed_version,
        "base_effective_guard": base_effective,
        "base_guard_source": base_guard_source,
        "pr_effective_guard": pr_effective,
        "pr_guard_source": pr_guard_source,
        "verified_digests": verified_digests,
        "rendered_wait_migrations": rendered_waits,
        "rendered_core_migrations_job": core_migrations_image,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Preflight-check a signed demo digest-pin PR against the promotion receipt and chart."
    )
    parser.add_argument("--repo", type=Path, default=Path("."), help="Git repository root.")
    parser.add_argument("--receipt", type=Path, required=True, help="Path to Harbor promotion receipt.json.")
    parser.add_argument(
        "--reviewed-commit",
        default=None,
        help="Optional full 40-char reviewed commit SHA to assert against the receipt.",
    )
    parser.add_argument(
        "--base-ref",
        default="origin/demo/prod-release",
        help="Deployment branch git ref before the pin PR (default: origin/demo/prod-release).",
    )
    parser.add_argument(
        "--pr-dir",
        type=Path,
        default=None,
        help="Working directory of the candidate pin PR (defaults to --repo).",
    )
    parser.add_argument(
        "--require-service",
        action="append",
        default=[],
        help="Chart service key (e.g. core, webNg, agent) that must be pinned to the receipt digest.",
    )
    parser.add_argument("--helm-binary", default=None, help="Explicit path to helm binary.")
    args = parser.parse_args(argv)

    try:
        receipt_data = json.loads(args.receipt.read_text(encoding="utf-8"))
        receipt_sha, _ = parse_promotion_receipt(
            receipt_data,
            expected_commit=args.reviewed_commit,
        )
        repo = args.repo.resolve()
        reviewed_source = TreeSource(repo=repo, ref=receipt_sha)
        base_source = TreeSource(repo=repo, ref=args.base_ref)
        pr_source = TreeSource(directory=(args.pr_dir or repo))

        summary = run_preflight(
            receipt_data=receipt_data,
            reviewed_source=reviewed_source,
            base_source=base_source,
            pr_source=pr_source,
            expected_commit=args.reviewed_commit,
            require_services=args.require_service,
            helm_binary=args.helm_binary,
        )
    except (PreflightError, OSError, json.JSONDecodeError, yaml.YAMLError) as exc:
        print(f"demo pin preflight failed: {exc}", file=sys.stderr)
        return 1

    print(json.dumps(summary, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
