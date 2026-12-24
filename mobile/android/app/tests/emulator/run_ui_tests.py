"""Runs the UI tests on the one Android device that adb sees.

The device must be an emulator that allows `adb root` and has Chrome, such as one with a
google_apis image. The screenshots end up in the outputs of the test.
"""

import os
from pathlib import Path
import shutil
import subprocess
import sys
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
LIMIT_SECONDS = 40 * 60
# How long the emulator may take to let adb in as root.
ROOT_SECONDS = 120
# The pause between two tries, so that an adb that fails at once is not started again and again.
RETRY_SECONDS = 2
# How long the stub server may take to end.
SERVER_SECONDS = 10


def adb(*arguments: str) -> str:
    done = subprocess.run(["adb", *arguments], capture_output=True, text=True)
    if done.returncode:
        raise RuntimeError(f"adb {' '.join(arguments)}: {done.stdout}{done.stderr}")
    return done.stdout


def become_root() -> None:
    """The emulator can drop the connection while it still starts, also in the middle of `adb root`.

    `adb root` returns before adbd has started again, so each try first waits for the device to come back.
    """
    answers = []
    end = time.monotonic() + ROOT_SECONDS
    while (left := end - time.monotonic()) > 0:
        try:
            user = subprocess.run(
                ["adb", "wait-for-device", "shell", "id -u"], capture_output=True, text=True, timeout=left
            )
            if user.stdout.strip() == "0":
                return
            root = subprocess.run(["adb", "root"], capture_output=True, text=True, timeout=max(end - time.monotonic(), 1))
            answers = [user.stdout, user.stderr, root.stdout, root.stderr]
        except subprocess.TimeoutExpired as late:
            answers = [f"{late.cmd} did not end in time"]
            break
        time.sleep(RETRY_SECONDS)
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


class UiTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        scratch = tempfile.TemporaryDirectory()
        cls.addClassCleanup(scratch.cleanup)
        directory = Path(scratch.name) / "installation"
        installation.make_certificates(directory)
        server, port = installation.start(directory, OUTPUTS / "stub_server.log")
        cls.addClassCleanup(server.stdout.close)
        cls.addClassCleanup(server.wait, SERVER_SECONDS)
        cls.addClassCleanup(server.terminate)

        become_root()
        adb("reverse", f"tcp:{port}", f"tcp:{port}")
        cls.addClassCleanup(adb, "reverse", "--remove", f"tcp:{port}")
        trust(installation.authority(directory), Path(scratch.name))
        # Without its welcome, which asks for an account. Only a debugged Chrome reads the file.
        # It would leave out parts of a page for a screen reader that it does not know.
        options = "chrome --disable-fre --no-default-browser-check --no-first-run --force-renderer-accessibility"
        adb("shell", f"echo '{options}' > /data/local/tmp/chrome-command-line")
        adb("shell", "chmod 644 /data/local/tmp/chrome-command-line")
        adb("shell", "am set-debug-app --persistent com.android.chrome")
        for scale in ("window_animation_scale", "transition_animation_scale", "animator_duration_scale"):
            adb("shell", f"settings put global {scale} 0")

        adb("shell", f"rm -rf {PICTURES} && mkdir -p {PICTURES} && chmod 777 {PICTURES}")
        for apk in ("APP", "TESTS"):
            adb("install", "-r", os.environ[apk])
        cls.addClassCleanup(cls.collect)

    @classmethod
    def collect(cls):
        try:
            adb("pull", f"{PICTURES}/.", str(OUTPUTS))
        finally:
            (OUTPUTS / "logcat.txt").write_text(adb("logcat", "-d", "-v", "threadtime"))

    def run_on_device(self, *options: str) -> None:
        command = ["adb", "shell", "am", "instrument", "-w", "-r", *options, RUNNER]
        try:
            done = subprocess.run(command, capture_output=True, text=True, errors="replace", timeout=LIMIT_SECONDS)
            report, problems = done.stdout, done.stderr
        except subprocess.TimeoutExpired as late:
            report, problems = (
                (output or b"").decode(errors="replace") if isinstance(output, bytes) else output or ""
                for output in (late.stdout, late.stderr)
            )
        print(report, flush=True)
        print(problems, file=sys.stderr, flush=True)
        # RESULT_OK. A crash of the app ends the report with another code or none.
        self.assertIn("INSTRUMENTATION_CODE: -1", report)

    def test_every_screen(self):
        self.run_on_device()

    def test_the_app_lock(self):
        # A lock without its PIN would keep every other test out of the app.
        self.addCleanup(self.unlock)
        self.run_on_device("-e", "test", "LockTest#hidesTheAppUntilItIsUnlocked")

    @staticmethod
    def unlock() -> None:
        adb("shell", "am force-stop com.serviceradar.mobile")
        adb("shell", f"rm -f {LOCK_SETTING}")
        # The test has done it, unless it crashed. Without a PIN the command fails.
        subprocess.run(["adb", "shell", f"locksettings clear --old {PIN}"], check=False)

    def test_the_session_outlives_the_app(self):
        self.run_on_device("-e", "test", "RestartTest#signsIn")
        # Android ends the app before it runs tests in it.
        self.run_on_device("-e", "test", "RestartTest#isStillSignedIn")


if __name__ == "__main__":
    unittest.main()
