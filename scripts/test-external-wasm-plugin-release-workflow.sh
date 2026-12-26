#!/usr/bin/env bash
set -euo pipefail

if [[ -n "${TEST_SRCDIR:-}" && -n "${TEST_WORKSPACE:-}" ]]; then
  repo_root="${TEST_SRCDIR}/${TEST_WORKSPACE}"
else
  repo_root="$(git rev-parse --show-toplevel)"
fi

if ! command -v jq >/dev/null 2>&1 && [[ -n "${TEST_SRCDIR:-}" ]]; then
  case "$(uname -m)" in
    x86_64|amd64) jq_repository="jq_linux_amd64" ;;
    aarch64|arm64) jq_repository="jq_linux_arm64" ;;
    *) jq_repository="" ;;
  esac
  if [[ -n "${jq_repository}" ]]; then
    jq_binary="$(find -L "${TEST_SRCDIR}" -type f -path "*${jq_repository}/*" -perm -111 -print -quit)"
    if [[ -n "${jq_binary}" ]]; then
      mkdir -p "${TEST_TMPDIR}/jq-bin"
      ln -sf "${jq_binary}" "${TEST_TMPDIR}/jq-bin/jq"
      export PATH="${TEST_TMPDIR}/jq-bin:${PATH}"
    fi
  fi
fi

bash -n \
  "${repo_root}/scripts/install-external-wasm-tinygo.sh" \
  "${repo_root}/scripts/publish-external-wasm-plugin-release.sh"
python3 "${repo_root}/scripts/test-publish-external-wasm-plugin-release.py"
python3 "${repo_root}/scripts/test-validate-external-wasm-plugin-bundle.py"

# Under Bazel, PyYAML comes only from the pinned @pyyaml runfiles; elsewhere, from the host.
yaml_path="${PYTHONPATH:-}"
if [[ -n "${TEST_SRCDIR:-}" ]]; then
  yaml_path=""
  for candidate in "${TEST_SRCDIR}"/*pyyaml/lib; do
    if [[ -f "${candidate}/yaml/__init__.py" ]]; then
      yaml_path="${candidate}"
      break
    fi
  done
  if [[ -z "${yaml_path}" ]]; then
    echo "pinned PyYAML (yaml/__init__.py under */pyyaml/lib) is missing from ${TEST_SRCDIR}" >&2
    exit 1
  fi
fi
PYTHONPATH="${yaml_path}" python3 "${repo_root}/scripts/test-external-wasm-plugin-release-workflow.py"

echo "external Wasm plugin protected release contracts verified"
