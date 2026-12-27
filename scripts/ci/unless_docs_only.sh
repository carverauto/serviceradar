#!/usr/bin/env bash
set -euo pipefail

MARKER="${DOCS_ONLY_MARKER:-/tmp/serviceradar-docs-only-marker}"

if [ -e "$MARKER" ]; then
  reason="$(head -n 1 "$MARKER" 2>/dev/null || true)"
  case "$reason" in
    "already merged into "*)
      echo "${reason}: BazelCI step skipped ($*)"
      ;;
    *)
      echo "docs-only change: BazelCI step skipped ($*)"
      ;;
  esac
  exit 0
fi

exec "$@"
