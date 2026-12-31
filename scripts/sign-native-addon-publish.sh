#!/usr/bin/env bash
# Cosign-signs the published native add-on OCI artifacts (issue 3425,
# add-native-addon-build-signing §2.1). Adapted from sign-wasm-plugin-publish.sh:
# identical OCI/cosign mechanics (one classic `.sig` signature per digest, which
# the WASM-derived verify-then-mirror importer accepts), only the
# metadata source differs (//build/native_addons:all_metadata). Per-arch
# agent-release ed25519 signatures are produced at push time
# (build/native_addons/publish_addon.sh); the bundle is covered by the Cosign
# signature over the OCI artifact.
set -euo pipefail

# This credential-bearing launcher must run on the publisher host. Reuse the
# checksum-verified tool installed by harbor-publish.py setup, including when
# release.yml has checked out an older release after setup.
export OCI_PROJECT="${OCI_PROJECT:-serviceradar-builds}"
if [[ "${OCI_PROJECT}" != "serviceradar-builds" ]]; then
  echo "error: direct protected publication is forbidden; use the verified GitHub publishing workflow" >&2
  exit 2
fi
capacity_tool="${HARBOR_LIFECYCLE_DIR:?Run harbor-publish.py setup through the GitHub publishing workflow}/tool/k8s/harbor/promote-artifacts.py"
python3 "${capacity_tool}" --check-capacity-only

# shellcheck source=scripts/cosign_common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/cosign_common.sh"
trap cosign_cleanup_temp_files EXIT

for tool in cosign python3 jq curl; do
  command -v "${tool}" >/dev/null 2>&1 || { echo "error: ${tool} is required" >&2; exit 1; }
done

ORAS_BIN="$(cosign_resolve_executable oras || true)"
if [[ -z "${ORAS_BIN}" ]]; then
  echo "error: oras is required" >&2
  exit 1
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BAZEL_BIN="${BAZEL_BIN:-bazel}"
read -r -a BAZEL_BUILD_FLAGS <<<"${BAZEL_BUILD_FLAGS:--c opt}"
BAZEL_BIN_DIR="${BAZEL_BIN_DIR:-$("${BAZEL_BIN}" info "${BAZEL_BUILD_FLAGS[@]}" bazel-bin 2>/dev/null)}"
METADATA_DIR="${METADATA_DIR:-${BAZEL_BIN_DIR}/build/native_addons}"
REGISTRY_HOST="${OCI_REGISTRY:-registry.carverauto.dev}"
OCI_PROJECT="${OCI_PROJECT:-serviceradar-builds}"
COMMIT_TAG="sha-$(git -C "${REPO_ROOT}" rev-parse HEAD)"
# One signature format: the classic `.sig` tag that admission reads, created once per
# digest (no Sigstore bundle referrer), carrying its transparency-log receipt and recorded
# in the signing ledger (attach_legacy_signature in cosign_common.sh).

if [[ "$#" -eq 0 ]]; then
  TAGS=("${COMMIT_TAG}")
else
  TAGS=("$@")
fi

declare -A seen_tags=()
deduped_tags=()
for tag in "${TAGS[@]}"; do
  if [[ -n "${tag}" && -z "${seen_tags[${tag}]+x}" ]]; then
    deduped_tags+=("${tag}")
    seen_tags["${tag}"]=1
  fi
done

cosign_init_sign_args

"${BAZEL_BIN}" build "${BAZEL_BUILD_FLAGS[@]}" //build/native_addons:all_metadata >/dev/null

