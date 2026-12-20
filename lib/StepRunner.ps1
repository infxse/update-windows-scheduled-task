# Runs the update steps and collects their results.
# Uses from the main script: $AllSteps, $Skip, $IsAdmin.

$Results = [System.Collections.Generic.List[object]]::new()
$script:StepWarning = $null
$script:StepIndex = 0

function Test-Tool([string]$Name) { [bool](Get-Command $Name -ErrorAction SilentlyContinue) }

# Second progress bar, shown under the overall one (e.g. "winget 16/44: Spotify").
function Show-SubProgress([string]$Activity, [int]$Current, [int]$Total, [string]$Item) {
    $percent = if ($Total -gt 0) { [math]::Min(100, [int](($Current - 1) / $Total * 100)) } else { 0 }
    Write-Progress -Id 1 -ParentId 0 -Activity $Activity -Status "$Current/$Total  $Item" -PercentComplete $percent
}

# Joins the non-empty parts.
function Join-Note([string[]]$Parts) { ($Parts | Where-Object { $_ }) -join '; ' }

# Several warnings in one step are kept, not overwritten.
function Set-StepWarning([string]$Message) {
    $script:StepWarning = Join-Note $script:StepWarning, $Message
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

function Add-StepResult([string]$Name, [string]$Status, [string]$Note, [string]$Duration) {
    $Results.Add([pscustomobject]@{ Step = $Name; Status = $Status; Duration = $Duration; Note = $Note })
    # Skipped steps only appear in the summary event, so the log isn't flooded every week.
    $level = switch ($Status) { 'OK' { 'Information' } 'Warning' { 'Warning' } 'Failed' { 'Error' } default { $null } }
    if ($level) {
        $eventId = $EventIds.StepBase + [array]::IndexOf($AllSteps, $Name) + 1
        Write-EventEntry $level $eventId ("${Name}: $Status after $Duration." + $(if ($Note) { " $Note" } else { '' }))
    }
}

function Invoke-Step {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][scriptblock]$Action,
        [string]$RequiresTool,
        [switch]$RequiresAdmin
    )
    $script:StepIndex++
    Write-Progress -Id 0 -Activity 'Update-Everything' -Status "Step $script:StepIndex of $($AllSteps.Count): $Name" `
        -PercentComplete ([int](($script:StepIndex - 1) / $AllSteps.Count * 100))

    $skipReason =
        if ($Name -in $Skip)                                       { 'by -Skip' }
        elseif ($RequiresTool -and -not (Test-Tool $RequiresTool)) { "$RequiresTool not installed" }
        elseif ($RequiresAdmin -and -not $IsAdmin)                 { 'needs admin' }
    if ($skipReason) { Add-StepResult $Name 'Skipped' $skipReason; return }

    Write-Host "`n==================== $Name ====================" -ForegroundColor Cyan
    $script:StepWarning = $null
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        $note = (& $Action) -join '; '
        $status = if ($script:StepWarning) { 'Warning' } else { 'OK' }
        $note = Join-Note $script:StepWarning, $note
    } catch {
        $status = 'Failed'
        $note = $_.Exception.Message
        Write-Host "  FAILED: $note" -ForegroundColor Red
    } finally {
        Write-Progress -Id 1 -Completed
    }
    Add-StepResult $Name $status $note ('{0:mm\:ss}' -f $sw.Elapsed)
}
