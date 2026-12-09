# scripts/startStop/restartFeeder.ps1
#
# Stops and relaunches one yfinance feed.py exchange feeder in place - same
# spawn mechanism (hiddenSpawn.ps1), same args, same log file (appended,
# not truncated, so history isn't lost) as startupEverything.sh's own
# launch of it. Built for a daily restart-after-EOD cadence, not a
# crash-recovery tool - see runRestartAsiaFeedersDaily.ps1/
# runRestartUsFeedersDaily.ps1's own headers for why: 2026-12-03,
# hkex/nasdaq/nikkei/nyse were all found holding 2.2-2.6GB working sets
# (vs 100-400MB for futures/fx/rateidx) - all four share eq_m1_yfinance's
# tp:5060, matching the pre-existing "nasdaq/nyse feeder memory growth;
# nikkei 11.20 duplicates" open item, now confirmed to include hkex too.
# Restarting once a day while that exchange is actually closed reclaims
# the growth with nothing live in flight to lose at that moment - a
# mitigation, not a fix for whatever is actually accumulating.
#
# Finds every process at any depth of the launch chain (the hiddenSpawn.ps1
# cmd.exe wrapper, the .venv python.exe launcher stub, and the real
# interpreter child it re-execs into - confirmed 2026-12-03 to be 3 PIDs
# deep) whose command line names this exact exchange's feed.py invocation,
# stops them, then relaunches via hiddenSpawn.ps1 with the identical
# args startupEverything.sh uses for that exchange.
#
# Usage: powershell -File restartFeeder.ps1 -Exchange hkex [-Force]
#   -Force passes feed.py --force: the first poll re-sends bars already
#   stored (normally skipped). Applies to this run of the feeder only.
param(
  [Parameter(Mandatory=$true)]
  [ValidateSet('hkex','nasdaq','nyse','nikkei','futures','fx','rateidx')]
  [string]$Exchange,
  [switch]$Force
)
$ErrorActionPreference = "Stop"
$repoRoot = "C:\Users\giant\Downloads\Work\Git\openQ"
$yf = "$repoRoot\modules\ingest\yfinance"
$hiddenSpawn = "$repoRoot\scripts\startStop\lib\hiddenSpawn.ps1"
$portMap = @{ hkex = 5060; nasdaq = 5060; nyse = 5060; nikkei = 5060; futures = 5084; fx = 5140; rateidx = 5079 }
$extraMap = @{ futures = @('--no-session'); fx = @('--no-session') }
$port = $portMap[$Exchange]
$extraArgs = if ($extraMap.ContainsKey($Exchange)) { $extraMap[$Exchange] } else { @() }
$logFile = "$yf\logs\feed\$Exchange.log"
$ts = { Get-Date -Format 'HH:mm:ss' }

# Match feed.py invocations naming THIS exchange specifically (quoted
# "--exchange" "hkex" token pair, as every launch tier in the chain shows
# it) - not a looser substring match, so "nasdaq" never also matches a
# "nikkei" row etc.
$procs = Get-CimInstance Win32_Process -Filter "name='python.exe' or name='cmd.exe'" |
  Where-Object { $_.CommandLine -and $_.CommandLine -match 'feed\.py' -and $_.CommandLine -match "--exchange.{0,3}$Exchange(`"|\s|$)" }

if ($procs.Count -eq 0) {
  Write-Output "$(& $ts) no running $Exchange feeder found - starting fresh"
} else {
  foreach ($p in $procs) {
    Write-Output "$(& $ts) stopping PID $($p.ProcessId) ($($p.Name)): $($p.CommandLine)"
    Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
  }
  Start-Sleep -Seconds 2
}

$spawnArgs = @('py/feed.py', '--exchange', $Exchange, '--sink', 'tp', '--host', 'localhost', '--port', "$port") + $extraArgs
if ($Force) { $spawnArgs += '--force' }
$newPid = & $hiddenSpawn -WorkDir $yf -LogFile $logFile -Mode append -Exe ".venv/Scripts/python.exe" @spawnArgs
Write-Output "$(& $ts) restarted $Exchange feeder, new PID $newPid"
