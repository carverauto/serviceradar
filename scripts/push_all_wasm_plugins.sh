#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BAZEL_BIN="${BAZEL_BIN:-bazel}"
BAZEL_QUERY='attr(name, ".*_push$", //build/wasm_plugins:*)'
read -r -a BAZEL_BUILD_FLAGS <<<"${BAZEL_BUILD_FLAGS:-}"
# Release CI builds with --remote_download_minimal, which leaves transitive
# runfiles as dangling symlinks. Building every bundle target and the signature
# tool as top-level outputs with --remote_download_toplevel places every file
# publish_plugin.sh needs directly in bazel-bin, and avoids per-plugin
# `bazel run` server-lock contention.
RUN_DOWNLOAD_FLAGS=(--remote_download_toplevel)
PUSH_CONCURRENCY="${PUSH_CONCURRENCY:-4}"

extra_tag=""
dry_run=false
build_only=false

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

resolve_upload_signature_tool() {
  local bazel_bin_dir="$1"
  shift
  local candidate=""

  candidate="$("${BAZEL_BIN}" cquery --output=files "$@" \
    //build/wasm_plugins:upload_signature_tool 2>/dev/null | head -n1 || true)"
  if [[ -n "${candidate}" && ! -x "${candidate}" && -x "${bazel_bin_dir}/${candidate}" ]]; then
    candidate="${bazel_bin_dir}/${candidate}"
  fi
  if [[ -z "${candidate}" || ! -x "${candidate}" ]]; then
    candidate="$(find "${bazel_bin_dir}/build/wasm_plugins" \
      -type f -name upload_signature_tool -perm -111 2>/dev/null | head -n1 || true)"
  fi
  if [[ -z "${candidate}" || ! -x "${candidate}" ]]; then
    echo "error: missing local upload signature tool under ${bazel_bin_dir}/build/wasm_plugins" >&2
    exit 1
  fi

  printf '%s\n' "${candidate}"
}

usage() {
  cat <<'EOF'
Usage: ./scripts/push_all_wasm_plugins.sh [--tag <tag>] [--dry-run] [--build-only]

  --build-only  Build every bundle in one Bazel invocation and publish nothing.
                Release CI runs this before it authenticates to OpenBao, so the
                short-lived signing token is not spent waiting on compilation.

Environment:
  BAZEL_BIN          Bazel executable to use (default: bazel)
  BAZEL_BUILD_FLAGS  Optional flags for remote bundle builds, for example:
                     BAZEL_BUILD_FLAGS='-c opt --config=ci --stamp'
  PUSH_CONCURRENCY   Maximum concurrent publish workers (default: 4)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag)
      extra_tag="$2"
      shift 2
      ;;
    --dry-run)
      dry_run=true
      shift
      ;;
    --build-only)
      build_only=true
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if ! [[ "${PUSH_CONCURRENCY}" =~ ^[1-9][0-9]*$ ]]; then
  echo "error: PUSH_CONCURRENCY must be a positive integer, got: ${PUSH_CONCURRENCY}" >&2
  exit 1
fi

cd "${REPO_ROOT}"

# `mapfile` is a bash 4.0 builtin and macOS ships bash 3.2, where it does not exist
# ("mapfile: command not found"). This read loop is the portable stand-in.
push_targets=()
while IFS= read -r push_target; do
  push_targets+=("${push_target}")
done < <(
  "${BAZEL_BIN}" query "${BAZEL_QUERY}" 2>/dev/null |
    grep '^//build/wasm_plugins:' |
    LC_ALL=C sort
)

