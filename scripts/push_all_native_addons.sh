#!/usr/bin/env bash
# Builds every native add-on bundle once, then publishes each OCI artifact with
# bounded concurrency. Mirrors scripts/push_all_wasm_plugins.sh.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BAZEL_BIN="${BAZEL_BIN:-bazel}"
BAZEL_QUERY='attr(name, ".*_push$", //build/native_addons:*)'
read -r -a BAZEL_BUILD_FLAGS <<<"${BAZEL_BUILD_FLAGS:--c opt}"
PUSH_CONCURRENCY="${PUSH_CONCURRENCY:-4}"

extra_tag=""
dry_run=false

usage() {
  cat <<'EOF'
Usage: ./scripts/push_all_native_addons.sh [--tag <tag>] [--dry-run]

Environment:
  BAZEL_BIN          Bazel executable to use (default: bazel)
  BAZEL_BUILD_FLAGS  Bazel build flags (default: -c opt)
  PUSH_CONCURRENCY   Maximum concurrent publish workers (default: 4)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag) extra_tag="$2"; shift 2 ;;
    --dry-run) dry_run=true; shift ;;
    --help|-h) usage; exit 0 ;;
    *) echo "error: unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

if ! [[ "${PUSH_CONCURRENCY}" =~ ^[1-9][0-9]*$ ]]; then
  echo "error: PUSH_CONCURRENCY must be a positive integer, got: ${PUSH_CONCURRENCY}" >&2
  exit 1
fi

resolve_bazel_info_path() {
  local key="$1"
  shift

  local output
  if ! output="$("${BAZEL_BIN}" info "$@" "${key}" 2>&1)"; then
    printf '%s\n' "${output}" >&2
    echo "error: unable to resolve bazel info ${key}" >&2
    exit 1
  fi

  printf '%s\n' "${output}" | awk '/^\// { path = $0 } END { print path }'
}

resolve_artifact_signature_tool() {
  local bazel_bin_dir="$1"
  local candidate=""

  candidate="$("${BAZEL_BIN}" cquery --output=files "${BAZEL_BUILD_FLAGS[@]}" \
    //build/native_addons:addon_artifact_signature_tool 2>/dev/null | head -n1 || true)"
  if [[ -n "${candidate}" && ! -x "${candidate}" && -x "${bazel_bin_dir}/${candidate}" ]]; then
    candidate="${bazel_bin_dir}/${candidate}"
  fi
  if [[ -z "${candidate}" || ! -x "${candidate}" ]]; then
    candidate="$(find "${bazel_bin_dir}/build/native_addons" \
      -type f -name addon_artifact_signature_tool -perm -111 2>/dev/null | head -n1 || true)"
  fi
  if [[ -z "${candidate}" || ! -x "${candidate}" ]]; then
    echo "error: missing local addon artifact signature tool under ${bazel_bin_dir}/build/native_addons" >&2
    exit 1
  fi

  printf '%s\n' "${candidate}"
}

cd "${REPO_ROOT}"

push_targets=()
while IFS= read -r push_target; do
  push_targets+=("${push_target}")
done < <(
  "${BAZEL_BIN}" query "${BAZEL_QUERY}" 2>/dev/null |
    grep '^//build/native_addons:' |
    LC_ALL=C sort
)

