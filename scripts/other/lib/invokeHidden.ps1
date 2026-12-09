# scripts/other/lib/invokeHidden.ps1
#
# Shared helper for the scheduled-task entry scripts in this directory
# (runCentralBanksDaily.ps1, runFxResearchDaily.ps1, runCandlePatternDaily.ps1,
# runEconCalDaily.ps1). Task Scheduler launches each of those with
# `-WindowStyle Hidden`, but that only hides THAT top-level powershell.exe's
# own window - any console-subsystem child it spawns via the `&` call
# operator (python.exe, q.exe) still got handed a brand-new VISIBLE window
# by Windows Terminal, confirmed live on 2026-11-19 (the user saw the
# centralBanks batch's python.exe window pop up even though the task's
# own powershell.exe was launched hidden). This is Windows 11's "default
# terminal application" reassignment, which intercepts console allocation
# per-process, not just for the top-level process in a launch chain -
# PowerShell's own Start-Process -WindowStyle Hidden does not prevent it
# either (same root cause scripts/startStop/lib/hiddenSpawn.ps1 works
# around for the always-on platform daemons, by a different route).
#
# The only thing that actually stops a console from being allocated at
# all - so there is nothing for Windows Terminal to intercept - is
# .NET's ProcessStartInfo.CreateNoWindow, which isn't exposed by
# PowerShell's own Start-Process. Confirmed directly: a child launched
# this way owns no window at all (EnumWindows found nothing for it),
# versus the plain `&` operator's child always getting one.
function Invoke-HiddenProcess {
  param(
    [Parameter(Mandatory)] [string]$FilePath,
    [Parameter(Mandatory)] [string[]]$ArgumentList,
    # Optional: append this child's stdout+stderr (interleaved, each line
    # tagged OUT/ERR, same shape 2>&1 would give a console) to a log file -
    # added after a real production incident this file's header doesn't
    # cover: with no -LogFile, Invoke-HiddenProcess's CreateNoWindow child
    # has nowhere for its output to go at all (not even "lost to a hidden
    # console" - no console is ever allocated), so a scheduled task that
    # fails leaves zero trace of *why*, same gap that made candlePattern's
    # and fxResearch's `LastTaskResult=1` nights undiagnosable after the
    # fact (2026-12-01). $null (the default) keeps every existing caller
    # byte-for-byte unchanged.
    [string]$LogFile = $null,
    # When a caller makes several Invoke-HiddenProcess calls into the same
    # -LogFile in one run (runCentralBanksDaily.ps1's 7-bank loop + stage +
    # load + reload), only the FIRST call should clobber; every later one
    # in that same run passes -Append so the file reads as one continuous
    # transcript instead of just the last step.
    [switch]$Append,
    # Optional: the child's working directory, set explicitly on the PSI
    # instead of relying on it inheriting the CALLING PowerShell process's
    # current directory (the previous behavior - see the big comment just
    # below). Added after candlePattern's task failed overnight 2026-12-01
    # with "the system cannot find the path specified" on the very first
    # repo-root-relative `system "l ..."` in run.q, even though the caller
    # had already done `Set-Location $repoRoot` right before calling this.
    # Could not pin down a root cause (no TaskScheduler/System/Defender
    # event near that second, and a same-script retry worked immediately),
    # so rather than leave every caller exposed to whatever that was,
    # every run*.ps1 wrapper now also passes -WorkingDirectory explicitly -
    # removing the dependency on implicit inheritance entirely regardless
    # of what actually caused it.
    [string]$WorkingDirectory = $null
  )
  # ProcessStartInfo.ArgumentList came back null on this machine's
  # PowerShell 5.1 / .NET Framework combo (Add() threw "cannot call a
  # method on a null-valued expression" for every element) - build the
  # classic quoted Arguments string by hand instead. Doubling embedded
  # `"` is CommandLineToArgvW's own escaping rule, same one cmd.exe/
  # PowerShell's native argument parsing already relies on.
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $FilePath
  $psi.Arguments = ($ArgumentList | ForEach-Object { '"' + ($_ -replace '"', '""') + '"' }) -join ' '
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  # Left unset, WorkingDirectory defaults to this PowerShell process's own
  # current directory, same as the `&` operator these calls replace, so an
  # earlier Set-Location in the caller applies exactly as before - but that
  # is implicit inheritance, and 2026-12-01's candlePattern incident (see
  # -WorkingDirectory's own comment above) showed that link can't always be
  # trusted. Every current caller now passes -WorkingDirectory explicitly;
  # this stays optional (not Mandatory) only so a future ad hoc call site
  # doesn't fail outright if it forgets to.
  if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }

  if (-not $LogFile) {
    $p = [System.Diagnostics.Process]::Start($psi)
    $p.WaitForExit()
    return $p.ExitCode
  }

  # Redirecting requires draining both streams asynchronously - reading
  # either one synchronously (e.g. $p.StandardOutput.ReadToEnd() before
  # the process exits) risks a classic deadlock if the child fills the
  # OTHER stream's OS pipe buffer while nobody's reading it yet. Event
  # handlers + Begin*ReadLine() avoid that; each run overwrites the log
  # (one file, last run wins - same convention as jobStatus.q's
  # .mon.job.tab), so a before/after rerun during debugging stays clean.
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $logDir = Split-Path -Parent $LogFile
  if ($logDir -and -not (Test-Path $logDir)) { New-Item -ItemType Directory -Force -Path $logDir | Out-Null }
  $header = "=== $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') : $FilePath $($psi.Arguments) ==="
  if ($Append) { Add-Content -Path $LogFile -Value $header -Encoding utf8 }
  else { Set-Content -Path $LogFile -Value $header -Encoding utf8 }

  $p = New-Object System.Diagnostics.Process
  $p.StartInfo = $psi
  $writeLock = New-Object object
  $onOut = {
    if ($null -ne $EventArgs.Data) {
      [System.Threading.Monitor]::Enter($Event.MessageData.Lock)
      try { Add-Content -Path $Event.MessageData.LogFile -Value "OUT| $($EventArgs.Data)" -Encoding utf8 }
      finally { [System.Threading.Monitor]::Exit($Event.MessageData.Lock) }
    }
  }
  $onErr = {
    if ($null -ne $EventArgs.Data) {
      [System.Threading.Monitor]::Enter($Event.MessageData.Lock)
      try { Add-Content -Path $Event.MessageData.LogFile -Value "ERR| $($EventArgs.Data)" -Encoding utf8 }
      finally { [System.Threading.Monitor]::Exit($Event.MessageData.Lock) }
    }
  }
  $msgData = [pscustomobject]@{ LogFile = $LogFile; Lock = $writeLock }
  $outSub = Register-ObjectEvent -InputObject $p -EventName OutputDataReceived -Action $onOut -MessageData $msgData
  $errSub = Register-ObjectEvent -InputObject $p -EventName ErrorDataReceived -Action $onErr -MessageData $msgData
  try {
    [void]$p.Start()
    $p.BeginOutputReadLine()
    $p.BeginErrorReadLine()
    $p.WaitForExit()
    return $p.ExitCode
  } finally {
    Unregister-Event -SourceIdentifier $outSub.Name -ErrorAction SilentlyContinue
    Unregister-Event -SourceIdentifier $errSub.Name -ErrorAction SilentlyContinue
    Remove-Job -Name $outSub.Name -Force -ErrorAction SilentlyContinue
    Remove-Job -Name $errSub.Name -Force -ErrorAction SilentlyContinue
  }
}
