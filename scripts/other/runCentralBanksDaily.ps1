# scripts/other/runCentralBanksDaily.ps1
# Windows Task Scheduler's entry point for the daily centralBanks
# refresh: runs all 7 central-bank scrapers (Fed/ECB/BOE/BOC/SNB/RBA/
# BOJ), joins their notes+sentiment CSVs into one staging file
# (build_centralBanks_stage.py), loads it into `centralBanks`
# (q/load_fxResearch.q -table centralBanks), then tells the already-
# running fxResearch_hdb (:5151) to pick it up immediately via
# reloadHdb.q - a live hdb process caches its partition domain at
# startup and won't see freshly-written partitions on its own.
#
# This is a SEPARATE job from openQ_fxResearch_daily (scrape_all.py) -
# that orchestrator only covers the 11 bank-note sources (MUFG, ING,
# Sucden, ...) and was never wired to touch centralBanks at all, which
# is exactly why it had gone stale for weeks before anyone noticed - see
# build_centralBanks_stage.py's own usage comment for the by-hand
# pipeline this automates.
#
# One bank's scraper failing (a dead RSS link, a site change) does NOT
# stop the others - same "one source down shouldn't crash the rest"
# stance scrape_all.py takes for the note sources; PowerShell's default
# $ErrorActionPreference ("Continue") already lets the loop carry on
# past a non-zero exit code here, and build_centralBanks_stage.py
# itself skips a prefix cleanly (stderr warning, not an error) if that
# scraper never wrote its notes/sentiment CSV.
#
# Registered by scripts/other/scheduleCentralBanksDaily.ps1; run this
# file directly to test the exact command Task Scheduler will run.
$repoRoot = "C:\Users\giant\Downloads\Work\Git\openQ"
$pyDir = "$repoRoot\modules\ingest\fxResearch\py"
$dataDir = "$repoRoot\modules\ingest\fxResearch\data"
$python = "$repoRoot\modules\ingest\fxResearch\.venv\Scripts\python.exe"
$q = "C:\q\w64\q.exe"
$banks = @("fed", "ecb", "boe", "boc", "snb", "rba", "boj")

. "$repoRoot\scripts\other\lib\invokeHidden.ps1"

$logFile = "$repoRoot\scripts\logs\task_centralBanks.log"

Set-Location $pyDir
$first = $true
foreach ($b in $banks) {
  if ($first) { Set-Content -Path $logFile -Value "=== $b ===" -Encoding utf8; $first = $false }
  else { Add-Content -Path $logFile -Value "=== $b ===" -Encoding utf8 }
  Invoke-HiddenProcess -FilePath $python -ArgumentList @(
    "$pyDir\scrape_$b.py", "--out-notes", "$dataDir\${b}_notes.csv", "--out-sentiment", "$dataDir\${b}_sentiment.csv"
  ) -LogFile $logFile -Append -WorkingDirectory $pyDir | Out-Null
}

$stageCsv = "$dataDir\centralBanks_stage.csv"
Add-Content -Path $logFile -Value "=== build_centralBanks_stage ===" -Encoding utf8
$exitCode = Invoke-HiddenProcess -FilePath $python -ArgumentList @(
  "$pyDir\build_centralBanks_stage.py", "--prefix", "fed", "ecb", "boe", "boc", "snb", "rba", "boj",
  "--data-dir", $dataDir, "--out", $stageCsv
) -LogFile $logFile -Append -WorkingDirectory $pyDir
if ($exitCode -ne 0) { Add-Content -Path $logFile -Value "build_centralBanks_stage.py failed, exit $exitCode"; exit $exitCode }

Add-Content -Path $logFile -Value "=== load_fxResearch ===" -Encoding utf8
$exitCode = Invoke-HiddenProcess -FilePath $q -ArgumentList @(
  "$repoRoot\modules\ingest\fxResearch\q\load_fxResearch.q",
  "-stage", $stageCsv, "-db", "C:/data/fxResearch",
  "-schema", "$repoRoot\schemas\schema_fxResearch.q", "-table", "centralBanks"
) -LogFile $logFile -Append -WorkingDirectory $pyDir
if ($exitCode -ne 0) { Add-Content -Path $logFile -Value "load_fxResearch.q failed, exit $exitCode"; exit $exitCode }

Add-Content -Path $logFile -Value "=== reloadHdb 5151 ===" -Encoding utf8
$exitCode = Invoke-HiddenProcess -FilePath $q -ArgumentList @("$repoRoot\modules\ingest\yfinance\reloadHdb.q", "5151") -LogFile $logFile -Append -WorkingDirectory $pyDir
exit $exitCode
