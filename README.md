# Update-Everything

A PowerShell script that updates everything on a Windows machine: programs,
package managers, dev tools, WSL distros, git repos, Defender and Windows Update.

Each step only runs if its tool is installed, a failing step never stops the rest,
and every run ends with a summary table and a log in `%LOCALAPPDATA%\Update-Everything\logs`.
Results also go to the Windows Event Log (Application log, source `Update-Everything`).

## Steps

| Step | What it does |
|---|---|
| WinGet | `winget upgrade --all --scope machine` (silent) |
| WinGetUser | Same for apps installed only for you (e.g. Claude Code), run without admin rights through a temporary task |
| Store | Triggers a Microsoft Store update scan |
| Chocolatey | `choco upgrade all` |
| Scoop | Updates scoop, buckets and apps, then cleans old versions and cache |
| Npm | `npm update -g` |
| Python | Upgrades pip, plus `pipx upgrade-all` / `uv tool upgrade --all` |
| Rust | `rustup update`, `cargo install-update -a` |
| DotnetTools | Updates every global dotnet tool |
| GhExtensions | `gh extension upgrade --all` |
| VSCode | `code --update-extensions` |
| PSModules | `Update-Module` for PowerShell Gallery modules |
| WSL | `wsl --update`, then apt/pacman/dnf/zypper/apk and Homebrew in every distro |
| GitRepos | Fetches and fast-forwards clean repos; never touches repos with local changes |
| Defender | `Update-MpSignature` |
| WindowsUpdate | Installs Windows updates via PSWindowsUpdate (never reboots on its own) |
| PowerShell | Updates PowerShell 7 itself, see below |

## Usage

Requires PowerShell 7. Restarts itself as administrator unless `-NoElevate` is given.

```powershell
.\Update-Everything.ps1                                  # everything
.\Update-Everything.ps1 -Skip WindowsUpdate,WSL          # leave steps out
.\Update-Everything.ps1 -RepoRoots D:\work -RepoDepth 5  # where to look for git repos
.\Update-Everything.ps1 -IncludeUnknown                  # winget: also apps with unknown version
.\Update-Everything.ps1 -RegisterTask                    # scheduled task, Sundays 12:00
```

## PowerShell 7 updates

PowerShell 7's installer closes every running `pwsh.exe`, including this script. So the script pins
`Microsoft.PowerShell` in winget (`upgrade --all` leaves it alone), and the PowerShell step starts a
helper in Windows PowerShell 5.1, as its own scheduled task `Update-Everything-PowerShell`. The helper waits until all
PowerShell 7 windows are closed (up to 12 hours), installs the update, logs event 1231 or 1232 and removes
its task. Its log is `powershell-upgrade-*.log` next to the others.

## Checks before the run

The script stops before updating anything (exit code 3, critical event) when the log can't be written,
the system drive has less than `-MinFreeGB` (default 10) GB free, a laptop is on battery
(`-AllowBattery` overrides) or there is no internet after three tries.

## Exit codes and events

| Exit code | Meaning |
|---|---|
| 0 | all OK |
| 1 | some step had warnings |
| 2 | some step failed |
| 3 | critical: stopped before or during the run |

Task Scheduler shows the exit code as *Last Run Result*.

| Event ID | Level | What |
|---|---|---|
| 1000 / 1001 | Information; 1001 also Warning/Error | run started / finished, with the summary table |
| 1002 | Warning | reboot required |
| 1101-1117 | Information / Warning / Error | one per step (1101 = WinGet ... 1117 = PowerShell) |
| 1200 / 1201 | Information / Warning | winget package updated / failed |
| 1210 / 1211 | Information / Warning | git repo updated / failed |
| 1220 / 1221 | Information / Warning | WSL distro updated / failed |
| 1230 / 1231 / 1232 | Information / Information / Warning | PowerShell 7 update scheduled / done / failed or postponed |
| 1900 / 1901 | Error | critical stop / unexpected error |

The event source is registered on the first run as admin.

Once the task is registered, `Start-ScheduledTask Update-Everything` runs it without a UAC prompt.

To keep winget away from a program, pin it: `winget pin add --id Spotify.Spotify`.

## Files

`Update-Everything.ps1` needs the `lib` and `payloads` folders next to it, so clone the repo instead of
copying the single file.

| Path | What |
|---|---|
| `Update-Everything.ps1` | Parameters, the list of steps and the summary. Add or change steps here. |
| `lib\EventLog.ps1` | Event IDs, Event Log output, critical stop |
| `lib\Tasks.ps1` | Restart as administrator, scheduled tasks |
| `lib\Preflight.ps1` | Checks before the run |
| `lib\StepRunner.ps1` | Runs a step, records its result, progress bars |
| `lib\Winget.ps1`, `GitRepos.ps1`, `Wsl.ps1`, `PowerShellUpdate.ps1` | The longer steps |
| `payloads\` | Scripts that run in Windows PowerShell 5.1 or inside WSL |

To add a step, add its name to `$AllSteps` and an `Invoke-Step` block. The position in `$AllSteps` sets
the step's event ID, so add new ones at the end.
