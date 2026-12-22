#!/usr/bin/env python3
"""Tests for scripts/preflight-demo-pin.py against real chart rendering and git refs."""

from __future__ import annotations

import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest import mock

import yaml


def _repo_root() -> Path:
    srcdir = os.environ.get("TEST_SRCDIR")
    workspace = os.environ.get("TEST_WORKSPACE")
    if srcdir and workspace:
        candidate = Path(srcdir) / workspace
        if candidate.is_dir():
            return candidate
    return Path(__file__).resolve().parent.parent.parent


REPO_ROOT = _repo_root()
CHART_DIR = REPO_ROOT / "helm" / "serviceradar"
INVENTORY_FILE = REPO_ROOT / "docker" / "images" / "image_inventory.bzl"
SCRIPT_PATH = REPO_ROOT / "scripts" / "preflight-demo-pin.py"


def _load_preflight_module():
    spec = importlib.util.spec_from_file_location("preflight_demo_pin", SCRIPT_PATH)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(module)
    return module


preflight = _load_preflight_module()

SYNTHETIC_COMMIT = "1" * 40
CORE_DIGEST = "sha256:" + "a" * 64
WEB_DIGEST = "sha256:" + "b" * 64
AGENT_DIGEST = "sha256:" + "c" * 64
OTHER_DIGEST = "sha256:" + "d" * 64
NVR_DIGEST = "sha256:" + "e" * 64


def _set_nested(target: dict, dotted_key: str, value) -> None:
    parts = dotted_key.split(".")
    cursor = target
    for part in parts[:-1]:
        nxt = cursor.get(part)
        if not isinstance(nxt, dict):
            nxt = {}
            cursor[part] = nxt
        cursor = nxt
    cursor[parts[-1]] = value


