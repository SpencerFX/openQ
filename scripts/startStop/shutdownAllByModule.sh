#!/bin/bash
# scripts/startStop/shutdownAllByModule.sh
# Stops everything scripts/startStop/startupAllByModule.sh started for one module,
# using the PIDs it recorded in openq-<module>.pids. Safe to run even if
# some/all processes already died.
#
# Usage: ./scripts/startStop/shutdownAllByModule.sh <module-name>
#   e.g. ./scripts/startStop/shutdownAllByModule.sh mon
set -uo pipefail

MODULE="${1:-}"
if [ -z "$MODULE" ]; then
  echo "Usage: $0 <module-name>" >&2
  echo "e.g.:  $0 mon" >&2
  exit 1
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LOGS="$ROOT/scripts/logs"
source "$ROOT/scripts/startStop/lib/winproc.sh"
# see startupAllByModule.sh's own comment on MODID - a nested module name
# (e.g. yfinance/eq_m1_yfinance) still finds the plain eq_m1_yfinance-named
# PID file startup actually wrote.
MODID="$(basename "$MODULE")"
PIDFILE="$LOGS/openq-${MODID}.pids"

if [ ! -f "$PIDFILE" ]; then
  echo "No $PIDFILE found - module '$MODULE' isn't running (or was started another way)."
  exit 0
fi

echo "=== stopping module '$MODULE' ==="
stopped=0
missing=0
while read -r role pid; do
  [ -z "${pid:-}" ] && continue
  if win_q_alive "$pid"; then
    if win_q_stop "$pid"; then
      echo "stopped $role (pid $pid)"
      stopped=$((stopped+1))
    else
      echo "FAILED to stop $role (pid $pid)"
    fi
  else
    echo "$role (pid $pid) already not running (or that pid is no longer a q.exe)"
    missing=$((missing+1))
  fi
done < "$PIDFILE"

rm -f "$PIDFILE"
echo ""
echo "=== done: $stopped stopped, $missing already gone ==="
