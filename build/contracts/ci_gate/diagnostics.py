"""Scale diagnostic workflow and failure handling contracts."""

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import yaml

from .checks import WorkflowChecks
from .inputs import WORKFLOW
from .lifecycle import hermetic_bash_env, run_hermetic_bash, run_lifecycle
from .workflow import database_lifecycle_shell, named_action


class ScaleDiagnosticsContractTest(WorkflowChecks):
    def test_scale_opt_in_uses_the_existing_dispatch_only_diagnostic_lifecycle(self):
        action = named_action("WebNgDbDiagnostic")
        workflow = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        diagnostic = [item for item in workflow["actions"] if item["name"] == "WebNgDbDiagnostic"]
        self.assertEqual(1, len(diagnostic))
        self.assertEqual({}, diagnostic[0]["triggers"])
        shell = database_lifecycle_shell(action)
        selection = shell[shell.index('SCALE_VARIANT=""'):shell.index("\nRUN_ID=")]
        validators = shell[shell.index("validate_ready_json() {"):shell.index("wait_for_marker() {")]
        admission = shell[shell.index("scale_remaining() {"):shell.index("validate_cleanup_json() {")]
        # Run the real selector through the observer launch, including the
        # production limit that runs before admission. Replace only external
        # Bazel work, while real JSON validation rejects another run's clone.
        start = shell.index("OBSERVER_MAX_SECONDS=1800")
        observer_pid = shell.index("OBSERVER_PID=$!", start)
        selector = shell[start:shell.index("\n", observer_pid) + 1]
        execution = shell[shell.index('PROVISION_JSON="$(bazel run'):]
        recorder = r"""
RUN_ID=synthetic
FLAGS='-c opt'
GENERATION_DIGEST=synthetic-digest
RUN_DATABASE=sr_core_test_synthetic
SERVICERADAR_DIAGNOSTIC_START_FILE="$(mktemp)"
echo "${SCALE_ACTION_START:-900}" > "$SERVICERADAR_DIAGNOSTIC_START_FILE"
READY_FILE=ready
SUITE_COMPLETE_FILE=suite-complete
QUIESCENT_FILE=quiescent
STOP_FILE=stop
OBSERVER_TIMEOUT_LOG="$(mktemp)"
OBSERVER_ARGS_LOG="$(mktemp)"
record_observer() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --max-seconds) max_seconds="$2" ;;
      --required-pool-slots) pool_slots="$2" ;;
    esac
    shift
  done
  printf 'observer=%s pool=%s\n' "$max_seconds" "$pool_slots" > "$OBSERVER_ARGS_LOG"
}
CLOCK_FILE="$(mktemp)"
echo 1000 > "$CLOCK_FILE"
date() {
  if [[ "$1" == "+%s%N" ]]; then echo $((${SCALE_OBSERVER_START:-950} * 1000000000)); else cat "$CLOCK_FILE"; fi
}
timeout() {
  spec="$1 $2 $3"
  limit="$3"
  shift 3
  if [[ " $* " == *" //rust/integration-db:observe_connections "* ]]; then
    printf '%s\n' "$spec" > "$OBSERVER_TIMEOUT_LOG"
    record_observer "$@"
    return 0
  fi
  [[ "$spec" == '--signal=TERM --kill-after=5s '* ]] || return 1
  if [[ "${@: -1}" != //elixir/web-ng:topology_bitmap_scale_* ]]; then echo "limit=$limit"; fi
  [[ "${@: -1}" != //elixir/web-ng:topology_bitmap_scale_* || "$spec" == '--signal=TERM --kill-after=5s 2755s' ]] || return 1
  "$@"
}
bazel() {
  if [[ "$1" == run && " $* " == *" //rust/integration-db:observe_connections "* ]]; then record_observer "$@"; return 0; fi
  local arg targets=()
  for arg in "$@"; do [[ "$arg" == //* ]] && targets+=("$arg"); done
  target="${@: -1}"
  case "$1" in
    build) echo "$1 ${targets[*]}" ;;
    test)
      case "$target" in
        //elixir/web-ng:topology_bitmap_scale_*)
          [[ " $* " == *" --test_timeout=2700 "* ]] || return 1
          elapsed="${SCALE_SECONDS:-0}" ;;
        //elixir/web-ng:networks_live_db_test) elapsed="${NETWORK_SECONDS:-0}" ;;
        *) elapsed=0 ;;
      esac
      echo $(($(cat "$CLOCK_FILE") + elapsed)) > "$CLOCK_FILE"
      echo "$1 $target"
      ;;
    run)
      echo "run $target" >&2
      lease="$RUN_DATABASE"
      if [[ "$target" == "${SCALE_BAD_CLONE:-}" ]]; then lease=other_run; fi
      printf '{"digest":"%s","lease_id":"%s","status":"cloned"}\n' "$GENERATION_DIGEST" "$lease"
      ;;
    *) return 1 ;;
  esac
}
wait_for_observer_ready() { return 0; }
"""
        script = (
            recorder + selection + validators + admission + selector + execution
            + '\nwait\n'
            + "if [[ -n \"$SCALE_VARIANT\" ]]; then printf 'observer-timeout=%s\\n' \"$(cat \"$OBSERVER_TIMEOUT_LOG\")\"; fi\n"
            + 'cat "$OBSERVER_ARGS_LOG"\n'
        )
        for selected in ("", "0", "compact", "sparse"):
            with self.subTest(selected=selected):
                result = run_hermetic_bash(
                    script,
                    SERVICERADAR_TOPOLOGY_BITMAP_SCALE=selected,
                )
                self.assertEqual(0, result.returncode, result.stderr)
                enabled = selected in ("compact", "sparse")
                target = f"//elixir/web-ng:topology_bitmap_scale_{selected}_acceptance"
                # Scale runs first; each existing case is then bounded by the
                # observer deadline (950 + 3300) less the 165s reserve.
                scale_build = (
                    "build //elixir/web-ng:networks_live_db_test //elixir/web-ng:plugin_config_cli_db_test "
                    f"{target} //rust/integration-db:observe_connections"
                )
                expected = (
                    [scale_build, f"test {target}", "limit=3080s"]
                    if enabled
                    else ["build //rust/integration-db:observe_connections"]
                )
                expected.append("test //elixir/web-ng:networks_live_db_test")
                if enabled:
                    expected.append("limit=3080s")
                expected.append("test //elixir/web-ng:plugin_config_cli_db_test")
                if enabled:
                    expected.append("observer-timeout=--signal=TERM --kill-after=5s 3295s")
                expected.append("observer=3300 pool=45" if enabled else "observer=1800 pool=45")
                self.assertEqual(expected, [line for line in result.stdout.splitlines() if not line.startswith("{")])
                clones = ["run //rust/integration-db:provision_generation_web_ng"]
                if enabled:
                    clones.append("run //rust/integration-db:provision_generation_serial_1")
                self.assertEqual(clones, result.stderr.splitlines())
        for selected, bad_clone in (("both", ""), ("invalid", ""),
                                    ("compact", "//rust/integration-db:provision_generation_web_ng"),
                                    ("compact", "//rust/integration-db:provision_generation_serial_1"),
                                    ("sparse", "//rust/integration-db:provision_generation_serial_1")):
            with self.subTest(selected=selected, bad_clone=bad_clone):
                result = run_hermetic_bash(
                    script,
                    SERVICERADAR_TOPOLOGY_BITMAP_SCALE=selected,
                    SCALE_BAD_CLONE=bad_clone,
                )
                self.assertNotEqual(0, result.returncode)
                self.assertFalse(
                    any(
                        line.startswith("test //elixir/web-ng:topology_bitmap_scale_")
                        for line in result.stdout.splitlines()
                    )
                )

        # Both independent deadlines include the command envelope, quiet period
        # and cleanup. An otherwise passing workload must not start too late.
        for action_start, observer_start, admitted in (
            (325, 1025, True),
            (310, 1010, False),
            (310, 610, False),
            (309, 610, False),
            (310, 609, False),
        ):
            with self.subTest(action_start=action_start, observer_start=observer_start):
                result = run_hermetic_bash(
                    script,
                    SERVICERADAR_TOPOLOGY_BITMAP_SCALE="compact",
                    SCALE_ACTION_START=str(action_start),
                    SCALE_OBSERVER_START=str(observer_start),
                )
                self.assertEqual(admitted, result.returncode == 0, result.stderr)
                self.assertEqual(
                    admitted,
                    "test //elixir/web-ng:topology_bitmap_scale_compact_acceptance" in result.stdout.splitlines(),
                )
                if not admitted:
                    self.assertIn("Scale admission refused", result.stderr)

        # The existing cases still run after an admitted scale test, each
        # bounded by what is left of both deadlines before cleanup. Running
        # out reports failure and starts nothing further.
        ordinary = ("test //elixir/web-ng:networks_live_db_test", "test //elixir/web-ng:plugin_config_cli_db_test")
        for scale_seconds, network_seconds, limits, completed in (
            (2000, 400, ["limit=1080s", "limit=680s"], 2),
            (2755, 0, ["limit=325s", "limit=325s"], 2),
            (2755, 400, ["limit=325s"], 1),
            (3082, 0, [], 0),
        ):
            with self.subTest(scale_seconds=scale_seconds, network_seconds=network_seconds):
                result = run_hermetic_bash(
                    script,
                    SERVICERADAR_TOPOLOGY_BITMAP_SCALE="compact",
                    SCALE_SECONDS=str(scale_seconds),
                    NETWORK_SECONDS=str(network_seconds),
                )
                lines = result.stdout.splitlines()
                self.assertIn("test //elixir/web-ng:topology_bitmap_scale_compact_acceptance", lines)
                self.assertEqual(limits, [line for line in lines if line.startswith("limit=")])
                self.assertEqual(list(ordinary[:completed]), [line for line in lines if line in ordinary])
                self.assertEqual(completed == 2, result.returncode == 0, result.stderr)
                if completed < 2:
                    self.assertIn("Diagnostic budget exhausted after scale", result.stderr)

        for action_start, expected in ((900, "3300 3295s"), (400, "2990 2985s")):
            result = run_hermetic_bash(
                recorder + selection + admission + selector +
                '\nwait\nlimit_scale_observer\necho "$OBSERVER_MAX_SECONDS ${OBSERVER_TIMEOUT[3]}"',
                SERVICERADAR_TOPOLOGY_BITMAP_SCALE="compact",
                SCALE_ACTION_START=str(action_start),
            )
            self.assertEqual(0, result.returncode, result.stderr)
            self.assertEqual(expected, result.stdout.splitlines()[-1])

    def test_scale_cleanup_preserves_each_failure_and_attempts_release_after_teardown_failure(self):
        shell = database_lifecycle_shell(named_action("WebNgDbDiagnostic"))
        # Run the real action from selection through observer readiness. Only
        # external Bazel work, the observer process and the clock are replaced,
        # so an early preparation failure reaches cleanup in production order.
        lifecycle = shell[shell.index('SCALE_VARIANT=""'):shell.index('PROVISION_JSON="$(bazel run')]
        preparation = [
            "run //:buildbuddy_setup_fixture_env",
            "test //rust/integration-db:sweep_stale_dbs",
            "run //rust/integration-db:cleanup_generations",
            "run //rust/integration-db:prepare_generation",
            "test //elixir/serviceradar_core:migrate_generation",
        ]
        bounded = "timeout --signal=TERM --kill-after=5s 55s "
        teardown = "test //rust/integration-db:teardown_db"
        release = "run //rust/integration-db:release_generation"
        cases = (
            # selector, migrate, build, teardown, release, observer, expected status, reached
            ("compact", 7, 0, 0, 0, 0, 7, "migrate"),
            ("sparse", 0, 9, 13, 0, 0, 9, "build"),
            ("", 7, 0, 0, 0, 0, 7, "migrate"),
            ("compact", 0, 0, 0, 0, 0, 0, "observer"),
            ("compact", 0, 0, 13, 0, 0, 13, "observer"),
            ("sparse", 0, 0, 0, 14, 0, 14, "observer"),
            ("compact", 0, 0, 0, 0, 124, 124, "observer"),
            ("compact", 0, 0, 137, 0, 0, 137, "observer"),
        )
        for selected, migrate, build, teardown_failure, release_failure, observer, status, reached in cases:
            with self.subTest(selected=selected, migrate=migrate, build=build, teardown=teardown_failure,
                              release=release_failure, observer=observer), tempfile.TemporaryDirectory() as tmp:
                log = Path(tmp, "lifecycle.log")
                result = run_lifecycle(
                    lifecycle, tmp, SERVICERADAR_TOPOLOGY_BITMAP_SCALE=selected, MIGRATE_FAILURE=str(migrate),
                    BUILD_FAILURE=str(build), TEARDOWN_FAILURE=str(teardown_failure),
                    RELEASE_FAILURE=str(release_failure), OBSERVER_FAILURE=str(observer),
                )
                self.assertEqual(status, result.returncode, result.stderr)
                scale = selected != ""
                expected = list(preparation)
                if reached != "migrate":
                    expected.append("run //rust/integration-db:prepare_generation")
                    if scale:
                        expected.append(
                            "build //elixir/web-ng:networks_live_db_test //elixir/web-ng:plugin_config_cli_db_test "
                            f"//elixir/web-ng:topology_bitmap_scale_{selected}_acceptance "
                            "//rust/integration-db:observe_connections"
                        )
                    else:
                        expected.append("build //rust/integration-db:observe_connections")
                if reached == "observer":
                    expected.append("timeout --signal=TERM --kill-after=5s 3295s //rust/integration-db:observe_connections")
                    expected.append("run //rust/integration-db:observe_connections")
                prefix = bounded if scale else ""
                if scale:
                    expected.append(prefix + "//rust/integration-db:teardown_db")
                expected.append(teardown)
                if scale:
                    expected.append(prefix + "//rust/integration-db:release_generation")
                expected.append(release)
                self.assertEqual(expected, log.read_text(encoding="utf-8").splitlines())
                self.assertEqual(["lifecycle.log", "prepared"], sorted(path.name for path in Path(tmp).iterdir()))

    @unittest.skipUnless(sys.platform.startswith("linux"), "runner clock capture reads Linux /proc")
    def test_scale_action_clock_includes_runner_work_before_the_first_step(self):
        action = named_action("WebNgDbDiagnostic")
        capture = action[action.index("          set -euo pipefail"):action.index("          bazel run")]
        capture = "\n".join(line[10:] for line in capture.splitlines())
        parent = r'''
import os, subprocess, sys, time
started = int(time.time())
time.sleep(2)
env = dict(os.environ)
env["BUILDBUDDY_CI_RUNNER_ABSPATH"] = sys.executable
env["SERVICERADAR_TOPOLOGY_BITMAP_SCALE"] = "compact"
env["SERVICERADAR_DIAGNOSTIC_START_FILE"] = sys.argv[2]
result = subprocess.run(
    ["bash", "--noprofile", "--norc", "-euc", sys.argv[1]],
    env=env,
    text=True,
    capture_output=True,
)
if result.returncode:
    raise SystemExit(result.stderr)
print(started)
print(open(sys.argv[2]).read().strip())
'''
        with tempfile.TemporaryDirectory() as tmp:
            start_file = str(Path(tmp) / "diagnostic-start")
            result = subprocess.run(
                [sys.executable, "-c", parent, capture, start_file],
                text=True,
                capture_output=True,
                timeout=8,
                env=hermetic_bash_env(TMPDIR=tmp),
            )
            self.assertEqual(0, result.returncode, result.stderr)
            started, measured = map(int, result.stdout.splitlines())
            self.assertLessEqual(measured, started)
            self.assertLessEqual(started - measured, 2)
            absent = Path(tmp) / "ordinary-start"
            ordinary = run_hermetic_bash(
                capture,
                timeout=5,
                TMPDIR=tmp,
                SERVICERADAR_DIAGNOSTIC_START_FILE=str(absent),
            )
            self.assertEqual(0, ordinary.returncode, ordinary.stderr)
            self.assertFalse(absent.exists())

    def test_lifecycle_and_scale_shells_ignore_noisy_shell_profiles_and_bash_env(self):
        noisy_script = (
            'echo "noisy profile stdout"\n'
            'echo "noisy profile stderr" >&2\n'
            "atuin_missing_command || true\n"
        )
        action = named_action("WebNgDbDiagnostic")
        capture = action[action.index("          set -euo pipefail"):action.index("          bazel run")]
        capture = "\n".join(line[10:] for line in capture.splitlines())
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp, "home")
            home.mkdir()
            for name in (".bashrc", ".bash_profile", ".profile"):
                Path(home, name).write_text(noisy_script, encoding="utf-8")
            bash_env = Path(tmp, "bash_env.sh")
            bash_env.write_text(noisy_script, encoding="utf-8")
            noisy_env = {
                "HOME": str(home),
                "BASH_ENV": str(bash_env),
                "ENV": str(bash_env),
                "PROMPT_COMMAND": 'echo "noisy prompt stdout"; echo "noisy prompt stderr" >&2',
                "SSH_CLIENT": "192.0.2.1 12345 22",
                "SSH_CONNECTION": "192.0.2.1 12345 192.0.2.2 22",
            }
            unguarded = subprocess.run(
                ["bash", "--noprofile", "--norc", "-euc", "true"],
                text=True,
                capture_output=True,
                timeout=5,
                env={**os.environ, **noisy_env},
            )
            self.assertIn("noisy profile stdout", unguarded.stdout)
            self.assertIn("noisy profile stderr", unguarded.stderr)
            self.assertIn("atuin_missing_command", unguarded.stderr)

            with mock.patch.dict(os.environ, noisy_env, clear=False):
                lifecycle_tmp = Path(tmp, "lifecycle")
                lifecycle_tmp.mkdir()
                shell = database_lifecycle_shell(named_action("WorldWorkerScale"))
                lifecycle = shell[shell.index("\nRUN_ID=") + 1:]
                lifecycle_result = run_lifecycle(lifecycle, str(lifecycle_tmp))
                self.assertEqual(0, lifecycle_result.returncode, lifecycle_result.stderr)
                self.assertNotIn("noisy", lifecycle_result.stdout)
                self.assertNotIn("noisy", lifecycle_result.stderr)
                self.assertNotIn("atuin_missing_command", lifecycle_result.stderr)

                self.test_scale_opt_in_uses_the_existing_dispatch_only_diagnostic_lifecycle()

                absent = Path(tmp, "ordinary-start")
                ordinary = run_hermetic_bash(
                    capture,
                    timeout=5,
                    TMPDIR=str(lifecycle_tmp),
                    SERVICERADAR_DIAGNOSTIC_START_FILE=str(absent),
                )
                self.assertEqual(0, ordinary.returncode, ordinary.stderr)
                self.assertEqual("", ordinary.stdout)
                self.assertEqual("", ordinary.stderr)
                self.assertFalse(absent.exists())
                if sys.platform.startswith("linux"):
                    self.test_scale_action_clock_includes_runner_work_before_the_first_step()
