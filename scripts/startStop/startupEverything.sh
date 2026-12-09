#!/bin/bash
# scripts/startStop/startupEverything.sh
#
# One script, cold machine -> fully up: every openQ pipeline/module process,
# all 7 yfinance Python ingest feeders (feed.py, one per exchange), the
# pidstats poller, the openDash gateway, and both frontend dev servers
# (openDash + openDashRetail). The yfinance options module is offboarded
# (2026-12-09): only its HDB (:5164, history to 25 Nov) is started, in step 2;
# no options tp/rdb/idb/housekeeping, no options_snapshot.py, and the
# openQ_optionsSnapshot_daily task is disabled. A new options data provider
# is still to be chosen.
# Written after a 2026-11-15 full-machine-restart session where bringing
# everything back up by hand took many manual round trips - this is that
# whole checklist, made re-runnable.
#
# IDEMPOTENT: every step checks its own port (or, for the Python feeders and
# pidstat-feeder, its own command line via Get-CimInstance) before starting
# anything, so re-running this against an already-up - or partially-up -
# stack only starts what's actually missing. Safe to run any time you're
# asked to "bring the processes up".
#
# Usage: ./scripts/startStop/startupEverything.sh
# Assumes the sibling-repo layout this machine actually has:
#   <Work/Git>/openQ            (this repo)
#   <Work/Git>/openDash          (gateway + broker-facing dashboard)
#   <Work/Git>/openDashRetail    (retail-facing dashboard)
# Override with OPENDASH_ROOT / OPENDASHRETAIL_ROOT env vars if that's wrong.
#
# KNOWN GAP (inherited from startupAllByModule.sh / startupAll.sh, not
# something this script works around): their "already running?" check only
# looks at the FIRST pid in a module's pidfile. If a module is PARTIALLY
# down (e.g. one process in it died but the rest are up), re-running this
# script will see that first pid alive and skip the whole module, so the
# dead straggler won't be restarted. The final procmon report below exists
# specifically to surface that - check it, and start any straggler by hand
# the way the rest of this session did (one initFromCfg.q call, or
# shutdownAllByModule.sh <module> first if you want a clean full restart of
# just that module).
#
# THINGS THIS SCRIPT DELIBERATELY DOES NOT DO:
#   - Delete tplogs/ before starting a tp/cep pair. Once (this session,
#     markout), a tp's tplogs/ directory had 4590 stale empty rotation
#     stubs piled up (no feeder had been attached in a long time), and the
#     cep's replay-on-first-connect took hours grinding through them. That
#     was diagnosed and cleaned up as a deliberate one-off - this script
#     does NOT auto-delete tplogs on every cold start, since that could
#     discard real unflushed data on a module that actually had a feeder
#     running. If a cep's first connect is grinding for a long time, check
#     its bymod_<module>_cep.log for "Replaying N log segment(s)" - if N is
#     in the thousands and you've confirmed nothing real is in those
#     segments, see this session's own cleanup for how to clear them.
#   - Force-restart anything that's already up. This is additive-only.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DASH_ROOT="${OPENDASH_ROOT:-$ROOT/../openDash}"
RETAIL_ROOT="${OPENDASHRETAIL_ROOT:-$ROOT/../openDashRetail}"
YF_PY_ROOT="$ROOT/modules/ingest/yfinance"
source "$ROOT/scripts/startStop/lib/hiddenSpawn.sh"

port_up() {
  # true (0) if anything is LISTENING on port $1, on ANY address. Asks
  # Windows (netstat) instead of connecting to 127.0.0.1: the vite dev
  # servers (openDash :5173, openDashRetail :5180) listen on IPv6 ::1 only,
  # so the old /dev/tcp/127.0.0.1 probe always said "down" and step 8
  # launched duplicate frontends (port_up false negative, 2026-11-19;
  # cause found 2026-12-01).
  netstat -ano -p TCP 2>/dev/null | tr -d '' | grep -Eq "^[[:space:]]*TCP[[:space:]]+[^[:space:]]*:$1[[:space:]].*LISTENING" && return 0
  netstat -ano -p TCPv6 2>/dev/null | tr -d '' | grep -Eq "^[[:space:]]*TCP[[:space:]]+[^[:space:]]*:$1[[:space:]].*LISTENING"
}

