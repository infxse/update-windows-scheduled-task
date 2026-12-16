# Upgrades PowerShell 7 itself. Its installer closes every running pwsh.exe (this script, your
# terminals), so a helper in Windows PowerShell 5.1 waits until they are all closed, then installs.
# It runs as its own scheduled task so it outlives this script, and removes the task when done.
# Uses from the main script: $logDir.

function Start-PowerShellUpdate([string]$HelperScript) {
    $taskName = 'Update-Everything-PowerShell'
    $row = winget upgrade --include-pinned --accept-source-agreements --disable-interactivity |
        Select-String '\sMicrosoft\.PowerShell\s' | Select-Object -First 1
    if (-not $row) { return "up to date ($($PSVersionTable.PSVersion))" }
    $cols = "$row".Trim() -split '\s+'
    $newVersion = $cols[[array]::IndexOf($cols, 'Microsoft.PowerShell') + 2]

    $existing = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    if ($existing -and $existing.State -eq 'Running') { return "update to $newVersion already waiting from an earlier run" }

    # A copy outside the repo, because the helper may still be waiting when the repo changes.
    $helperPath = Join-Path $env:LOCALAPPDATA 'Update-Everything\Upgrade-PowerShell.ps1'
    Set-Content -Path $helperPath -Value $HelperScript -Encoding utf8BOM
    $helperLog = Join-Path $logDir ("powershell-upgrade-{0:yyyyMMdd-HHmmss}.log" -f (Get-Date))

    Register-UserTask -Name $taskName -RunLevel Highest -Settings (New-HelperTaskSettings -MaxHours 13) `
        -Execute "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" `
        -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$helperPath`" -LogFile `"$helperLog`""
    Start-ScheduledTask -TaskName $taskName

    Write-EventEntry Information $EventIds.PwshScheduled "PowerShell 7 update to $newVersion scheduled: it installs as soon as all PowerShell 7 windows are closed (waits up to 12 h)."
    "update to $newVersion installs once all PowerShell 7 windows are closed"
}
