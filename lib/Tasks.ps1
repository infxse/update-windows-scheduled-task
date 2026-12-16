# Elevation and scheduled tasks.
# Uses from the main script: $pwshExe.

# For -EncodedCommand, which avoids all quoting problems.
function ConvertTo-EncodedCommand([string]$Command) {
    [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Command))
}

function ConvertTo-ArgLiteral($v) {
    if ($v -is [switch] -or $v -is [bool]) { return "`$$([bool]$v)" }
    if ($v -is [int]) { return "$v" }
    $items = @($v) | ForEach-Object { "'" + ("$_" -replace "'", "''") + "'" }
    return '@(' + ($items -join ',') + ')'
}

# Starts the script again in an elevated window with the same parameters. Both arguments come from
# the caller: in here, $PSCommandPath and $PSBoundParameters would mean this file and this function.
function Restart-Elevated([string]$ScriptPath, [System.Collections.IDictionary]$BoundParameters) {
    $argList = $BoundParameters.GetEnumerator() | ForEach-Object { "-$($_.Key):$(ConvertTo-ArgLiteral $_.Value)" }
    $encoded = ConvertTo-EncodedCommand "& '$($ScriptPath -replace "'", "''")' $($argList -join ' ')"
    Write-Host 'Restarting as administrator...' -ForegroundColor Yellow
    try {
        Start-Process -FilePath $pwshExe -Verb RunAs `
            -ArgumentList '-NoProfile', '-NoExit', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded
    } catch {
        Stop-Critical "Could not restart as administrator (UAC declined?): $($_.Exception.Message)"
    }
}

# Registers (or replaces) a task that runs as the current user while logged in.
function Register-UserTask {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Execute,
        [Parameter(Mandatory)][string]$Argument,
        [Parameter(Mandatory)][ValidateSet('Limited', 'Highest')][string]$RunLevel,
        [Parameter(Mandatory)]$Settings,
        $Trigger
    )
    $task = @{
        TaskName  = $Name
        Action    = New-ScheduledTaskAction -Execute $Execute -Argument $Argument
        Principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel $RunLevel
        Settings  = $Settings
    }
    if ($Trigger) { $task.Trigger = $Trigger }
    Register-ScheduledTask @task -Force | Out-Null
}

# Settings for the temporary helper tasks, which must also run on battery.
function New-HelperTaskSettings([int]$MaxHours) {
    New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Hours $MaxHours) `
        -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
}

# The weekly run (-RegisterTask).
function Register-WeeklyTask([string]$ScriptPath) {
    $trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At 12:00
    # Without a UTC offset the time stays 12:00 local across daylight saving changes.
    $trigger.StartBoundary = (Get-Date -Hour 12 -Minute 0 -Second 0).ToString('yyyy-MM-ddTHH:mm:ss')
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 4)
    Register-UserTask -Name 'Update-Everything' -Execute $pwshExe -RunLevel Highest -Settings $settings -Trigger $trigger `
        -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$ScriptPath`""
    Write-Host "Scheduled task 'Update-Everything' registered (Sundays 12:00, runs when you're logged in)." -ForegroundColor Green
}
