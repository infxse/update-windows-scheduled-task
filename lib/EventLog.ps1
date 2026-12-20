# Windows Event Log output and the "stop everything" path.
# Uses from the main script: $script:logFile, $script:TranscriptOn.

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
