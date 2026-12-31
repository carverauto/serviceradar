#!/usr/bin/env bash
set -euo pipefail

if [[ -n "${TEST_SRCDIR:-}" && -n "${TEST_WORKSPACE:-}" ]]; then
  script="${TEST_SRCDIR}/${TEST_WORKSPACE}/build/wasm_plugins/publish_plugin.sh"
else
  script="$(git rev-parse --show-toplevel)/build/wasm_plugins/publish_plugin.sh"
fi

tmp_dir="$(mktemp -d)"
trap 'rm -rf "${tmp_dir}"' EXIT
export HARBOR_LIFECYCLE_DIR="${tmp_dir}/lifecycle"
mkdir -p "${HARBOR_LIFECYCLE_DIR}/tool/k8s/harbor"
printf '# synthetic capacity endpoint\n' >"${HARBOR_LIFECYCLE_DIR}/tool/k8s/harbor/promote-artifacts.py"
bundle="${tmp_dir}/test.zip"
metadata="${tmp_dir}/test.metadata.json"
oras_log="${tmp_dir}/oras.log"

printf 'bundle\n' >"${bundle}"
cat >"${metadata}" <<'JSON'
{
  "plugin_id": "test",
  "repository_name": "wasm-plugin-test",
  "artifact_type": "application/test",
  "bundle_media_type": "application/zip",
  "upload_signature_media_type": "application/test-signature"
}
JSON

cat >"${tmp_dir}/upload_signature_tool" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
out=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) out="$2"; shift 2 ;;
    *) shift ;;
  esac
done
printf '{}\n' >"${out}"
SH
chmod +x "${tmp_dir}/upload_signature_tool"

cat >"${tmp_dir}/oras" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "push" ]]; then
  for arg in "$@"; do
    case "${arg}" in
      *:*)
        path="${arg%%:*}"
        if [[ "${path}" == /* ]]; then
          echo "Error: absolute file path detected: ${path}" >&2
          exit 1
        fi
        if [[ "${arg}" == *:application/zip || "${arg}" == *:application/test-signature ]]; then
          if [[ "${path}" == */* ]]; then
            echo "Error: expected clean basename layer path, got: ${path}" >&2
            exit 1
          fi
          if [[ ! -f "${PWD}/${path}" ]]; then
            echo "Error: staged layer file missing from working directory: ${PWD}/${path}" >&2
            exit 1
          fi
        fi
        ;;
    esac
  done
fi
printf '%s\n' "$*" >>"${ORAS_LOG}"
SH
chmod +x "${tmp_dir}/oras"

(
  cd "${tmp_dir}"
  PATH="${tmp_dir}:${PATH}" \
    ORAS_LOG="${oras_log}" \
    OCI_REGISTRY=registry.test \
    OCI_PROJECT=serviceradar-builds \
    "${script}" \
      --bundle "${bundle}" \
      --metadata "${metadata}" \
      --oras "${tmp_dir}/oras" \
      --upload-signature-tool "${tmp_dir}/upload_signature_tool" \
      --commit-sha aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa \
      --tag v0.1.0
)

grep -F "registry.test/serviceradar-builds/wasm-plugin-test:sha-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa,v0.1.0" "${oras_log}" >/dev/null
grep -F " test.zip:application/zip upload-signature.json:application/test-signature " "${oras_log}" >/dev/null

# Relative --oras path must resolve before changing into the staging directory.
mkdir -p "${tmp_dir}/rel"
cp "${tmp_dir}/oras" "${tmp_dir}/rel/custom-oras"
chmod +x "${tmp_dir}/rel/custom-oras"
: >"${oras_log}"
(
  cd "${tmp_dir}"
  ORAS_LOG="${oras_log}" \
    OCI_REGISTRY=registry.test \
    OCI_PROJECT=serviceradar-builds \
    PATH="/usr/bin:/bin" \
    "${script}" \
      --bundle "${bundle}" \
      --metadata "${metadata}" \
      --oras "./rel/custom-oras" \
      --upload-signature-tool "${tmp_dir}/upload_signature_tool" \
      --commit-sha aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa \
      --tag v0.1.0
)
grep -F " test.zip:application/zip upload-signature.json:application/test-signature " "${oras_log}" >/dev/null

cat >"${tmp_dir}/oras" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${ORAS_LOG}"
if [[ "$1" == "push" ]]; then
  echo "Error response from registry: precondition: configured as immutable." >&2
  exit 1
fi
SH
chmod +x "${tmp_dir}/oras"

if (
  cd "${tmp_dir}"
  PATH="${tmp_dir}:${PATH}" \
    ORAS_LOG="${oras_log}" \
    OCI_REGISTRY=registry.test \
    OCI_PROJECT=serviceradar-builds \
    "${script}" \
      --bundle "${bundle}" \
      --metadata "${metadata}" \
      --oras "${tmp_dir}/oras" \
      --upload-signature-tool "${tmp_dir}/upload_signature_tool" \
      --commit-sha aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa \
      --tag v0.1.0
) >/dev/null 2>&1; then
  echo "publisher succeeded although the registry refused the push" >&2
  exit 1
fi

cat >"${tmp_dir}/oras" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${ORAS_LOG}"
SH
chmod +x "${tmp_dir}/oras"

if (
  cd "${tmp_dir}"
  PATH="${tmp_dir}:${PATH}" \
    ORAS_LOG="${oras_log}" \
    "${script}" \
      --bundle "${bundle}" \
      --metadata "${metadata}" \
      --oras "${tmp_dir}/oras" \
      --upload-signature-tool "${tmp_dir}/upload_signature_tool" \
      --commit-sha not-a-commit
) >/dev/null 2>&1; then
  echo "publisher accepted an invalid external commit" >&2
  exit 1
fi

echo "external commit publication contract verified"