wait_for_port() {
  # polls up to ~$2 seconds (default 20) for $1 to start listening
  local p="$1" maxWait="${2:-20}" waited=0
  while ! port_up "$p"; do
    waited=$((waited + 2))
    if [ "$waited" -ge "$maxWait" ]; then return 1; fi
    sleep 2
  done
  return 0
}

ps_running() {
  # true (0) if any python.exe/node.exe command line contains $1 (substring).
  # Quote characters are stripped before matching: hidden_spawn quotes each
  # argument separately ("py/feed.py" "--exchange" "hkex"), so an unstripped
  # match on "feed.py --exchange hkex " never succeeded and step 7 relaunched
  # every exchange feeder on every run (fixed 2026-11-30).
  powershell -NoProfile -NonInteractive -Command \
    "if (Get-CimInstance Win32_Process -Filter \"name='python.exe' or name='node.exe'\" | Where-Object { \$_.CommandLine -and \$_.CommandLine.Replace([string][char]34,'') -like '*$1*' }) { exit 0 } else { exit 1 }" \
    > /dev/null 2>&1
}

echo "########## 1. openQ core bundle (default + mon/markout/massive/spread) ##########"
"$ROOT/scripts/startStop/startupAll.sh" || echo "  (startupAll.sh reported already running or a non-fatal issue - continuing)"

echo ""
echo "########## 2. openQ standalone + nested modules ##########"
# markout/massive/mon/spread are already in startupAll.sh's bundle above -
# everything else under cfg_proc/modules/ gets its own call here.
MODULES="calendar candlePattern eq fx fxResearch macroStats primefinance retail weather weatherDWD \
  yfinance/eq_m1_yfinance yfinance/fx_m1_yfinance yfinance/futures_m1_yfinance yfinance/rateIndices_m1_yfinance \
  yfinance/fx_d1_yfinance yfinance/futures_d1_yfinance yfinance/rateIndices_d1_yfinance"
for m in $MODULES; do
  "$ROOT/scripts/startStop/startupAllByModule.sh" "$m" || echo "  ($m already running or a non-fatal issue - continuing)"
done
# options_m1_yfinance: offboarded 2026-12-09 (Yahoo kept refusing the options
# chain) - only its HDB is kept up, so the history stays queryable.
if port_up 5164; then
  echo "  options_m1_yfinance_hdb (:5164) already up"
else
  hidden_spawn "$ROOT/core" "$ROOT/scripts/logs/bymod_options_m1_yfinance_hdb.log" append "${Q_BIN:-q}" \
    initFromCfg.q -config "$ROOT/cfg_proc/modules/yfinance/options_m1_yfinance/hdb.json" > /dev/null
  sleep 1
  echo "  started options_m1_yfinance_hdb"
fi

echo ""
echo "########## 3. mon_gw + markout_housekeeping + spread_housekeeping (startupAll.sh's core bundle omits these) ##########"
if port_up 5025; then
  echo "  mon_gw (:5025) already up"
else
  hidden_spawn "$ROOT/core" "$ROOT/scripts/logs/bymod_mon_gw.log" truncate "${Q_BIN:-q}" \
    initFromCfg.q -config "$ROOT/cfg_proc/modules/mon/gw.json" > /dev/null
  sleep 1
  echo "  started mon_gw"
fi
if port_up 5107; then
  echo "  markout_housekeeping (:5107) already up"
else
  hidden_spawn "$ROOT/core" "$ROOT/scripts/logs/bymod_markout_housekeeping.log" truncate "${Q_BIN:-q}" \
    initFromCfg.q -config "$ROOT/cfg_proc/modules/markout/housekeeping.json" > /dev/null
  sleep 1
  echo "  started markout_housekeeping"
