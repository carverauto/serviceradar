#!/usr/bin/env python3
"""Preflight validator for signed demo digest-pin pull requests into demo/prod-release.

Validates a candidate pin PR against:
1. The exact signed commit recorded in the Harbor promotion receipt.
2. Agreement between the reviewed commit's chart default (`values.yaml`) and its
   newest Ecto migration (`elixir/serviceradar_core/priv/repo/migrations/`).
3. The deployment branch's effective `core.migrations.expectedVersion` guard
   (existing `.argocd-source-serviceradar-demo-prod.yaml` parameter if present,
   otherwise the deployment branch's chart default).
   - If the effective guard is older than the reviewed schema version, the PR
     must add or raise the `core.migrations.expectedVersion` pin to match.
   - If the effective guard matches, it must remain unchanged.
   - Downgrades (effective guard newer than the reviewed schema version, or
     lowering/clearing the guard) are always rejected.
4. Protected digest parity between every changed/required `image.digests.*` pin
   and the promotion receipt's verified `published` entries.
5. Rendered Helm manifests (with `values-demo.yaml` and all Argo parameters):
   both `wait-migrations` init containers (`serviceradar-core` and
   `serviceradar-web-ng`) must carry `MIGRATIONS_EXPECTED_VERSION` equal to the
   reviewed schema version, and `serviceradar-core-migrations` plus pinned
   workloads must reference the verified protected digests.
"""

from __future__ import annotations

import argparse
import ast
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

# Workload mapping used to verify rendered manifests carry the pinned digests.
SERVICE_WORKLOADS: dict[str, tuple[tuple[str, str], ...]] = {
    "core": (
        ("Deployment", "serviceradar-core"),
        ("Job", "serviceradar-core-migrations"),
    ),
    "webNg": (("Deployment", "serviceradar-web-ng"),),
    "agent": (("Deployment", "serviceradar-agent"),),
    "agentGateway": (("Deployment", "serviceradar-agent-gateway"),),
    "datasvc": (("Deployment", "serviceradar-datasvc"),),
    "trapd": (("Deployment", "serviceradar-trapd"),),
    "logCollector": (("Deployment", "serviceradar-log-collector"),),
    "flowCollector": (("Deployment", "serviceradar-flow-collector"),),
    "bmpCollector": (("Deployment", "serviceradar-bmp-collector"),),
    "k8sInventory": (("Deployment", "serviceradar-k8s-inventory"),),
    "nvr": (("Deployment", "serviceradar-nvr"),),
    "faker": (("Deployment", "serviceradar-faker"),),
    "tools": (("Deployment", "serviceradar-tools"),),
}


class PreflightError(ValueError):
    """Raised when a demo pin PR violates a schema-guard or digest invariant."""


