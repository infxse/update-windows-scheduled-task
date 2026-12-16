#Requires -Version 7.0
<#
.SYNOPSIS
    Updates everything on this machine in one go: programs, package managers, dev tools,
    WSL distros, git repos, Defender signatures and Windows Update.

.DESCRIPTION
    Each step only runs when its tool is installed. A failing step never aborts the run;
    everything is summarised in a table at the end and logged to
    %LOCALAPPDATA%\Update-Everything\logs and to the Windows Event Log
    (Application log, source "Update-Everything").

    Steps (names usable with -Skip):
      WinGet, WinGetUser, Store, Chocolatey, Scoop, Npm, Python, Rust, DotnetTools,
      GhExtensions, VSCode, PSModules, WSL, GitRepos, Defender, WindowsUpdate, PowerShell

    PowerShell 7 is pinned in winget so `upgrade --all` never replaces pwsh.exe while this
    script runs in it. The PowerShell step instead starts a helper (Windows PowerShell 5.1,
    own scheduled task) that installs the update once all PowerShell 7 windows are closed.

    Before any step runs, the script checks for problems that make the run pointless or
    risky (log not writable, too little disk space, on battery, no internet). Any of
    those is logged as critical and the script stops.

    Event IDs (Application log, source Update-Everything):
      1000        run started                         Information
      1001        run finished, with summary table    Information / Warning / Error
      1002        reboot required                     Warning
      1101-1117   one per step, in the order above    Information (OK) / Warning / Error (Failed)
      1200 / 1201 winget package updated / failed     Information / Warning
      1210 / 1211 git repo updated / failed           Information / Warning
      1220 / 1221 WSL distro updated / failed         Information / Warning
      1230        PowerShell 7 update scheduled       Information
      1231 / 1232 PowerShell 7 updated / failed       Information / Warning (written by the helper)
      1900        critical, run stopped               Error (message starts with "CRITICAL:")
      1901        unexpected error, run stopped       Error
    Windows offers no "Critical" level for classic event sources, so criticals are Errors
    with their own IDs.

    Exit codes (shown as "Last Run Result" in Task Scheduler):
      0 all OK, 1 some warnings, 2 some step failed, 3 critical / stopped early

.EXAMPLE
    .\Update-Everything.ps1
.EXAMPLE
    .\Update-Everything.ps1 -Skip WindowsUpdate,WSL
.EXAMPLE
    .\Update-Everything.ps1 -RepoRoots "$HOME\Desktop\code","D:\work" -RepoDepth 5
.EXAMPLE
    .\Update-Everything.ps1 -RegisterTask      # run automatically every Sunday 12:00
#>
[CmdletBinding()]
param(
    [string[]]$Skip = @(),
    [string[]]$RepoRoots = @("$HOME\Desktop\code", "$HOME\source\repos"),
    [int]$RepoDepth = 4,
    [int]$MinFreeGB = 10,      # stop (critical) when the system drive has less free space
    [switch]$AllowBattery,     # run even when a laptop is on battery
    [switch]$IncludeUnknown,   # winget: also upgrade apps whose installed version is unknown
    [switch]$NoElevate,        # run without admin; admin-only steps are skipped
    [switch]$RegisterTask
)

$ErrorActionPreference = 'Stop'
$pwshExe = (Get-Process -Id $PID).Path
$script:logFile = $null
$script:TranscriptOn = $false

#region Event log
$EventSource = 'Update-Everything'
$EventIds = @{ RunStart = 1000; RunEnd = 1001; RebootRequired = 1002; StepBase = 1100
               WingetUpdated = 1200; WingetFailed = 1201; RepoUpdated = 1210; RepoFailed = 1211
               DistroUpdated = 1220; DistroFailed = 1221; PwshScheduled = 1230; PwshUpdated = 1231; PwshFailed = 1232
               Critical = 1900; Unhandled = 1901 }

# SourceExists throws for non-admins when the source is missing (it can't search the Security log).
$script:EventLogReady = try { [Diagnostics.EventLog]::SourceExists($EventSource) } catch { $false }

# Registering a source needs admin, so this runs after elevation (and in -RegisterTask).
function Initialize-EventSource {
    if ($script:EventLogReady) { return }
    try {
        [Diagnostics.EventLog]::CreateEventSource($EventSource, 'Application')
        $script:EventLogReady = $true
    } catch {
        Write-Warning "Could not register event source '$EventSource' ($($_.Exception.Message)). Run once as admin; until then nothing goes to the Event Log."
    }
}

