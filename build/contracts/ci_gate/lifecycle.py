"""Hermetic shell harness for workflow lifecycle tests."""

import os
import subprocess
from pathlib import Path


# Replaces only external Bazel work, the observer process and the clock, so a
# workflow lifecycle shell runs its real assignments, traps and validators.
LIFECYCLE_STUBS = r"""
set -o pipefail
SERVICERADAR_DIAGNOSTIC_START_FILE="$TEST_TMP/diagnostic-start"
echo 900 > "$SERVICERADAR_DIAGNOSTIC_START_FILE"
date() {
  if [[ "$1" == "+%s%N" ]]; then echo 950000000000; else echo 1000; fi
}
timeout() {
  local spec="$1 $2 $3"
  shift 3
  local arg target=""
  for arg in "$@"; do [[ "$arg" == //* ]] && target="$arg"; done
  echo "timeout $spec $target" >> "$LIFECYCLE_LOG"
  "$@"
}
# The workflow budgets a one-second poll for real database jobs. The stub
# produces local files immediately. Keep the same marker checks and loop counts.
sleep() {
  if [[ $# -eq 1 && "$1" == 1 ]]; then
    command sleep 0.1
  else
    command sleep "$@"
  fi
}
observe() {
  touch "$READY_FILE"
  while [[ ! -e "$SUITE_COMPLETE_FILE" ]]; do sleep 0.1; done
  touch "$QUIESCENT_FILE"
  while [[ ! -e "$STOP_FILE" ]]; do sleep 0.1; done
  return "$OBSERVER_FAILURE"
}
bazel() {
  local arg target="" targets=()
  for arg in "$@"; do [[ "$arg" == //* ]] && target="$arg" && targets+=("$arg"); done
  if [[ "$1" == build ]]; then
    echo "build ${targets[*]}" >> "$LIFECYCLE_LOG"
    return "$BUILD_FAILURE"
  fi
  if [[ "$1" == test ]]; then
    echo "test ${targets[*]}" >> "$LIFECYCLE_LOG"
  else
    echo "$1 $target" >> "$LIFECYCLE_LOG"
  fi
  if [[ "$1" == test && ( " $* " != *" --nocache_test_results "* || " $* " != *" --noremote_upload_local_results "* ) ]]; then
    return 98
  fi
  local digest=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  case "$target" in
    //:buildbuddy_setup_fixture_env) echo "SERVICERADAR_TEST_ENV_FLAGS=" > "$SERVICERADAR_FIXTURE_ENV_FILE" ;;
    //rust/integration-db:cleanup_generations) echo '[]' ;;
    //rust/integration-db:prepare_generation)
      local status=needs_migration
      if [[ -e "$TEST_TMP/prepared" ]]; then status=ready; fi
      touch "$TEST_TMP/prepared"
      printf '{"builder_token":1,"database":"sr_tpl_%s","digest":"%s","status":"%s"}\n' "${digest:0:48}" "$digest" "$status"
      ;;
    //elixir/serviceradar_core:migrate_generation) return "$MIGRATE_FAILURE" ;;
    //rust/integration-db:provision_generation*)
      printf '{"digest":"%s","lease_id":"%s","status":"cloned"}\n' "$digest" "$RUN_DATABASE"
      ;;
    //rust/integration-db:observe_connections) observe ;;
    //rust/integration-db:teardown_db) return "$TEARDOWN_FAILURE" ;;
    //rust/integration-db:release_generation)
      printf '{"digest":"%s","lease_id":"%s","status":"released"}\n' "$digest" "$RUN_DATABASE"
      return "$RELEASE_FAILURE"
      ;;
  esac
}
"""


SCRUBBED_BASH_ENV_KEYS = (
    "BASH_ENV",
    "ENV",
    "PROMPT_COMMAND",
    "SHELLOPTS",
    "BASHOPTS",
    "CDPATH",
    "GLOBIGNORE",
    "IFS",
    "PS1",
    "PS2",
    "PS4",
    "SSH_CLIENT",
    "SSH2_CLIENT",
    "SSH_CONNECTION",
    "SSH_TTY",
)


def hermetic_bash_env(**overrides: str) -> dict[str, str]:
    env = {
        "PATH": os.environ["PATH"],
        "HOME": os.environ.get("HOME", "/tmp"),
    }
    if "TMPDIR" in os.environ:
        env["TMPDIR"] = os.environ["TMPDIR"]
    env.update(overrides)
    for key in SCRUBBED_BASH_ENV_KEYS:
        env.pop(key, None)
    return env


def run_hermetic_bash(
    script: str,
    *,
    timeout: float = 5,
    **env: str,
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["bash", "--noprofile", "--norc", "-euc", script],
        text=True,
        capture_output=True,
        timeout=timeout,
        env=hermetic_bash_env(**env),
    )


def run_lifecycle(lifecycle: str, tmp: str, **env: str) -> subprocess.CompletedProcess[str]:
    defaults = {
        "MIGRATE_FAILURE": "0",
        "BUILD_FAILURE": "0",
        "TEARDOWN_FAILURE": "0",
        "RELEASE_FAILURE": "0",
        "OBSERVER_FAILURE": "0",
        "SERVICERADAR_TOPOLOGY_BITMAP_SCALE": "",
    }
    return run_hermetic_bash(
        LIFECYCLE_STUBS + lifecycle + "\nexit 0\n",
        timeout=20,
        TMPDIR=tmp,
        TEST_TMP=tmp,
        LIFECYCLE_LOG=str(Path(tmp, "lifecycle.log")),
        **{**defaults, **env},
    )