shopt -s nullglob
raw_metadata_files=("${METADATA_DIR}"/*.metadata.json)
shopt -u nullglob

if [[ ${#raw_metadata_files[@]} -eq 0 ]]; then
  echo "error: no native add-on metadata files found in ${METADATA_DIR}" >&2
  exit 1
fi

metadata_files=()
while IFS= read -r metadata_file; do
  metadata_files+=("${metadata_file}")
done < <(printf '%s\n' "${raw_metadata_files[@]}" | LC_ALL=C sort)

SIGN_CONCURRENCY="${SIGN_CONCURRENCY:-4}"
if ! [[ "${SIGN_CONCURRENCY}" =~ ^[1-9][0-9]*$ ]]; then
  echo "error: SIGN_CONCURRENCY must be a positive integer, got: ${SIGN_CONCURRENCY}" >&2
  exit 1
fi

SIGN_WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/sign-native-addons.XXXXXX")"
cleanup_sign_native_addons() {
  rm -rf "${SIGN_WORK_DIR}"
  cosign_cleanup_temp_files
}
trap cleanup_sign_native_addons EXIT

SIGNING_LEDGER="${SERVICERADAR_SIGNING_LEDGER:-}"

reap_sign_workers() {
  local wait_mode="$1"
  while ((${#active_pids[@]} > 0)); do
    local next_pids=()
    local reaped=false
    local i pid
    for ((i = 0; i < ${#active_pids[@]}; i++)); do
      pid="${active_pids[i]}"
      if [[ "${wait_mode}" == "all" ]] || ! kill -0 "${pid}" 2>/dev/null; then
        if ! wait "${pid}"; then
          batch_failed=1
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

# Process tags sequentially so a second tag sharing the same digest observes
# the signature created for the first tag instead of racing Harbor immutability.
for ((tag_idx = 0; tag_idx < ${#deduped_tags[@]}; tag_idx++)); do
  tag="${deduped_tags[tag_idx]}"
  batch_dir="${SIGN_WORK_DIR}/tag-${tag_idx}"
  mkdir -p "${batch_dir}"
  active_pids=()
  batch_failed=0

  for ((idx = 0; idx < ${#metadata_files[@]}; idx++)); do
    if ((${#active_pids[@]} >= SIGN_CONCURRENCY)); then
      reap_sign_workers slot
    fi
    metadata="${metadata_files[idx]}"
    worker_ledger="${batch_dir}/${idx}.ledger"
    (
      COSIGN_TEMP_FILES=()
      trap cosign_cleanup_temp_files EXIT
      if [[ -n "${SIGNING_LEDGER}" ]]; then
        : >"${worker_ledger}"
        export SERVICERADAR_SIGNING_LEDGER="${worker_ledger}"
      fi
      repository_name="$(python3 - <<'PY' "${metadata}"
import json
import sys
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    print(json.load(fh)["repository_name"])
PY
)"
      ref="${REGISTRY_HOST}/${OCI_PROJECT}/${repository_name}:${tag}"
      digest="$("${ORAS_BIN}" manifest fetch --descriptor "${ref}" | jq -r '.digest')"
      if [[ -z "${digest}" || "${digest}" == "null" ]]; then
        echo "error: failed to resolve digest for ${ref}" >&2
        exit 1
      fi
      echo "signing ${REGISTRY_HOST}/${OCI_PROJECT}/${repository_name}@${digest}"
      ref="${REGISTRY_HOST}/${OCI_PROJECT}/${repository_name}@${digest}"
      attach_legacy_signature "${ref}"
    ) >"${batch_dir}/${idx}.out" 2>"${batch_dir}/${idx}.err" &
    active_pids+=("$!")
  done

  reap_sign_workers all

  for ((idx = 0; idx < ${#metadata_files[@]}; idx++)); do
    [[ -s "${batch_dir}/${idx}.out" ]] && cat "${batch_dir}/${idx}.out"
    [[ -s "${batch_dir}/${idx}.err" ]] && cat "${batch_dir}/${idx}.err" >&2
    if [[ -n "${SIGNING_LEDGER}" && -s "${batch_dir}/${idx}.ledger" ]]; then
      cat "${batch_dir}/${idx}.ledger" >>"${SIGNING_LEDGER}"
    fi
  done

  if [[ "${batch_failed}" -ne 0 ]]; then
    exit 1
  fi
done