function Write-EventEntry {
    param(
        [Parameter(Mandatory)][ValidateSet('Information', 'Warning', 'Error', 'Critical')][string]$Level,
        [Parameter(Mandatory)][int]$Id,
        [Parameter(Mandatory)][string]$Message
    )
    if (-not $script:EventLogReady) { return }
    $type = if ($Level -eq 'Critical') { 'Error' } else { $Level }
    if ($Level -eq 'Critical') { $Message = "CRITICAL: $Message" }
    if ($script:logFile) { $Message += "`r`n`r`nLog: $script:logFile" }
    if ($Message.Length -gt 31000) { $Message = $Message.Substring(0, 31000) + ' ...' }   # event size limit
    try {
        [Diagnostics.EventLog]::WriteEntry($EventSource, $Message, [Diagnostics.EventLogEntryType]$type, $Id)
    } catch {
        Write-Warning "Writing to the Event Log failed: $($_.Exception.Message)"
        $script:EventLogReady = $false
    }
}

# Logs a critical problem and ends the script with exit code 3.
function Stop-Critical([string]$Message) {
    Write-Host "CRITICAL: $Message" -ForegroundColor Red
    Write-EventEntry Critical $EventIds.Critical $Message
    if ($script:TranscriptOn) { Stop-Transcript | Out-Null }
    exit 3
}

# Anything that escapes the per-step error handling ends up here.
trap {
    Write-Host "UNEXPECTED ERROR: $($_.Exception.Message)" -ForegroundColor Red
    Write-EventEntry Error $EventIds.Unhandled "Run stopped by an unexpected error: $($_.Exception.Message)`r`n$($_.ScriptStackTrace)"
    if ($script:TranscriptOn) { Stop-Transcript | Out-Null }
    exit 3
}
#endregion

$AllSteps = 'WinGet', 'WinGetUser', 'Store', 'Chocolatey', 'Scoop', 'Npm', 'Python', 'Rust', 'DotnetTools',
            'GhExtensions', 'VSCode', 'PSModules', 'WSL', 'GitRepos', 'Defender', 'WindowsUpdate', 'PowerShell'
$Skip = $Skip | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ }
foreach ($s in $Skip) {
    if ($s -notin $AllSteps) { Stop-Critical "Unknown step '$s' in -Skip. Valid: $($AllSteps -join ', ')" }
}

$IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).
    IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

