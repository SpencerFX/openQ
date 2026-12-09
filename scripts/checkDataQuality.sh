#!/bin/bash
# scripts/checkDataQuality.sh
#
# One command, one table: data quality across every yfinance pipeline -
# feeder process liveness (this script, via the gateway's /api/pidstats -
# an OS-level check scripts/dataQuality.q has no way to do itself) PLUS
# connectivity / active-rdb consistency / duplicate-row detection /
# staleness (scripts/dataQuality.q, direct kdb+ IPC). Every check here
# maps to a real bug this session actually hit: the fx double-feeder
# (duplicate rows), the rateIndices port collision (no active rdb), the
# fxResearch cold-.Q.pn-cache timeout (surfaces here as staleness if a
# feeder's genuinely stuck), and the options Yahoo rate-limit (surfaces
# as staleness too).
#
# Usage: ./scripts/checkDataQuality.sh [gateway-base-url]
#   default gateway base url: http://localhost:8899
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GW="${1:-http://localhost:8899}"
# a plain mktemp path (/tmp/...) doesn't resolve for the native q.exe this
# script hands it to below - q.exe needs a real Windows-visible path, same
# C:/tmp convention used everywhere else this session for cross-tool
# file handoffs between bash and a Windows .exe.
mkdir -p /c/tmp
TMP="/c/tmp/dataQuality_feeders.$$.psv"
trap 'rm -f "$TMP"' EXIT

# module -> the yfinance_feed_<x> sym(s) pidstats should show for it (see
# openDash/gateway/tools/pidstat-feeder.js's classify() for how those
# names are derived - "feed.py --exchange X" gets yfinance_feed_X).
# options_m1_yfinance deliberately has no entry here: as of 2026-12-03 its
# feeder (options_snapshot.py) is a once-a-day Windows Scheduled Task
# (openQ_optionsSnapshot_daily), not a continuous process, so "is a
# feeder process running right now" no longer applies to it - same as
# every other once-daily task (candlePattern, fxResearch, ...), which
# were never in this liveness check either. Check that task's own
# LastTaskResult / scripts/logs/task_optionsSnapshot.log instead.
declare -A MODULE_FEEDERS=(
  [eq_m1_yfinance]="hkex nasdaq nyse nikkei"
  [fx_m1_yfinance]="fx"
  [futures_m1_yfinance]="futures"
  [rateIndices_m1_yfinance]="rateidx"
)

pidstats_json="$(curl -s --max-time 5 "$GW/api/pidstats" || echo '{}')"
running_feeders="$(echo "$pidstats_json" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    d = {}
rows = d.get("rows", [])
syms = {str(r.get("sym")) for r in rows if str(r.get("sym", "")).startswith("yfinance_feed_")}
print("\n".join(sorted(syms)))
' 2>/dev/null || true)"

: > "$TMP"
for module in "${!MODULE_FEEDERS[@]}"; do
  for ex in ${MODULE_FEEDERS[$module]}; do
    sym="yfinance_feed_${ex}"
    if echo "$running_feeders" | grep -qx "$sym"; then
      echo "${module}|feeder:${ex}|OK|feeder process running (pidstats: ${sym})" >> "$TMP"
    else
      echo "${module}|feeder:${ex}|FAIL|feeder process NOT running - check logs/feed/${ex}.log, restart with startupEverything.sh" >> "$TMP"
    fi
  done
done

if [ -z "$running_feeders" ]; then
  echo "(warning: could not reach $GW/api/pidstats - feeder liveness rows above may be wrong; is the gateway up?)" >&2
fi

"${Q_BIN:-C:/q/w64/q.exe}" "$ROOT/scripts/dataQuality.q" -extra "$TMP"
