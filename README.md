# Update-Everything

One PowerShell script that updates everything on a Windows machine: programs,
package managers, dev tools, WSL distros, git repos, Defender and Windows Update.

Each step only runs if its tool is installed, a failing step never stops the rest,
and every run ends with a summary table and a log in `%LOCALAPPDATA%\Update-Everything\logs`.

## Steps

| Step | What it does |
|---|---|
| WinGet | `winget upgrade --all` (silent) |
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

## Usage

Requires PowerShell 7. Restarts itself as administrator unless `-NoElevate` is given.

```powershell
.\Update-Everything.ps1                                  # everything
.\Update-Everything.ps1 -Skip WindowsUpdate,WSL          # leave steps out
.\Update-Everything.ps1 -RepoRoots D:\work -RepoDepth 5  # where to look for git repos
.\Update-Everything.ps1 -IncludeUnknown                  # winget: also apps with unknown version
.\Update-Everything.ps1 -RegisterTask                    # scheduled task, Sundays 12:00
```

Once the task is registered, `Start-ScheduledTask Update-Everything` runs it without a UAC prompt.

To keep winget away from a program, pin it: `winget pin add --id Spotify.Spotify`.