#region Elevation
if (-not $IsAdmin -and -not $NoElevate) {
    function ConvertTo-ArgLiteral($v) {
        if ($v -is [switch] -or $v -is [bool]) { return "`$$([bool]$v)" }
        if ($v -is [int]) { return "$v" }
        $items = @($v) | ForEach-Object { "'" + ("$_" -replace "'", "''") + "'" }
        return '@(' + ($items -join ',') + ')'
    }
    $argList = $PSBoundParameters.GetEnumerator() | ForEach-Object { "-$($_.Key):$(ConvertTo-ArgLiteral $_.Value)" }
    $cmd = "& '$($PSCommandPath -replace "'", "''")' $($argList -join ' ')"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
    Write-Host 'Restarting as administrator...' -ForegroundColor Yellow
    try {
        Start-Process -FilePath $pwshExe -Verb RunAs `
            -ArgumentList '-NoProfile', '-NoExit', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded
    } catch {
        Stop-Critical "Could not restart as administrator (UAC declined?): $($_.Exception.Message)"
    }
    return
}
#endregion

#region Scheduled task
if ($RegisterTask) {
    if (-not $IsAdmin) { Stop-Critical '-RegisterTask needs admin rights.' }
    Initialize-EventSource
    $action    = New-ScheduledTaskAction -Execute $pwshExe `
                   -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    $trigger   = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At 12:00
    # Without a UTC offset the time stays 12:00 local across daylight saving changes.
    $trigger.StartBoundary = (Get-Date -Hour 12 -Minute 0 -Second 0).ToString('yyyy-MM-ddTHH:mm:ss')
    $principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Highest
    $settings  = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 4)
    Register-ScheduledTask -TaskName 'Update-Everything' -Action $action -Trigger $trigger `
        -Principal $principal -Settings $settings -Force | Out-Null
    Write-Host "Scheduled task 'Update-Everything' registered (Sundays 12:00, runs when you're logged in)." -ForegroundColor Green
    return
}
#endregion

Initialize-EventSource

#region Logging
$logDir = Join-Path $env:LOCALAPPDATA 'Update-Everything\logs'
try {
    New-Item -ItemType Directory -Force -Path $logDir | Out-Null
    Get-ChildItem $logDir -Filter *.log | Sort-Object LastWriteTime -Descending | Select-Object -Skip 20 | Remove-Item -Force
    $script:logFile = Join-Path $logDir ("update-{0:yyyyMMdd-HHmmss}.log" -f (Get-Date))
    Start-Transcript -Path $script:logFile | Out-Null
    $script:TranscriptOn = $true
} catch {
    $script:logFile = $null
    Stop-Critical "Cannot write the log in '$logDir': $($_.Exception.Message)"
}
$logFile = $script:logFile

Write-EventEntry Information $EventIds.RunStart ("Run started as $env:USERNAME (admin: $IsAdmin)." +
    $(if ($Skip) { " Skipped with -Skip: $($Skip -join ', ')." } else { '' }))
#endregion

#region Preflight
# Problems that make the whole run pointless or risky: log as critical and stop.
$freeGB = [math]::Round((Get-PSDrive ($env:SystemDrive.TrimEnd(':'))).Free / 1GB, 1)
if ($freeGB -lt $MinFreeGB) {
    Stop-Critical "Only $freeGB GB free on $env:SystemDrive (minimum $MinFreeGB GB). Free up space or lower -MinFreeGB."
}

if (-not $AllowBattery) {
    $battery = Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($battery -and $battery.BatteryStatus -eq 1) {   # 1 = discharging
        Stop-Critical "Running on battery ($($battery.EstimatedChargeRemaining)%). An installer cut off by a dead battery can break the app; plug in or pass -AllowBattery."
    }
}

# Right after wake-up or logon the network can take a moment, so retry before giving up.
$online = $false
foreach ($attempt in 1..3) {
    try {
        Invoke-WebRequest 'http://www.msftconnecttest.com/connecttest.txt' -TimeoutSec 10 -UseBasicParsing | Out-Null
        $online = $true
        break
    } catch {
        if ($attempt -lt 3) {
            Write-Host "No internet yet (attempt $attempt/3), retrying in 30 s..." -ForegroundColor Yellow
            Start-Sleep -Seconds 30
        }
    }
}
if (-not $online) { Stop-Critical 'No internet connection (checked 3 times over about a minute).' }
#endregion

#region Helpers
$Results = [System.Collections.Generic.List[object]]::new()
$script:StepWarning = $null

# Git must never block waiting for a password prompt.
$env:GIT_TERMINAL_PROMPT = '0'
$env:GCM_INTERACTIVE = 'never'
# Makes `wsl -l` print UTF-8 instead of UTF-16.
$env:WSL_UTF8 = '1'
# winget writes UTF-8; without this, package names and its progress bar characters get garbled when piped.
[Console]::OutputEncoding = [Text.Encoding]::UTF8

$script:StepIndex = 0

function Test-Tool([string]$Name) { [bool](Get-Command $Name -ErrorAction SilentlyContinue) }

# Second progress bar, shown under the overall one (e.g. "winget 16/44: Spotify").
function Show-SubProgress([string]$Activity, [int]$Current, [int]$Total, [string]$Item) {
    $percent = if ($Total -gt 0) { [math]::Min(100, [int](($Current - 1) / $Total * 100)) } else { 0 }
    Write-Progress -Id 1 -ParentId 0 -Activity $Activity -Status "$Current/$Total  $Item" -PercentComplete $percent
}

# Several warnings in one step are kept, not overwritten.
function Set-StepWarning([string]$Message) {
    $script:StepWarning = (@($script:StepWarning, $Message) | Where-Object { $_ }) -join '; '
}

# Runs a native command, streams its output, throws on a non-zero exit code.
# Deliberately a simple function using $args: a param() block would make PowerShell
# try to bind flags like -y or -d (-> -Debug!) to this function instead of passing them on.
function Invoke-Native {
    # Not `$file, $rest = $args`: with one argument $rest becomes a plain string,
    # and splatting a string passes it character by character ("update" -> "u" ...).
    $file = $args[0]
    $rest = @($args | Select-Object -Skip 1)
    $global:LASTEXITCODE = 0
    & $file @rest | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "'$file $($rest -join ' ')' exited with code $LASTEXITCODE" }
}

function Invoke-Step {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][scriptblock]$Action,
        [string]$RequiresTool,
        [switch]$RequiresAdmin
    )
    $script:StepIndex++
    $eventId = $EventIds.StepBase + [array]::IndexOf($AllSteps, $Name) + 1
    $record = {
        param($status, $note, $duration)
        $Results.Add([pscustomobject]@{ Step = $Name; Status = $status; Duration = $duration; Note = $note })
        # Skipped steps only appear in the summary event, so the log isn't flooded every week.
        $level = switch ($status) { 'OK' { 'Information' } 'Warning' { 'Warning' } 'Failed' { 'Error' } default { $null } }
        if ($level) {
            Write-EventEntry $level $eventId ("${Name}: $status after $duration." + $(if ($note) { " $note" } else { '' }))
        }
    }

    Write-Progress -Id 0 -Activity 'Update-Everything' -Status "Step $script:StepIndex of $($AllSteps.Count): $Name" `
        -PercentComplete ([int](($script:StepIndex - 1) / $AllSteps.Count * 100))

    if ($Name -in $Skip)                                       { & $record 'Skipped' 'by -Skip' ''; return }
    if ($RequiresTool -and -not (Test-Tool $RequiresTool))     { & $record 'Skipped' "$RequiresTool not installed" ''; return }
    if ($RequiresAdmin -and -not $IsAdmin)                     { & $record 'Skipped' 'needs admin' ''; return }

    Write-Host "`n==================== $Name ====================" -ForegroundColor Cyan
    $script:StepWarning = $null
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        $note = (& $Action) -join '; '
        $status = if ($script:StepWarning) { 'Warning' } else { 'OK' }
        if ($script:StepWarning) { $note = (@($script:StepWarning, $note) | Where-Object { $_ }) -join '; ' }
    } catch {
        $status = 'Failed'
        $note = $_.Exception.Message
        Write-Host "  FAILED: $note" -ForegroundColor Red
    } finally {
        Write-Progress -Id 1 -Completed
    }
    & $record $status $note ('{0:mm\:ss}' -f $sw.Elapsed)
}

