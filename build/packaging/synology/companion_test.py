"""Exercise the DSM companion as packaged, including its unprivileged hooks."""

import configparser
import io
import json
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest
from unittest.mock import patch

from build.packaging.synology import companion


def build():
    return companion.package(b"synthetic seed", b"synthetic supervisor", "2.4.7", 3)


class CompanionTest(unittest.TestCase):
    def test_package_unit_and_executables(self):
        with tarfile.open(fileobj=io.BytesIO(build())) as spk:
            def read(name):
                return spk.extractfile(name).read()

            info = dict(line.split("=", 1) for line in read("INFO").decode().splitlines())
            self.assertEqual(info["package"], '"ServiceRadarAgent"')
            self.assertEqual(info["version"], '"2.4.7-0003"')
            self.assertEqual(info["arch"], '"x86_64"')
            self.assertEqual(json.loads(read("conf/privilege"))["defaults"]["run-as"], "package")
            self.assertIn("systemd-user-unit", json.loads(read("conf/resource")))
            unit = configparser.ConfigParser()
            unit.read_string(read("conf/systemd/pkguser-ServiceRadarAgent.service").decode())
            service = unit["Service"]
            self.assertEqual(service["ExecStart"], "/usr/local/bin/serviceradar-agent-updater supervise")
            self.assertEqual(service["Restart"], "no")
            self.assertEqual(int(service["UMask"], 8), 0o077)
            with tarfile.open(fileobj=io.BytesIO(read("package.tgz")), mode="r:gz") as payload:
                expected = {
                    "bin/serviceradar-agent-seed": b"synthetic seed",
                    "bin/serviceradar-agent-updater": b"synthetic supervisor",
                }
                self.assertEqual(set(payload.getnames()), set(expected))
                for name, data in expected.items():
                    self.assertEqual(payload.getmember(name).mode, 0o755)
                    self.assertEqual(payload.extractfile(name).read(), data)
            for hook in ["preinst", "postinst", "preupgrade", "postupgrade", "preuninst",
                         "postuninst", "start-stop-status"]:
                name = f"scripts/{hook}"
                self.assertEqual(spk.getmember(name).mode, 0o755)
                subprocess.run(["sh", "-n"], input=read(name), check=True)

    def test_install_guards_and_private_state(self):
        with tempfile.TemporaryDirectory() as tmp:
            helper = Path(tmp) / "updater"
            mapping = Path(tmp) / "runtime"
            private = Path(tmp) / "private"
            with patch.multiple(companion, HELPER=str(helper), PRIVATE=str(private), MAPPING=str(mapping)):
                data = build()
            with tarfile.open(fileobj=io.BytesIO(data)) as spk:
                def hook(name, *args):
                    cmd = spk.extractfile(f"scripts/{name}").read()
                    return subprocess.run(["sh", "-s", *args], input=cmd, capture_output=True).returncode

                self.assertEqual(hook("preinst"), 0)
                self.assertEqual(hook("postinst"), 0)
                self.assertEqual(private.stat().st_mode & 0o777, 0o700)
                mapping.symlink_to(private)
                self.assertNotEqual(hook("start-stop-status", "start"), 0)
                state = private / "identity"
                state.write_bytes(b"keep")
                self.assertEqual(hook("preupgrade"), 0)
                self.assertEqual(hook("postupgrade"), 0)
                self.assertEqual(state.read_bytes(), b"keep")
                helper.write_bytes(b"some other tool")
                helper.chmod(0o755)
                self.assertNotEqual(hook("preupgrade"), 0)
                self.assertEqual(helper.read_bytes(), b"some other tool")
                helper.unlink()
                helper.symlink_to(Path(tmp) / "missing")
                self.assertNotEqual(hook("preinst"), 0)
                helper.unlink()
                mapping.unlink()
                mapping.symlink_to(Path(tmp) / "other")
                self.assertNotEqual(hook("preinst"), 0)
                self.assertEqual(os.readlink(mapping), str(Path(tmp) / "other"))
                private.chmod(0o755)
                self.assertNotEqual(hook("postupgrade"), 0)
                self.assertEqual(state.read_bytes(), b"keep")


if __name__ == "__main__":
    unittest.main()
