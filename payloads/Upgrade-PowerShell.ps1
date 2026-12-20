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
