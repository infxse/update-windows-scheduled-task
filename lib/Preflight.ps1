# Problems that make the whole run pointless or risky: each is logged as critical and stops the script.

function Assert-FreeSpace([int]$MinFreeGB) {
    $freeGB = [math]::Round((Get-PSDrive ($env:SystemDrive.TrimEnd(':'))).Free / 1GB, 1)
    if ($freeGB -lt $MinFreeGB) {
        Stop-Critical "Only $freeGB GB free on $env:SystemDrive (minimum $MinFreeGB GB). Free up space or lower -MinFreeGB."
    }
}

function Assert-NotOnBattery {
    $battery = Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($battery -and $battery.BatteryStatus -eq 1) {   # 1 = discharging
        Stop-Critical "Running on battery ($($battery.EstimatedChargeRemaining)%). An installer cut off by a dead battery can break the app; plug in or pass -AllowBattery."
    }
}

# Right after wake-up or logon the network can take a moment, so retry before giving up.
function Assert-Online {
    foreach ($attempt in 1..3) {
        try {
            Invoke-WebRequest 'http://www.msftconnecttest.com/connecttest.txt' -TimeoutSec 10 -UseBasicParsing | Out-Null
            return
        } catch {
            if ($attempt -lt 3) {
                Write-Host "No internet yet (attempt $attempt/3), retrying in 30 s..." -ForegroundColor Yellow
                Start-Sleep -Seconds 30
            }
        }
    }
    Stop-Critical 'No internet connection (checked 3 times over about a minute).'
}
