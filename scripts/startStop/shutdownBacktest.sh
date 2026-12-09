#!/bin/bash
# scripts/startStop/shutdownBacktest.sh
# Stops the backtest service started by scripts/startStop/startupBacktest.sh,
# using the PID it recorded. Safe to run even if it already died.
#
# Usage: ./scripts/startStop/shutdownBacktest.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LOGS="$ROOT/scripts/logs"
source "$ROOT/scripts/startStop/lib/winproc.sh"
PIDFILE="$LOGS/openq-backtest.pids"

if [ ! -f "$PIDFILE" ]; then
  echo "No $PIDFILE found - backtest service isn't running (or was started another way)."
  exit 0
fi

echo "=== stopping backtest service ==="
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
