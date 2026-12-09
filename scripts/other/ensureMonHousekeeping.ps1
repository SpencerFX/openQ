# scripts/other/ensureMonHousekeeping.ps1
# Watchdog entry point for mon_housekeeping (cfg_proc/modules/mon/
# housekeeping.json) - mon's once-a-day EOD housekeeping job
# (modules/mon/eod_housekeeping.q), a long-running RESIDENT q process
# (hkfreq 1 minute, EOD trigger at 00:00:00), not a one-shot batch
# script like every other job already scheduled from this directory.
# Confirmed directly: it was started at some point (its own log runs
# 2026.10.04 -> 2026.10.09) and then died with nothing bringing it back
# up, even though the rest of mon's tp/rdb/idb/hdb/cep kept running -
# nothing in this stack auto-restarts a crashed q process on its own.
# This script is the fix: a no-op if it's already running, otherwise
# starts it fresh via the same cfg_proc/modules/<name>/*.json +
# initFromCfg.q launch startupAllByModule.sh's own start_proc uses - run
# on an interval (see scheduleMonHousekeepingWatchdog.ps1) so a future
# crash gets picked back up automatically instead of silently staying
# down for days the way this one did.
#
# Liveness check is the q.exe command line itself (matching this
# config's path), not the PID file - a stale PID file entry (confirmed:
# scripts/logs/openq-mon.pids still named a PID that was long dead) is
# exactly the failure mode this script must not trust blindly. The PID
# file is still updated on a (re)start, for shutdownAllByModule.sh's own
# benefit, but is never read here.
#
# cmd.exe wraps the launch solely to get a single `>` log redirect with
# 2>&1 merged in, matching the bash start_proc convention's own
# truncate-on-start behaviour - every process in this platform already
# gets a fresh log on each start, this is not an exception.
$ErrorActionPreference = "Stop"

$repoRoot = "C:\Users\giant\Downloads\Work\Git\openQ"
$core = "$repoRoot\core"
$config = "$repoRoot\cfg_proc\modules\mon\housekeeping.json"
$logFile = "$repoRoot\scripts\logs\bymod_mon_housekeeping.log"
$pidFile = "$repoRoot\scripts\logs\openq-mon.pids"
$qExe = "C:\q\w64\q.exe"
$configMatch = "modules\mon\housekeeping.json"

$running = Get-CimInstance Win32_Process -Filter "Name='q.exe'" |
  Where-Object { $_.CommandLine -and $_.CommandLine.Replace('/', '\').Contains($configMatch) }

if ($running) {
  Write-Output "$(Get-Date -Format o) mon_housekeeping already running (PID $(($running | ForEach-Object { $_.ProcessId }) -join ','))"
  exit 0
}

Write-Output "$(Get-Date -Format o) mon_housekeeping not running - starting"

$cmdArg = "/c `"`"$qExe`" initFromCfg.q -config `"$config`" > `"$logFile`" 2>&1`""
$proc = Start-Process -FilePath "cmd.exe" -ArgumentList $cmdArg -WorkingDirectory $core -WindowStyle Hidden -PassThru

if (Test-Path $pidFile) {
  $lines = Get-Content $pidFile | Where-Object { $_ -notmatch '^mon_housekeeping ' }
} else {
  $lines = @()
}
($lines + "mon_housekeeping $($proc.Id)") | Set-Content $pidFile -Encoding utf8

Write-Output "$(Get-Date -Format o) mon_housekeeping started, PID $($proc.Id)"
