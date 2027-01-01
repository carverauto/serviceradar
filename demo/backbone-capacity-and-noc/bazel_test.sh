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

if ! command -v node >/dev/null 2>&1; then
  for dir in "$HOME"/.nvm/versions/node/*/bin /usr/local/bin /opt/homebrew/bin; do
    if [[ -x "$dir/node" ]]; then
      export PATH="$dir:$PATH"
      break
    fi
  done
fi

cd "$PKG_DIR"
node --test model.test.mjs
