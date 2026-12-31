#!/usr/bin/env bash
# Verify-before-release for native add-on OCI artifacts (issue 3425,
# add-native-addon-build-signing §2.4). Adapted from verify-wasm-plugin-publish.sh:
# checks artifactType, the bundle layer, and the Cosign signature, and verifies
# every per-arch pushed-artifact tarball against its agent-release ed25519
# signature (the signature the agent itself checks on fetch).
set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/cosign_common.sh"
trap cosign_cleanup_temp_files EXIT

ORAS_BIN="$(cosign_resolve_executable oras || true)"
if [[ -z "${ORAS_BIN}" ]]; then
  echo "error: oras is required" >&2
  exit 1
fi
for tool in jq cosign; do
  command -v "${tool}" >/dev/null 2>&1 || { echo "error: ${tool} is required" >&2; exit 1; }
done

_ARTIFACT_MEDIA_TYPE="application/vnd.serviceradar.native-addon.artifact.v1+gzip"
_ARTIFACT_SIGNATURE_MEDIA_TYPE="application/vnd.serviceradar.native-addon.artifact-signature.v1+hex"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BAZEL_BIN="${BAZEL_BIN:-bazel}"
read -r -a BAZEL_BUILD_FLAGS <<<"${BAZEL_BUILD_FLAGS:--c opt}"
BAZEL_BIN_DIR="${BAZEL_BIN_DIR:-$("${BAZEL_BIN}" info "${BAZEL_BUILD_FLAGS[@]}" bazel-bin 2>/dev/null)}"
METADATA_DIR="${METADATA_DIR:-${BAZEL_BIN_DIR}/build/native_addons}"
REGISTRY_HOST="${OCI_REGISTRY:-registry.carverauto.dev}"
OCI_PROJECT="${OCI_PROJECT:-serviceradar}"
TMP_DIR="$(mktemp -d)"
cleanup_verify_native() {
  rm -rf "${TMP_DIR}"
  cosign_cleanup_temp_files
}
trap cleanup_verify_native EXIT

if [[ "$#" -eq 0 ]]; then
  TAGS=("sha-$(git -C "${REPO_ROOT}" rev-parse HEAD)")
else
  TAGS=("$@")
fi

"${BAZEL_BIN}" build "${BAZEL_BUILD_FLAGS[@]}" \
  //build/native_addons:all_metadata \
  //build/native_addons:addon_artifact_signature_tool >/dev/null

resolve_tool() {
  local label="$1" name="$2" resolved
  resolved="$("${BAZEL_BIN}" cquery --output=files "${label}" 2>/dev/null | head -n1)"
  if [[ -n "${resolved}" && ! -x "${resolved}" && -x "${BAZEL_BIN_DIR}/${resolved}" ]]; then
    resolved="${BAZEL_BIN_DIR}/${resolved}"
  fi
  if [[ -z "${resolved}" || ! -x "${resolved}" ]]; then
    resolved="$(find "${BAZEL_BIN_DIR}" -type f -name "${name}" -perm -111 2>/dev/null | head -n1)"
  fi
  [[ -n "${resolved}" && -x "${resolved}" ]] || { echo "error: unable to resolve ${name}" >&2; exit 1; }
  printf '%s\n' "${resolved}"
}

ARTIFACT_SIGNATURE_TOOL="$(resolve_tool //build/native_addons:addon_artifact_signature_tool addon_artifact_signature_tool)"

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
for artifact in data.get("artifacts", []):
    title = artifact.get("tarball_file")
    if title:
        print(f"ARTIFACT\t{title}")
