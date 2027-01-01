"""Exercise DSM storage-mode markers, legacy retention, and upgrade hooks."""

import gzip
import io
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import unittest

import yaml

from build.packaging.synology import spk


class ModeGuardTest(unittest.TestCase):
    def _snapshot(self, root):
        entries = {}
        for current, dirs, files in os.walk(root, followlinks=False):
            dirs.sort()
            entries[Path(current).relative_to(root).as_posix()] = ("dir", None)
            for name in sorted(dirs):
                item = Path(current) / name
                if item.is_symlink():
                    entries[item.relative_to(root).as_posix()] = ("symlink", os.readlink(item))
            for name in sorted(files):
                item = Path(current) / name
                rel = item.relative_to(root).as_posix()
                entries[rel] = ("symlink", os.readlink(item)) if item.is_symlink() else ("file", item.read_bytes())
        return entries

    def _package_hooks(self, source=None):
        hooks = {}
        data = release if source is None else source
        for native in (False, True):
            payload = spk.package(data, version, 1, native_agent=native, private_web=True)
            with tarfile.open(fileobj=io.BytesIO(payload)) as outer:
                hooks[native] = {
                    name: outer.extractfile("scripts/" + name).read()
                    for name in ("preinst", "postinst", "preupgrade")
                }
        return hooks

    def test_agent_mode_and_dsm_upgrade_lifecycle_with_unset_pkgvar_in_preinst(self):
        hooks = self._package_hooks()

        for native in (False, True):
            expected_mode = "native" if native else "bundled"
            with self.subTest(native=native), tempfile.TemporaryDirectory() as tmp:
                data = Path(tmp) / "data"
                install_env = {
                    "SYNOPKG_PKGVAR": tmp,
                    "SYNOPKG_PKG_STATUS": "INSTALL",
                    "wizard_sr_password": "Synthetic-install",
                    "wizard_sr_confirm": "Synthetic-install",
                }
                for step in ("preinst", "postinst"):
                    subprocess.run(["sh"], input=hooks[native][step], env=install_env, check=True, capture_output=True)
                marker = data / ".agent-mode"
                self.assertTrue(marker.is_file() and not marker.is_symlink())
                self.assertEqual(marker.stat().st_mode & 0o777, 0o600)
                self.assertEqual(marker.read_bytes(), (expected_mode + "\n").encode())
                for name in ("agent-checkers", "agent-data"):
                    self.assertEqual((data / name).is_dir(), not native)
                self.assertTrue((data / "onboarding-signing").is_dir())
                (data / "sentinel").write_bytes(b"retained-state")
                admin_dir = data / "admin-creds"
                admin_dir.mkdir(exist_ok=True)
                (admin_dir / "admin-password").write_bytes(b"preserved-login")

                upgrade_env = {"SYNOPKG_PKGVAR": tmp, "SYNOPKG_PKG_STATUS": "UPGRADE"}
                unset_upgrade_env = {"SYNOPKG_PKG_STATUS": "UPGRADE"}
                before_upgrade = self._snapshot(Path(tmp))
                for step, env in (
                    ("preupgrade", upgrade_env),
                    ("preinst", unset_upgrade_env),
                    ("preinst", upgrade_env),
                    ("postinst", upgrade_env),
                ):
                    subprocess.run(["sh"], input=hooks[native][step], env=env, check=True, capture_output=True)
                self.assertEqual(self._snapshot(Path(tmp)), before_upgrade)

                for step in ("preinst", "postinst"):
                    subprocess.run(["sh"], input=hooks[native][step], env=install_env, check=True, capture_output=True)

                before_conflict = self._snapshot(Path(tmp))
                for step, env in (
                    ("preupgrade", upgrade_env),
                    ("preinst", install_env),
                    ("preinst", upgrade_env),
                    ("postinst", install_env),
                    ("postinst", upgrade_env),
                ):
                    conflict = subprocess.run(["sh"], input=hooks[not native][step], env=env, capture_output=True)
                    self.assertNotEqual(conflict.returncode, 0, (step, env["SYNOPKG_PKG_STATUS"]))
                    self.assertIn(b"agent mode", conflict.stderr)
                    self.assertEqual(self._snapshot(Path(tmp)), before_conflict)

        with tempfile.TemporaryDirectory() as tmp:
            upgrade_env = {"SYNOPKG_PKGVAR": tmp, "SYNOPKG_PKG_STATUS": "UPGRADE"}
            unset_upgrade_env = {"SYNOPKG_PKG_STATUS": "UPGRADE"}
            for native in (False, True):
                for step, env in (
                    ("preupgrade", upgrade_env),
                    ("preupgrade", unset_upgrade_env),
                    ("postinst", upgrade_env),
                ):
                    missing = subprocess.run(["sh"], input=hooks[native][step], env=env, capture_output=True)
                    self.assertNotEqual(missing.returncode, 0, (native, step, env))
                    self.assertIn(b"named-volume", missing.stderr)
                unset_post = subprocess.run(["sh"], input=hooks[native]["postinst"], env=unset_upgrade_env, capture_output=True)
                self.assertNotEqual(unset_post.returncode, 0)
                preinst_unset = subprocess.run(["sh"], input=hooks[native]["preinst"], env=unset_upgrade_env, capture_output=True)
                self.assertEqual(preinst_unset.returncode, 0, preinst_unset.stderr)
                preinst_missing = subprocess.run(["sh"], input=hooks[native]["preinst"], env=upgrade_env, capture_output=True)
                self.assertEqual(preinst_missing.returncode, 0, preinst_missing.stderr)

    def test_bundled_hook_requires_agent_dirs_even_for_trimmed_archives(self):
        source = dict(original)
        compose_path = "serviceradar/docker-compose.yml"
        project = yaml.safe_load(source[compose_path])
        project["services"].pop("agent", None)
        project["volumes"].pop("agent-data", None)
        project["volumes"].pop("agent-checkers", None)
        source[compose_path] = yaml.safe_dump(project).encode()
        payload = spk.package(gzip.compress(spk.pack(source)), version, 1, native_agent=False)
        with tarfile.open(fileobj=io.BytesIO(payload)) as outer:
            bundled_hooks = {
                name: outer.extractfile("scripts/" + name).read()
                for name in ("preupgrade", "preinst", "postinst")
            }

        with tempfile.TemporaryDirectory() as tmp:
            data = Path(tmp) / "data"
            (data / "bootstrap").mkdir(parents=True)
            (data / ".agent-mode").write_bytes(b"bundled\n")
            before = self._snapshot(Path(tmp))
            install_env = {
                "SYNOPKG_PKGVAR": tmp,
                "SYNOPKG_PKG_STATUS": "INSTALL",
                "wizard_sr_password": "Synthetic-install",
                "wizard_sr_confirm": "Synthetic-install",
            }
            upgrade_env = {"SYNOPKG_PKGVAR": tmp, "SYNOPKG_PKG_STATUS": "UPGRADE"}
            for step, env in (
                ("preupgrade", upgrade_env),
                ("preinst", install_env),
                ("preinst", upgrade_env),
                ("postinst", install_env),
                ("postinst", upgrade_env),
            ):
                result = subprocess.run(["sh"], input=bundled_hooks[step], env=env, capture_output=True)
                self.assertNotEqual(result.returncode, 0, (step, env["SYNOPKG_PKG_STATUS"]))
                self.assertEqual(self._snapshot(Path(tmp)), before)

    def test_legacy_bundled_storage_and_incomplete_trees_are_enforced_without_mutation(self):
        hooks = self._package_hooks()

        with tempfile.TemporaryDirectory() as tmp:
            data = Path(tmp) / "data"
            for name in ("bootstrap", "agent-data", "agent-checkers"):
                (data / name).mkdir(parents=True)
            (data / "sentinel").write_bytes(b"legacy-bundled")
            install_env = {
                "SYNOPKG_PKGVAR": tmp,
                "SYNOPKG_PKG_STATUS": "INSTALL",
                "wizard_sr_password": "Synthetic-install",
                "wizard_sr_confirm": "Synthetic-install",
            }
            upgrade_env = {"SYNOPKG_PKGVAR": tmp, "SYNOPKG_PKG_STATUS": "UPGRADE"}

            before = self._snapshot(Path(tmp))
            for step, env in (
                ("preupgrade", upgrade_env),
                ("preinst", install_env),
                ("preinst", upgrade_env),
                ("postinst", install_env),
                ("postinst", upgrade_env),
            ):
                rejected = subprocess.run(["sh"], input=hooks[True][step], env=env, capture_output=True)
                self.assertNotEqual(rejected.returncode, 0, step)
                self.assertIn(b"agent mode", rejected.stderr)
                self.assertEqual(self._snapshot(Path(tmp)), before)

            for step, env in (
                ("preupgrade", upgrade_env),
                ("preinst", upgrade_env),
                ("postinst", upgrade_env),
                ("preinst", install_env),
            ):
                subprocess.run(["sh"], input=hooks[False][step], env=env, check=True, capture_output=True)
            self.assertEqual(self._snapshot(Path(tmp)), before)

            subprocess.run(["sh"], input=hooks[False]["postinst"], env=install_env, check=True, capture_output=True)
            marker = data / ".agent-mode"
            self.assertEqual(marker.read_bytes(), b"bundled\n")
            self.assertEqual(marker.stat().st_mode & 0o777, 0o600)

        def mkdirs(base, *names):
            for name in names:
                (base / name).mkdir(parents=True, exist_ok=True)

        def setup_case(root, case):
            data = root / "data"
            if case == "data-file":
                data.write_bytes(b"not-a-dir")
                return
            if case == "data-symlink":
                target = root / "external"
                mkdirs(target, "bootstrap", "agent-data", "agent-checkers")
                data.symlink_to(target)
                return
            if case == "data-dangling-symlink":
                data.symlink_to(root / "missing")
                return
            data.mkdir()
            (data / "sentinel").write_bytes(b"keep")
            if case == "empty":
                return
            layouts = {
                "unmarked-native-layout": (None, ("bootstrap", "onboarding-signing")),
                "legacy-missing-agent-checkers": (None, ("bootstrap", "agent-data")),
                "legacy-missing-agent-data": (None, ("bootstrap", "agent-checkers")),
                "legacy-missing-bootstrap": (None, ("agent-data", "agent-checkers")),
                "native-missing-signing": (b"native\n", ("bootstrap",)),
                "native-missing-bootstrap": (b"native\n", ("onboarding-signing",)),
                "native-with-agent-dir": (b"native\n", ("bootstrap", "onboarding-signing", "agent-data")),
                "bundled-missing-agent-data": (b"bundled\n", ("bootstrap", "agent-checkers")),
                "bundled-missing-both-agent-dirs": (b"bundled\n", ("bootstrap", "onboarding-signing")),
                "bundled-missing-bootstrap": (b"bundled\n", ("agent-data", "agent-checkers")),
            }
            if case in layouts:
                marker_bytes, dirs = layouts[case]
                if marker_bytes is not None:
                    (data / ".agent-mode").write_bytes(marker_bytes)
                mkdirs(data, *dirs)
            elif case == "native-with-agent-symlink":
                (data / ".agent-mode").write_bytes(b"native\n")
                mkdirs(data, "bootstrap", "onboarding-signing")
                (data / "agent-checkers").symlink_to(root / "missing")
            elif case == "native-signing-symlink":
                (data / ".agent-mode").write_bytes(b"native\n")
                mkdirs(data, "bootstrap")
                mkdirs(root, "ext-signing")
                (data / "onboarding-signing").symlink_to(root / "ext-signing")
            elif case == "bundled-agent-symlink":
                (data / ".agent-mode").write_bytes(b"bundled\n")
                mkdirs(data, "bootstrap", "agent-data")
                mkdirs(root, "ext-checkers")
                (data / "agent-checkers").symlink_to(root / "ext-checkers")
            elif case == "bootstrap-symlink":
                (data / ".agent-mode").write_bytes(b"bundled\n")
                mkdirs(root, "ext-bootstrap")
                (data / "bootstrap").symlink_to(root / "ext-bootstrap")
                mkdirs(data, "agent-data", "agent-checkers")
            elif case == "marker-symlink":
                target = root / "ext-mode"
                target.write_bytes(b"bundled\n")
                (data / ".agent-mode").symlink_to(target)
                mkdirs(data, "bootstrap", "agent-data", "agent-checkers")
            elif case == "marker-dir":
                mkdirs(data, ".agent-mode", "bootstrap", "agent-data", "agent-checkers")
            else:
                mkdirs(data, "bootstrap", "onboarding-signing", "agent-data", "agent-checkers")
                malformed = {
                    "marker-empty": b"",
                    "marker-no-newline": b"native",
                    "marker-extra-newline": b"native\n\n",
                    "marker-extra-line": b"bundled\nextra\n",
                    "marker-padded": b" native\n",
                    "marker-unknown": b"custom\n",
                    "marker-nul": b"native\x00\n",
                }
                (data / ".agent-mode").write_bytes(malformed[case])

        cases = (
            "data-file", "data-symlink", "data-dangling-symlink", "empty",
            "unmarked-native-layout", "legacy-missing-agent-checkers",
            "legacy-missing-agent-data", "legacy-missing-bootstrap",
            "native-missing-signing", "native-missing-bootstrap",
            "native-with-agent-dir", "native-with-agent-symlink",
            "native-signing-symlink", "bundled-missing-agent-data",
            "bundled-missing-both-agent-dirs", "bundled-missing-bootstrap",
            "bundled-agent-symlink", "bootstrap-symlink",
            "marker-symlink", "marker-dir", "marker-empty",
            "marker-no-newline", "marker-extra-newline", "marker-extra-line",
            "marker-padded", "marker-unknown", "marker-nul",
        )
        for case in cases:
            with self.subTest(case=case), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                setup_case(root, case)
                before = self._snapshot(root)
                install_env = {
                    "SYNOPKG_PKGVAR": tmp,
                    "SYNOPKG_PKG_STATUS": "INSTALL",
                    "wizard_sr_password": "Synthetic-install",
                    "wizard_sr_confirm": "Synthetic-install",
                }
                upgrade_env = {"SYNOPKG_PKGVAR": tmp, "SYNOPKG_PKG_STATUS": "UPGRADE"}
                for native in (False, True):
                    for step, env in (
                        ("preupgrade", upgrade_env),
                        ("preinst", install_env),
                        ("preinst", upgrade_env),
                        ("postinst", install_env),
                        ("postinst", upgrade_env),
                    ):
                        result = subprocess.run(["sh"], input=hooks[native][step], env=env, capture_output=True)
                        self.assertNotEqual(result.returncode, 0, (case, native, step, env["SYNOPKG_PKG_STATUS"]))
                        self.assertEqual(self._snapshot(root), before, (case, native, step))


if __name__ == "__main__":
    archive_path, version_path = sys.argv[1:]
    release = Path(archive_path).read_bytes()
    version = Path(version_path).read_text().strip()
    with tarfile.open(fileobj=io.BytesIO(release), mode="r:gz") as archive:
        original = {item.name: archive.extractfile(item).read() if item.isfile() else None for item in archive}
    unittest.main(argv=sys.argv[:1])
