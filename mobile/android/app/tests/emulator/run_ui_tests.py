"""Runs the UI tests on the one Android device that adb sees.

The device must be an emulator that allows `adb root` and has Chrome, such as one with a
google_apis image. The screenshots end up in the outputs of the test.
"""

import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import time
import unittest

import installation

OUTPUTS = Path(os.environ["TEST_UNDECLARED_OUTPUTS_DIR"])
PICTURES = "/data/local/tmp/ui_tests"
AUTHORITIES = "/data/misc/user/0/cacerts-added"
LOCK_SETTING = "/data/user/0/com.serviceradar.mobile/no_backup/app-lock.json"
# As in DevicePin.kt.
PIN = "1234"
RUNNER = "com.serviceradar.mobile.uitests/.UiTests"
# Ends before the job does, so that the pictures of a run that hangs are kept.
LIMIT_SECONDS = 50 * 60


def adb(*arguments: str) -> str:
    done = subprocess.run(["adb", *arguments], capture_output=True, text=True)
    if done.returncode:
        raise RuntimeError(f"adb {' '.join(arguments)}: {done.stdout}{done.stderr}")
    return done.stdout


def become_root() -> None:
    """The emulator can drop the connection while it still starts, also in the middle of `adb root`."""
    answers = []
    for _ in range(5):
        root = subprocess.run(["adb", "root"], capture_output=True, text=True)
        adb("wait-for-device")
        user = subprocess.run(["adb", "shell", "id -u"], capture_output=True, text=True)
        if user.stdout.strip() == "0":
            return
        answers += [root.stdout, root.stderr, user.stdout, user.stderr]
    raise RuntimeError(f"the emulator does not allow adb root: {''.join(answers)}")


def trust(authority: Path, scratch: Path) -> None:
    """Installs it where the settings of the phone would put it."""
    name = subprocess.run(
        ["openssl", "x509", "-in", authority, "-noout", "-subject_hash_old"], capture_output=True, text=True, check=True
    ).stdout.strip()
    # Android finds an authority by the name of its file.
    file = shutil.copy(authority, scratch / f"{name}.0")
    adb("shell", f"mkdir -p {AUTHORITIES}")
    adb("push", str(file), f"{AUTHORITIES}/")
    adb("shell", f"chown -R system:system {AUTHORITIES} && chmod 755 {AUTHORITIES} && chmod 644 {AUTHORITIES}/*")
    adb("shell", f"restorecon -R {AUTHORITIES}")


def leave_out_decoder(name: str, scratch: Path) -> None:
    """Android lists only the decoders that its configuration names."""
    for file in adb("shell", "ls /vendor/etc/media_codecs*.xml").split():
        text = adb("shell", f"cat {file}")
        (OUTPUTS / Path(file).name).write_text(text)
        entry = rf'<MediaCodec\s+name="{re.escape(name)}"[^>]*?(?:/>|>.*?</MediaCodec>)'
        shorter = re.sub(entry, "", text, flags=re.DOTALL)
        print(f"{file}: {len(text) - len(shorter)} characters left out", flush=True)
        if shorter == text:
            continue
        copy = scratch / Path(file).name
        copy.write_text(shorter)
        adb("push", str(copy), "/data/local/tmp/")
        ours = f"/data/local/tmp/{copy.name}"
        adb("shell", f"chmod 644 {ours} && chcon u:object_r:vendor_configs_file:s0 {ours} && mount --bind {ours} {file}")
    before = adb("shell", "pidof mediaserver")
    adb("shell", "setprop ctl.restart media")
    for _ in range(60):
        now = subprocess.run(["adb", "shell", "pidof mediaserver"], capture_output=True, text=True).stdout
        found = subprocess.run(["adb", "shell", "dumpsys media.player"], capture_output=True, text=True).stdout
        if now and now != before and "video/avc" in found:
            break
        time.sleep(1)
    (OUTPUTS / "decoders.txt").write_text(found)
    if f'"{name}"' in found or "video/avc" not in found:
        raise RuntimeError(f"Android still has {name}, or no list of decoders")


class UiTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        scratch = tempfile.TemporaryDirectory()
        cls.addClassCleanup(scratch.cleanup)
        directory = Path(scratch.name) / "installation"
        installation.make_certificates(directory)
        server, port = installation.start(directory, OUTPUTS / "stub_server.log")
        cls.addClassCleanup(server.stdout.close)
        cls.addClassCleanup(server.wait)
        cls.addClassCleanup(server.terminate)

        become_root()
        adb("reverse", f"tcp:{port}", f"tcp:{port}")
        trust(installation.authority(directory), Path(scratch.name))
        # Without its welcome, which asks for an account. Only a debugged Chrome reads the file.
        # It would leave out parts of a page for a screen reader that it does not know.
        options = "chrome --disable-fre --no-default-browser-check --no-first-run --force-renderer-accessibility"
        adb("shell", f"echo '{options}' > /data/local/tmp/chrome-command-line")
        adb("shell", "chmod 644 /data/local/tmp/chrome-command-line")
        adb("shell", "am set-debug-app --persistent com.android.chrome")
        for scale in ("window_animation_scale", "transition_animation_scale", "animator_duration_scale"):
            adb("shell", f"settings put global {scale} 0")

        if os.environ["DECODER"] == "software":
            leave_out_decoder("c2.goldfish.h264.decoder", Path(scratch.name))
        adb("shell", f"rm -rf {PICTURES} && mkdir -p {PICTURES} && chmod 777 {PICTURES}")
        for apk in ("APP", "TESTS"):
            adb("install", "-r", os.environ[apk])
        cls.addClassCleanup(cls.collect)

    @classmethod
    def collect(cls):
        adb("pull", f"{PICTURES}/.", str(OUTPUTS))
        (OUTPUTS / "logcat.txt").write_text(adb("logcat", "-d", "-v", "threadtime"))

    def run_on_device(self, *options: str) -> None:
        command = ["adb", "shell", "am", "instrument", "-w", "-r", *options, RUNNER]
        try:
            report = subprocess.run(command, capture_output=True, text=True, timeout=LIMIT_SECONDS).stdout
        except subprocess.TimeoutExpired as late:
            report = (late.stdout or b"").decode()
        print(report, flush=True)
        # RESULT_OK. A crash of the app ends the report with another code or none.
        self.assertIn("INSTRUMENTATION_CODE: -1", report)

    def test_a_probe(self):
        adb("logcat", "-G", "64M")
        self.run_on_device("-e", "test", "PictureProbe#all")

    def test_b_recording(self):
        """Every one counts, also after one that failed."""
        results = {}
        for _ in range(5):
            for fixed in ("no", "yes"):
                for late in ("no", "yes"):
                    good = True
                    try:
                        test = "RecordingTest#playsUpToAGapAndGoesOnAfterIt"
                        self.run_on_device("-e", "test", test, "-e", "fixed", fixed, "-e", "late", late)
                    except AssertionError:
                        good = False
                    results.setdefault(f"fixed={fixed} late={late}", []).append(good)
        print(f"RECORDING TESTS {results}", flush=True)
        self.assertTrue(all(results["fixed=yes late=no"] + results["fixed=yes late=yes"]))
        self.assertFalse(any(results["fixed=no late=yes"]))


if __name__ == "__main__":
    unittest.main()