PY
)
      repository_name="${meta[0]}"
      artifact_type="${meta[1]}"
      bundle_media_type="${meta[2]}"
      expected_artifact_titles=()
      for line in "${meta[@]:3}"; do
        [[ "${line}" == ARTIFACT$'\t'* ]] || continue
        expected_artifact_titles+=("${line#*$'\t'}")
      done
      repo="${REGISTRY_HOST}/${OCI_PROJECT}/${repository_name}"
      ref="${repo}:${tag}"

      echo "checking ${ref}"
      manifest="$("${ORAS_BIN}" manifest fetch "${ref}" --format json)"
      content="$(jq -c '.content // .' <<<"${manifest}")"

      actual_artifact_type="$(jq -r '.artifactType // .config.mediaType // empty' <<<"${content}")"
      if [[ "${actual_artifact_type}" != "${artifact_type}" ]]; then
        echo "error: ${ref} artifactType mismatch: expected ${artifact_type}, got ${actual_artifact_type}" >&2
        exit 1
      fi

      jq -e --arg m "${bundle_media_type}" 'any(.layers[]?; .mediaType == $m)' <<<"${content}" >/dev/null || {
        echo "error: ${ref} is missing a ${bundle_media_type} bundle layer" >&2
        exit 1
      }

      # Per-arch pushed-artifact tarballs: verify each tarball against its agent-release
      # ed25519 signature, pairing layers by title (<tarball> and <tarball>.sig).
      artifact_count=0
      seen_artifact_titles=()
      artifact_digests=()
      artifact_signature_digests=()
      while IFS=$'\t' read -r title digest; do
        [[ -n "${title}" ]] || continue
        if [[ ! "${title}" =~ ^[A-Za-z0-9._-]+\.tar\.gz$ ]]; then
          echo "error: ${ref} has unsafe native add-on artifact title: ${title}" >&2
          exit 1
        fi
        expected=false
        for expected_title in "${expected_artifact_titles[@]}"; do
          if [[ "${title}" == "${expected_title}" ]]; then
            expected=true
            break
          fi
        done
        if [[ "${expected}" != true ]]; then
          echo "error: ${ref} has unexpected native add-on artifact title: ${title}" >&2
          exit 1
        fi
        for seen_title in "${seen_artifact_titles[@]}"; do
          if [[ "${title}" == "${seen_title}" ]]; then
            echo "error: ${ref} has duplicate native add-on artifact title: ${title}" >&2
            exit 1
          fi
        done
        seen_artifact_titles+=("${title}")
        sig_digest="$(jq -r --arg t "${title}.sig" --arg m "${_ARTIFACT_SIGNATURE_MEDIA_TYPE}" \
          '.layers[] | select(.mediaType == $m and (.annotations["org.opencontainers.image.title"] == $t)) | .digest' <<<"${content}" | head -n1)"
        if [[ -z "${sig_digest}" || "${sig_digest}" == "null" ]]; then
          echo "error: ${ref} artifact ${title} is missing its signature layer" >&2
          exit 1
        fi
        artifact_digests+=("${digest}")
        artifact_signature_digests+=("${sig_digest}")
        artifact_count=$((artifact_count + 1))
      done < <(jq -r --arg m "${_ARTIFACT_MEDIA_TYPE}" \
        '.layers[] | select(.mediaType == $m) | [.annotations["org.opencontainers.image.title"], .digest] | @tsv' <<<"${content}")
      if ((artifact_count == 0)); then
        echo "error: ${ref} has no per-arch native add-on artifact layers" >&2
        exit 1
      fi
      if ((artifact_count != ${#expected_artifact_titles[@]})); then
        echo "error: ${ref} native add-on artifact count mismatch: expected ${#expected_artifact_titles[@]}, got ${artifact_count}" >&2
        exit 1
      fi

      for ((artifact_index = 0; artifact_index < artifact_count; artifact_index++)); do
        tarball_path="${item_dir}/artifact-${artifact_index}.tar.gz"
        sig_path="${item_dir}/artifact-${artifact_index}.tar.gz.sig"
        "${ORAS_BIN}" blob fetch --output "${tarball_path}" "${repo}@${artifact_digests[artifact_index]}" >/dev/null
        "${ORAS_BIN}" blob fetch --output "${sig_path}" "${repo}@${artifact_signature_digests[artifact_index]}" >/dev/null
        "${ARTIFACT_SIGNATURE_TOOL}" verify --artifact "${tarball_path}" --signature "@${sig_path}"
      done
      echo "  verified ${artifact_count} per-arch artifact signature(s)"

      digest="$("${ORAS_BIN}" manifest fetch --descriptor "${ref}" | jq -r '.digest')"
      cosign_verify_legacy_signature "${repo}@${digest}" native-addon >/dev/null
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

echo "verified native add-on OCI artifacts and signatures for tags: ${TAGS[*]}"
