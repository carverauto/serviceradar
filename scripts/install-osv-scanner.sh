#!/usr/bin/env bash

set -euo pipefail

version="${OSV_SCANNER_VERSION:-v2.7.1}"
install_root="${RUNNER_TEMP:-${HOME}/.local}/bin"
tmpdir="$(mktemp -d)"
trap 'rm -rf "${tmpdir}"' EXIT
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/install-download-integrity.sh"

case "$(uname -s)-$(uname -m)" in
  Linux-x86_64|Linux-amd64)
    asset="osv-scanner_linux_amd64"
    expected_sha256="${OSV_SCANNER_SHA256:-fb7dab19a8bd9bbe5c3189f09d4b7ee1820c9553a23bac202648a56efd2f6ee8}"
    ;;
  Linux-aarch64|Linux-arm64)
    asset="osv-scanner_linux_arm64"
    expected_sha256="${OSV_SCANNER_SHA256:-983d22fbad9724514e3fcc6acc83b5fa64c5ffa6b0d9f510028f22c1b223ff81}"
    ;;
  Darwin-arm64)
    asset="osv-scanner_darwin_arm64"
    expected_sha256="${OSV_SCANNER_SHA256:-b22c02877a811c8f78956e8643efa554932b7378f590d13f8e97d4e9448a29f3}"
    ;;
  Darwin-x86_64)
    asset="osv-scanner_darwin_amd64"
    expected_sha256="${OSV_SCANNER_SHA256:-b8420d5485ba792626315f1bf9a5a2046e971d38eea75bf9090c38852dbc3b1b}"
    ;;
  *)
    echo "Unsupported platform: $(uname -s)-$(uname -m)" >&2
    exit 1
    ;;
esac

if [[ "$version" != "v2.7.1" && -z "${OSV_SCANNER_SHA256:-}" ]]; then
  expected_sha256=""
fi

mkdir -p "${install_root}"
sr_download_verified \
  "https://github.com/google/osv-scanner/releases/download/${version}/${asset}" \
  "${tmpdir}/osv-scanner" \
  "$expected_sha256" \
  "osv-scanner ${version} ${asset}"
install -m 0755 "${tmpdir}/osv-scanner" "${install_root}/osv-scanner"

if [[ -n "${GITHUB_PATH:-}" ]]; then
  echo "${install_root}" >> "${GITHUB_PATH}"
else
  export PATH="${install_root}:${PATH}"
fi

"${install_root}/osv-scanner" --version
