# scripts/other/runEconCalDaily.ps1
# Windows Task Scheduler's entry point for the daily econCal refresh:
# re-scrapes the current year from fxStreet (econCalScraper, a sibling
# checkout of openQ, not a subdirectory of it) so events that have
# already happened pick up their `actual` result once fxStreet
# publishes it, then reloads that into `econCal` (modules/ingest/
# calendar/py/to_kdb.py) and tells the already-running calendar_hdb
# (:5078) to pick it up immediately via reloadHdb.q - a live hdb process
# caches its partition domain at startup and won't see freshly-written
# partitions on its own otherwise (confirmed the hard way: a kill+
# relaunch isn't needed, this lightweight .oq.hdb.loadHDB reload is).
#
# Re-scrapes the WHOLE current year every run (scrape_calendar.py takes
# no narrower range) and to_kdb.py's own glob is scoped to just that
# year - idempotent per month (load_calendar.q's own header), so this
# is safe to run nightly indefinitely.
#
# Registered by scripts/other/scheduleEconCalDaily.ps1; run this file
# directly to test the exact command Task Scheduler will run.
#
# $ErrorActionPreference deliberately stays "Continue" (the default) -
# see runCandlePatternDaily.ps1's own header for why a harmless stderr
# line must not get promoted into a terminating error that skips the
# real exit-code checks below.
$repoRoot = "C:\Users\giant\Downloads\Work\Git\openQ"
$scraperRoot = "C:\Users\giant\Downloads\Work\Git\econCalScraper"
$python = "C:\Users\giant\AppData\Local\Python\pythoncore-3.14-64\python.exe"
$q = "C:\q\w64\q.exe"
$year = (Get-Date).Year

. "$repoRoot\scripts\other\lib\invokeHidden.ps1"

$calendarPyDir = "$repoRoot\modules\ingest\calendar\py"
Set-Location $scraperRoot
$exitCode = Invoke-HiddenProcess -FilePath $python -ArgumentList @("$scraperRoot\scrape_calendar.py", "$year") -WorkingDirectory $scraperRoot
if ($exitCode -ne 0) { Write-Output "scrape_calendar.py failed, exit $exitCode"; exit $exitCode }

Set-Location $calendarPyDir
$exitCode = Invoke-HiddenProcess -FilePath $python -ArgumentList @("$repoRoot\modules\ingest\calendar\py\to_kdb.py", "--glob", "$year/*.csv") -WorkingDirectory $calendarPyDir
if ($exitCode -ne 0) { Write-Output "to_kdb.py failed, exit $exitCode"; exit $exitCode }

$exitCode = Invoke-HiddenProcess -FilePath $q -ArgumentList @("$repoRoot\modules\ingest\yfinance\reloadHdb.q", "5078") -WorkingDirectory $calendarPyDir
exit $exitCode