function Get-WingetArgs([string]$Scope) {
    $a = @('upgrade', '--all', '--scope', $Scope, '--silent', '--accept-package-agreements',
           '--accept-source-agreements', '--disable-interactivity')
    if ($IncludeUnknown) { $a += '--include-unknown' }
    $a
}

# Lines winget redraws (spinner frames, progress bars, blank lines) that aren't worth logging.
function Test-WingetNoise([string]$Line) { $Line -match '^\s*[-\\|/]?\s*$' -or $Line -match '[█▒]' }

# Turns winget's output into one result per package: updated, or failed with the reason.
function Get-WingetPackageResults([string[]]$Lines) {
    $pkg = $null
    foreach ($line in $Lines) {
        if ($line -match '^\(\d+/\d+\) Found (.+?) \[(.+?)\] Version (\S+)') {
            if ($pkg) { $pkg }
            $pkg = [pscustomobject]@{ Name = $Matches[1]; Id = $Matches[2]; Version = $Matches[3]; Result = 'no result'; Detail = '' }
        }
        elseif ($pkg -and $pkg.Result -ne 'updated') {
            if ($line -like 'Successfully installed*') { $pkg.Result = 'updated'; $pkg.Detail = '' }
            elseif ($line -match 'fail|not permitted|error|cannot|unable|Installer log') {
                $pkg.Result = 'failed'
                $pkg.Detail = (@($pkg.Detail, $line.Trim()) | Where-Object { $_ }) -join ' '
            }
        }
    }
    if ($pkg) { $pkg }
}

# Writes one event per package and returns the step note.
function Complete-WingetStep([string]$Scope, [string[]]$Lines, [int]$ExitCode) {
    $packages = @(Get-WingetPackageResults $Lines)
    $updated  = @($packages | Where-Object Result -eq 'updated')
    $failed   = @($packages | Where-Object Result -ne 'updated')
    foreach ($p in $updated) {
        Write-EventEntry Information $EventIds.WingetUpdated "winget ($Scope): updated $($p.Name) [$($p.Id)] to $($p.Version)."
    }
    foreach ($p in $failed) {
        Write-EventEntry Warning $EventIds.WingetFailed "winget ($Scope): $($p.Name) [$($p.Id)] $($p.Version) $($p.Result). $($p.Detail)"
    }
    if ($failed) { Set-StepWarning "failed: $($failed.Name -join ', ')" }
    # 0x8A15002B = nothing to update. Other non-zero codes without a failed package are still worth a look.
    elseif ($ExitCode -ne 0 -and $ExitCode -ne 0x8A15002B) {
        Set-StepWarning ('winget exited with 0x{0:X8}, see log' -f $ExitCode)
    }
    if ($packages) { "$($updated.Count) updated, $($failed.Count) failed" } else { 'nothing to update' }
}
#endregion

#region Bootstrap winget
# winget lives in WindowsApps, which isn't always on PATH (e.g. in elevated or older shells).
if (-not (Test-Tool winget)) {
    $wingetPath = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps'
    if (Test-Path (Join-Path $wingetPath 'winget.exe')) {
        $env:PATH = "$wingetPath;$env:PATH"
    } else {
        Write-Host 'winget not found, registering App Installer...' -ForegroundColor Yellow
        try {
            Add-AppxPackage -RegisterByFamilyName -MainPackage Microsoft.DesktopAppInstaller_8wekyb3d8bbwe
            $env:PATH = "$wingetPath;$env:PATH"
        } catch {
            Write-Warning "Could not install winget: $($_.Exception.Message). Install 'App Installer' from the Microsoft Store."
        }
    }
}

# PowerShell 7 must not be upgraded by `winget upgrade --all`: that would replace pwsh.exe while
# this script runs in it. The pin keeps it out; the PowerShell step at the end upgrades it safely.
if ((Test-Tool winget) -and -not (winget pin list --disable-interactivity | Select-String '\sMicrosoft\.PowerShell\s')) {
    winget pin add --id Microsoft.PowerShell --exact --disable-interactivity | Out-Null
}
#endregion

