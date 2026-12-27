#!/usr/bin/env bash

set -euo pipefail

version="${GOLANGCI_LINT_VERSION:-v2.15.0}"
version_no_v="${version#v}"
install_root="${RUNNER_TEMP:-${HOME}/.local}/bin"
tmpdir="$(mktemp -d)"
trap 'rm -rf "${tmpdir}"' EXIT
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/install-download-integrity.sh"

case "$(uname -s)-$(uname -m)" in
  Linux-x86_64|Linux-amd64)
    os_arch="linux-amd64"
    expected_sha256="${GOLANGCI_LINT_SHA256:-9b7fe6a6bf6334b98decf8d86b11415ea7889afdabdd1959fdce23af2a9ebcea}"
    ;;
  Linux-aarch64|Linux-arm64)
    os_arch="linux-arm64"
    expected_sha256="${GOLANGCI_LINT_SHA256:-b4d8f17068b35ee6060cc2f69a16fb48740d706fbba81661c318649c114a6998}"
    ;;
  Darwin-arm64)
    os_arch="darwin-arm64"
    expected_sha256="${GOLANGCI_LINT_SHA256:-d1e409481a8ca846c4bc97e781eb5cb1bd5c23353a0b3977a1cbda1b1b6447d5}"
    ;;
  Darwin-x86_64)
    os_arch="darwin-amd64"
    expected_sha256="${GOLANGCI_LINT_SHA256:-767b899a28285e88ded2823d5dcc4bc5ef681173eb2d80f029a7b17ee4ece3b8}"
    ;;
  *)
    echo "Unsupported platform: $(uname -s)-$(uname -m)" >&2
    exit 1
    ;;
esac

if [[ "$version" != "v2.15.0" && -z "${GOLANGCI_LINT_SHA256:-}" ]]; then
  expected_sha256=""
fi

asset="golangci-lint-${version_no_v}-${os_arch}.tar.gz"
archive_dir="golangci-lint-${version_no_v}-${os_arch}"

sr_download_verified \
  "https://github.com/golangci/golangci-lint/releases/download/${version}/${asset}" \
  "${tmpdir}/golangci-lint.tgz" \
  "$expected_sha256" \
  "golangci-lint ${version} ${asset}"
tar -xzf "${tmpdir}/golangci-lint.tgz" -C "${tmpdir}"

mkdir -p "${install_root}"
install -m 0755 "${tmpdir}/${archive_dir}/golangci-lint" "${install_root}/golangci-lint"

if [[ -n "${GITHUB_PATH:-}" ]]; then
  echo "${install_root}" >> "${GITHUB_PATH}"
else
  export PATH="${install_root}:${PATH}"
fi

"${install_root}/golangci-lint" version
