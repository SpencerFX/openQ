# scripts/other/ensureMarkoutHousekeeping.ps1
# Watchdog entry point for markout_housekeeping (cfg_proc/modules/markout/
# housekeeping.json) - markout's once-a-day EOD housekeeping job
# (modules/analytics/markout/eod_housekeeping.q), a long-running RESIDENT
# q process (hkfreq 1 minute, EOD trigger at 00:00:00), not a one-shot
# batch script like every other job already scheduled from this directory.
# Same shape as ensureMonHousekeeping.ps1 (see its own header) - markout's
# tp/rdb/idb/hdb/cep were all confirmed running while housekeeping alone
# was down (ECONNREFUSED on :5107), the same "nothing in this stack
# auto-restarts a crashed q process on its own" failure mode mon hit.
#
# Liveness check is the q.exe command line itself (matching this config's
# path), not a PID file - same reasoning as ensureMonHousekeeping.ps1.
$ErrorActionPreference = "Stop"

$repoRoot = "C:\Users\giant\Downloads\Work\Git\openQ"
$core = "$repoRoot\core"
$config = "$repoRoot\cfg_proc\modules\markout\housekeeping.json"
$logFile = "$repoRoot\scripts\logs\bymod_markout_housekeeping.log"
$pidFile = "$repoRoot\scripts\logs\openq-markout.pids"
$qExe = "C:\q\w64\q.exe"
$configMatch = "modules\markout\housekeeping.json"

$running = Get-CimInstance Win32_Process -Filter "Name='q.exe'" |
  Where-Object { $_.CommandLine -and $_.CommandLine.Replace('/', '\').Contains($configMatch) }

if ($running) {
  Write-Output "$(Get-Date -Format o) markout_housekeeping already running (PID $(($running | ForEach-Object { $_.ProcessId }) -join ','))"
  exit 0
}

Write-Output "$(Get-Date -Format o) markout_housekeeping not running - starting"

$cmdArg = "/c `"`"$qExe`" initFromCfg.q -config `"$config`" > `"$logFile`" 2>&1`""
$proc = Start-Process -FilePath "cmd.exe" -ArgumentList $cmdArg -WorkingDirectory $core -WindowStyle Hidden -PassThru

if (Test-Path $pidFile) {
  $lines = Get-Content $pidFile | Where-Object { $_ -notmatch '^markout_housekeeping ' }
} else {
  $lines = @()
}
($lines + "markout_housekeeping $($proc.Id)") | Set-Content $pidFile -Encoding utf8

Write-Output "$(Get-Date -Format o) markout_housekeeping started, PID $($proc.Id)"