#region Steps
# As admin this pass covers machine-wide installs only: winget refuses to upgrade per-user
# installs from an admin process, so those get their own pass in WinGetUser.
Invoke-Step WinGet -RequiresTool winget {
    $scope = if ($IsAdmin) { 'machine' } else { 'user' }
    # Not `& winget | ForEach-Object`: PowerShell turns off ANSI in the console while a native
    # command runs in a pipeline, so Write-Progress would print its escape codes as text.
    $psi = [Diagnostics.ProcessStartInfo]::new('winget')
    foreach ($a in (Get-WingetArgs $scope)) { $psi.ArgumentList.Add($a) }
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $winget = [Diagnostics.Process]::Start($psi)

    $output = [System.Collections.Generic.List[string]]::new()
    $current = 0; $total = 0; $package = ''
    $phase = 'Checking for updates'
    $phaseTimer = [Diagnostics.Stopwatch]::StartNew()

    # winget prints nothing while piped during a download or install, which can last many minutes.
    $showStatus = {
        $status = "$phase $('{0:mm\:ss}' -f $phaseTimer.Elapsed)"
        $installer = Get-CimInstance Win32_Process -Filter "ParentProcessId=$($winget.Id)" | Select-Object -First 1
        if ($installer) { $status += " ($($installer.Name))" }
        if ($total) { Show-SubProgress 'winget' $current $total "$package - $status" }
        else        { Write-Progress -Id 1 -ParentId 0 -Activity 'winget' -Status $status }
    }

    $read = $winget.StandardOutput.ReadLineAsync()
    while ($true) {
        if (-not $read.Wait(1000)) { & $showStatus; continue }
        $line = $read.Result
        if ($null -eq $line) { break }
        $read = $winget.StandardOutput.ReadLineAsync()

        if (Test-WingetNoise $line) { continue }
        Write-Host $line
        $output.Add($line)

        $newPhase = $null
        if ($line -match '^\((\d+)/(\d+)\) Found (.+?) \[') {
            $current = [int]$Matches[1]; $total = [int]$Matches[2]; $package = $Matches[3]
            $newPhase = 'Preparing'
        }
        elseif ($line -like 'Downloading *')                { $newPhase = 'Downloading' }
        elseif ($line -like 'Extracting archive*')          { $newPhase = 'Extracting' }
        elseif ($line -like 'Starting package uninstall*')  { $newPhase = 'Removing old version' }
        elseif ($line -like 'Starting package install*')    { $newPhase = 'Installing' }
        if ($newPhase) {
            $phase = $newPhase
            $phaseTimer.Restart()
            & $showStatus
        }
    }
    $winget.WaitForExit()
    Complete-WingetStep $scope $output $winget.ExitCode
}

