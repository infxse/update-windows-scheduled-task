# Updates the packages inside every WSL distro.

function Update-WslDistros([string]$DistroScript, [string]$BrewScript) {
    $distros = (wsl -l -q) -replace "`0", '' | ForEach-Object { $_.Trim() } |
        Where-Object { $_ -and $_ -notlike 'docker-desktop*' }
    $failed = @()
    $i = 0
    foreach ($d in $distros) {
        Show-SubProgress 'WSL distros' (++$i) @($distros).Count $d
        Write-Host "--- $d ---" -ForegroundColor DarkCyan
        try {
            Invoke-Native wsl -d $d -u root --exec sh -c ($DistroScript -replace "`r", '')
            # Homebrew on Linux must run as the normal user, never as root.
            Invoke-Native wsl -d $d --exec sh -c ($BrewScript -replace "`r", '')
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
