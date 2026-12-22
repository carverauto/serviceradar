#!/usr/bin/env python3
"""Behaviour of the `wait-migrations` init container's schema check.

The init container runs from the tools image, which lists every migration of
the commit it was built from. It must hold core and web-ng back until the
database records all of them: a schema left behind by a skipped migration hook
(`helm upgrade --no-hooks` skips serviceradar-core-migrations, a pre-upgrade
hook) otherwise surfaces as an OOM or a crashloop instead of "your schema is
stale".

These tests run the rendered script against the list taken out of the image
layer, at the path the chart names, so the chart and the image cannot drift.
"""

from pathlib import Path
import json
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import tarfile
import tempfile
import unittest

import yaml


def _repo_root() -> Path:
    """Repo root, from the runfiles tree under Bazel and the source tree otherwise.

    Preferring TEST_SRCDIR keeps this working on RBE, where there is no source
    tree beside the runfiles for Path.resolve() to land back in.
    """
    srcdir = os.environ.get("TEST_SRCDIR")
    workspace = os.environ.get("TEST_WORKSPACE")
    if srcdir and workspace:
        candidate = Path(srcdir) / workspace
        if candidate.is_dir():
            return candidate
    return Path(__file__).resolve().parent.parent.parent


REPO_ROOT = _repo_root()
CHART_DIR = REPO_ROOT / "helm" / "serviceradar"
SHIPPED_LAYER = REPO_ROOT / "docker" / "images" / "schema_migrations_layer.tar"
MIGRATIONS_DIR = (
    REPO_ROOT / "elixir" / "serviceradar_core" / "priv" / "repo" / "migrations"
)

VERSION_RE = re.compile(r"^(\d{14})_")
PINNED = "20200102030405"


def repository_migration_versions() -> list[int]:
    versions = sorted(
        int(match.group(1))
        for path in MIGRATIONS_DIR.glob("*.exs")
        if (match := VERSION_RE.match(path.name))
    )
    if not versions:
        raise AssertionError(f"no migrations found under {MIGRATIONS_DIR}")
    return versions


def shipped_list(path: str) -> str:
    """The file the tools image carries at an absolute path."""
    with tarfile.open(SHIPPED_LAYER) as layer:
        for member in layer.getmembers():
            if member.isfile() and member.name.lstrip("./") == path.lstrip("/"):
                return layer.extractfile(member).read().decode("utf-8")
    raise AssertionError(f"the tools image layer has no {path}")


class WaitMigrationsTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.rendered = cls.render_init_containers()

    @classmethod
    def render_init_containers(cls):
        """Consume helm-unittest's generated manifest snapshots, without golden files."""
        binary = Path(os.environ["SERVICERADAR_HELM_UNITTEST_BINARY"]).resolve()
        with tempfile.TemporaryDirectory(dir=os.environ.get("TEST_TMPDIR")) as tmp:
            chart = Path(tmp) / "chart"
            chart.mkdir()
            for name in (
                "Chart.yaml", "values.yaml", "templates", "charts", "crds",
                "dashboards", "files",
            ):
                source = CHART_DIR / name
                if source.is_dir():
                    shutil.copytree(source, chart / name)
                elif source.is_file():
                    shutil.copy2(source, chart / name)
            tests = chart / "tests"
            tests.mkdir()
            values_files = {}
            for name, literal in (
                ("pinned_number", PINNED), ("any_number", "0"), ("null", "null"),
            ):
                values_file = tests / f"{name}.yaml"
                values_file.write_text(
                    f"core:\n  migrations:\n    expectedVersion: {literal}\n",
                    encoding="utf-8",
                )
                values_files[name] = [values_file.name]
            suite = {
                "suite": "migration guard executable configuration",
                "templates": [
                    "templates/web.yaml",
                    "templates/core.yaml",
                    "templates/core-migrations-job.yaml",
                ],
                "release": {"name": "schema-test", "namespace": "schema-test"},
                "tests": [
                    {
                        "it": name,
                        "template": template,
                        "set": overrides,
                        "values": values_files.get(name, []),
                        "documentSelector": {"path": "kind", "value": kind},
                        "asserts": [{"matchSnapshot": {
                            "path": "spec.template.spec.initContainers",
                        }}],
                    }
                    for name, template, kind, overrides in (
                        ("default", "templates/web.yaml", "Deployment", {}),
                        ("pinned", "templates/web.yaml", "Deployment", {"core.migrations.expectedVersion": PINNED}),
                        ("any", "templates/web.yaml", "Deployment", {"core.migrations.expectedVersion": "0"}),
                        ("pinned_number", "templates/web.yaml", "Deployment", {}),
                        ("any_number", "templates/web.yaml", "Deployment", {}),
                        ("any_set_number", "templates/web.yaml", "Deployment", {"core.migrations.expectedVersion": 0}),
                        ("null", "templates/web.yaml", "Deployment", {}),
                        ("core_default", "templates/core.yaml", "Deployment", {}),
                        ("migrations_job", "templates/core-migrations-job.yaml", "Job", {}),
                    )
                ],
            }
            (tests / "migration_guard_test.yaml").write_text(
                json.dumps(suite), encoding="utf-8",
            )
            env = {
                key: value for key, value in os.environ.items()
                if not key.startswith("HELM_")
            }
            rendered = subprocess.run(
                [str(binary), str(chart)],
                env=env,
                capture_output=True,
                text=True,
                timeout=60,
            )
            if rendered.returncode:
                raise AssertionError(f"Helm rendering failed:\n{rendered.stdout}{rendered.stderr}")
            snapshot_path = tests / "__snapshot__" / "migration_guard_test.yaml.snap"
            with snapshot_path.open(encoding="utf-8") as snapshot:
                manifests = yaml.safe_load(snapshot)
            containers = {}
            for name, expected_container in (
                ("default", "wait-migrations"),
                ("pinned", "wait-migrations"),
                ("any", "wait-migrations"),
                ("pinned_number", "wait-migrations"),
                ("any_number", "wait-migrations"),
                ("any_set_number", "wait-migrations"),
                ("null", "wait-migrations"),
                ("core_default", "wait-migrations"),
                ("migrations_job", "wait-for-cnpg"),
            ):
                snapshots = list(manifests[name].values())
                if len(snapshots) != 1:
                    raise AssertionError(f"expected one emitted snapshot for {name}")
                emitted = yaml.safe_load(snapshots[0]) or []
                matching = [
                    container for container in emitted
                    if container["name"] == expected_container
                ]
                if len(matching) != 1:
                    raise AssertionError(
                        f"expected one {expected_container} container in {name}, got {matching}"
                    )
                containers[name] = matching[0]
            return containers

    def test_wait_for_cnpg_init_container_gates_on_ca_and_postgres(self):
        container = self.rendered["migrations_job"]
        with tempfile.TemporaryDirectory(dir=os.environ.get("TEST_TMPDIR")) as tmp:
            directory = Path(tmp)
            ca_file = directory / "ca.crt"
            ca_file.write_text("synthetic-ca-cert\n", encoding="utf-8")
            psql = directory / "psql"
            psql.write_text(
                f"#!{sys.executable}\n"
                "import os, sys\n"
                "if os.environ.get('FAKE_PSQL_FAIL') == '1':\n"
                "    sys.exit(1)\n"
                "print('1')\n",
                encoding="utf-8",
            )
            psql.chmod(0o755)
            sleep = directory / "sleep"
            sleep.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            sleep.chmod(0o755)

            base_env = os.environ.copy()
            for entry in container["env"]:
                if "value" in entry:
                    base_env[entry["name"]] = entry["value"]
                else:
                    base_env[entry["name"]] = "synthetic-test-value"
            base_env["PATH"] = str(directory) + os.pathsep + os.defpath
            base_env["CNPG_CA_FILE"] = str(ca_file)

            ok = subprocess.run(
                container["command"] + container["args"],
                env=base_env,
                capture_output=True,
                text=True,
                timeout=60,
            )
            self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)
            self.assertIn("CNPG cluster is ready", ok.stdout)

            fail_env = dict(base_env, FAKE_PSQL_FAIL="1")
            failed = subprocess.run(
                container["command"] + container["args"],
                env=fail_env,
                capture_output=True,
                text=True,
                timeout=60,
            )
            self.assertEqual(failed.returncode, 1, failed.stdout + failed.stderr)
            self.assertIn("Timed out waiting for CNPG cluster", failed.stderr)

            missing_ca_env = dict(base_env, CNPG_CA_FILE=str(directory / "missing-ca.crt"))
            missing_ca = subprocess.run(
                container["command"] + container["args"],
                env=missing_ca_env,
                capture_output=True,
                text=True,
                timeout=60,
            )
            self.assertEqual(missing_ca.returncode, 1, missing_ca.stdout + missing_ca.stderr)
            self.assertIn("Waiting for CNPG CA certificate", missing_ca.stdout)

    def run_guard(self, container, applied, shipped=None):
        with tempfile.TemporaryDirectory(dir=os.environ.get("TEST_TMPDIR")) as tmp:
            directory = Path(tmp)
            database = directory / "schema.sqlite"
            with sqlite3.connect(database) as connection:
                if applied is not None:
                    connection.execute("CREATE TABLE schema_migrations (version BIGINT)")
                    connection.executemany(
                        "INSERT INTO schema_migrations VALUES (?)",
                        [(version,) for version in applied],
                    )
            psql = directory / "psql"
            psql.write_text(
                f"#!{sys.executable}\n"
                "import json, os, sqlite3, sys\n"
                "query = sys.argv[sys.argv.index('-tAc') + 1]\n"
                "with open(os.environ['PROBE_LOG'], 'a') as log:\n"
                "    log.write(json.dumps(query) + '\\n')\n"
                "with sqlite3.connect(':memory:') as db:\n"
                "    db.execute('ATTACH DATABASE ? AS platform', (os.environ['PROBE_DATABASE'],))\n"
                "    for row in db.execute(query):\n"
                "        print('|'.join(('t' if cell else 'f') if index == 1 else str(cell)\n"
                "                       for index, cell in enumerate(row)))\n",
                encoding="utf-8",
            )
            psql.chmod(0o755)
            sleep = directory / "sleep"
            sleep.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            sleep.chmod(0o755)
            env = os.environ.copy()
            for entry in container["env"]:
                if "value" in entry:
                    env[entry["name"]] = entry["value"]
                else:
                    env[entry["name"]] = "synthetic-test-value"
            shipped_file = directory / "schema-migrations"
            if shipped is not None:
                shipped_file.write_text(shipped, encoding="utf-8")
            env.update(
                MIGRATIONS_SHIPPED_FILE=str(shipped_file),
                PATH=str(directory) + os.pathsep + os.defpath,
                PROBE_DATABASE=str(database),
                PROBE_LOG=str(directory / "queries.jsonl"),
            )
            result = subprocess.run(
                container["command"] + container["args"],
                env=env,
                capture_output=True,
                text=True,
                timeout=60,
            )
            self.assertTrue(
                (directory / "queries.jsonl").is_file(),
                result.stdout + result.stderr,
            )
            return result

    def assert_guard(self, name, applied, shipped, status, message):
        result = self.run_guard(self.rendered[name], applied, shipped)
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, status, output)
        self.assertIn(message, output)
        return result

    def test_default_guard_requires_every_migration_the_image_lists(self):
        for name in ("default", "core_default"):
            env = {entry["name"]: entry.get("value") for entry in self.rendered[name]["env"]}
            shipped = shipped_list(env["MIGRATIONS_SHIPPED_FILE"])
            versions = repository_migration_versions()
            with self.subTest(name, case="complete"):
                self.assert_guard(name, versions, shipped, 0, "Migrations current")
            with self.subTest(name, case="database ahead of the image"):
                self.assert_guard(name, [*versions, versions[-1] + 1], shipped, 0, "Migrations current")
            # A release can ship a migration older than the newest one already applied.
            for missing in (versions[-1], versions[len(versions) // 2]):
                with self.subTest(name, missing=missing):
                    applied = [version for version in versions if version != missing]
                    result = self.assert_guard(name, applied, shipped, 1, "schema is stale")
                    self.assertIn(f"first missing={missing}", result.stderr)
                    self.assertIn("--no-hooks", result.stderr)
            with self.subTest(name, case="empty ledger"):
                self.assert_guard(name, [], shipped, 1, "schema is stale")
            with self.subTest(name, case="no ledger"):
                self.assert_guard(name, None, shipped, 1, "schema_migrations unreadable")

    def test_expected_version_renders_as_plain_digits_however_it_is_typed(self):
        for name, expected in (
            ("default", ""),
            ("null", ""),
            ("pinned", PINNED),
            ("pinned_number", PINNED),
            ("any", "0"),
            ("any_number", "0"),
            ("any_set_number", "0"),
        ):
            with self.subTest(name):
                env = {entry["name"]: entry.get("value") for entry in self.rendered[name]["env"]}
                self.assertEqual(env["MIGRATIONS_EXPECTED_VERSION"], expected)

    def test_explicit_version_and_unlisted_image_compare_the_newest_applied(self):
        pinned = int(PINNED)
        shipped = f"{pinned}\n{pinned + 1}\n"
        cases = (
            ("pinned", [pinned - 1], shipped, 1, "schema is stale"),
            ("pinned", [pinned], shipped, 0, "Migrations current"),
            ("any", [1], shipped, 0, "Migrations current"),
            ("any_number", [1], shipped, 0, "Migrations current"),
            ("any", None, shipped, 1, "schema_migrations unreadable"),
            # A tools image that predates the list.
            ("default", [1], None, 0, "this image lists no migrations"),
            ("default", None, None, 1, "schema_migrations unreadable"),
        )
        for name, applied, listed, status, message in cases:
            with self.subTest(name, applied=applied, listed=listed is not None):
                self.assert_guard(name, applied, listed, status, message)


if __name__ == "__main__":
    unittest.main()
