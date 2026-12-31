"""Exercise the DSM companion CLI, verifier, and unprivileged hooks."""

import configparser
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest
from unittest.mock import patch

from python.runfiles import runfiles

from build.packaging.synology import companion


class CompanionTest(unittest.TestCase):
    def setUp(self):
        self.locator = runfiles.Create()
        self.cli = self.locator.Rlocation(os.environ["COMPANION_CLI"])
        self.sign_fixture = self.locator.Rlocation(os.environ["SIGN_FIXTURE"])
        self.helper_bytes = Path(self.locator.Rlocation(os.environ["DSM_AGENT"])).read_bytes()

    def _signed_release_dir(self, root, version="2.4.7"):
        work = root / "release"
        work.mkdir()
        key_path = root / "test-release-signing-key.txt"
        seed_path = root / "expected-seed"
        subprocess.run(
            [
                self.sign_fixture,
                "--dir", str(work),
                "--version", version,
                "--key-out", str(key_path),
                "--seed-out", str(seed_path),
            ],
            check=True,
            capture_output=True,
            text=True,
        )
        archive = work / f"serviceradar-agent_{version}_linux_amd64.tar.gz"
        manifest = work / "serviceradar-agent-release-manifest.json"
        sig = manifest.with_suffix(".sig")
        return work, archive, manifest, sig, key_path, seed_path.read_bytes()

    def _run_cli(self, archive, *extra_args, key_path=None):
        env = dict(os.environ)
        if key_path is not None:
            env["AGENT_RELEASE_KEY_PATH"] = str(key_path)
        return subprocess.run(
            [self.cli, str(archive), *extra_args],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )

    def test_cli_verifies_signed_release_and_publishes_spk_and_checksum(self):
        with tempfile.TemporaryDirectory() as tmp:
            work, archive, _, _, key_path, executable = self._signed_release_dir(Path(tmp), version="2.4.7")
            result = self._run_cli(archive, "--revision", "3", key_path=key_path)
            self.assertEqual(result.returncode, 0, result.stderr)

            output = work / "ServiceRadarAgent-2.4.7-0003.spk"
            checksum = work / "ServiceRadarAgent-2.4.7-0003.spk.sha256"
            self.assertTrue(output.is_file())
            self.assertTrue(checksum.is_file())
            self.assertEqual(
                sorted(p.name for p in work.iterdir()),
                sorted([
                    archive.name,
                    "serviceradar-agent-release-manifest.json",
                    "serviceradar-agent-release-manifest.sig",
                    output.name,
                    checksum.name,
                ]),
            )

            spk_bytes = output.read_bytes()
            self.assertEqual(
                checksum.read_text(),
                f"{hashlib.sha256(spk_bytes).hexdigest()}  {output.name}\n",
            )
            helper_hash = hashlib.sha256(self.helper_bytes).hexdigest()
            self.assertEqual(
                result.stdout.splitlines(),
                [str(output), f"Updater SHA-256 {helper_hash}"],
            )

            with tarfile.open(fileobj=io.BytesIO(spk_bytes)) as spk:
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
                        "bin/serviceradar-agent-seed": executable,
                        "bin/serviceradar-agent-updater": self.helper_bytes,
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

    def test_cli_rejects_altered_or_untrusted_inputs_without_publishing(self):
        for failure in ("altered-archive", "altered-manifest", "untrusted-production-key",
                        "missing-signature", "invalid-revision"):
            with self.subTest(failure=failure), tempfile.TemporaryDirectory() as tmp:
                work, archive, manifest, sig, key_path, _ = self._signed_release_dir(Path(tmp), version="2.4.7")
                use_key = key_path
                args = ("--revision", "1")
                if failure == "altered-archive":
                    archive.write_bytes(archive.read_bytes() + b"\x00")
                elif failure == "altered-manifest":
                    manifest.write_text(manifest.read_text().replace("2.4.7", "2.4.8", 1))
                elif failure == "untrusted-production-key":
                    use_key = None
                elif failure == "missing-signature":
                    sig.unlink()
                elif failure == "invalid-revision":
                    args = ("--revision", "0")

                before = sorted(p.name for p in work.iterdir())
                result = self._run_cli(archive, *args, key_path=use_key)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(sorted(p.name for p in work.iterdir()), before)
                self.assertFalse(list(work.glob("*.spk*")))

    def test_install_guards_and_private_state(self):
        with tempfile.TemporaryDirectory() as tmp:
            helper = Path(tmp) / "updater"
            mapping = Path(tmp) / "runtime"
            private = Path(tmp) / "private"
            with patch.multiple(companion, HELPER=str(helper), PRIVATE=str(private), MAPPING=str(mapping)):
                data = companion.package(b"synthetic seed", b"synthetic supervisor", "2.4.7", 3)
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