# Per-user installs (e.g. Claude Code, Spotify) through a temporary task that runs with
# normal rights: the only reliable way to drop admin rights from an elevated process.
Invoke-Step WinGetUser -RequiresTool winget {
    if (-not $IsAdmin) { return 'already covered by the WinGet step (not running as admin)' }

    $taskName = 'Update-Everything-WinGetUser'
    $outFile  = Join-Path $env:TEMP "update-everything-winget-user-$PID.txt"
    $cmd = "[Console]::OutputEncoding = [Text.Encoding]::UTF8; " +
           "winget $((Get-WingetArgs 'user') -join ' ') *> '$outFile'; exit `$LASTEXITCODE"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))

    $action    = New-ScheduledTaskAction -Execute $pwshExe -Argument "-NoProfile -WindowStyle Hidden -EncodedCommand $encoded"
    $principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited
    $settings  = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Hours 1) `
                   -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal -Settings $settings -Force | Out-Null
    try {
        Start-ScheduledTask -TaskName $taskName
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while ($true) {
            Start-Sleep -Seconds 2
            Write-Progress -Id 1 -ParentId 0 -Activity 'winget (per-user installs)' -Status ('running {0:mm\:ss}' -f $sw.Elapsed)
            $state = (Get-ScheduledTask -TaskName $taskName).State
            $info  = Get-ScheduledTaskInfo -TaskName $taskName
            # 0x41303 = task has not started yet; give it a minute before treating that as final.
            $notStarted = $info.LastTaskResult -eq 0x41303 -and $sw.Elapsed.TotalSeconds -lt 60
            if ($state -notin 'Running', 'Queued' -and -not $notStarted) { break }
        }
        if ($info.LastTaskResult -eq 0x41303) { throw 'the per-user winget task never started (are you logged in?)' }
        $lines = if (Test-Path $outFile) {
            @(Get-Content $outFile -Encoding utf8 | Where-Object { -not (Test-WingetNoise $_) })
        } else { @() }
        $lines | Out-Host
        # LastTaskResult is unsigned; winget's 0x8A15.... codes overflow [int] unless reinterpreted.
        Complete-WingetStep 'user' $lines ([BitConverter]::ToInt32([BitConverter]::GetBytes([uint32]$info.LastTaskResult), 0))
    } finally {
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
        Remove-Item $outFile -Force -ErrorAction SilentlyContinue
    }
}

Invoke-Step Store -RequiresAdmin {
    Get-CimInstance -Namespace 'root\cimv2\mdm\dmmap' -ClassName 'MDM_EnterpriseModernAppManagement_AppManagement01' |
        Invoke-CimMethod -MethodName UpdateScanMethod | Out-Null
    'update scan triggered, Store downloads in background'
}

Invoke-Step Chocolatey -RequiresTool choco -RequiresAdmin {
    Invoke-Native choco upgrade all -y --no-progress
}

Invoke-Step Scoop -RequiresTool scoop {
    Invoke-Native scoop update            # scoop itself + buckets
    Invoke-Native scoop update '*'
    Invoke-Native scoop cleanup '*'
    Invoke-Native scoop cache rm '*'
}

Invoke-Step Npm -RequiresTool npm {
    Invoke-Native npm update -g
}

Invoke-Step Python -RequiresTool py {
    # Only pip itself and isolated tool installs: blanket-upgrading global packages breaks dependency pins.
    Invoke-Native py -m pip install --upgrade pip --quiet --disable-pip-version-check
    if (Test-Tool pipx) { Invoke-Native pipx upgrade-all }
    if (Test-Tool uv)   { Invoke-Native uv self update; Invoke-Native uv tool upgrade --all }
}

Invoke-Step Rust -RequiresTool rustup {
    Invoke-Native rustup update
    if (Test-Tool cargo-install-update) { Invoke-Native cargo install-update -a }
}

Invoke-Step DotnetTools -RequiresTool dotnet {
    $tools = dotnet tool list -g | Select-Object -Skip 2 | ForEach-Object { ($_ -split '\s+')[0] } | Where-Object { $_ }
    $i = 0
    foreach ($t in $tools) {
        Show-SubProgress 'dotnet tools' (++$i) @($tools).Count $t
        Invoke-Native dotnet tool update -g $t
    }
    "$(@($tools).Count) global tool(s)"
}

Invoke-Step GhExtensions -RequiresTool gh {
    Invoke-Native gh extension upgrade --all
}

Invoke-Step VSCode -RequiresTool code {
    Invoke-Native code --update-extensions
}

Invoke-Step PSModules {
    $modules = @(Get-InstalledModule -ErrorAction SilentlyContinue)
    if ($modules.Count -eq 0) { return 'no PSGallery modules installed' }
    $modules | Update-Module -AcceptLicense -ErrorAction Continue
    "$($modules.Count) module(s)"
}

Invoke-Step WSL -RequiresTool wsl {
    Invoke-Native wsl --update

    $pkgUpgrade = @'
if command -v apt-get >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update && apt-get -y full-upgrade && apt-get -y autoremove
elif command -v pacman >/dev/null 2>&1; then
  pacman -Sy --noconfirm --needed archlinux-keyring && pacman -Su --noconfirm
elif command -v dnf >/dev/null 2>&1; then
  dnf -y upgrade
elif command -v zypper >/dev/null 2>&1; then
  zypper -n refresh && zypper -n update
elif command -v apk >/dev/null 2>&1; then
  apk update && apk upgrade
else
  echo "no known package manager"
fi
'@
    # Homebrew on Linux must run as the normal user, never as root.
    $brewUpgrade = @'
b=$(command -v brew || echo /home/linuxbrew/.linuxbrew/bin/brew)
if [ -x "$b" ]; then "$b" update && "$b" upgrade && "$b" cleanup; fi
'@

    $distros = (wsl -l -q) -replace "`0", '' | ForEach-Object { $_.Trim() } |
        Where-Object { $_ -and $_ -notlike 'docker-desktop*' }
    $failed = @()
    $i = 0
    foreach ($d in $distros) {
        Show-SubProgress 'WSL distros' (++$i) @($distros).Count $d
        Write-Host "--- $d ---" -ForegroundColor DarkCyan
        try {
            Invoke-Native wsl -d $d -u root --exec sh -c ($pkgUpgrade -replace "`r", '')
            Invoke-Native wsl -d $d --exec sh -c ($brewUpgrade -replace "`r", '')
            Write-EventEntry Information $EventIds.DistroUpdated "WSL: $d updated."
        } catch {
            Write-Host "  $d failed: $($_.Exception.Message)" -ForegroundColor Red
            Write-EventEntry Warning $EventIds.DistroFailed "WSL: $d failed: $($_.Exception.Message)"
            $failed += $d
        }
    }
    if ($failed) { Set-StepWarning "failed: $($failed -join ', ')" }
    "distros: $($distros -join ', ')"
}

