#!/bin/bash
# tests/sh/run_pkg_test.sh
# Runs tests/q/pkg_test.q (core/utils/pkg.q, the package manager) with a
# throwaway bare q process on PKG_PUSH_PORT as the .util.pkg.push target.
# Only that one process is stopped afterwards (by PID) - a running openQ
# platform is left alone.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
Q=/c/q/w64/q.exe
PORT="${PKG_PUSH_PORT:-5998}"

mkdir -p "$ROOT/tests/logs"
rm -rf "$ROOT/tests/logs/pkgfix"

"$Q" -p "$PORT" -q < /dev/null > "$ROOT/tests/logs/pkg_push_target.log" 2>&1 &
SRV=$!
trap 'kill $SRV 2>/dev/null' EXIT
sleep 1

cd "$ROOT"
"$Q" tests/q/pkg_test.q -pushPort "$PORT" -q < /dev/null
code=$?
echo "exit $code"
exit $code
