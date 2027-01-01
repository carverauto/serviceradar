#!/usr/bin/env bash
# Runs the Backbone NetMap node --test contract and view-model suite.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ -n "${BUILD_WORKSPACE_DIRECTORY:-}" && -f "${BUILD_WORKSPACE_DIRECTORY}/demo/backbone-netmap/package.json" ]]; then
  PKG_DIR="${BUILD_WORKSPACE_DIRECTORY}/demo/backbone-netmap"
elif [[ -n "${TEST_SRCDIR:-}" && -n "${TEST_WORKSPACE:-}" ]]; then
  RUNFILES_PKG="${TEST_SRCDIR}/${TEST_WORKSPACE}/demo/backbone-netmap/package.json"
  if [[ -e "$RUNFILES_PKG" ]]; then
    PKG_DIR="$(cd "$(dirname "$RUNFILES_PKG")" && pwd -P)"
  fi
fi

if [[ -z "${PKG_DIR:-}" ]]; then
  PKG_DIR="$SCRIPT_DIR"
fi

cd "$PKG_DIR"

if ! command -v node >/dev/null 2>&1; then
  for dir in "$HOME"/.nvm/versions/node/*/bin /usr/local/bin /opt/homebrew/bin; do
    if [[ -x "$dir/node" ]]; then
      export PATH="$dir:$PATH"
      break
    fi
  done
fi

if ! command -v node >/dev/null 2>&1; then
  echo "bazel_test.sh: node not found on PATH; install Node.js >= 20 to run this target." >&2
  exit 1
fi

node --test netmap.test.mjs
