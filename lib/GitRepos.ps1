# Fetches and fast-forwards git repos; never touches repos with local changes.

function Find-GitRepos([string[]]$Roots, [int]$Depth) {
    $repos = foreach ($root in $Roots) {
        if (Test-Path $root) {
            Get-ChildItem $root -Directory -Recurse -Depth $Depth -Filter .git -Force -ErrorAction SilentlyContinue |
                ForEach-Object { $_.Parent.FullName }
        }
    }
    # Dependency folders can contain git clones made by package managers (e.g. composer
    # "source" installs); those aren't your repos.
    $repos | Where-Object { $_ -notmatch '\\(vendor|node_modules)\\' } | Sort-Object -Unique
}

# Returns what happened as text; throws when the fetch fails.
function Update-GitRepo([string]$Path, [string]$Branch) {
    if (-not $Branch) { return 'skipped: detached HEAD' }

    $upstream = git -C $Path rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>$null
    if (-not $upstream) { return 'skipped: no upstream' }

    # Keep git's own message: "could not read Username" and "repository not found" need different fixes.
    $fetchOut = git -C $Path fetch --all --prune --quiet 2>&1
    if ($LASTEXITCODE -ne 0) {
        $reason = @($fetchOut | ForEach-Object { "$_" } | Where-Object { $_ -match 'fatal|error' }) | Select-Object -Last 1
        throw "fetch failed: $(if ($reason) { $reason -replace '^(fatal|error):\s*', '' } else { 'auth/network?' })"
    }
    if (git -C $Path status --porcelain --untracked-files=no) { return 'fetched only: uncommitted changes' }

    $before = git -C $Path rev-parse HEAD
    git -C $Path merge --ff-only --quiet '@{u}' 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { return 'fetched only: diverged from upstream' }

    $n = git -C $Path rev-list --count "$before..HEAD"
    if ([int]$n -gt 0) { "updated: $n new commit(s)" } else { 'up to date' }
}

function Update-GitRepos([string[]]$Roots, [int]$Depth) {
    $repos = @(Find-GitRepos $Roots $Depth)
    $i = 0
    $table = foreach ($r in $repos) {
        Show-SubProgress 'Git repos' (++$i) $repos.Count (Split-Path $r -Leaf)
        $branch = git -C $r symbolic-ref --short -q HEAD
        $result = try { Update-GitRepo $r $branch } catch { "FAILED: $($_.Exception.Message)" }
        [pscustomobject]@{ Repo = $r; Branch = $branch; Result = $result }
    }
    $table | Format-Table -AutoSize | Out-Host

    foreach ($t in $table) {
        if ($t.Result -like 'FAILED*')  { Write-EventEntry Warning $EventIds.RepoFailed "Git: $($t.Repo) ($($t.Branch)) $($t.Result)" }
        if ($t.Result -like 'updated*') { Write-EventEntry Information $EventIds.RepoUpdated "Git: $($t.Repo) ($($t.Branch)) $($t.Result)" }
    }
    $failed = @($table | Where-Object Result -like 'FAILED*')
    if ($failed) { Set-StepWarning "$($failed.Count) repo(s) failed: $(($failed.Repo | Split-Path -Leaf) -join ', ')" }
    $updated = @($table | Where-Object Result -like 'updated*').Count
    "$($repos.Count) repos, $updated updated"
}
