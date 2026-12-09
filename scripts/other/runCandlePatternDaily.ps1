# scripts/other/runCandlePatternDaily.ps1
# Windows Task Scheduler's entry point for the daily candlePattern batch
# (modules/analytics/candle/run.q). Just sets the working directory to
# the repo root (run.q's own loads are repo-root-relative, same as every
# other modules/*/run.q or simulator.q script) and runs it with no -date,
# so it always covers "yesterday" - run.q's own default, and the same
# reasoning eq_m1_yfinance/mon's own housekeeping use for their daily
# EOD promotes. Tracked via jobStatus (modules/mon/jobStatus.q) - see
# run.q's own header for how; nothing scheduling-specific to track here.
#
# Registered by scripts/other/scheduleCandlePatternDaily.ps1; run this
# file directly to test the exact command Task Scheduler will run.
#
# $ErrorActionPreference deliberately stays "Continue" (the default), not
# "Stop": run.q's own startup always logs one harmless WARN to stderr
# (.util.ipc.hopen's identify handshake reads .util.start.CLP, which only
# ever gets populated by initFromCfg.q - run.q is a standalone script, so
# it's never set, and the identify send throws and gets caught+logged -
# see core/utils/conn.q's .util.conn.identify / core/utils/ipc.q's
# .util.ipc.hopen). Harmless everywhere else, but with ErrorActionPreference
# = "Stop" PowerShell treats that one stderr line as a terminating script
# error and this script exits 1 at that point - skipping the real
# exit $LASTEXITCODE check below - even though the already-launched q
# process (the `&` call operator blocks until it exits) had already
# finished the actual scan+save+jobStatus SUCCESS underneath. Found the
# hard way: Task Scheduler showed LastTaskResult=1 every night for 5+
# weeks while examples/data/db1/ta actually had real, correctly-saved
# partitions for nearly every one of those same dates - the only true
# gaps were dates eq_m1_yfinance itself had no data for (a separate feed
# outage), not this script's fault at all. $LASTEXITCODE below is the
# real, authoritative success/failure signal - no need to also fail on
# incidental stderr content.
$repoRoot = "C:\Users\giant\Downloads\Work\Git\openQ"
$qBin = "C:\q\w64\q.exe"
. "$repoRoot\scripts\other\lib\invokeHidden.ps1"

Set-Location $repoRoot
$logFile = "$repoRoot\scripts\logs\task_candlePattern.log"
$exitCode = Invoke-HiddenProcess -FilePath $qBin -ArgumentList @("$repoRoot\modules\analytics\candle\run.q", "-q") -LogFile $logFile -WorkingDirectory $repoRoot
exit $exitCode
