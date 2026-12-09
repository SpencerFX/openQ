# scripts/other/scheduleFuturesD1Daily.ps1 - registers openQ_futuresD1_daily:
# weekdays 15:45 local (PST), after the 14:00 PST CME close and the 15:30 eq_d1 task.
$ErrorActionPreference = "Stop"
$scriptPath = "C:\Users\giant\Downloads\Work\Git\openQ\scripts\other\runFuturesD1Daily.ps1"
$action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-ExecutionPolicy Bypass -WindowStyle Hidden -File `"$scriptPath`""
$trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Monday,Tuesday,Wednesday,Thursday,Friday -At "15:45"
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -DontStopOnIdleEnd -ExecutionTimeLimit (New-TimeSpan -Minutes 30) -Hidden
Register-ScheduledTask -TaskName "openQ_futuresD1_daily" -Action $action -Trigger $trigger -Settings $settings -Description "Weekday Yahoo daily-bar top-up of futures_d1_yfinance (last 7 days, symbol-count guard), reloads futures d1 HDB :5089." -Force
Get-ScheduledTask -TaskName "openQ_futuresD1_daily" | Select-Object TaskName, State
