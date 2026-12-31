"""Exercise the DSM companion CLI, verifier, and unprivileged hooks."""

import base64
import configparser
import gzip
import hashlib
import io
import json
import os
from pathlib import Path
import secrets
import struct
import subprocess
import tarfile
import tempfile
import unittest
from unittest.mock import patch

from python.runfiles import runfiles

from build.packaging.synology import companion

_ED25519_P = (1 << 255) - 19
_ED25519_L = (1 << 252) + 27742317777372353535851937790883648493
_ED25519_D = (-121665 * pow(121666, -1, _ED25519_P)) % _ED25519_P
_ED25519_BY = (4 * pow(5, -1, _ED25519_P)) % _ED25519_P
_ED25519_BX = 15112221349535400772501151409588531511454012693041857206046113283949847762202
_ED25519_BASE = (_ED25519_BX, _ED25519_BY, 1, _ED25519_BX * _ED25519_BY % _ED25519_P)


def _ed_add(p, q):
    a = (p[1] - p[0]) * (q[1] - q[0]) % _ED25519_P
    b = (p[1] + p[0]) * (q[1] + q[0]) % _ED25519_P
    c = 2 * p[3] * q[3] * _ED25519_D % _ED25519_P
    d = 2 * p[2] * q[2] % _ED25519_P
    e, f, g, h = (b - a) % _ED25519_P, (d - c) % _ED25519_P, (d + c) % _ED25519_P, (b + a) % _ED25519_P
    return (e * f % _ED25519_P, g * h % _ED25519_P, f * g % _ED25519_P, e * h % _ED25519_P)


def _ed_mul(point, scalar):
    acc = (0, 1, 1, 0)
    cur = point
    while scalar:
        if scalar & 1:
            acc = _ed_add(acc, cur)
        cur = _ed_add(cur, cur)
        scalar >>= 1
    return acc


def _ed_encode(point):
    zinv = pow(point[2], -1, _ED25519_P)
    x = point[0] * zinv % _ED25519_P
    y = point[1] * zinv % _ED25519_P
    return (y | ((x & 1) << 255)).to_bytes(32, "little")


def _ed25519_sign(seed, message):
    digest = hashlib.sha512(seed).digest()
    scalar = int.from_bytes(digest[:32], "little")
    scalar &= (1 << 254) - 8
    scalar |= 1 << 254
    public = _ed_encode(_ed_mul(_ED25519_BASE, scalar))
    nonce = int.from_bytes(hashlib.sha512(digest[32:] + message).digest(), "little") % _ED25519_L
    r_bytes = _ed_encode(_ed_mul(_ED25519_BASE, nonce))
    challenge = int.from_bytes(hashlib.sha512(r_bytes + public + message).digest(), "little") % _ED25519_L
    s_bytes = ((nonce + challenge * scalar) % _ED25519_L).to_bytes(32, "little")
    return public, r_bytes + s_bytes


def _synthetic_elf():
    header = (
        b"\x7fELF\x02\x01\x01" + b"\x00" * 9
        + struct.pack("<HHIQQQIHHHHHH", 2, 62, 1, 0, 0, 0, 0, 64, 0, 0, 0, 0, 0)
    )
    return header + b"synthetic-linux-amd64-agent"


def _signed_release_dir(directory, version="2.4.7"):
    executable = _synthetic_elf()
    tar_buf = io.BytesIO()
    with gzip.GzipFile(fileobj=tar_buf, mode="wb", mtime=0) as gz:
        with tarfile.open(fileobj=gz, mode="w") as tar:
            info = tarfile.TarInfo("serviceradar-agent")
            info.mode = 0o755
            info.size = len(executable)
            tar.addfile(info, io.BytesIO(executable))
    archive_bytes = tar_buf.getvalue()
    archive_digest = hashlib.sha256(archive_bytes).hexdigest()

    archive_path = directory / f"serviceradar-agent_{version}_linux_amd64.tar.gz"
    archive_path.write_bytes(archive_bytes)

    manifest_obj = {
        "version": version,
        "artifacts": [
            {"os": "linux", "arch": "arm64"},
            {
                "os": "linux",
                "arch": "amd64",
                "entrypoint": "serviceradar-agent",
                "format": "tar.gz",
                "sha256": archive_digest,
                "checksums": {"sha256": archive_digest},
            },
        ],
    }
    canonical = json.dumps(manifest_obj, sort_keys=True, separators=(",", ":")).encode()
    manifest_path = directory / "serviceradar-agent-release-manifest.json"
    manifest_path.write_text(json.dumps(manifest_obj, indent=2) + "\n")

    public, signature = _ed25519_sign(secrets.token_bytes(32), canonical)
    sig_path = manifest_path.with_suffix(".sig")
    sig_path.write_text(base64.b64encode(signature).decode() + "\n")
    key_path = directory / "test-release-signing-key.txt"
    key_path.write_text("# test-only Ed25519 key\n\n" + base64.b64encode(public).decode() + "\n")
    return archive_path, manifest_path, sig_path, key_path, executable


class CompanionTest(unittest.TestCase):
    def setUp(self):
        self.locator = runfiles.Create()
        self.cli = self.locator.Rlocation(os.environ["COMPANION_CLI"])
        self.helper_bytes = Path(self.locator.Rlocation(os.environ["DSM_AGENT"])).read_bytes()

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
            work = Path(tmp)
            archive, _, _, key_path, executable = _signed_release_dir(work, version="2.4.7")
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
                    key_path.name,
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
                work = Path(tmp)
                archive, manifest, sig, key_path, _ = _signed_release_dir(work, version="2.4.7")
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