Invoke-Step GitRepos -RequiresTool git {
    $repos = foreach ($root in $RepoRoots) {
        if (Test-Path $root) {
            Get-ChildItem $root -Directory -Recurse -Depth $RepoDepth -Filter .git -Force -ErrorAction SilentlyContinue |
                ForEach-Object { $_.Parent.FullName }
        }
    }
    # Dependency folders can contain git clones made by package managers (e.g. composer
    # "source" installs); those aren't your repos.
    $repos = @($repos | Where-Object { $_ -notmatch '\\(vendor|node_modules)\\' } | Sort-Object -Unique)

    $i = 0
    $table = foreach ($r in $repos) {
        Show-SubProgress 'Git repos' (++$i) $repos.Count (Split-Path $r -Leaf)
        $branch = $null
        $result = try {
            $branch = git -C $r symbolic-ref --short -q HEAD
            if (-not $branch) { 'skipped: detached HEAD' }
            else {
                $upstream = git -C $r rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>$null
                if (-not $upstream) { 'skipped: no upstream' }
                else {
                    # Keep git's own message: "could not read Username" and "repository not found" need different fixes.
                    $fetchOut = git -C $r fetch --all --prune --quiet 2>&1
                    if ($LASTEXITCODE -ne 0) {
                        $reason = @($fetchOut | ForEach-Object { "$_" } | Where-Object { $_ -match 'fatal|error' }) | Select-Object -Last 1
                        throw "fetch failed: $(if ($reason) { $reason -replace '^(fatal|error):\s*', '' } else { 'auth/network?' })"
                    }
                    if (git -C $r status --porcelain --untracked-files=no) { 'fetched only: uncommitted changes' }
                    else {
                        $before = git -C $r rev-parse HEAD
                        git -C $r merge --ff-only --quiet '@{u}' 2>&1 | Out-Null
                        if ($LASTEXITCODE -ne 0) { 'fetched only: diverged from upstream' }
                        else {
                            $n = git -C $r rev-list --count "$before..HEAD"
                            if ([int]$n -gt 0) { "updated: $n new commit(s)" } else { 'up to date' }
                        }
                    }
                }
            }
        } catch { "FAILED: $($_.Exception.Message)" }
        [pscustomobject]@{ Repo = $r; Branch = $branch; Result = $result }
    }
    $table | Format-Table -AutoSize | Out-Host

    foreach ($t in $table) {
        if ($t.Result -like 'FAILED*')  { Write-EventEntry Warning $EventIds.RepoFailed "Git: $($t.Repo) ($($t.Branch)) $($t.Result)" }
        if ($t.Result -like 'updated*') { Write-EventEntry Information $EventIds.RepoUpdated "Git: $($t.Repo) ($($t.Branch)) $($t.Result)" }
    }
    $failed = @($table | Where-Object Result -like 'FAILED*')
    if ($failed) { Set-StepWarning "$($failed.Count) repo(s) failed: $(($failed.Repo | Split-Path -Leaf) -join ', ')" }
    $updated = @($table | Where-Object Result -like 'updated*').Count
    "$($repos.Count) repos, $updated updated"
}

Invoke-Step Defender -RequiresAdmin {
    Update-MpSignature
}

Invoke-Step WindowsUpdate -RequiresAdmin {
    # PSWindowsUpdate is a Windows PowerShell module, so run it in powershell.exe (5.1).
    $wu = @'
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
if (-not (Get-Module -ListAvailable PSWindowsUpdate)) {
    Write-Host 'Installing PSWindowsUpdate module...'
    if (-not (Get-PackageProvider -ListAvailable -Name NuGet -ErrorAction SilentlyContinue)) {
        Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force -Scope CurrentUser | Out-Null
    }
    Install-Module PSWindowsUpdate -Scope CurrentUser -Force
}
Import-Module PSWindowsUpdate
Install-WindowsUpdate -AcceptAll -IgnoreReboot | Format-Table -AutoSize
'@
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($wu))
    Invoke-Native powershell.exe -NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded
}

