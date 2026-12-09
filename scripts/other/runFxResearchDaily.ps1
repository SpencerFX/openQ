# scripts/other/runFxResearchDaily.ps1
# Windows Task Scheduler's entry point for the daily fxResearch
# incremental re-scrape (modules/ingest/fxResearch/py/scrape_all.py) -
# MUFG, ING, Sucden, Danske, Mizuho, merged and loaded into
# C:/data/fxResearch. One source failing (a site change, a transient
# block, MUFG's pagination getting stuck again - see the module's
# README for that whole saga) does NOT stop the others; scrape_all.py's
# own exit code reflects "did everything succeed", not just "did the
# load step run", so a partial failure still shows up as a non-zero
# LastTaskResult even though the healthy sources still made it in.
#
# Registered by scripts/other/scheduleFxResearchDaily.ps1; run this
# file directly to test the exact command Task Scheduler will run.
#
# --since-days 3 (not scrape_all.py's own wider 10-day default): a
# daily job only needs to look back far enough to cover one missed run,
# and every source's own request volume (hence politeness toward sites
# like Sucden that have shown rate-sensitivity) scales with how far
# back it paginates before giving up - no reason to re-walk 10 days of
# listings every single night just to pick up what's usually 1 day of
# real new content.
#
# $ErrorActionPreference deliberately stays "Continue" (the default) -
# see runCandlePatternDaily.ps1's own header for the exact reason this
# matters: a harmless stderr line from any one of these scrapers must
# not get promoted into a terminating PowerShell error that skips the
# real exit-code check below.
$repoRoot = "C:\Users\giant\Downloads\Work\Git\openQ"
$pyDir = "$repoRoot\modules\ingest\fxResearch\py"
$python = "$repoRoot\modules\ingest\fxResearch\.venv\Scripts\python.exe"

. "$repoRoot\scripts\other\lib\invokeHidden.ps1"

Set-Location $pyDir
$logFile = "$repoRoot\scripts\logs\task_fxResearch.log"
$exitCode = Invoke-HiddenProcess -FilePath $python -ArgumentList @("$pyDir\scrape_all.py", "--since-days", "3") -LogFile $logFile -WorkingDirectory $pyDir
exit $exitCode
