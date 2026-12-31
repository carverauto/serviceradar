#!/usr/bin/env bash
set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/cosign_common.sh"
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/wasm-plugin-publish-context.sh"
trap cosign_cleanup_temp_files EXIT

ORAS_BIN="$(cosign_resolve_executable oras || true)"
if [[ -z "${ORAS_BIN}" ]]; then
  echo "error: oras is required" >&2
  exit 1
fi

if ! command -v jq >/dev/null 2>&1; then
  echo "error: jq is required" >&2
  exit 1
fi

if ! command -v cosign >/dev/null 2>&1; then
  echo "error: cosign is required" >&2
  exit 1
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
wasm_plugin_publish_init "${REPO_ROOT}"
REGISTRY_HOST="${OCI_REGISTRY:-registry.carverauto.dev}"
OCI_PROJECT="${OCI_PROJECT:-serviceradar}"
TMP_DIR="$(mktemp -d)"

cleanup_verify_wasm() {
  rm -rf "${TMP_DIR}"
  cosign_cleanup_temp_files
}

trap cleanup_verify_wasm EXIT

if [[ "$#" -eq 0 ]]; then
  TAGS=("sha-$(git -C "${REPO_ROOT}" rev-parse HEAD)")
else
  TAGS=("$@")
fi

wasm_plugin_publish_build_metadata \
  //build/wasm_plugins:all_metadata \
  //build/wasm_plugins:upload_signature_tool
UPLOAD_SIGNATURE_TOOL="$(wasm_plugin_publish_resolve_upload_signature_tool)"

shopt -s nullglob
raw_metadata_files=("${METADATA_DIR}"/*.metadata.json)
shopt -u nullglob

if [[ ${#raw_metadata_files[@]} -eq 0 ]]; then
  echo "error: no Wasm plugin metadata files found in ${METADATA_DIR}" >&2
  exit 1
fi

metadata_files=()
while IFS= read -r metadata_file; do
  metadata_files+=("${metadata_file}")
done < <(printf '%s\n' "${raw_metadata_files[@]}" | LC_ALL=C sort)

VERIFY_CONCURRENCY="${VERIFY_CONCURRENCY:-6}"
if ! [[ "${VERIFY_CONCURRENCY}" =~ ^[1-9][0-9]*$ ]]; then
  echo "error: VERIFY_CONCURRENCY must be a positive integer, got: ${VERIFY_CONCURRENCY}" >&2
  exit 1
fi

if ! cosign_init_verify_args; then
  echo "error: ${REGISTRY_HOST}/${OCI_PROJECT} cannot resolve a Cosign verification identity; restore the configured key or provide a trusted public key/keyless identity" >&2
  exit 1
fi

reap_verify_workers() {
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

for ((tag_idx = 0; tag_idx < ${#TAGS[@]}; tag_idx++)); do
  tag="${TAGS[tag_idx]}"
  batch_dir="${TMP_DIR}/tag-${tag_idx}"
  mkdir -p "${batch_dir}"
  active_pids=()
  batch_failed=0

  for ((idx = 0; idx < ${#metadata_files[@]}; idx++)); do
    if ((${#active_pids[@]} >= VERIFY_CONCURRENCY)); then
      reap_verify_workers slot
    fi
    metadata="${metadata_files[idx]}"
    item_dir="${batch_dir}/${idx}"
    mkdir -p "${item_dir}"
    (
      meta=()
      while IFS= read -r meta_line; do
        meta+=("${meta_line}")
      done < <(python3 - <<'PY' "${metadata}"
import json
import sys
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    data = json.load(fh)
print(data["repository_name"])
print(data["artifact_type"])
print(data["bundle_media_type"])
print(data["upload_signature_media_type"])
PY
)
      repository_name="${meta[0]}"
      artifact_type="${meta[1]}"
      bundle_media_type="${meta[2]}"
      upload_signature_media_type="${meta[3]}"
      ref="${REGISTRY_HOST}/${OCI_PROJECT}/${repository_name}:${tag}"

      echo "checking ${ref}"
      manifest="$("${ORAS_BIN}" manifest fetch "${ref}" --format json)"
      manifest_content="$(jq -c '.content // .' <<<"${manifest}")"
      actual_artifact_type="$(jq -r '.artifactType // .config.mediaType // empty' <<<"${manifest_content}")"
      if [[ "${actual_artifact_type}" != "${artifact_type}" ]]; then
        echo "error: ${ref} artifactType mismatch: expected ${artifact_type}, got ${actual_artifact_type}" >&2
        exit 1
      fi

      jq -e --arg media_type "${bundle_media_type}" '
        any(.layers[]?; .mediaType == $media_type)
      ' <<<"${manifest_content}" >/dev/null || {
        echo "error: ${ref} is missing an ${bundle_media_type} layer" >&2
        exit 1
      }

      jq -e --arg media_type "${upload_signature_media_type}" '
        any(.layers[]?; .mediaType == $media_type)
      ' <<<"${manifest_content}" >/dev/null || {
        echo "error: ${ref} is missing an ${upload_signature_media_type} layer" >&2
        exit 1
      }

      bundle_digest="$(jq -r --arg media_type "${bundle_media_type}" '.layers[] | select(.mediaType == $media_type) | .digest' <<<"${manifest_content}" | head -n1)"
      signature_digest="$(jq -r --arg media_type "${upload_signature_media_type}" '.layers[] | select(.mediaType == $media_type) | .digest' <<<"${manifest_content}" | head -n1)"

      bundle_path="${item_dir}/${repository_name}-${tag}.zip"
      signature_path="${item_dir}/${repository_name}-${tag}.upload-signature.json"
      "${ORAS_BIN}" blob fetch --output "${bundle_path}" "${REGISTRY_HOST}/${OCI_PROJECT}/${repository_name}@${bundle_digest}" >/dev/null
      "${ORAS_BIN}" blob fetch --output "${signature_path}" "${REGISTRY_HOST}/${OCI_PROJECT}/${repository_name}@${signature_digest}" >/dev/null
      "${UPLOAD_SIGNATURE_TOOL}" verify --bundle "${bundle_path}" --signature "${signature_path}"

      digest="$("${ORAS_BIN}" manifest fetch --descriptor "${ref}" | jq -r '.digest')"
      cosign_verify_legacy_signature "${REGISTRY_HOST}/${OCI_PROJECT}/${repository_name}@${digest}" wasm-plugin >/dev/null
    ) >"${batch_dir}/${idx}.out" 2>"${batch_dir}/${idx}.err" &
    active_pids+=("$!")
  done

  reap_verify_workers all

  for ((idx = 0; idx < ${#metadata_files[@]}; idx++)); do
    [[ -s "${batch_dir}/${idx}.out" ]] && cat "${batch_dir}/${idx}.out"
    [[ -s "${batch_dir}/${idx}.err" ]] && cat "${batch_dir}/${idx}.err" >&2
  done

  if [[ "${batch_failed}" -ne 0 ]]; then
    exit 1
  fi
done

echo "verified Wasm plugin OCI artifacts and signatures for tags: ${TAGS[*]}"
