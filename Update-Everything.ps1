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

# Anything that escapes the per-step error handling ends up here.
trap {
    Write-Host "UNEXPECTED ERROR: $($_.Exception.Message)" -ForegroundColor Red
    # Missing when loading lib\ is what failed.
    if (Get-Command Write-EventEntry -ErrorAction SilentlyContinue) {
        Write-EventEntry Error $EventIds.Unhandled "Run stopped by an unexpected error: $($_.Exception.Message)`r`n$($_.ScriptStackTrace)"
    }
    if ($script:TranscriptOn) { Stop-Transcript | Out-Null }
    exit 3
}

#region Load lib and payloads
# All of it up front: the GitRepos step may update this very repo in the middle of a run.
foreach ($lib in 'EventLog', 'Tasks', 'Preflight', 'StepRunner', 'Winget', 'GitRepos', 'Wsl', 'PowerShellUpdate') {
    . (Join-Path $PSScriptRoot "lib\$lib.ps1")
}
# Scripts that run elsewhere: in Windows PowerShell 5.1 or inside a WSL distro.
$Payloads = @{}
foreach ($file in 'Install-WindowsUpdates.ps1', 'Upgrade-PowerShell.ps1', 'upgrade-distro.sh', 'upgrade-brew.sh') {
    $Payloads[$file] = (Get-Content (Join-Path $PSScriptRoot "payloads\$file") -Raw).TrimEnd()
}
#endregion

#region Parameters, elevation, -RegisterTask
$AllSteps = 'WinGet', 'WinGetUser', 'Store', 'Chocolatey', 'Scoop', 'Npm', 'Python', 'Rust', 'DotnetTools',
            'GhExtensions', 'VSCode', 'PSModules', 'WSL', 'GitRepos', 'Defender', 'WindowsUpdate', 'PowerShell'
$Skip = $Skip | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ }
foreach ($s in $Skip) {
    if ($s -notin $AllSteps) { Stop-Critical "Unknown step '$s' in -Skip. Valid: $($AllSteps -join ', ')" }
}

$IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).
    IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

if (-not $IsAdmin -and -not $NoElevate) {
    Restart-Elevated $PSCommandPath $PSBoundParameters
    return
}

if ($RegisterTask) {
    if (-not $IsAdmin) { Stop-Critical '-RegisterTask needs admin rights.' }
    Initialize-EventSource
    Register-WeeklyTask $PSCommandPath
    return
}
#endregion

#region Logging
Initialize-EventSource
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

Write-EventEntry Information $EventIds.RunStart ("Run started as $env:USERNAME (admin: $IsAdmin)." +
    $(if ($Skip) { " Skipped with -Skip: $($Skip -join ', ')." } else { '' }))
#endregion

#region Preflight and environment
Assert-FreeSpace $MinFreeGB
if (-not $AllowBattery) { Assert-NotOnBattery }
Assert-Online

# Git must never block waiting for a password prompt.
$env:GIT_TERMINAL_PROMPT = '0'
$env:GCM_INTERACTIVE = 'never'
# Makes `wsl -l` print UTF-8 instead of UTF-16.
$env:WSL_UTF8 = '1'
# winget writes UTF-8; without this, package names and its progress bar characters get garbled when piped.
[Console]::OutputEncoding = [Text.Encoding]::UTF8

Initialize-Winget
#endregion

#region Steps
# As admin this pass covers machine-wide installs only: winget refuses to upgrade per-user
# installs from an admin process, so those get their own pass in WinGetUser.
Invoke-Step WinGet -RequiresTool winget {
    Update-WingetPackages $(if ($IsAdmin) { 'machine' } else { 'user' })
}

# Per-user installs (e.g. Claude Code, Spotify).
Invoke-Step WinGetUser -RequiresTool winget {
    if (-not $IsAdmin) { return 'already covered by the WinGet step (not running as admin)' }
    Update-WingetUserPackages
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
    $tools = @(dotnet tool list -g | Select-Object -Skip 2 | ForEach-Object { ($_ -split '\s+')[0] } | Where-Object { $_ })
    $i = 0
    foreach ($t in $tools) {
        Show-SubProgress 'dotnet tools' (++$i) $tools.Count $t
        Invoke-Native dotnet tool update -g $t
    }
    "$($tools.Count) global tool(s)"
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
    Update-WslDistros $Payloads['upgrade-distro.sh'] $Payloads['upgrade-brew.sh']
}

Invoke-Step GitRepos -RequiresTool git {
    Update-GitRepos $RepoRoots $RepoDepth
}

Invoke-Step Defender -RequiresAdmin {
    Update-MpSignature
}

Invoke-Step WindowsUpdate -RequiresAdmin {
    # PSWindowsUpdate is a Windows PowerShell module, so run it in powershell.exe (5.1).
    $encoded = ConvertTo-EncodedCommand $Payloads['Install-WindowsUpdates.ps1']
    Invoke-Native powershell.exe -NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded
}

Invoke-Step PowerShell -RequiresTool winget -RequiresAdmin {
    Start-PowerShellUpdate $Payloads['Upgrade-PowerShell.ps1']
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
Write-Host "Log: $script:logFile" -ForegroundColor DarkGray
Stop-Transcript | Out-Null
exit $exitCode
#endregion
