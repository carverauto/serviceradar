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


def _make_receipt(
    *,
    commit: str = SYNTHETIC_COMMIT,
    core_digest: str = CORE_DIGEST,
    web_digest: str = WEB_DIGEST,
    agent_digest: str = AGENT_DIGEST,
    omit_artifact_ref: bool = False,
) -> dict:
    entries = [
        ("serviceradar-core-elx", core_digest),
        ("serviceradar-web-ng", web_digest),
        ("serviceradar-agent", agent_digest),
    ]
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
) -> Path:
    chart_dest = root / "helm" / "serviceradar"
    shutil.copytree(
        CHART_DIR,
        chart_dest,
        ignore=shutil.ignore_patterns("tests", "__snapshot__", "__pycache__", "BUILD.bazel"),
    )
    chart_yaml_path = chart_dest / "Chart.yaml"
    chart_yaml = yaml.safe_load(chart_yaml_path.read_text(encoding="utf-8"))
    chart_yaml["version"] = chart_version
    chart_yaml_path.write_text(yaml.safe_dump(chart_yaml, sort_keys=False), encoding="utf-8")

    values_path = chart_dest / "values.yaml"
    values = yaml.safe_load(values_path.read_text(encoding="utf-8"))
    values["core"]["migrations"]["expectedVersion"] = chart_expected_version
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

    def _run(self, *, reviewed_dir: Path, base_dir: Path, pr_dir: Path, receipt: dict, require_services=None):
        return preflight.run_preflight(
            receipt_data=receipt,
            reviewed_source=preflight.TreeSource(directory=reviewed_dir),
            base_source=preflight.TreeSource(directory=base_dir),
            pr_source=preflight.TreeSource(directory=pr_dir),
            expected_commit=SYNTHETIC_COMMIT,
            require_services=require_services or ["core", "webNg", "agent"],
            untt_binary=self.untt,
            helm_binary=self.helm,
        )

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
                    digests={"core": CORE_DIGEST, "webNg": WEB_DIGEST, "agent": AGENT_DIGEST},
                ),
            )

            receipt = _make_receipt()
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
            self.assertIn("Job/serviceradar-core-migrations", summary["rendered_workloads"]["core"])
            self.assertIn("Deployment/serviceradar-core", summary["rendered_workloads"]["core"])
            self.assertIn("Deployment/serviceradar-web-ng", summary["rendered_workloads"]["webNg"])
            self.assertIn("Deployment/serviceradar-agent", summary["rendered_workloads"]["agent"])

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

            # Equal guard (chart default matches reviewed version, no pin needed)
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

    def test_downgrades_and_mismatches_are_rejected(self):
        with tempfile.TemporaryDirectory(dir=os.environ.get("TEST_TMPDIR")) as tmp:
            root = Path(tmp)
            receipt = _make_receipt()

            # Downgrade against an existing newer pin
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

            # Downgrade against a newer chart default with no pin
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

            # Reviewed commit chart default disagrees with its own migrations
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

            # Receipt artifact reference missing
            with self.assertRaisesRegex(preflight.PreflightError, "missing verified artifact reference"):
                self._run(
                    reviewed_dir=older_reviewed,
                    base_dir=older_reviewed,
                    pr_dir=pr_downgrade,
                    receipt=_make_receipt(omit_artifact_ref=True),
                )

            # Wrong digest in PR Argo source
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

            # Clearing core.migrations.expectedVersion to empty string is rejected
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

            # Mutating an unrelated Argo parameter is rejected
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
            )
            subprocess.run(["git", "init", "-b", "demo/prod-release", str(repo)], check=True, env=env, capture_output=True)

            # Commit 1: deployment branch at older version with NO expectedVersion pin
            _write_tree(
                repo,
                chart_expected_version="20261211160000",
                migration_versions=["20261211160000"],
                argocd_params=_base_params(),
            )
            subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True, env=env, capture_output=True)
            subprocess.run(["git", "-C", str(repo), "commit", "-m", "base release"], check=True, env=env, capture_output=True)

            # Commit 2: reviewed feature commit with newer migration + matching chart default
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

            # Branch 3: candidate pin PR branched from demo/prod-release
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

            renderer_args = (
                ["--untt-binary", str(self.untt)]
                if self.untt is not None
                else ["--helm-binary", str(self.helm)]
            )
            rc = preflight.main(
                [
                    "--repo",
                    str(repo),
                    "--receipt",
                    str(receipt_path),
                    "--reviewed-commit",
                    reviewed_sha,
                    "--base-ref",
                    "demo/prod-release",
                    "--require-service",
                    "core",
                    "--require-service",
                    "webNg",
                    "--require-service",
                    "agent",
                    *renderer_args,
                ]
            )
            self.assertEqual(rc, 0)


if __name__ == "__main__":
    unittest.main()
