#Requires -Version 7.0
<#
.SYNOPSIS
    Updates everything on this machine in one go: programs, package managers, dev tools,
    WSL distros, git repos, Defender signatures and Windows Update.

.DESCRIPTION
    Each step only runs when its tool is installed. A failing step never aborts the run;
    everything is summarised in a table at the end and logged to
    %LOCALAPPDATA%\Update-Everything\logs.

    Steps (names usable with -Skip):
      WinGet, Store, Chocolatey, Scoop, Npm, Python, Rust, DotnetTools, GhExtensions,
      VSCode, PSModules, WSL, GitRepos, Defender, WindowsUpdate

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
    [switch]$IncludeUnknown,   # winget: also upgrade apps whose installed version is unknown
    [switch]$NoElevate,        # run without admin; admin-only steps are skipped
    [switch]$RegisterTask
)

$ErrorActionPreference = 'Stop'

$AllSteps = 'WinGet', 'Store', 'Chocolatey', 'Scoop', 'Npm', 'Python', 'Rust', 'DotnetTools',
            'GhExtensions', 'VSCode', 'PSModules', 'WSL', 'GitRepos', 'Defender', 'WindowsUpdate'
$Skip = $Skip | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ }
foreach ($s in $Skip) {
    if ($s -notin $AllSteps) { throw "Unknown step '$s'. Valid: $($AllSteps -join ', ')" }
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
    Start-Process -FilePath (Get-Process -Id $PID).Path -Verb RunAs `
        -ArgumentList '-NoProfile', '-NoExit', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded
    return
}
#endregion

#region Scheduled task
if ($RegisterTask) {
    if (-not $IsAdmin) { throw '-RegisterTask needs admin rights.' }
    $pwshExe = (Get-Process -Id $PID).Path
    $action    = New-ScheduledTaskAction -Execute $pwshExe `
                   -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    $trigger   = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At 12:00
    $principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Highest
    $settings  = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 4)
    Register-ScheduledTask -TaskName 'Update-Everything' -Action $action -Trigger $trigger `
        -Principal $principal -Settings $settings -Force | Out-Null
    Write-Host "Scheduled task 'Update-Everything' registered (Sundays 12:00, runs when you're logged in)." -ForegroundColor Green
    return
}
#endregion

#region Logging
$logDir = Join-Path $env:LOCALAPPDATA 'Update-Everything\logs'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
Get-ChildItem $logDir -Filter *.log | Sort-Object LastWriteTime -Descending | Select-Object -Skip 20 | Remove-Item -Force
$logFile = Join-Path $logDir ("update-{0:yyyyMMdd-HHmmss}.log" -f (Get-Date))
Start-Transcript -Path $logFile | Out-Null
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

function ConvertTo-Bytes([double]$Value, [string]$Unit) {
    $Value * @{ KB = 1KB; MB = 1MB; GB = 1GB }[$Unit]
}

function Set-StepWarning([string]$Message) { $script:StepWarning = $Message }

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
    $record = { param($status, $note, $duration) $Results.Add([pscustomobject]@{
        Step = $Name; Status = $status; Duration = $duration; Note = $note }) }

    $script:StepIndex++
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
        Write-Progress -Id 2 -Completed
        Write-Progress -Id 1 -Completed
    }
    & $record $status $note ('{0:mm\:ss}' -f $sw.Elapsed)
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
#endregion

#region Steps
Invoke-Step WinGet -RequiresTool winget {
    $wingetArgs = @('upgrade', '--all', '--silent', '--accept-package-agreements',
                    '--accept-source-agreements', '--disable-interactivity')
    if ($IncludeUnknown) { $wingetArgs += '--include-unknown' }
    $global:LASTEXITCODE = 0
    # Read winget's output line by line to drive the progress bars:
    #   "(16/44) Found Spotify [Spotify.Spotify] Version ..."  -> package bar
    #   "  ████▒▒▒▒  45.0 MB / 120 MB"                         -> download bar
    & winget @wingetArgs | ForEach-Object {
        foreach ($line in ($_ -split "`r")) {
            if ($line -match '^\((\d+)/(\d+)\) Found (.+?) \[') {
                Write-Progress -Id 2 -Completed
                Show-SubProgress 'winget' $Matches[1] $Matches[2] $Matches[3]
            }
            elseif ($line -match '([\d.]+)\s*(KB|MB|GB)\s*/\s*([\d.]+)\s*(KB|MB|GB)') {
                $done  = ConvertTo-Bytes $Matches[1] $Matches[2]
                $total = ConvertTo-Bytes $Matches[3] $Matches[4]
                if ($total -gt 0) {
                    Write-Progress -Id 2 -ParentId 1 -Activity 'Download' -Status $line.Trim(' █▒') `
                        -PercentComplete ([math]::Min(100, [int]($done / $total * 100)))
                }
                continue   # don't flood the console/log with every bar redraw
            }
            # Skip winget's spinner frames and empty redraws.
            if ($line -match '^\s*[-\\|/]?\s*$' -or $line -match '[█▒]') { continue }
            Write-Host $line
        }
    }
    # winget returns non-zero if any single package failed; the rest still got updated.
    if ($LASTEXITCODE -ne 0) { Set-StepWarning ('some packages failed (exit 0x{0:X8}), see log' -f $LASTEXITCODE) }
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
        } catch {
            Write-Host "  $d failed: $($_.Exception.Message)" -ForegroundColor Red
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
                    git -C $r fetch --all --prune --quiet 2>&1 | Out-Null
                    if ($LASTEXITCODE -ne 0) { throw 'fetch failed (auth/network?)' }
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

    $failed = @($table | Where-Object Result -like 'FAILED*')
    if ($failed) { Set-StepWarning "$($failed.Count) repo(s) failed" }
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
#endregion

#region Summary
Write-Progress -Id 0 -Completed
Write-Host "`n==================== Summary ====================" -ForegroundColor Cyan
$Results | Format-Table -AutoSize -Wrap | Out-Host

$rebootKeys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired',
              'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
if ($rebootKeys | Where-Object { Test-Path $_ }) {
    Write-Host 'A reboot is required to finish installing updates.' -ForegroundColor Yellow
}
Write-Host "Log: $logFile" -ForegroundColor DarkGray
Stop-Transcript | Out-Null
#endregion