class TreeSource:
    """Read-only abstraction over either a filesystem directory or a git ref."""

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
        chart_dest = dest / "chart"
        if self.directory is not None:
            src_chart = self.directory / CHART_REL
            if not src_chart.is_dir():
                raise PreflightError(f"missing chart directory: {src_chart}")
            shutil.copytree(
                src_chart,
                chart_dest,
                ignore=shutil.ignore_patterns("tests", "__snapshot__", "__pycache__"),
            )
            return chart_dest
        chart_dest.mkdir(parents=True, exist_ok=True)
        archive = subprocess.run(
            ["git", "-C", str(self.repo), "archive", self.ref, CHART_REL.as_posix()],
            capture_output=True,
            check=False,
        )
        if archive.returncode != 0:
            raise PreflightError(
                f"unable to archive {CHART_REL} at {self.ref}: {archive.stderr.decode(errors='replace').strip()}"
            )
        extract_root = dest / "archive"
        extract_root.mkdir(parents=True, exist_ok=True)
        unpack = subprocess.run(
            ["tar", "-xf", "-", "-C", str(extract_root)],
            input=archive.stdout,
            capture_output=True,
            check=False,
        )
        if unpack.returncode != 0:
            raise PreflightError(
                f"unable to extract chart archive: {unpack.stderr.decode(errors='replace').strip()}"
            )
        extracted = extract_root / CHART_REL
        shutil.copytree(
            extracted,
            chart_dest,
            ignore=shutil.ignore_patterns("tests", "__snapshot__", "__pycache__"),
            dirs_exist_ok=True,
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


def chart_expected_version(source: TreeSource) -> str:
    values = yaml.safe_load(source.read_text(VALUES_REL)) or {}
    expected = (((values.get("core") or {}).get("migrations") or {}).get("expectedVersion"))
    if not isinstance(expected, str) or not VERSION_RE.fullmatch(expected):
        raise PreflightError(
            f"{VALUES_REL} core.migrations.expectedVersion must be a 14-digit string, got {expected!r}"
        )
    return expected


def chart_version(source: TreeSource) -> str:
    chart_yaml = yaml.safe_load(source.read_text(CHART_YAML_REL)) or {}
    version = chart_yaml.get("version")
    if not isinstance(version, str) or not version.strip():
        raise PreflightError(f"{CHART_YAML_REL} missing chart version")
    return version.strip()


def parse_argocd_parameters(source: TreeSource) -> dict[str, dict[str, Any]]:
    raw = yaml.safe_load(source.read_text(ARGOCD_SOURCE_REL)) or {}
    params = (raw.get("helm") or {}).get("parameters")
    if not isinstance(params, list):
        raise PreflightError(f"{ARGOCD_SOURCE_REL} missing helm.parameters list")
    parsed: dict[str, dict[str, Any]] = {}
    for entry in params:
        if not isinstance(entry, dict) or not isinstance(entry.get("name"), str):
            raise PreflightError(f"invalid Argo parameter entry in {ARGOCD_SOURCE_REL}: {entry!r}")
        name = entry["name"]
        if name in parsed:
            raise PreflightError(f"duplicate Argo parameter {name!r} in {ARGOCD_SOURCE_REL}")
        parsed[name] = entry
    return parsed


def effective_migration_guard(
    params: dict[str, dict[str, Any]],
    default_version: str,
    *,
    label: str,
) -> tuple[str, str]:
    """Return `(version, source)` where source is `'pin'` or `'chart-default'`."""
    entry = params.get("core.migrations.expectedVersion")
    if entry is None:
        return default_version, "chart-default"
    value = entry.get("value")
    if not isinstance(value, str) or not VERSION_RE.fullmatch(value):
        raise PreflightError(
            f"{label} sets invalid core.migrations.expectedVersion pin: {value!r} "
            "(must be a 14-digit migration version string)"
        )
    return value, "pin"


def set_nested(target: dict[str, Any], dotted_key: str, value: Any) -> None:
    parts = dotted_key.split(".")
    cursor = target
    for part in parts[:-1]:
        nxt = cursor.get(part)
        if not isinstance(nxt, dict):
            nxt = {}
            cursor[part] = nxt
        cursor = nxt
    cursor[parts[-1]] = value


def render_with_untt(
    chart_dir: Path,
    params: dict[str, dict[str, Any]],
    untt_binary: Path,
) -> list[dict[str, Any]]:
    tests_dir = chart_dir / "tests"
    tests_dir.mkdir(exist_ok=True)
    values_refs: list[str] = []
    demo_values = chart_dir / "values-demo.yaml"
    if demo_values.is_file():
        shutil.copy2(demo_values, tests_dir / "values-0-demo.yaml")
        values_refs.append("values-0-demo.yaml")

    overrides: dict[str, Any] = {}
    for name, entry in params.items():
        val = entry.get("value")
        if entry.get("forcestring"):
            val = "" if val is None else str(val)
        set_nested(overrides, name, val)
    (tests_dir / "values-1-argocd.yaml").write_text(
        yaml.safe_dump(overrides, sort_keys=False), encoding="utf-8"
    )
    values_refs.append("values-1-argocd.yaml")

    # Omit suite["templates"] so helm-unittest loads every template (including
    # cross-included templates such as templates/serviceradar-config.yaml).
    suite = {
        "suite": "demo pin preflight render",
        "release": {"name": "serviceradar", "namespace": "demo", "upgrade": True},
        "tests": [
            {
                "it": "all",
                "values": values_refs,
                "asserts": [{"matchSnapshot": {}}],
            }
        ],
    }
    (tests_dir / "preflight_render_test.yaml").write_text(json.dumps(suite), encoding="utf-8")
    env = {k: v for k, v in os.environ.items() if not k.startswith("HELM_")}
    proc = subprocess.run(
        [str(untt_binary), str(chart_dir)],
        env=env,
        capture_output=True,
        text=True,
        timeout=120,
        check=False,
    )
    if proc.returncode != 0:
        raise PreflightError(
            f"helm-unittest render failed:\n{proc.stdout}\n{proc.stderr}"
        )
    snap_file = tests_dir / "__snapshot__" / "preflight_render_test.yaml.snap"
    raw_snaps = yaml.safe_load(snap_file.read_text(encoding="utf-8")) or {}
    docs: list[dict[str, Any]] = []
    for _, doc_yaml in sorted((raw_snaps.get("all") or {}).items()):
        parsed = yaml.safe_load(doc_yaml)
        if isinstance(parsed, dict) and parsed.get("kind"):
            docs.append(parsed)
    return docs


def render_with_helm(
    chart_dir: Path,
    params: dict[str, dict[str, Any]],
    helm_binary: str,
) -> list[dict[str, Any]]:
    cmd = [helm_binary, "template", "serviceradar", str(chart_dir), "-n", "demo"]
    demo_values = chart_dir / "values-demo.yaml"
    if demo_values.is_file():
        cmd.extend(["-f", str(demo_values)])
    for name, entry in params.items():
        flag = "--set-string" if entry.get("forcestring") else "--set"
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
    pinned_services: list[str],
    untt_binary: Path | None = None,
    helm_binary: str | None = None,
) -> list[dict[str, Any]]:
    _ = pinned_services
    with tempfile.TemporaryDirectory(dir=os.environ.get("TEST_TMPDIR")) as tmp:
        chart_dir = pr_source.materialize_chart(Path(tmp))
        if untt_binary is not None:
            return render_with_untt(chart_dir, pr_params, untt_binary)
        helm = helm_binary or shutil.which("helm")
        if helm:
            return render_with_helm(chart_dir, pr_params, helm)
        env_untt = os.environ.get("SERVICERADAR_HELM_UNITTEST_BINARY")
        if env_untt:
            return render_with_untt(chart_dir, pr_params, Path(env_untt).resolve())
        raise PreflightError(
            "no Helm renderer available: install 'helm' or set SERVICERADAR_HELM_UNITTEST_BINARY"
        )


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


