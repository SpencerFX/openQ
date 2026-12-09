# scripts/other/scheduleMonHousekeepingWatchdog.ps1
# Registers scripts/other/ensureMonHousekeeping.ps1 as a Windows
# Scheduled Task ("openQ_mon_housekeeping_watchdog") that runs every 5
# minutes, indefinitely, starting now - unlike every OTHER task already
# scheduled from this directory (openQ_fxResearch_daily etc, all
# once-a-day batch jobs), this one exists to keep a RESIDENT process
# alive, not to run a periodic batch - see ensureMonHousekeeping.ps1's
# own header for why mon_housekeeping specifically needs this (it died
# once already with nothing bringing it back up).
#
# Run once (idempotent - -Force replaces an existing registration
# rather than erroring).
#
# To remove: Unregister-ScheduledTask -TaskName openQ_mon_housekeeping_watchdog
# To check history: Get-ScheduledTaskInfo -TaskName openQ_mon_housekeeping_watchdog
$ErrorActionPreference = "Stop"

$scriptPath = "C:\Users\giant\Downloads\Work\Git\openQ\scripts\other\ensureMonHousekeeping.ps1"
$action = New-ScheduledTaskAction -Execute "powershell.exe" `
  -Argument "-ExecutionPolicy Bypass -WindowStyle Hidden -File `"$scriptPath`""
# [TimeSpan]::MaxValue overflows Task Scheduler's XML duration format
# (confirmed: "Duration:P99999999DT23H59M59S" rejected outright) - 10
# years is the common idiom for "effectively indefinite" instead.
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date) `
  -RepetitionInterval (New-TimeSpan -Minutes 5) -RepetitionDuration (New-TimeSpan -Days 3650)
# -Hidden alone doesn't suppress the console window for a powershell.exe
# action (that's what -WindowStyle Hidden above is for) - it only hides
# the task's entry from some Task Scheduler UI views. Set anyway since
# it's free and matches intent.
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -DontStopOnIdleEnd `
  -ExecutionTimeLimit (New-TimeSpan -Minutes 2) -MultipleInstances IgnoreNew -Hidden

Register-ScheduledTask -TaskName "openQ_mon_housekeeping_watchdog" `
  -Action $action -Trigger $trigger -Settings $settings `
  -Description "Every 5 minutes: start mon_housekeeping (cfg_proc/modules/mon/housekeeping.json) if it isn't already running." `
  -Force

Get-ScheduledTask -TaskName "openQ_mon_housekeeping_watchdog" | Select-Object TaskName, State
