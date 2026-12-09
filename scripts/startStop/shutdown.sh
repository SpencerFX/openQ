#!/bin/bash
# scripts/startStop/shutdown.sh
# Stops the openQ/core platform started by scripts/startStop/startup.sh, using the
# PIDs it recorded. Safe to run even if some/all processes already died.
#
# Usage: ./scripts/startStop/shutdown.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LOGS="$ROOT/scripts/logs"
source "$ROOT/scripts/startStop/lib/winproc.sh"
PIDFILE="$LOGS/openq.pids"

if [ ! -f "$PIDFILE" ]; then
  echo "No $PIDFILE found - nothing to stop (openQ not running, or started another way)."
  exit 0
fi

echo "=== stopping openQ platform ==="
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
