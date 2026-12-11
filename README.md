# Windows PowerShell Profile

A more functional PowerShell profile that enhances its capabilities to match a Linux terminal, while also including a backup mechanism for apps installed via Winget.

## PowerShell profile setup

Run the following command in an elevated PowerShell 7 (`pwsh`) window to install the PowerShell profile (Windows PowerShell 5.1 is not supported; install PowerShell 7 first with `winget install --id Microsoft.PowerShell -e`):

```powershell
irm "https://github.com/willychen0146/powershell-profile/raw/main/script/setup.ps1" | iex
```

### Personal settings

`Microsoft.PowerShell_profile.ps1` is managed by this repository and is overwritten by `Update-Profile` (a timestamped `.bak` is kept). Put personal settings in `profile.ps1` instead (`Edit-Profile` or `ep` opens it); it is loaded before the managed profile and never touched by updates.

### VS Code terminal

winget installs PowerShell 7.7+ as a Microsoft Store (MSIX) package. VS Code cannot detect its `pwsh.exe` and opens Windows PowerShell 5.1 instead. The profile keeps a junction at `%LOCALAPPDATA%\PowerShell7` pointing at the current install (refreshed whenever `pwsh` starts from the Store install, e.g. in Windows Terminal), so point VS Code at it in `settings.json`:

```jsonc
"terminal.integrated.profiles.windows": {
    "PowerShell 7": {
        "path": ["${env:LOCALAPPDATA}\\PowerShell7\\pwsh.exe", "C:\\Program Files\\PowerShell\\7\\pwsh.exe"]
    }
},
"terminal.integrated.defaultProfile.windows": "PowerShell 7"
```

### Prompt theme

The default oh-my-posh theme is `cobalt2`. Switch themes with one command; the choice persists across sessions and profile updates:

```powershell
Set-PoshTheme everforest   # use themes/everforest.omp.json from this repository
Set-PoshTheme              # go back to the default theme
```

`Set-PoshTheme` downloads `themes/<name>.omp.json` from this repository, falling back to the themes shipped with oh-my-posh (`$env:POSH_THEMES_PATH`), and saves it as `theme.omp.json` next to `$PROFILE`. To add a theme, put a `<name>.omp.json` file in [`themes/`](themes/).

## AppSync: back up and restore apps with winget

`toolkit/AppSync.ps1` exports the apps installed with winget, shows what would change on another PC, installs or upgrades the missing ones, and can undo a run. It opens a window by default and also runs headless. It needs PowerShell 7.4+ on Windows and the `Microsoft.WinGet.Client` module (AppSync asks before installing it for your user account).

### Run it

Quick start (trusts whatever is on `main` right now):

```powershell
irm https://raw.githubusercontent.com/willychen0146/powershell-profile/main/toolkit/AppSync.ps1 | iex
```

> **Security:** `irm | iex` runs code from the internet with your rights, without any check. If this repository or account were compromised, so would be your PC. Prefer the verified start below, and do not run AppSync from an elevated shell unless you need a restore point.

Verified start (pinned commit plus the SHA256 published in the release notes):

```powershell
$ref  = '<commit-sha>'
$hash = '<sha256 from the release notes>'
$file = Join-Path $env:TEMP "AppSync-$ref.ps1"
Invoke-RestMethod "https://raw.githubusercontent.com/willychen0146/powershell-profile/$ref/toolkit/AppSync.ps1" -OutFile $file
if ((Get-FileHash $file -Algorithm SHA256).Hash -ne $hash) { Remove-Item $file; throw 'Hash mismatch - do not run.' }
pwsh -NoProfile -ExecutionPolicy Bypass -File $file
```

The hash protects against a corrupted or changed download, not against a compromised GitHub account. From the profile, `appsync` runs the quick start.

### Headless

```powershell
.\toolkit\AppSync.ps1 -Command Export  -Path .\apps.json                 # this PC -> profile
.\toolkit\AppSync.ps1 -Command Diff    -Path .\apps.json                 # compare, changes nothing
.\toolkit\AppSync.ps1 -Command Restore -Path .\apps.json -WhatIf         # dry run
.\toolkit\AppSync.ps1 -Command Restore -Path .\apps.json -AcceptPackageAgreements [-NoUpgrade] [-UsePinnedVersion] [-Scope User|Machine] [-CreateRestorePoint]
.\toolkit\AppSync.ps1 -Command Rollback -RunId 20260101-120000           # uninstall what that run installed
```

Pass parameters to the remote script with `& ([scriptblock]::Create((irm <url>))) -Command Diff -Path .\apps.json`. `-Path` also accepts an `https://` URL.

### What it does and does not do

- Profiles use the native `winget export` format (plus an informational `Name`), so `winget import -i apps.json` works without AppSync. Profiles from the old `ExportInstalledApps.ps1` still load.
- Profiles are data only. Package Ids, sources (`winget`, `msstore`) and versions are validated; anything else is rejected and never runs. Installer arguments are never read from a profile.
- Runtimes and OS components (VC++ redistributables, .NET runtimes, UI.Xaml, Windows App Runtime, Edge, App Installer) are left out by default. Add your own wildcards, or `!Id` to keep a default one, in `%LOCALAPPDATA%\AppSync\exclusions.txt`.
- Apps that no winget source knows are listed as manual installs instead of being dropped silently.
- Restore upgrades installed apps by default; turn it off with `-NoUpgrade` or the checkbox. Upgrades cannot be undone.
- Before each run AppSync saves a snapshot of the installed apps and logs every change to `%LOCALAPPDATA%\AppSync`. Rollback uninstalls only the apps that run installed. Stop means "after the current package": an installer is never killed halfway, and AppSync never restarts Windows.

### Preset profiles

Put shared profiles in a `toolkit/profiles/` folder (`.gitignore` already allows `*.json` there) and load them with their raw `https://` URL.

### Releasing

Tag the commit and publish its SHA and `(Get-FileHash toolkit/AppSync.ps1 -Algorithm SHA256).Hash` in the release notes, so the verified start can pin both.

## TODO

- [x] Ignore some system apps when doing backup
- [x] Add more functionality to the Profile

## Reference

[ChrisTitusTech](https://github.com/ChrisTitusTech/powershell-profile)
