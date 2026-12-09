# scripts/other/runOptionsSnapshotDaily.ps1
# Windows Task Scheduler's entry point for a single once-a-day NYSE
# options-chain snapshot (modules/ingest/yfinance/py/options_snapshot.py
# --once), replacing the previous continuous 5-min-interval intraday feed.
#
# That polling cadence (~78 polls/day x ~56 Yahoo calls/poll for the
# 28-ticker basket) is what tripped Yahoo's options-chain rate limit on
# 17-18 Nov (cleared on its own) and again from 30 Nov onward -
# options_m1_yfinance HDB rows: 25 Nov 5,347; 30 Nov/1 Dec/2 Dec 0. Every
# poll in the 2 Dec session got rate-limited on the very first ticker
# (JPM), backing off to 2,400s after 3 failures in a row, with no
# successful poll since the 30 Nov restart. One poll/day is ~2 orders of
# magnitude fewer Yahoo calls and gives any existing block a full day to
# clear on its own, same as the 17-18 Nov block did.
#
# Registered by scripts/other/scheduleOptionsSnapshotDaily.ps1 for 10:00
# PST (~13:00 ET) - comfortably mid-NYSE-session (options trade 9:25-16:05
# ET per exchanges.py's `nyse` spec), away from open/close volatility.
# options_snapshot.py's own session gating (weekday + 9:25-16:05 ET
# window) still applies even with --once, so a late/early fire or a
# market holiday just no-ops rather than polling a closed/stale market.
#
# The underlying options_m1_yfinance tp/rdb/idb/hdb pipeline is untouched
# - still started continuously by startupEverything.sh/startupAllByModule.sh
# like every other module. Only the snapshot FEEDER moved from a
# continuous loop to this once-daily call.
#
# Run this file directly to test the exact command Task Scheduler will run.
$repoRoot = "C:\Users\giant\Downloads\Work\Git\openQ"
$yf = "$repoRoot\modules\ingest\yfinance"
$log = "$repoRoot\scripts\logs\task_optionsSnapshot.log"
. "$repoRoot\scripts\other\lib\invokeHidden.ps1"
Set-Location $yf
$exitCode = Invoke-HiddenProcess -FilePath "$yf\.venv\Scripts\python.exe" -ArgumentList @(
  "$yf\py\options_snapshot.py", "--sink", "tp", "--host", "localhost", "--port", "5160", "--once"
) -LogFile $log -WorkingDirectory $yf
exit $exitCode
