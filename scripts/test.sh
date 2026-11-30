#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

if [[ "${1:-}" != "" ]]; then
  export NUXIFIER_TEST_FILTER="$1"
fi

exec nvim --headless -u NONE -n -c "luafile tests/runner.lua"
