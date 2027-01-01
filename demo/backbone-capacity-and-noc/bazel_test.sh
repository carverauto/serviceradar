#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ -n "${TEST_SRCDIR:-}" && -n "${TEST_WORKSPACE:-}" && -f "${TEST_SRCDIR}/${TEST_WORKSPACE}/demo/backbone-capacity-and-noc/model.test.mjs" ]]; then
  PKG_DIR="${TEST_SRCDIR}/${TEST_WORKSPACE}/demo/backbone-capacity-and-noc"
else
  PKG_DIR="$SCRIPT_DIR"
fi

for runtime in "$@"; do
  if [[ "$runtime" == */node ]]; then
    export PATH="$PWD/${runtime%/*}:$PATH"
  fi
done

cd "$PKG_DIR"
node --test model.test.mjs
