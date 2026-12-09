# scripts/other/scheduleOptionsSnapshotDaily.ps1 - registers
# openQ_optionsSnapshot_daily: weekdays 10:00 local (PST, ~13:00 ET),
# comfortably mid-NYSE-session. Replaces the old continuous
# options_snapshot.py loop (startupEverything.sh used to launch it as a
# standing feeder) with a single once-a-day poll - see
# runOptionsSnapshotDaily.ps1's header for the Yahoo rate-limit history
# that motivated this.
$ErrorActionPreference = "Stop"
$scriptPath = "C:\Users\giant\Downloads\Work\Git\openQ\scripts\other\runOptionsSnapshotDaily.ps1"
$action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-ExecutionPolicy Bypass -WindowStyle Hidden -File `"$scriptPath`""
$trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Monday,Tuesday,Wednesday,Thursday,Friday -At "10:00"
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -DontStopOnIdleEnd -ExecutionTimeLimit (New-TimeSpan -Minutes 15) -Hidden
Register-ScheduledTask -TaskName "openQ_optionsSnapshot_daily" -Action $action -Trigger $trigger -Settings $settings -Description "Once-daily NYSE options-chain snapshot (28-ticker basket) into options_m1_yfinance, replacing the old 5-min continuous feed that was tripping Yahoo's rate limit." -Force
Get-ScheduledTask -TaskName "openQ_optionsSnapshot_daily" | Select-Object TaskName, State