if [[ ${#push_targets[@]} -eq 0 ]]; then
  echo "error: no Bazel native add-on push targets found" >&2
  exit 1
fi

bundle_targets=()
bundle_names=()
for target in "${push_targets[@]}"; do
  target_name="${target##*:}"
  bundle_name="${target_name%_push}"
  bundle_names+=("${bundle_name}")
  bundle_targets+=("//build/native_addons:${bundle_name}")
done

build_cmd=(
  "${BAZEL_BIN}" build "${BAZEL_BUILD_FLAGS[@]}"
  "${bundle_targets[@]}"
  //build/native_addons:addon_artifact_signature_tool
)

printf '    '
printf '%q ' "${build_cmd[@]}"
printf '\n'

bazel_bin_dir="bazel-bin"
artifact_signature_tool="${bazel_bin_dir}/build/native_addons/addon_artifact_signature_tool_/addon_artifact_signature_tool"

if [[ "${dry_run}" == false ]]; then
  "${build_cmd[@]}"
  bazel_bin_dir="$(resolve_bazel_info_path bazel-bin "${BAZEL_BUILD_FLAGS[@]}")"
  artifact_signature_tool="$(resolve_artifact_signature_tool "${bazel_bin_dir}")"
  for bundle_name in "${bundle_names[@]}"; do
    if [[ ! -f "${bazel_bin_dir}/build/native_addons/${bundle_name}.zip" ]]; then
      echo "error: missing built native add-on bundle: ${bundle_name}.zip" >&2
      exit 1
    fi
    if [[ ! -f "${bazel_bin_dir}/build/native_addons/${bundle_name}.metadata.json" ]]; then
      echo "error: missing built native add-on metadata: ${bundle_name}.metadata.json" >&2
      exit 1
    fi
  done
fi

if [[ "${dry_run}" == true ]]; then
  for ((idx = 0; idx < ${#push_targets[@]}; idx++)); do
    target="${push_targets[idx]}"
    bundle_name="${bundle_names[idx]}"
    publish_cmd=(
      "${REPO_ROOT}/build/native_addons/publish_addon.sh"
      --bundle "${bazel_bin_dir}/build/native_addons/${bundle_name}.zip"
      --metadata "${bazel_bin_dir}/build/native_addons/${bundle_name}.metadata.json"
      --oras oras
      --artifact-signature-tool "${artifact_signature_tool}"
    )
    if [[ -n "${extra_tag}" ]]; then
      publish_cmd+=(--tag "${extra_tag}")
    fi
    printf '==> %s\n' "${target}"
    printf '    '
    printf '%q ' "${publish_cmd[@]}"
    printf '\n'
  done
  exit 0
fi

work_dir="$(mktemp -d "${TMPDIR:-/tmp}/push-native-addons.XXXXXX")"
trap 'rm -rf "${work_dir}"' EXIT

active_pids=()
failed=0

reap_completed() {
  local wait_mode="$1"
  while ((${#active_pids[@]} > 0)); do
    local next_pids=()
    local reaped=false
    local i pid
    for ((i = 0; i < ${#active_pids[@]}; i++)); do
      pid="${active_pids[i]}"
      if [[ "${wait_mode}" == "all" ]] || ! kill -0 "${pid}" 2>/dev/null; then
        if ! wait "${pid}"; then
          failed=1
        fi
        reaped=true
      else
        next_pids+=("${pid}")
      fi
    done
    active_pids=("${next_pids[@]+"${next_pids[@]}"}")
    if [[ "${wait_mode}" == "all" || "${reaped}" == true ]]; then
      break
    fi
    sleep 0.05
  done
}

for ((idx = 0; idx < ${#push_targets[@]}; idx++)); do
  if ((${#active_pids[@]} >= PUSH_CONCURRENCY)); then
    reap_completed slot
  fi
  target="${push_targets[idx]}"
  bundle_name="${bundle_names[idx]}"
  publish_cmd=(
    "${REPO_ROOT}/build/native_addons/publish_addon.sh"
    --bundle "${bazel_bin_dir}/build/native_addons/${bundle_name}.zip"
    --metadata "${bazel_bin_dir}/build/native_addons/${bundle_name}.metadata.json"
    --oras oras
    --artifact-signature-tool "${artifact_signature_tool}"
  )
  if [[ -n "${extra_tag}" ]]; then
    publish_cmd+=(--tag "${extra_tag}")
  fi
  (
    printf '==> %s\n' "${target}"
    printf '    '
    printf '%q ' "${publish_cmd[@]}"
    printf '\n'
    "${publish_cmd[@]}"
  ) >"${work_dir}/${idx}.out" 2>"${work_dir}/${idx}.err" &
  active_pids+=("$!")
done

reap_completed all

for ((idx = 0; idx < ${#push_targets[@]}; idx++)); do
  [[ -s "${work_dir}/${idx}.out" ]] && cat "${work_dir}/${idx}.out"
  [[ -s "${work_dir}/${idx}.err" ]] && cat "${work_dir}/${idx}.err" >&2
done

exit "${failed}"
