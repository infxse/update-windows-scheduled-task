# winget: setup, running upgrades and reading their output.
# Uses from the main script: $IncludeUnknown, $pwshExe.

# winget lives in WindowsApps, which isn't always on PATH (e.g. in elevated or older shells).
function Initialize-Winget {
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

# Runs `winget upgrade --all` with the rights of this process, showing live progress.
function Update-WingetPackages([string]$Scope) {
    # Not `& winget | ForEach-Object`: PowerShell turns off ANSI in the console while a native
    # command runs in a pipeline, so Write-Progress would print its escape codes as text.
    $psi = [Diagnostics.ProcessStartInfo]::new('winget')
    foreach ($a in (Get-WingetArgs $Scope)) { $psi.ArgumentList.Add($a) }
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
    Complete-WingetStep $Scope $output $winget.ExitCode
}

# Upgrades per-user installs through a temporary task that runs with normal rights: the only
# reliable way to drop admin rights from an elevated process.
function Update-WingetUserPackages {
    $notStartedCode = 0x41303   # task result for "has not run yet"
    $taskName = 'Update-Everything-WinGetUser'
    $outFile  = Join-Path $env:TEMP "update-everything-winget-user-$PID.txt"
    $cmd = "[Console]::OutputEncoding = [Text.Encoding]::UTF8; " +
           "winget $((Get-WingetArgs 'user') -join ' ') *> '$outFile'; exit `$LASTEXITCODE"

    Register-UserTask -Name $taskName -Execute $pwshExe -RunLevel Limited -Settings (New-HelperTaskSettings -MaxHours 1) `
        -Argument "-NoProfile -WindowStyle Hidden -EncodedCommand $(ConvertTo-EncodedCommand $cmd)"
    try {
        Start-ScheduledTask -TaskName $taskName
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while ($true) {
            Start-Sleep -Seconds 2
            Write-Progress -Id 1 -ParentId 0 -Activity 'winget (per-user installs)' -Status ('running {0:mm\:ss}' -f $sw.Elapsed)
            $state = (Get-ScheduledTask -TaskName $taskName).State
            $info  = Get-ScheduledTaskInfo -TaskName $taskName
            # Give the task a minute to start before treating "has not run yet" as final.
            $notStarted = $info.LastTaskResult -eq $notStartedCode -and $sw.Elapsed.TotalSeconds -lt 60
            if ($state -notin 'Running', 'Queued' -and -not $notStarted) { break }
        }
        if ($info.LastTaskResult -eq $notStartedCode) { throw 'the per-user winget task never started (are you logged in?)' }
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