def _render_with_untt(
    chart_dir: Path,
    params: dict[str, dict],
    untt_binary: Path,
) -> list[dict]:
    """Bazel RBE test renderer backed by helm-unittest when `helm` is absent."""
    demo_values = chart_dir / "values-demo.yaml"
    if not demo_values.is_file():
        raise preflight.PreflightError(
            f"missing required demo values overlay: {preflight.VALUES_DEMO_REL}"
        )
    tests_dir = chart_dir / "tests"
    tests_dir.mkdir(exist_ok=True)
    shutil.copy2(demo_values, tests_dir / "values-0-demo.yaml")

    overrides: dict = {}
    for name, entry in params.items():
        val = entry.get("value")
        if entry.get("forcestring") is True:
            val = "" if val is None else str(val)
        _set_nested(overrides, name, val)
    (tests_dir / "values-1-argocd.yaml").write_text(
        yaml.safe_dump(overrides, sort_keys=False), encoding="utf-8"
    )

    # Omit suite["templates"] so helm-unittest loads every template (including
    # cross-included templates such as templates/serviceradar-config.yaml).
    suite = {
        "suite": "demo pin preflight render",
        "release": {"name": "serviceradar", "namespace": "demo", "upgrade": False},
        "tests": [
            {
                "it": "all",
                "values": ["values-0-demo.yaml", "values-1-argocd.yaml"],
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
        raise preflight.PreflightError(
            f"helm-unittest render failed:\n{proc.stdout}\n{proc.stderr}"
        )
    snap_file = tests_dir / "__snapshot__" / "preflight_render_test.yaml.snap"
    raw_snaps = yaml.safe_load(snap_file.read_text(encoding="utf-8")) or {}
    docs: list[dict] = []
    for _, doc_yaml in sorted((raw_snaps.get("all") or {}).items()):
        parsed = yaml.safe_load(doc_yaml)
        if isinstance(parsed, dict) and parsed.get("kind"):
            docs.append(parsed)
    return docs


def _make_receipt(
    *,
    commit: str = SYNTHETIC_COMMIT,
    core_digest: str | None = CORE_DIGEST,
    web_digest: str | None = WEB_DIGEST,
    agent_digest: str | None = AGENT_DIGEST,
    nvr_digest: str | None = None,
    omit_artifact_ref: bool = False,
) -> dict:
    entries: list[tuple[str, str]] = []
    if core_digest is not None:
        entries.append(("serviceradar-core-elx", core_digest))
    if web_digest is not None:
        entries.append(("serviceradar-web-ng", web_digest))
    if agent_digest is not None:
        entries.append(("serviceradar-agent", agent_digest))
    if nvr_digest is not None:
        entries.append(("serviceradar-nvr", nvr_digest))
    artifacts = [
        {"reference": f"registry.carverauto.dev/serviceradar/{repo}@{digest}"}
        for repo, digest in entries
    ]
    if omit_artifact_ref:
        artifacts.pop(0)
    return {
        "artifacts": artifacts,
        "published": [
            {"repository": repo, "digest": digest, "tags": [f"sha-{commit}"]}
            for repo, digest in entries
        ],
    }


def _write_tree(
    root: Path,
    *,
    chart_expected_version: str,
    migration_versions: list[str],
    argocd_params: list[dict],
    chart_version: str = "1.10.0",
    chart_app_version: str | None = None,
    core_replicas: int | None = None,
    omit_demo_values: bool = False,
) -> Path:
    chart_dest = root / "helm" / "serviceradar"
    shutil.copytree(
        CHART_DIR,
        chart_dest,
        ignore=shutil.ignore_patterns("tests", "__snapshot__", "__pycache__", "BUILD.bazel"),
    )
    if omit_demo_values:
        (chart_dest / "values-demo.yaml").unlink()

    chart_yaml_path = chart_dest / "Chart.yaml"
    chart_yaml = yaml.safe_load(chart_yaml_path.read_text(encoding="utf-8"))
    chart_yaml["version"] = chart_version
    if chart_app_version is not None:
        chart_yaml["appVersion"] = chart_app_version
    chart_yaml_path.write_text(yaml.safe_dump(chart_yaml, sort_keys=False), encoding="utf-8")

    values_path = chart_dest / "values.yaml"
    values = yaml.safe_load(values_path.read_text(encoding="utf-8"))
    values["core"]["migrations"]["expectedVersion"] = chart_expected_version
    if core_replicas is not None:
        values["core"]["replicas"] = core_replicas
    values_path.write_text(yaml.safe_dump(values, sort_keys=False), encoding="utf-8")

    argocd_path = chart_dest / ".argocd-source-serviceradar-demo-prod.yaml"
    argocd_path.write_text(
        yaml.safe_dump({"helm": {"parameters": argocd_params}}, sort_keys=False),
        encoding="utf-8",
    )

    migrations_dir = root / "elixir" / "serviceradar_core" / "priv" / "repo" / "migrations"
    migrations_dir.mkdir(parents=True, exist_ok=True)
    for version in migration_versions:
        (migrations_dir / f"{version}_synthetic_migration.exs").write_text(
            "defmodule SyntheticMigration do end\n", encoding="utf-8"
        )

    inventory_dest = root / "docker" / "images" / "image_inventory.bzl"
    inventory_dest.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(INVENTORY_FILE, inventory_dest)
    return root


def _base_params(*, expected_version_pin: str | None = None, digests: dict[str, str] | None = None) -> list[dict]:
    params = [
        {"name": "global.imageTag", "value": "v1.10.0", "forcestring": True},
        {
            "name": "image.name",
            "value": "registry.carverauto.dev/serviceradar/serviceradar-web-ng",
            "forcestring": True,
        },
    ]
    if expected_version_pin is not None:
        params.append(
            {
                "name": "core.migrations.expectedVersion",
                "value": expected_version_pin,
                "forcestring": True,
            }
        )
    for service, digest in (digests or {}).items():
        params.append(
            {
                "name": f"image.digests.{service}",
                "value": digest,
                "forcestring": True,
            }
        )
    return params


class DemoPinPreflightTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        untt_env = os.environ.get("SERVICERADAR_HELM_UNITTEST_BINARY")
        cls.untt = Path(untt_env).resolve() if untt_env else None
        cls.helm = shutil.which("helm") if cls.untt is None else None
        if cls.untt is None and cls.helm is None:
            raise AssertionError("set SERVICERADAR_HELM_UNITTEST_BINARY or install helm")

    def _run(self, *, reviewed_dir: Path, base_dir: Path, pr_dir: Path, receipt: dict, require_services=()):
        def _invoke():
            return preflight.run_preflight(
                receipt_data=receipt,
                reviewed_source=preflight.TreeSource(directory=reviewed_dir),
                base_source=preflight.TreeSource(directory=base_dir),
                pr_source=preflight.TreeSource(directory=pr_dir),
                expected_commit=SYNTHETIC_COMMIT,
                require_services=require_services,
                helm_binary=self.helm,
            )

        if self.untt is not None:
            with mock.patch.object(
                preflight,
                "render_with_helm",
                side_effect=lambda chart_dir, params, helm_binary=None: _render_with_untt(
                    chart_dir, params, self.untt
                ),
            ):
                return _invoke()
        return _invoke()

    def test_absent_pin_with_older_chart_default_requires_and_accepts_added_guard_pin(self):
        with tempfile.TemporaryDirectory(dir=os.environ.get("TEST_TMPDIR")) as tmp:
            root = Path(tmp)
            reviewed = _write_tree(
                root / "reviewed",
                chart_expected_version="20261213045016",
                migration_versions=["20261211160000", "20261213045016"],
                argocd_params=_base_params(),
            )
            base = _write_tree(
                root / "base",
                chart_expected_version="20261211160000",
                migration_versions=["20261211160000"],
                argocd_params=_base_params(),
            )
            pr_missing_guard = _write_tree(
                root / "pr-missing",
                chart_expected_version="20261211160000",
                migration_versions=["20261211160000"],
                argocd_params=_base_params(
                    digests={"core": CORE_DIGEST, "webNg": WEB_DIGEST, "agent": AGENT_DIGEST}
                ),
            )
            pr_with_guard = _write_tree(
                root / "pr-ok",
                chart_expected_version="20261211160000",
                migration_versions=["20261211160000"],
                argocd_params=_base_params(
                    expected_version_pin="20261213045016",
                    digests={
                        "core": CORE_DIGEST,
                        "webNg": WEB_DIGEST,
                        "agent": AGENT_DIGEST,
                        "nvr": NVR_DIGEST,
                    },
                ),
            )

            receipt = _make_receipt(nvr_digest=NVR_DIGEST)
            with self.assertRaisesRegex(preflight.PreflightError, "advances schema version to 20261213045016"):
                self._run(reviewed_dir=reviewed, base_dir=base, pr_dir=pr_missing_guard, receipt=receipt)

            summary = self._run(reviewed_dir=reviewed, base_dir=base, pr_dir=pr_with_guard, receipt=receipt)
            self.assertEqual(summary["base_effective_guard"], "20261211160000")
            self.assertEqual(summary["base_guard_source"], "chart-default")
            self.assertEqual(summary["pr_effective_guard"], "20261213045016")
            self.assertEqual(summary["pr_guard_source"], "pin")
            self.assertEqual(
                summary["rendered_wait_migrations"],
                {
                    "serviceradar-core": "20261213045016",
                    "serviceradar-web-ng": "20261213045016",
                },
            )
            self.assertEqual(
                summary["rendered_core_migrations_job"],
                f"registry.carverauto.dev/serviceradar/serviceradar-core-elx@{CORE_DIGEST}",
            )
            self.assertEqual(summary["verified_digests"]["nvr"], NVR_DIGEST)

    def test_core_digest_required_by_default_and_verified_when_unchanged(self):
        with tempfile.TemporaryDirectory(dir=os.environ.get("TEST_TMPDIR")) as tmp:
            root = Path(tmp)
            reviewed_new = _write_tree(
                root / "reviewed-new",
                chart_expected_version="20261213045016",
                migration_versions=["20261211160000", "20261213045016"],
                argocd_params=_base_params(),
            )
            base_tag_only = _write_tree(
                root / "base-tag-only",
                chart_expected_version="20261211160000",
                migration_versions=["20261211160000"],
                argocd_params=_base_params(),
            )
            pr_web_only = _write_tree(
                root / "pr-web-only",
                chart_expected_version="20261211160000",
                migration_versions=["20261211160000"],
                argocd_params=_base_params(
                    expected_version_pin="20261213045016",
                    digests={"webNg": WEB_DIGEST},
                ),
            )
            receipt = _make_receipt()
            with self.assertRaisesRegex(preflight.PreflightError, "image.digests.core missing"):
                self._run(
                    reviewed_dir=reviewed_new,
                    base_dir=base_tag_only,
                    pr_dir=pr_web_only,
                    receipt=receipt,
                )

            # Advancing schema while leaving an older core pin unchanged must also fail by default.
            base_old_core = _write_tree(
                root / "base-old-core",
                chart_expected_version="20261211160000",
                migration_versions=["20261211160000"],
                argocd_params=_base_params(digests={"core": OTHER_DIGEST}),
            )
            pr_stale_core = _write_tree(
                root / "pr-stale-core",
                chart_expected_version="20261211160000",
                migration_versions=["20261211160000"],
                argocd_params=_base_params(
                    expected_version_pin="20261213045016",
                    digests={"core": OTHER_DIGEST, "webNg": WEB_DIGEST},
                ),
            )
            with self.assertRaisesRegex(preflight.PreflightError, "image.digests.core .* does not match promoted digest"):
                self._run(
                    reviewed_dir=reviewed_new,
                    base_dir=base_old_core,
                    pr_dir=pr_stale_core,
                    receipt=receipt,
                )

            # Same schema version with unchanged core pin and webNg-only receipt succeeds and checks migration Job.
            reviewed_same = _write_tree(
                root / "reviewed-same",
                chart_expected_version="20261211160000",
                migration_versions=["20261211160000"],
                argocd_params=_base_params(),
            )
            pr_web_fastpath = _write_tree(
                root / "pr-web-fastpath",
                chart_expected_version="20261211160000",
                migration_versions=["20261211160000"],
                argocd_params=_base_params(digests={"core": OTHER_DIGEST, "webNg": WEB_DIGEST}),
            )
            web_only_receipt = _make_receipt(core_digest=None, web_digest=WEB_DIGEST, agent_digest=None)
            summary = self._run(
                reviewed_dir=reviewed_same,
                base_dir=base_old_core,
                pr_dir=pr_web_fastpath,
                receipt=web_only_receipt,
            )
            self.assertEqual(
                summary["rendered_core_migrations_job"],
                f"registry.carverauto.dev/serviceradar/serviceradar-core-elx@{OTHER_DIGEST}",
            )
            self.assertEqual(summary["verified_digests"], {"webNg": WEB_DIGEST})

    def test_existing_older_pin_must_advance_and_matching_guard_stays_unchanged(self):
        with tempfile.TemporaryDirectory(dir=os.environ.get("TEST_TMPDIR")) as tmp:
            root = Path(tmp)
            reviewed = _write_tree(
                root / "reviewed",
                chart_expected_version="20261213045016",
                migration_versions=["20261211160000", "20261212090000", "20261213045016"],
                argocd_params=_base_params(),
            )
            base_with_older_pin = _write_tree(
                root / "base-older-pin",
                chart_expected_version="20261211160000",
                migration_versions=["20261211160000"],
                argocd_params=_base_params(expected_version_pin="20261212090000"),
            )
            pr_stale_pin = _write_tree(
                root / "pr-stale-pin",
                chart_expected_version="20261211160000",
                migration_versions=["20261211160000"],
                argocd_params=_base_params(
                    expected_version_pin="20261212090000",
                    digests={"core": CORE_DIGEST, "webNg": WEB_DIGEST, "agent": AGENT_DIGEST},
                ),
            )
            pr_updated_pin = _write_tree(
                root / "pr-updated-pin",
                chart_expected_version="20261211160000",
                migration_versions=["20261211160000"],
                argocd_params=_base_params(
                    expected_version_pin="20261213045016",
                    digests={"core": CORE_DIGEST, "webNg": WEB_DIGEST, "agent": AGENT_DIGEST},
                ),
            )
            receipt = _make_receipt()

            with self.assertRaisesRegex(preflight.PreflightError, "advances schema version"):
                self._run(reviewed_dir=reviewed, base_dir=base_with_older_pin, pr_dir=pr_stale_pin, receipt=receipt)

            summary = self._run(
                reviewed_dir=reviewed, base_dir=base_with_older_pin, pr_dir=pr_updated_pin, receipt=receipt
            )
            self.assertEqual(summary["base_effective_guard"], "20261212090000")
            self.assertEqual(summary["base_guard_source"], "pin")
            self.assertEqual(summary["pr_effective_guard"], "20261213045016")

            reviewed_same = _write_tree(
                root / "reviewed-same",
                chart_expected_version="20261211160000",
                migration_versions=["20261211160000"],
                argocd_params=_base_params(),
            )
            base_same = _write_tree(
                root / "base-same",
                chart_expected_version="20261211160000",
                migration_versions=["20261211160000"],
                argocd_params=_base_params(),
            )
            pr_same = _write_tree(
                root / "pr-same",
                chart_expected_version="20261211160000",
                migration_versions=["20261211160000"],
                argocd_params=_base_params(
                    digests={"core": CORE_DIGEST, "webNg": WEB_DIGEST, "agent": AGENT_DIGEST}
                ),
            )
            same_summary = self._run(
                reviewed_dir=reviewed_same, base_dir=base_same, pr_dir=pr_same, receipt=receipt
            )
            self.assertEqual(same_summary["pr_guard_source"], "chart-default")
            self.assertEqual(
                same_summary["rendered_wait_migrations"],
                {
                    "serviceradar-core": "20261211160000",
                    "serviceradar-web-ng": "20261211160000",
                },
            )

    def test_equal_schema_preserves_guard_pin_presence(self):
        version = "20261211160000"
        with tempfile.TemporaryDirectory(dir=os.environ.get("TEST_TMPDIR")) as tmp:
            root = Path(tmp)
            trees = {
                (role, pin): _write_tree(
                    root / f"{role}-{pin}",
                    chart_expected_version=version,
                    migration_versions=[version],
                    argocd_params=_base_params(expected_version_pin=pin, digests=digests),
                )
                for role, digests in (("base", None), ("pr", {"core": CORE_DIGEST}))
                for pin in (None, version)
            }
            receipt = _make_receipt()

            for label, base_pin, pr_pin in (("cleared", version, None), ("added", None, version)):
                with self.subTest(label), self.assertRaisesRegex(
                    preflight.PreflightError, "guard unchanged"
                ):
                    self._run(
                        reviewed_dir=trees["base", None],
                        base_dir=trees["base", base_pin],
                        pr_dir=trees["pr", pr_pin],
                        receipt=receipt,
                    )

            summary = self._run(
                reviewed_dir=trees["base", None],
                base_dir=trees["base", version],
                pr_dir=trees["pr", version],
                receipt=receipt,
            )
            self.assertEqual(summary["pr_guard_source"], "pin")
            self.assertEqual(summary["pr_effective_guard"], version)

    def test_chart_without_a_version_takes_the_guard_from_its_migrations(self):
        old, new = "20261211160000", "20261213045016"
        digests = {"core": CORE_DIGEST}
        with tempfile.TemporaryDirectory(dir=os.environ.get("TEST_TMPDIR")) as tmp:
            root = Path(tmp)
            trees = {
                name: _write_tree(
                    root / name,
                    chart_expected_version="",
                    migration_versions=versions,
                    argocd_params=_base_params(expected_version_pin=pin, digests=pinned),
                )
                for name, versions, pin, pinned in (
                    ("base", [old], None, None),
                    ("reviewed", [old, new], None, None),
                    ("pr", [old], None, digests),
                    ("pr-pinned", [old], new, digests),
                )
            }
            receipt = _make_receipt()

            # The deployed tools image lists only the old migrations, so the pin PR must name
            # the newer schema its core image expects.
            with self.assertRaisesRegex(preflight.PreflightError, f"advances schema version to {new}"):
                self._run(
                    reviewed_dir=trees["reviewed"],
                    base_dir=trees["base"],
                    pr_dir=trees["pr"],
                    receipt=receipt,
                )
            summary = self._run(
                reviewed_dir=trees["reviewed"],
                base_dir=trees["base"],
                pr_dir=trees["pr-pinned"],
                receipt=receipt,
            )
            self.assertEqual(summary["base_effective_guard"], old)
            self.assertEqual(set(summary["rendered_wait_migrations"].values()), {new})

            summary = self._run(
                reviewed_dir=trees["base"],
                base_dir=trees["base"],
                pr_dir=trees["pr"],
                receipt=receipt,
            )
            self.assertEqual(summary["pr_effective_guard"], old)
            self.assertEqual(set(summary["rendered_wait_migrations"].values()), {""})

    def test_argocd_source_rejects_overrides_outside_helm_parameters(self):
        version = "20261211160000"
        params = _base_params(digests={"core": CORE_DIGEST})
        cases = {
            "values": ({"helm": {"parameters": params, "values": "core: {}"}}, "helm.values"),
            "values-object": (
                {"helm": {"parameters": params, "valuesObject": {"core": {"replicas": 7}}}},
                "helm.valuesObject",
            ),
            "value-files": (
                {"helm": {"parameters": params, "valueFiles": ["other.yaml"]}},
                "helm.valueFiles",
            ),
            "file-parameters": (
                {"helm": {"parameters": params, "fileParameters": []}},
                "helm.fileParameters",
            ),
            "top-level": ({"helm": {"parameters": params}, "kustomize": {}}, "kustomize"),
            "root-list": ([], "must be a YAML mapping"),
            "helm-list": ({"helm": []}, "must be a YAML mapping"),
            "helm-string": ({"helm": "parameters"}, "must be a YAML mapping"),
        }
        with tempfile.TemporaryDirectory(dir=os.environ.get("TEST_TMPDIR")) as tmp:
            root = Path(tmp)
            base = _write_tree(
                root / "base",
                chart_expected_version=version,
                migration_versions=[version],
                argocd_params=_base_params(),
            )
            pr = _write_tree(
                root / "pr",
                chart_expected_version=version,
                migration_versions=[version],
                argocd_params=params,
            )
            for label, (content, message) in cases.items():
                with self.subTest(label):
                    (pr / preflight.ARGOCD_SOURCE_REL).write_text(
                        yaml.safe_dump(content), encoding="utf-8"
                    )
                    with self.assertRaisesRegex(preflight.PreflightError, message):
                        self._run(reviewed_dir=base, base_dir=base, pr_dir=pr, receipt=_make_receipt())

    def test_chart_values_reject_non_mapping_nodes(self):
        version = "20261211160000"
        with tempfile.TemporaryDirectory(dir=os.environ.get("TEST_TMPDIR")) as tmp:
            tree = _write_tree(
                Path(tmp) / "tree",
                chart_expected_version=version,
                migration_versions=[version],
                argocd_params=_base_params(digests={"core": CORE_DIGEST}),
            )
            for content in (["core"], {"core": "migrations"}, {"core": {"migrations": [version]}}):
                with self.subTest(content=content):
                    (tree / preflight.VALUES_REL).write_text(
                        yaml.safe_dump(content), encoding="utf-8"
                    )
                    with self.assertRaisesRegex(preflight.PreflightError, "must be a YAML mapping"):
                        self._run(reviewed_dir=tree, base_dir=tree, pr_dir=tree, receipt=_make_receipt())

    def test_chart_values_forcestring_and_demo_overlay_invariants(self):
        with tempfile.TemporaryDirectory(dir=os.environ.get("TEST_TMPDIR")) as tmp:
            root = Path(tmp)
            receipt = _make_receipt()
            base = _write_tree(
                root / "base",
                chart_expected_version="20261211160000",
                migration_versions=["20261211160000"],
                argocd_params=_base_params(),
            )

            # Mutating Chart.yaml appVersion outside `version` must be rejected.
            pr_chart_app_ver = _write_tree(
                root / "pr-chart-app-ver",
                chart_expected_version="20261211160000",
                migration_versions=["20261211160000"],
                chart_app_version="9.9.9-synthetic",
                argocd_params=_base_params(digests={"core": CORE_DIGEST}),
            )
            with self.assertRaisesRegex(preflight.PreflightError, "must not modify helm/serviceradar/Chart.yaml"):
                self._run(reviewed_dir=base, base_dir=base, pr_dir=pr_chart_app_ver, receipt=receipt)

            # Mutating values.yaml outside `expectedVersion` must be rejected.
            pr_values_replicas = _write_tree(
                root / "pr-values-replicas",
                chart_expected_version="20261211160000",
                migration_versions=["20261211160000"],
                core_replicas=7,
                argocd_params=_base_params(digests={"core": CORE_DIGEST}),
            )
            with self.assertRaisesRegex(preflight.PreflightError, "must not modify helm/serviceradar/values.yaml"):
                self._run(reviewed_dir=base, base_dir=base, pr_dir=pr_values_replicas, receipt=receipt)

            # Quoted string `"false"` or `"true"` for forcestring must be rejected.
            for bad_forcestring in ("false", "true", 1):
                params_bad_fs = _base_params(digests={"core": CORE_DIGEST})
                params_bad_fs[-1]["forcestring"] = bad_forcestring
                pr_bad_fs = _write_tree(
                    root / f"pr-bad-fs-{bad_forcestring}",
                    chart_expected_version="20261211160000",
                    migration_versions=["20261211160000"],
                    argocd_params=params_bad_fs,
                )
                with self.assertRaisesRegex(preflight.PreflightError, "non-boolean forcestring"):
                    self._run(reviewed_dir=base, base_dir=base, pr_dir=pr_bad_fs, receipt=receipt)

            # Missing values-demo.yaml must fail rather than falling back to chart defaults.
            pr_no_demo_overlay = _write_tree(
                root / "pr-no-demo-overlay",
                chart_expected_version="20261211160000",
                migration_versions=["20261211160000"],
                argocd_params=_base_params(digests={"core": CORE_DIGEST}),
                omit_demo_values=True,
            )
            with self.assertRaisesRegex(preflight.PreflightError, "missing required demo values overlay"):
                self._run(reviewed_dir=base, base_dir=base, pr_dir=pr_no_demo_overlay, receipt=receipt)

            # Also verify production render_with_helm enforces values-demo.yaml before invoking helm.
            with self.assertRaisesRegex(preflight.PreflightError, "missing required demo values overlay"):
                preflight.render_with_helm(
                    pr_no_demo_overlay / "helm" / "serviceradar",
                    {},
                    helm_binary="/nonexistent/helm",
                )

    def test_downgrades_and_mismatches_are_rejected(self):
        with tempfile.TemporaryDirectory(dir=os.environ.get("TEST_TMPDIR")) as tmp:
            root = Path(tmp)
            receipt = _make_receipt()

            older_reviewed = _write_tree(
                root / "older-reviewed",
                chart_expected_version="20261211160000",
                migration_versions=["20261211160000"],
                argocd_params=_base_params(),
            )
            newer_base_pin = _write_tree(
                root / "newer-base-pin",
                chart_expected_version="20261211160000",
                migration_versions=["20261211160000"],
                argocd_params=_base_params(expected_version_pin="20261213045016"),
            )
            pr_downgrade = _write_tree(
                root / "pr-downgrade",
                chart_expected_version="20261211160000",
                migration_versions=["20261211160000"],
                argocd_params=_base_params(
                    expected_version_pin="20261211160000",
                    digests={"core": CORE_DIGEST, "webNg": WEB_DIGEST, "agent": AGENT_DIGEST},
                ),
            )
            with self.assertRaisesRegex(preflight.PreflightError, "downgrade disallowed"):
                self._run(reviewed_dir=older_reviewed, base_dir=newer_base_pin, pr_dir=pr_downgrade, receipt=receipt)

            newer_base_default = _write_tree(
                root / "newer-base-default",
                chart_expected_version="20261213045016",
                migration_versions=["20261211160000", "20261213045016"],
                argocd_params=_base_params(),
            )
            with self.assertRaisesRegex(preflight.PreflightError, "downgrade disallowed"):
                self._run(
                    reviewed_dir=older_reviewed,
                    base_dir=newer_base_default,
                    pr_dir=_write_tree(
                        root / "pr-downgrade-default",
                        chart_expected_version="20261213045016",
                        migration_versions=["20261211160000", "20261213045016"],
                        argocd_params=_base_params(
                            digests={"core": CORE_DIGEST, "webNg": WEB_DIGEST, "agent": AGENT_DIGEST}
                        ),
                    ),
                    receipt=receipt,
                )

            mismatched_reviewed = _write_tree(
                root / "mismatched-reviewed",
                chart_expected_version="20261211160000",
                migration_versions=["20261211160000", "20261213045016"],
                argocd_params=_base_params(),
            )
            with self.assertRaisesRegex(preflight.PreflightError, "mismatched chart default"):
                self._run(
                    reviewed_dir=mismatched_reviewed,
                    base_dir=older_reviewed,
                    pr_dir=pr_downgrade,
                    receipt=receipt,
                )

            with self.assertRaisesRegex(preflight.PreflightError, "missing verified artifact reference"):
                self._run(
                    reviewed_dir=older_reviewed,
                    base_dir=older_reviewed,
                    pr_dir=pr_downgrade,
                    receipt=_make_receipt(omit_artifact_ref=True),
                )

            pr_wrong_digest = _write_tree(
                root / "pr-wrong-digest",
                chart_expected_version="20261211160000",
                migration_versions=["20261211160000"],
                argocd_params=_base_params(
                    digests={"core": OTHER_DIGEST, "webNg": WEB_DIGEST, "agent": AGENT_DIGEST}
                ),
            )
            with self.assertRaisesRegex(preflight.PreflightError, "does not match promoted digest"):
                self._run(
                    reviewed_dir=older_reviewed,
                    base_dir=older_reviewed,
                    pr_dir=pr_wrong_digest,
                    receipt=receipt,
                )

            pr_empty_guard = _write_tree(
                root / "pr-empty-guard",
                chart_expected_version="20261211160000",
                migration_versions=["20261211160000"],
                argocd_params=_base_params(
                    expected_version_pin="",
                    digests={"core": CORE_DIGEST, "webNg": WEB_DIGEST, "agent": AGENT_DIGEST},
                ),
            )
            with self.assertRaisesRegex(preflight.PreflightError, "invalid core.migrations.expectedVersion pin"):
                self._run(
                    reviewed_dir=older_reviewed,
                    base_dir=older_reviewed,
                    pr_dir=pr_empty_guard,
                    receipt=receipt,
                )

            mutated_params = _base_params(
                digests={"core": CORE_DIGEST, "webNg": WEB_DIGEST, "agent": AGENT_DIGEST}
            )
            mutated_params.append({"name": "core.replicas", "value": "3", "forcestring": False})
            pr_unrelated_param = _write_tree(
                root / "pr-unrelated-param",
                chart_expected_version="20261211160000",
                migration_versions=["20261211160000"],
                argocd_params=mutated_params,
            )
            with self.assertRaisesRegex(preflight.PreflightError, "preserve unrelated Argo parameter"):
                self._run(
                    reviewed_dir=older_reviewed,
                    base_dir=older_reviewed,
                    pr_dir=pr_unrelated_param,
                    receipt=receipt,
                )

    def test_cli_validates_real_git_refs_from_signed_receipt_commit(self):
        with tempfile.TemporaryDirectory(dir=os.environ.get("TEST_TMPDIR")) as tmp:
            root = Path(tmp)
            repo = root / "repo"
            repo.mkdir()
            env = dict(
                os.environ,
                GIT_AUTHOR_NAME="Synthetic Test",
                GIT_AUTHOR_EMAIL="synthetic@example.test",
                GIT_COMMITTER_NAME="Synthetic Test",
                GIT_COMMITTER_EMAIL="synthetic@example.test",
                GIT_CONFIG_NOSYSTEM="1",
                GIT_CONFIG_GLOBAL="/dev/null",
            )
            subprocess.run(["git", "init", "-b", "demo/prod-release", str(repo)], check=True, env=env, capture_output=True)

            _write_tree(
                repo,
                chart_expected_version="20261211160000",
                migration_versions=["20261211160000"],
                argocd_params=_base_params(),
            )
            subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True, env=env, capture_output=True)
            subprocess.run(["git", "-C", str(repo), "commit", "-m", "base release"], check=True, env=env, capture_output=True)

            subprocess.run(["git", "-C", str(repo), "checkout", "-b", "reviewed"], check=True, env=env, capture_output=True)
            values_path = repo / "helm" / "serviceradar" / "values.yaml"
            values = yaml.safe_load(values_path.read_text(encoding="utf-8"))
            values["core"]["migrations"]["expectedVersion"] = "20261213045016"
            values_path.write_text(yaml.safe_dump(values, sort_keys=False), encoding="utf-8")
            (
                repo
                / "elixir"
                / "serviceradar_core"
                / "priv"
                / "repo"
                / "migrations"
                / "20261213045016_synthetic_new.exs"
            ).write_text("defmodule SyntheticNew do end\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True, env=env, capture_output=True)
            subprocess.run(["git", "-C", str(repo), "commit", "-m", "reviewed feature"], check=True, env=env, capture_output=True)
            reviewed_sha = subprocess.check_output(
                ["git", "-C", str(repo), "rev-parse", "HEAD"], text=True
            ).strip()

            subprocess.run(
                ["git", "-C", str(repo), "checkout", "-b", "pin-pr", "demo/prod-release"],
                check=True,
                env=env,
                capture_output=True,
            )
            argocd_path = repo / "helm" / "serviceradar" / ".argocd-source-serviceradar-demo-prod.yaml"
            argocd_path.write_text(
                yaml.safe_dump(
                    {
                        "helm": {
                            "parameters": _base_params(
                                expected_version_pin="20261213045016",
                                digests={"core": CORE_DIGEST, "webNg": WEB_DIGEST, "agent": AGENT_DIGEST},
                            )
                        }
                    },
                    sort_keys=False,
                ),
                encoding="utf-8",
            )

            receipt_path = root / "receipt.json"
            receipt_path.write_text(json.dumps(_make_receipt(commit=reviewed_sha)), encoding="utf-8")

            argv = [
                "--repo",
                str(repo),
                "--receipt",
                str(receipt_path),
                "--reviewed-commit",
                reviewed_sha,
                "--base-ref",
                "demo/prod-release",
            ]
            if self.untt is not None:
                with mock.patch.object(
                    preflight,
                    "render_with_helm",
                    side_effect=lambda chart_dir, params, helm_binary=None: _render_with_untt(
                        chart_dir, params, self.untt
                    ),
                ):
                    rc = preflight.main(argv)
            else:
                rc = preflight.main([*argv, "--helm-binary", str(self.helm)])
            self.assertEqual(rc, 0)


if __name__ == "__main__":
    unittest.main()