def verify_rendered_digests(
    docs: list[dict[str, Any]],
    pinned_digests: dict[str, str],
    service_repos: dict[str, str],
) -> dict[str, list[str]]:
    checked: dict[str, list[str]] = {}
    for service, digest in pinned_digests.items():
        repo = service_repos.get(service)
        if not repo:
            raise PreflightError(f"unknown chart service {service!r} in image.digests.*")
        expected_image = f"{REGISTRY}/{PROTECTED_PROJECT}/{repo}@{digest}"
        workloads = SERVICE_WORKLOADS.get(service, ())
        matched_workloads: list[str] = []
        for kind, name in workloads:
            doc = find_workload(docs, kind, name)
            pod_spec = ((doc.get("spec") or {}).get("template") or {}).get("spec") or {}
            containers = pod_spec.get("containers") or []
            images = [c.get("image") for c in containers if isinstance(c, dict)]
            if expected_image not in images:
                raise PreflightError(
                    f"{kind}/{name} did not render protected digest {expected_image}; "
                    f"rendered containers: {images}"
                )
            matched_workloads.append(f"{kind}/{name}")
        checked[service] = matched_workloads
    return checked


def run_preflight(
    *,
    receipt_data: dict[str, Any],
    reviewed_source: TreeSource,
    base_source: TreeSource,
    pr_source: TreeSource,
    expected_commit: str | None = None,
    require_services: list[str] = (),
    untt_binary: Path | None = None,
    helm_binary: str | None = None,
) -> dict[str, Any]:
    receipt_sha, receipt_digests = parse_promotion_receipt(
        receipt_data,
        expected_commit=expected_commit,
    )

    reviewed_newest = newest_migration_version(reviewed_source)
    reviewed_chart_default = chart_expected_version(reviewed_source)
    if reviewed_chart_default != reviewed_newest:
        raise PreflightError(
            f"reviewed commit {receipt_sha} has mismatched chart default "
            f"core.migrations.expectedVersion={reviewed_chart_default!r} vs newest migration "
            f"{reviewed_newest!r}"
        )
    reviewed_version = reviewed_newest

    service_repos = parse_service_repositories(reviewed_source.read_text(IMAGE_INVENTORY_REL))

    base_chart_ver = chart_version(base_source)
    pr_chart_ver = chart_version(pr_source)
    if pr_chart_ver != base_chart_ver:
        raise PreflightError(
            f"digest-pin PR must preserve Chart.yaml version {base_chart_ver!r}, got {pr_chart_ver!r}"
        )

    base_chart_default = chart_expected_version(base_source)
    pr_chart_default = chart_expected_version(pr_source)
    if pr_chart_default != base_chart_default:
        raise PreflightError(
            f"digest-pin PR must not modify helm/serviceradar/values.yaml expectedVersion "
            f"({base_chart_default!r} -> {pr_chart_default!r}); pin core.migrations.expectedVersion "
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
        base_params, base_chart_default, label="deployment branch"
    )
    pr_effective, pr_guard_source = effective_migration_guard(
        pr_params, pr_chart_default, label="pin PR"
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

    if int(reviewed_version) > int(base_effective):
        pin_entry = pr_params.get("core.migrations.expectedVersion")
        if pin_entry is None or pr_effective != reviewed_version:
            raise PreflightError(
                f"reviewed commit {receipt_sha} advances schema version to {reviewed_version} "
                f"(deployment branch effective guard is {base_effective} from {base_guard_source}); "
                f"set parameter core.migrations.expectedVersion={reviewed_version!r} with "
                f"forcestring: true in {ARGOCD_SOURCE_REL}"
            )
        if not pin_entry.get("forcestring"):
            raise PreflightError(
                f"core.migrations.expectedVersion pin in {ARGOCD_SOURCE_REL} must set forcestring: true"
            )
    else:
        if pr_effective != reviewed_version:
            raise PreflightError(
                f"pin PR effective migration guard {pr_effective} must match reviewed version "
                f"{reviewed_version}"
            )
        if pr_guard_source == "pin" and not pr_params["core.migrations.expectedVersion"].get("forcestring"):
            raise PreflightError(
                f"core.migrations.expectedVersion pin in {ARGOCD_SOURCE_REL} must set forcestring: true"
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

    changed_digests: dict[str, str] = {}
    for svc, entry in pr_digests.items():
        digest = entry.get("value")
        if not isinstance(digest, str) or not DIGEST_RE.fullmatch(digest):
            raise PreflightError(f"invalid digest value for image.digests.{svc}: {digest!r}")
        if not entry.get("forcestring"):
            raise PreflightError(
                f"image.digests.{svc} in {ARGOCD_SOURCE_REL} must set forcestring: true"
            )
        base_val = (base_digests.get(svc) or {}).get("value")
        if digest != base_val or svc in require_services:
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
            changed_digests[svc] = digest

    for svc in require_services:
        if svc not in pr_digests:
            raise PreflightError(
                f"required service pin image.digests.{svc} missing from {ARGOCD_SOURCE_REL}"
            )

    docs = render_demo_manifests(
        pr_source,
        pr_params,
        pinned_services=sorted(changed_digests),
        untt_binary=untt_binary,
        helm_binary=helm_binary,
    )
    rendered_waits = verify_rendered_wait_migrations(docs, reviewed_version)
    rendered_workloads = verify_rendered_digests(docs, changed_digests, service_repos)

    return {
        "reviewed_commit": receipt_sha,
        "reviewed_migration_version": reviewed_version,
        "base_effective_guard": base_effective,
        "base_guard_source": base_guard_source,
        "pr_effective_guard": pr_effective,
        "pr_guard_source": pr_guard_source,
        "verified_digests": changed_digests,
        "rendered_wait_migrations": rendered_waits,
        "rendered_workloads": rendered_workloads,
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
        "--pr-ref",
        default=None,
        help="Optional git ref of the candidate pin PR (defaults to reading --pr-dir / --repo worktree).",
    )
    parser.add_argument(
        "--pr-dir",
        type=Path,
        default=None,
        help="Working directory of the candidate pin PR (defaults to --repo when --pr-ref is omitted).",
    )
    parser.add_argument(
        "--require-service",
        action="append",
        default=[],
        help="Chart service key (e.g. core, webNg, agent) that must be pinned to the receipt digest.",
    )
    parser.add_argument("--helm-binary", default=None, help="Explicit path to helm binary.")
    parser.add_argument("--untt-binary", type=Path, default=None, help="Explicit path to helm-unittest untt binary.")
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
        if args.pr_ref is not None:
            pr_source = TreeSource(repo=repo, ref=args.pr_ref)
        else:
            pr_source = TreeSource(directory=(args.pr_dir or repo))

        summary = run_preflight(
            receipt_data=receipt_data,
            reviewed_source=reviewed_source,
            base_source=base_source,
            pr_source=pr_source,
            expected_commit=args.reviewed_commit,
            require_services=args.require_service,
            untt_binary=args.untt_binary,
            helm_binary=args.helm_binary,
        )
    except (PreflightError, OSError, json.JSONDecodeError, yaml.YAMLError) as exc:
        print(f"demo pin preflight failed: {exc}", file=sys.stderr)
        return 1

    print(json.dumps(summary, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