fi
# spread's daily EOD promote (same 00:00 UTC trigger as the fx EOD) - see
# modules/analytics/spread/eod_housekeeping.q
if port_up 5053; then
  echo "  spread_housekeeping (:5053) already up"
else
  hidden_spawn "$ROOT/core" "$ROOT/scripts/logs/bymod_spread_housekeeping.log" truncate "${Q_BIN:-q}" \
    initFromCfg.q -config "$ROOT/cfg_proc/modules/spread/housekeeping.json" > /dev/null
  sleep 1
  echo "  started spread_housekeeping"
fi

echo ""
echo "########## 4. priming cold-cache HDBs (.Q.pn gotcha - see core/hdb.q) ##########"
# A freshly \l-loaded HDB's per-table partition-presence cache is unbuilt;
# the first query on it must be a direct (non-gateway) call, or a
# gateway-routed query fails with "noupdate: `.Q `pn". For a many-partition
# table (fxResearch had 2052) that first cold-disk-cache scan can take over
# a minute - priming it here means nobody hits that cost through the UI.
prime_hdb() {
  local port="$1" table="$2" label="$3"
  if ! wait_for_port "$port" 30; then
    echo "  $label (:$port) never came up - skipping prime"
    return
  fi
  "${Q_BIN:-q}" -q <<EOF 2>&1 | sed "s/^/  [$label] /"
h:hopen \`\$":127.0.0.1:$port";
st:.z.p;
n:count h "select from $table where date=(exec max date from select date from $table)";
-1 "primed, ",string[n]," row(s) on the latest date (",string[\`long\$(.z.p-st)%1000000000],"s)";
hclose h;
exit 0
EOF
}
prime_hdb 5151 centralBanks   fxResearch_hdb
prime_hdb 5093 fx_m1_yfinance fx_hdb
prime_hdb 5143 fx_m1_yfinance fx_m1_yfinance_hdb
prime_hdb 5078 econCal        calendar_hdb

echo ""
echo "########## 5. pidstats poller (feeds CPU/RSS/PID into Process Mon) ##########"
if ps_running "pidstat-feeder.js"; then
  echo "  pidstat-feeder.js already running"
else
  mkdir -p "$DASH_ROOT/gateway/logs"
  hidden_spawn "$DASH_ROOT/gateway" "$DASH_ROOT/gateway/logs/pidstat-feeder.log" append node tools/pidstat-feeder.js > /dev/null
  echo "  started pidstat-feeder.js"
fi

echo ""
echo "########## 6. openDash gateway (:8899) ##########"
if port_up 8899; then
  echo "  gateway already up"
else
  mkdir -p "$DASH_ROOT/gateway/logs"
  hidden_spawn "$DASH_ROOT/gateway" "$DASH_ROOT/gateway/logs/gateway.log" append node index.js > /dev/null
  sleep 2
  echo "  started gateway"
fi

echo ""
echo "########## 7. yfinance Python ingest feeders (one per exchange, into their tp) ##########"
# Each needs its table's tp already listening (step 2, above) - feed.py
# just retries the connect if it isn't, but give it a moment regardless.
declare -A FEED_PORT=( [hkex]=5060 [nasdaq]=5060 [nyse]=5060 [nikkei]=5060 [futures]=5084 [fx]=5140 [rateidx]=5079 )
# futures and fx are both ~24h/weekday markets (CME Globex, FX spot) that
# reopen Sunday evening ET - but feed.py's in_session() has a hard
# `weekday() >= 5` gate ahead of the per-exchange poll window, so it always
# treats the whole of Saturday AND Sunday as closed, missing that Sunday
# reopen. Documented in exchanges.py's own comments on both specs as
# "use --no-session for that" - without it, this script would silently
# start a feeder that then idles all Sunday evening instead of ingesting.
declare -A FEED_EXTRA=( [futures]="--no-session" [fx]="--no-session" )
cd "$YF_PY_ROOT"
mkdir -p logs/feed
for ex in hkex nasdaq nyse nikkei futures fx rateidx; do
  if ps_running "feed.py --exchange $ex "; then
    echo "  $ex feeder already running"
    continue
  fi
  wait_for_port "${FEED_PORT[$ex]}" 20 || echo "  ($ex's tp :${FEED_PORT[$ex]} not up yet - feed.py will retry its own connect)"
  hidden_spawn "$YF_PY_ROOT" "$YF_PY_ROOT/logs/feed/$ex.log" append ".venv/Scripts/python.exe" \
    py/feed.py --exchange "$ex" --sink tp --host localhost --port "${FEED_PORT[$ex]}" ${FEED_EXTRA[$ex]:-} > /dev/null
  echo "  started $ex feeder"
done
# options_snapshot.py is not started: the options module was offboarded on
# 2026-12-09 (see the header).
cd "$ROOT"

echo ""
echo "########## 8. frontends ##########"
if port_up 5173; then
  echo "  openDash dashboard (:5173) already up"
else
  mkdir -p "$DASH_ROOT/openq-dashboard/logs"
  hidden_spawn "$DASH_ROOT/openq-dashboard" "$DASH_ROOT/openq-dashboard/logs/vite.log" append npm run dev > /dev/null
  echo "  started openDash dashboard"
fi
if port_up 5180; then
  echo "  openDashRetail dashboard (:5180) already up"
else
  mkdir -p "$RETAIL_ROOT/logs"
  hidden_spawn "$RETAIL_ROOT" "$RETAIL_ROOT/logs/vite.log" append npm run dev > /dev/null
  echo "  started openDashRetail dashboard"
fi

echo ""
echo "########## 8b. feeders still alive? ##########"
# A feeder can start and die within a second (2026-11-30: all 8 failed on a
# bad interpreter path, and this script still reported them started). Give
# them a moment, then check each one's process is still there.
sleep 15
feeders_down=0
for f in "feed.py --exchange hkex " "feed.py --exchange nasdaq " "feed.py --exchange nyse " "feed.py --exchange nikkei "          "feed.py --exchange futures " "feed.py --exchange fx " "feed.py --exchange rateidx " "pidstat-feeder"; do
  if ps_running "$f"; then
    echo "  ok    ${f% }"
  else
    echo "  DOWN  ${f% }  - check its log (modules/ingest/yfinance/logs/feed/, or openDash for pidstat-feeder)"
    feeders_down=$((feeders_down + 1))
  fi
done
[ "$feeders_down" -eq 0 ] && echo "  all feeders running" || echo "  WARNING: $feeders_down feeder(s) not running"

echo ""
echo "########## 9. final status (via the gateway's own Process Mon data) ##########"
if wait_for_port 8899 15; then
  sleep 2
  curl -s --max-time 15 http://localhost:8899/api/procmon | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception as e:
    print("  could not parse /api/procmon:", e); sys.exit(0)
t = d.get("totals", {})
up, total = t.get("up", 0), t.get("processes", 0)
fullyUp, modules = t.get("modulesFullyUp", 0), t.get("modules", 0)
print("  processes: " + str(up) + "/" + str(total) + " up, pipelines: " + str(fullyUp) + "/" + str(modules) + " fully healthy")
for m in d.get("modules", []):
    down = [p["name"] for p in m["procs"] if not p["up"] and not p["batch"]]
    if down:
        print("  " + m["name"] + " -> still down: " + str(down))
'
else
  echo "  gateway never came up on :8899 - check openDash/gateway/logs/gateway.log"
fi
echo ""
echo "Done. A process shown as \"still down\" above may just be slow to come up (e.g. report_cep's"
echo "idb_staging scan, or a cep mid tplog-replay) - re-check with a fresh curl to /api/procmon in a"
echo "minute or two before treating it as actually broken."