if [[ ${#push_targets[@]} -eq 0 ]]; then
  echo "error: no Bazel Wasm plugin push targets found" >&2
  exit 1
fi

bundle_names=()
build_targets=()
for target in "${push_targets[@]}"; do
  target_name="${target##*:}"
  bundle_name="${target_name%_push}"
  bundle_names+=("${bundle_name}")
  build_targets+=("//build/wasm_plugins:${bundle_name}")
done

if [[ ${#BAZEL_BUILD_FLAGS[@]} -gt 0 ]]; then
  build_cmd=("${BAZEL_BIN}" build "${BAZEL_BUILD_FLAGS[@]}" "${build_targets[@]}")
  tool_build_cmd=("${BAZEL_BIN}" build "${RUN_DOWNLOAD_FLAGS[@]}" //build/wasm_plugins:upload_signature_tool)
else
  build_cmd=("${BAZEL_BIN}" build "${RUN_DOWNLOAD_FLAGS[@]}" "${build_targets[@]}" //build/wasm_plugins:upload_signature_tool)
  tool_build_cmd=()
fi

printf '    '
printf '%q ' "${build_cmd[@]}"
printf '\n'
if [[ ${#tool_build_cmd[@]} -gt 0 ]]; then
  printf '    '
  printf '%q ' "${tool_build_cmd[@]}"
  printf '\n'
fi

if [[ "${dry_run}" == false ]]; then
  "${build_cmd[@]}"
  if [[ ${#tool_build_cmd[@]} -gt 0 ]]; then
    "${tool_build_cmd[@]}" >/dev/null
  fi
fi

if [[ "${build_only}" == true ]]; then
  exit 0
fi

bundle_bazel_bin_dir="bazel-bin"
upload_signature_tool="bazel-bin/build/wasm_plugins/upload_signature_tool_/upload_signature_tool"

if [[ "${dry_run}" == false ]]; then
  if [[ ${#BAZEL_BUILD_FLAGS[@]} -gt 0 ]]; then
    bundle_bazel_bin_dir="$(resolve_bazel_info_path bazel-bin "${BAZEL_BUILD_FLAGS[@]}")"
    tool_bazel_bin_dir="$(resolve_bazel_info_path bazel-bin)"
    upload_signature_tool="$(resolve_upload_signature_tool "${tool_bazel_bin_dir}" "${RUN_DOWNLOAD_FLAGS[@]}")"
  else
    bundle_bazel_bin_dir="$(resolve_bazel_info_path bazel-bin)"
    upload_signature_tool="$(resolve_upload_signature_tool "${bundle_bazel_bin_dir}" "${RUN_DOWNLOAD_FLAGS[@]}")"
  fi

  for bundle_name in "${bundle_names[@]}"; do
    if [[ ! -f "${bundle_bazel_bin_dir}/build/wasm_plugins/${bundle_name}.zip" ]]; then
      echo "error: missing built bundle: ${bundle_name}.zip" >&2
      exit 1
    fi
    if [[ ! -f "${bundle_bazel_bin_dir}/build/wasm_plugins/${bundle_name}.metadata.json" ]]; then
      echo "error: missing built metadata: ${bundle_name}.metadata.json" >&2
      exit 1
    fi
  done
fi

if [[ "${dry_run}" == true ]]; then
  for ((idx = 0; idx < ${#push_targets[@]}; idx++)); do
    target="${push_targets[idx]}"
    bundle_name="${bundle_names[idx]}"
    publish_cmd=(
      "${REPO_ROOT}/build/wasm_plugins/publish_plugin.sh"
      --bundle "${bundle_bazel_bin_dir}/build/wasm_plugins/${bundle_name}.zip"
      --metadata "${bundle_bazel_bin_dir}/build/wasm_plugins/${bundle_name}.metadata.json"
      --oras oras
      --upload-signature-tool "${upload_signature_tool}"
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

work_dir="$(mktemp -d "${TMPDIR:-/tmp}/push-wasm-plugins.XXXXXX")"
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
    "${REPO_ROOT}/build/wasm_plugins/publish_plugin.sh"
    --bundle "${bundle_bazel_bin_dir}/build/wasm_plugins/${bundle_name}.zip"
    --metadata "${bundle_bazel_bin_dir}/build/wasm_plugins/${bundle_name}.metadata.json"
    --oras oras
    --upload-signature-tool "${upload_signature_tool}"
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
