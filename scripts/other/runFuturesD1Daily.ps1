# scripts/other/runFuturesD1Daily.ps1
# Task Scheduler entry point (openQ_futuresD1_daily, registered by
# scheduleFuturesD1Daily.ps1): Yahoo daily-bar top-up of futures_d1_yfinance
# (last 7 days, symbol-count guard) via modules/ingest/yfinance/py/d1_topup.py,
# then reloads the futures d1 HDB (:5089). Output -> scripts/logs/task_futuresD1.log.
$repoRoot = "C:\Users\giant\Downloads\Work\Git\openQ"
$yf = "$repoRoot\modules\ingest\yfinance"
$log = "$repoRoot\scripts\logs\task_futuresD1.log"
. "$repoRoot\scripts\other\lib\invokeHidden.ps1"
Set-Location $yf
$exitCode = Invoke-HiddenProcess -FilePath "$yf\.venv\Scripts\python.exe" -ArgumentList @("$yf\py\d1_topup.py", "--exchange", "futures", "--db", "C:/data/db1/futures") -LogFile $log -WorkingDirectory $yf
if ($exitCode -ne 0) { Write-Output "d1_topup.py failed, exit $exitCode"; exit $exitCode }
$null = Invoke-HiddenProcess -FilePath "C:\q\w64\q.exe" -ArgumentList @("$yf\reloadHdb.q", "5089") -LogFile $log -Append -WorkingDirectory $yf
exit 0