# Upgrades PowerShell 7 itself. Its installer closes every running pwsh.exe (this script, your
# terminals), so a helper in Windows PowerShell 5.1 waits until they are all closed, then installs.
# It runs as its own scheduled task so it outlives this script, and removes the task when done.
Invoke-Step PowerShell -RequiresTool winget -RequiresAdmin {
    $taskName = 'Update-Everything-PowerShell'
    $row = winget upgrade --include-pinned --accept-source-agreements --disable-interactivity |
        Select-String '\sMicrosoft\.PowerShell\s' | Select-Object -First 1
    if (-not $row) { return "up to date ($($PSVersionTable.PSVersion))" }
    $cols = "$row".Trim() -split '\s+'
    $newVersion = $cols[[array]::IndexOf($cols, 'Microsoft.PowerShell') + 2]

    $existing = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    if ($existing -and $existing.State -eq 'Running') { return "update to $newVersion already waiting from an earlier run" }

    $helper = @'
param([string]$LogFile, [int]$MaxWaitHours = 12)
$ErrorActionPreference = 'Stop'
function Write-Result([string]$Type, [int]$Id, [string]$Message) {
    Add-Content -Path $LogFile -Value "$(Get-Date -Format s)  $Message" -Encoding UTF8
    try { Write-EventLog -LogName Application -Source 'Update-Everything' -EntryType $Type -EventId $Id -Message ($Message + "`r`n`r`nLog: " + $LogFile) } catch { }
}
try {
    Add-Content -Path $LogFile -Value "$(Get-Date -Format s)  Waiting until all PowerShell 7 (pwsh.exe) windows are closed..." -Encoding UTF8
    $deadline = (Get-Date).AddHours($MaxWaitHours)
    while (Get-Process pwsh -ErrorAction SilentlyContinue) {
        if ((Get-Date) -gt $deadline) {
            Write-Result Warning 1232 "PowerShell 7 update postponed: PowerShell 7 windows stayed open for $MaxWaitHours hours. The next run tries again."
            exit 1
        }
        Start-Sleep -Seconds 60
    }
    $winget = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe'
    if (-not (Test-Path $winget)) { $winget = 'winget' }
    $out = & $winget upgrade --id Microsoft.PowerShell --exact --include-pinned --silent `
        --accept-package-agreements --accept-source-agreements --disable-interactivity 2>&1 | Out-String
    $code = $LASTEXITCODE
    Add-Content -Path $LogFile -Value $out -Encoding UTF8
    $version = (Get-Item "$env:ProgramFiles\PowerShell\7\pwsh.exe").VersionInfo.ProductVersion
    if ($code -eq 0) { Write-Result Information 1231 "PowerShell 7 updated, now $version." }
    else { Write-Result Warning 1232 ("PowerShell 7 update failed (winget exit 0x" + $code.ToString('X8') + "), still $version.`r`n" + $out) }
} catch {
    Write-Result Warning 1232 "PowerShell 7 update failed: $($_.Exception.Message)"
} finally {
    Unregister-ScheduledTask -TaskName 'Update-Everything-PowerShell' -Confirm:$false -ErrorAction SilentlyContinue
}
'@
    $helperPath = Join-Path $env:LOCALAPPDATA 'Update-Everything\Upgrade-PowerShell.ps1'
    Set-Content -Path $helperPath -Value $helper -Encoding utf8BOM
    $helperLog = Join-Path $logDir ("powershell-upgrade-{0:yyyyMMdd-HHmmss}.log" -f (Get-Date))

    $action    = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" `
                   -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$helperPath`" -LogFile `"$helperLog`""
    $principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Highest
    $settings  = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Hours 13) `
                   -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal -Settings $settings -Force | Out-Null
    Start-ScheduledTask -TaskName $taskName

    $msg = "PowerShell 7 update to $newVersion scheduled: it installs as soon as all PowerShell 7 windows are closed (waits up to 12 h)."
    Write-EventEntry Information $EventIds.PwshScheduled $msg
    "update to $newVersion installs once all PowerShell 7 windows are closed"
}
#endregion

#region Summary
Write-Progress -Id 0 -Completed
Write-Host "`n==================== Summary ====================" -ForegroundColor Cyan
$Results | Format-Table -AutoSize -Wrap | Out-Host

$exitCode = if ($Results.Status -contains 'Failed') { 2 } elseif ($Results.Status -contains 'Warning') { 1 } else { 0 }
$verdict  = @('all OK', 'finished with warnings', 'finished with failed steps')[$exitCode]
$level    = @('Information', 'Warning', 'Error')[$exitCode]
$table    = $Results | Format-Table -AutoSize -Wrap | Out-String -Width 200
Write-EventEntry $level $EventIds.RunEnd "Run $verdict (exit code $exitCode).`r`n$table"

$rebootKeys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired',
              'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
if ($rebootKeys | Where-Object { Test-Path $_ }) {
    Write-Host 'A reboot is required to finish installing updates.' -ForegroundColor Yellow
    Write-EventEntry Warning $EventIds.RebootRequired 'A reboot is required to finish installing updates.'
}
Write-Host "Result: $verdict (exit code $exitCode)" -ForegroundColor $(@('Green', 'Yellow', 'Red')[$exitCode])
Write-Host "Log: $logFile" -ForegroundColor DarkGray
Stop-Transcript | Out-Null
exit $exitCode
#endregion
