#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ -n "${SERVICERADAR_REPO_ROOT:-}" ]]; then
  REPO_ROOT="$(cd "${SERVICERADAR_REPO_ROOT}" && pwd)"
elif REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null)"; then
  :
else
  REPO_ROOT="$(cd "${script_dir}/.." && pwd)"
fi

INVENTORY="${SERVICERADAR_IMAGE_INVENTORY:-${REPO_ROOT}/docker/images/image_inventory.bzl}"

if [[ ! -r "${INVENTORY}" ]]; then
  echo "image inventory is not readable: ${INVENTORY}" >&2
  exit 2
fi

if [[ $# -eq 0 ]]; then
  echo "usage: $0 <canonical-tag> [<matching-tag> ...]" >&2
  exit 2
fi

oci_helper=""
for candidate in \
  "${script_dir}/oci_registry.sh" \
  "${GITHUB_WORKSPACE:-}/scripts/oci_registry.sh"; do
  if [[ -f "${candidate}" ]]; then
    oci_helper="${candidate}"
    break
  fi
done
if [[ -z "${oci_helper}" ]]; then
  echo "oci_registry.sh not found" >&2
  exit 2
fi
# shellcheck source=scripts/oci_registry.sh
source "${oci_helper}"
if ! command -v oras >/dev/null 2>&1; then
  echo "oras is required" >&2
  exit 2
fi

mapfile -t repositories < <(
  python3 - "$INVENTORY" "${OCI_REGISTRY:-registry.carverauto.dev}" "${OCI_PROJECT:-serviceradar}" <<'PY'
import ast
import re
import sys
from pathlib import Path

path, registry, project = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
match = re.search(r"PUBLISHABLE_IMAGES\s*=\s*(\[[\s\S]*?\])\n\n", path.read_text())
if not match:
    raise SystemExit(f"unable to parse image inventory: {path}")
for entry in ast.literal_eval(match.group(1)):
    print(f"{registry}/{project}/{entry['repository'].rsplit('/', 1)[-1]}")
PY
)

if [[ ${#repositories[@]} -eq 0 ]]; then
  echo "no publishable image repositories found in ${INVENTORY}" >&2
  exit 2
fi

canonical_tag="$1"
shift
matching_tags=("$@")

concurrency="${SERVICERADAR_TAG_CHECK_CONCURRENCY:-6}"
if [[ ! "${concurrency}" =~ ^[1-9][0-9]*$ ]]; then
  echo "invalid SERVICERADAR_TAG_CHECK_CONCURRENCY: ${concurrency}" >&2
  exit 2
fi

work_dir="$(mktemp -d)"
trap 'rm -rf "${work_dir}"' EXIT

check_repository() {
  local idx="$1"
  local repository="$2"
  local out_file="${work_dir}/${idx}.out"
  local err_file="${work_dir}/${idx}.err"
  local inspect_err="${work_dir}/${idx}.inspect.err"
  local status_file="${work_dir}/${idx}.status"
  local repo_status=0
  local canonical_digest tag digest

  if ! canonical_digest="$(oci_registry_digest "${repository}:${canonical_tag}" 2>"${inspect_err}")"; then
    if grep -Eiq 'manifest unknown|name unknown|not found|not exist' "${inspect_err}"; then
      printf 'missing %s:%s\n' "${repository}" "${canonical_tag}" >>"${err_file}"
      printf '1\n' >"${status_file}"
      return 0
    fi
    printf 'failed to inspect %s:%s: %s\n' "${repository}" "${canonical_tag}" "$(cat "${inspect_err}")" >>"${err_file}"
    printf '2\n' >"${status_file}"
    return 0
  fi
  if [[ ! "${canonical_digest}" =~ ^sha256:[[:xdigit:]]{64}$ ]]; then
    printf 'invalid digest returned for %s:%s: %s\n' "${repository}" "${canonical_tag}" "${canonical_digest}" >>"${err_file}"
    printf '2\n' >"${status_file}"
    return 0
  fi
  printf 'found %s:%s at %s\n' "${repository}" "${canonical_tag}" "${canonical_digest}" >>"${out_file}"

  for tag in "${matching_tags[@]}"; do
    [[ -n "${tag}" ]] || continue
    if ! digest="$(oci_registry_digest "${repository}:${tag}" 2>"${inspect_err}")"; then
      if grep -Eiq 'manifest unknown|name unknown|not found|not exist' "${inspect_err}"; then
        printf 'missing %s:%s\n' "${repository}" "${tag}" >>"${err_file}"
        repo_status=1
        continue
      fi
      printf 'failed to inspect %s:%s: %s\n' "${repository}" "${tag}" "$(cat "${inspect_err}")" >>"${err_file}"
      printf '2\n' >"${status_file}"
      return 0
    fi
    if [[ ! "${digest}" =~ ^sha256:[[:xdigit:]]{64}$ ]]; then
      printf 'invalid digest returned for %s:%s: %s\n' "${repository}" "${tag}" "${digest}" >>"${err_file}"
      printf '2\n' >"${status_file}"
      return 0
    fi
    if [[ "${digest}" != "${canonical_digest}" ]]; then
      printf 'mismatched %s:%s: %s (expected %s)\n' "${repository}" "${tag}" "${digest}" "${canonical_digest}" >>"${err_file}"
      repo_status=1
      continue
    fi
    printf 'matched %s:%s at %s\n' "${repository}" "${tag}" "${digest}" >>"${out_file}"
  done

  printf '%d\n' "${repo_status}" >"${status_file}"
}

pids=()
for idx in "${!repositories[@]}"; do
  check_repository "${idx}" "${repositories[$idx]}" &
  pids+=("$!")
  if (( ${#pids[@]} >= concurrency )); then
    wait "${pids[0]}"
    pids=("${pids[@]:1}")
  fi
done
for pid in "${pids[@]}"; do
  wait "${pid}"
done

needs_publish=0
for idx in "${!repositories[@]}"; do
  [[ -f "${work_dir}/${idx}.out" ]] && cat "${work_dir}/${idx}.out"
  [[ -f "${work_dir}/${idx}.err" ]] && cat "${work_dir}/${idx}.err" >&2
  repo_status="$(cat "${work_dir}/${idx}.status" 2>/dev/null || echo 2)"
  if [[ "${repo_status}" -eq 2 ]]; then
    exit 2
  elif [[ "${repo_status}" -ne 0 ]]; then
    needs_publish=1
  fi
done

exit "${needs_publish}"
