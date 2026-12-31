#!/usr/bin/env bash
set -euo pipefail

bundle=""
metadata=""
oras_bin=""
upload_signature_tool=""
extra_tag=""
commit_sha=""

usage() {
  cat <<'EOF'
Usage: publish_plugin.sh --bundle <bundle.zip> --metadata <bundle.metadata.json> --oras <oras-bin> --upload-signature-tool <tool> [--tag <tag>] [--commit-sha <sha>]
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bundle)
      bundle="$2"
      shift 2
      ;;
    --metadata)
      metadata="$2"
      shift 2
      ;;
    --oras)
      oras_bin="$2"
      shift 2
      ;;
    --upload-signature-tool)
      upload_signature_tool="$2"
      shift 2
      ;;
    --tag)
      extra_tag="$2"
      shift 2
      ;;
    --commit-sha)
      commit_sha="$2"
      shift 2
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

[[ -n "${bundle}" ]] || { echo "error: --bundle is required" >&2; exit 1; }
[[ -n "${metadata}" ]] || { echo "error: --metadata is required" >&2; exit 1; }
[[ -n "${oras_bin}" ]] || { echo "error: --oras is required" >&2; exit 1; }
[[ -n "${upload_signature_tool}" ]] || { echo "error: --upload-signature-tool is required" >&2; exit 1; }

resolve_from_host() {
  command -v "$1" 2>/dev/null || true
}

export PATH="/opt/homebrew/bin:/usr/local/bin:${HOME:-}/.local/bin:${HOME:-}/bin:/usr/bin:/bin:${PATH:-}"

resolve_executable() {
  local candidate="$1"

  if [[ -z "${candidate}" ]]; then
    return 1
  fi

  if [[ "${candidate}" = */* ]]; then
    if [[ -x "${candidate}" ]]; then
      printf '%s\n' "${candidate}"
      return 0
    fi
    return 1
  fi

  local resolved
  resolved="$(resolve_from_host "${candidate}")"
  if [[ -n "${resolved}" && -x "${resolved}" ]]; then
    printf '%s\n' "${resolved}"
    return 0
  fi

  for path_candidate in \
    "${PWD}/${candidate}" \
    "/opt/homebrew/bin/${candidate}" \
    "/usr/local/bin/${candidate}" \
    "${HOME:-}/.local/bin/${candidate}" \
    "${HOME:-}/bin/${candidate}" \
    "/usr/bin/${candidate}" \
    "/bin/${candidate}"; do
    if [[ -x "${path_candidate}" ]]; then
      printf '%s\n' "${path_candidate}"
      return 0
    fi
  done

  return 1
}

# An explicit executable --oras path wins so hermetic tests can inject a
# fixture. Otherwise prefer a host oras over the Bazel runfiles copy.
if [[ "${oras_bin}" != /* || ! -x "${oras_bin}" ]]; then
  local_oras="$(resolve_executable oras || true)"
  if [[ -n "${local_oras}" ]]; then
    oras_bin="${local_oras}"
  else
    oras_bin="$(resolve_executable "${oras_bin}" || true)"
  fi
fi

if [[ -z "${oras_bin}" || ! -x "${oras_bin}" ]]; then
  echo "error: unable to resolve a runnable oras binary" >&2
  exit 1
fi

if [[ "${oras_bin}" != /* ]]; then
  oras_bin="$(cd "$(dirname "${oras_bin}")" && pwd)/$(basename "${oras_bin}")"
fi

if [[ ! -x "${upload_signature_tool}" ]]; then
  echo "error: upload signature tool is not executable: ${upload_signature_tool}" >&2
  exit 1
fi

read_metadata() {
  python3 - "$1" <<'PY'
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    data = json.load(fh)
print(data["plugin_id"])
print(data["repository_name"])
print(data["artifact_type"])
print(data["bundle_media_type"])
print(data["upload_signature_media_type"])
PY
}

meta=()
while IFS= read -r line; do
  meta+=("${line}")
done < <(read_metadata "${metadata}")
plugin_id="${meta[0]}"
repository_name="${meta[1]}"
artifact_type="${meta[2]}"
bundle_media_type="${meta[3]}"
upload_signature_media_type="${meta[4]}"

registry="${OCI_REGISTRY:-registry.carverauto.dev}"
project="${OCI_PROJECT:-serviceradar-builds}"
repo="${registry}/${project}/${repository_name}"
if [[ -z "${commit_sha}" ]]; then
  commit_sha="$(git -C "${BUILD_WORKSPACE_DIRECTORY:-$(pwd)}" rev-parse HEAD)"
fi
if [[ ! "${commit_sha}" =~ ^[0-9a-f]{40}$ ]]; then
  echo "error: commit SHA must be a lowercase 40-character Git commit" >&2
  exit 1
fi
tags=("sha-${commit_sha}")
staging="$(mktemp -d "${TMPDIR:-/tmp}/wasm-plugin-publish.XXXXXX")"
trap 'rm -rf "${staging}"' EXIT

bundle_name="$(basename "${bundle}")"
cp "${bundle}" "${staging}/${bundle_name}"
upload_signature_name="upload-signature.json"

"${upload_signature_tool}" sign --bundle "${staging}/${bundle_name}" --metadata "${metadata}" --out "${staging}/${upload_signature_name}"

if [[ -n "${extra_tag}" ]]; then
  tags+=("${extra_tag}")
fi

# One push names one manifest with every tag. oras stamps each push with an
# org.opencontainers.image.created timestamp, so a push per tag would give the
# commit and release tags different digests whenever the pushes straddle a
# second, and promotion (harbor-publish.py) refuses tags that disagree.
#
# Stage every layer in one directory and push by basename: oras push rejects
# absolute file paths without --disable-path-validation, and sets each layer's
# org.opencontainers.image.title to the path as given.
reference="${repo}:$(IFS=,; echo "${tags[*]}")"
echo "publishing ${reference}"
(
  cd "${staging}" && "${oras_bin}" push \
    --artifact-type "${artifact_type}" \
    "${reference}" \
    "${bundle_name}:${bundle_media_type}" \
    "${upload_signature_name}:${upload_signature_media_type}" \
    --annotation "org.opencontainers.image.title=${bundle_name}" \
    --annotation "io.serviceradar.plugin.id=${plugin_id}"
)
