### NoMercySusie's PowerShell Profile
### Version 2.0
# This file is managed by the repository: Update-Profile and setup.ps1 overwrite it.
# Put personal settings in $PROFILE.CurrentUserAllHosts (profile.ps1, open it with Edit-Profile or ep);
# it loads before this file and is never touched by updates.

# Opt out of telemetry when running as SYSTEM. The variable only affects PowerShell processes started after it is set.
if ([System.Security.Principal.WindowsIdentity]::GetCurrent().IsSystem -and $env:POWERSHELL_TELEMETRY_OPTOUT -ne 'true') {
    [System.Environment]::SetEnvironmentVariable('POWERSHELL_TELEMETRY_OPTOUT', 'true', [System.EnvironmentVariableTarget]::Machine)
}

# Import Modules and External Profiles
# Terminal-Icons (installed by setup.ps1) is imported once the prompt is idle to keep startup fast.
$null = Register-EngineEvent -SourceIdentifier PowerShell.OnIdle -MaxTriggerCount 1 -Action {
    Import-Module -Name Terminal-Icons -Global -ErrorAction SilentlyContinue
}

# Import Chocolatey profile if it exists
$ChocolateyProfile = "$env:ChocolateyInstall\helpers\chocolateyProfile.psm1"
if (Test-Path($ChocolateyProfile)) {
    Import-Module "$ChocolateyProfile"
}

# Check for Profile Updates
function Update-Profile {
    $url = "https://raw.githubusercontent.com/willychen0146/powershell-profile/main/Microsoft.PowerShell_profile.ps1"
    $tempProfile = Join-Path $env:TEMP "Microsoft.PowerShell_profile.ps1"
    try {
        Invoke-RestMethod $url -OutFile $tempProfile -TimeoutSec 5
        # Reject downloads that are not this profile (e.g. captive-portal HTML or a broken push).
        $parseErrors = $null
        $null = [System.Management.Automation.Language.Parser]::ParseFile($tempProfile, [ref]$null, [ref]$parseErrors)
        if ($parseErrors -or -not (Select-String -Path $tempProfile -SimpleMatch 'function Update-Profile' -Quiet)) {
            throw "Downloaded profile is not valid."
        }
        if ((Get-FileHash $tempProfile).Hash -ne (Get-FileHash $PROFILE).Hash) {
            $backup = "$PROFILE.$(Get-Date -Format 'yyyyMMddHHmmss').bak"
            Copy-Item -Path $PROFILE -Destination $backup
            Copy-Item -Path $tempProfile -Destination $PROFILE -Force
            Write-Host "Profile has been updated (previous version saved to $backup). Please restart your shell to reflect changes" -ForegroundColor Magenta
        }
    }
    catch {
        Write-Warning "Unable to check for `$profile updates. Error: $_"
    }
    finally {
        Remove-Item $tempProfile -ErrorAction SilentlyContinue
    }
}
Update-Profile

# Upgrade PowerShell with winget. Runs on demand only: PowerShell's own update notification
# (about_Update_Notifications) already reports new releases at startup without blocking it.
function Update-PowerShell {
    try {
        Write-Host "Checking for PowerShell updates..." -ForegroundColor Cyan
        $gitHubApiUrl = "https://api.github.com/repos/PowerShell/PowerShell/releases/latest"
        $latestVersion = (Invoke-RestMethod -Uri $gitHubApiUrl -TimeoutSec 5).tag_name.TrimStart('v')
        if ([semver]$PSVersionTable.PSVersion -lt [semver]$latestVersion) {
            # Running pwsh processes keep the version they loaded; only shells started afterwards get the new one.
            $otherShells = @(Get-Process -Name pwsh -ErrorAction SilentlyContinue | Where-Object Id -ne $PID).Count
            if ($otherShells) { Write-Warning "$otherShells other pwsh process(es) are running; restart them after the upgrade." }
            Write-Host "Updating PowerShell..." -ForegroundColor Yellow
            winget upgrade --id Microsoft.PowerShell -e --accept-source-agreements --accept-package-agreements
            if ($LASTEXITCODE -eq 0) {
                Write-Host "PowerShell has been updated. Please restart your shell to reflect changes" -ForegroundColor Magenta
            }
            else {
                Write-Warning "winget upgrade exited with code $LASTEXITCODE (winget can lag the GitHub release by a few days)."
            }
        }
        else {
            Write-Host "Your PowerShell is up to date." -ForegroundColor Green
        }
    }
    catch {
        Write-Warning "Failed to update PowerShell. Error: $_"
    }
}

# winget installs PowerShell 7.7+ as a Store (MSIX) package. VS Code cannot stat its pwsh.exe alias and falls back to
# Windows PowerShell, so keep a junction at %LOCALAPPDATA%\PowerShell7 pointing at the current install for VS Code.
if ($PSHOME -like '*\WindowsApps\Microsoft.PowerShell_*') {
    $pwshLink = Join-Path $env:LOCALAPPDATA 'PowerShell7'
    $pwshLinkItem = Get-Item $pwshLink -Force -ErrorAction SilentlyContinue
    # Only a missing or stale junction is (re)created; a real folder, file or symlink at this path is left alone.
    if (-not $pwshLinkItem -or ($pwshLinkItem.LinkType -eq 'Junction' -and $pwshLinkItem.Target -ne $PSHOME)) {
        try {
            # -Force replaces an existing junction (PowerShell 7.4+) without touching its old target.
            $null = New-Item -ItemType Junction -Path $pwshLink -Target $PSHOME -Force -ErrorAction Stop
        }
        catch {
            Write-Warning "Unable to update the $pwshLink junction. Error: $_"
        }
    }
}

# Admin Check and Window Title (Admin Suffix)
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$adminSuffix = if ($isAdmin) { " [ADMIN]" } else { "" }
$Host.UI.RawUI.WindowTitle = "PowerShell {0}$adminSuffix" -f $PSVersionTable.PSVersion.ToString()

# Utility Functions (Check for Command Existence)
function Test-CommandExists {
    param($command)
    $exists = $null -ne (Get-Command $command -ErrorAction SilentlyContinue)
    return $exists
}

# Editor Configuration (Vim, Neovim, Visual Studio Code, Notepad++, Sublime Text, Notepad)
$EDITOR = if (Test-CommandExists nvim) { 'nvim' }
elseif (Test-CommandExists pvim) { 'pvim' }
elseif (Test-CommandExists vim) { 'vim' }
elseif (Test-CommandExists vi) { 'vi' }
elseif (Test-CommandExists code) { 'code' }
elseif (Test-CommandExists notepad++) { 'notepad++' }
elseif (Test-CommandExists sublime_text) { 'sublime_text' }
else { 'notepad' }
# An alias named vim pointing to vim would shadow the executable and loop.
if ($EDITOR -ne 'vim') { Set-Alias -Name vim -Value $EDITOR }

function Edit-Profile {
    vim $PROFILE.CurrentUserAllHosts
}

# Touch Function for File Creation
function touch($file) {
    if (Test-Path $file) { (Get-Item $file).LastWriteTime = Get-Date } else { $null = New-Item -ItemType File -Path $file }
}

# Find Files Function
function ff($name) {
    Get-ChildItem -recurse -filter "*${name}*" -ErrorAction SilentlyContinue | ForEach-Object {
        Write-Output "$($_.FullName)"
    }
}

# Network Utilities (Public IP Address)
function Get-PubIP { (Invoke-WebRequest https://ifconfig.me/ip).Content }

# Open WinUtil (Open Source Windows Utilities)
function winutil {
    irm https://christitus.com/win | iex
}

# Open AppSync (back up, restore and roll back winget apps) from this repository; arguments pass through, e.g. appsync -Command Diff -Path .\apps.json
function appsync {
    & ([scriptblock]::Create((Invoke-RestMethod https://raw.githubusercontent.com/willychen0146/powershell-profile/main/toolkit/AppSync.ps1))) @args
}

# System Utilities
function admin {
    if ($args.Count -gt 0) {
        # Base64-encode the command so quotes, spaces and ';' (a wt separator) survive the wt -> pwsh hand-off.
        # ponytail: args are re-joined with spaces, so pass a command with quoted args as one string: admin "git commit -m 'msg'"
        $encodedCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($args -join ' '))
        Start-Process wt -Verb runAs -ArgumentList "pwsh.exe -NoExit -EncodedCommand $encodedCommand"
    }
    else {
        Start-Process wt -Verb runAs
    }
}

# Set UNIX-like aliases for the admin command, so sudo <command> will run the command with elevated rights.
Set-Alias -Name su -Value admin

# Reload the profile. Call it dot-sourced (". reload-profile") so the reloaded functions reach the session scope.
function reload-profile {
    . $PROFILE
}

# Extract a zip file
function unzip ($file) {
    Write-Host "Extracting $file to $PWD"
    Expand-Archive -Path $file -DestinationPath $PWD
}

# Search for a regex pattern in files
function grep($regex, $dir) {
    if ( $dir ) {
        Get-ChildItem $dir | select-string $regex
        return
    }
    $input | select-string $regex
}

# Display information about volumes
function df {
    get-volume
}

# Replace text in a file
function sed($file, $find, $replace) {
    (Get-Content $file).replace("$find", $replace) | Set-Content $file
}

# Show the path of a command
function which($name) {
    Get-Command $name | Select-Object -ExpandProperty Definition
}

# Set an environment variable
function export($name, $value) {
    set-item -force -path "env:$name" -value $value;
}

# Kill processes by name
function pkill($name) {
    Get-Process $name -ErrorAction SilentlyContinue | Stop-Process
}

# List processes by name
function pgrep($name) {
    Get-Process $name
}

# Display the first n lines of a file
function head {
    param($Path, $n = 10)
    Get-Content $Path -Head $n
}

# Display the last n lines of a file
function tail {
    param($Path, $n = 10, [switch]$f = $false)
    Get-Content $Path -Tail $n -Wait:$f
}

### File and Directory Management
# Quick File Creation
function nf { param($name) New-Item -ItemType "file" -Path . -Name $name }

# Directory Management (uses the built-in mkdir function)
function mkcd { param($dir) mkdir $dir -Force; Set-Location $dir }

### Navigation Shortcuts
function docs { Set-Location -Path $HOME\Documents }
function dtop { Set-Location -Path $HOME\Desktop }

# Quick Access to Editing the personal profile (same as Edit-Profile)
Set-Alias -Name ep -Value Edit-Profile

# Simplified Process Management (Kill Process by Name)
function k9 { Stop-Process -Name $args[0] }

# Enhanced Listing (la = List All including hidden, ll = alias of la)
function la { Get-ChildItem -Path . -Force | Format-Table -AutoSize }
Set-Alias -Name ll -Value la

# System Management
function diskspace {
    Get-CimInstance Win32_LogicalDisk | Select-Object DeviceID, @{n = 'Size(GB)'; e = { [math]::Round($_.Size / 1GB, 2) } }, @{n = 'FreeSpace(GB)'; e = { [math]::Round($_.FreeSpace / 1GB, 2) } }
}
function ram {
    Get-CimInstance Win32_OperatingSystem | Select-Object @{n = 'TotalMemory(GB)'; e = { [math]::Round($_.TotalVisibleMemorySize / 1MB, 2) } }, @{n = 'FreeMemory(GB)'; e = { [math]::Round($_.FreePhysicalMemory / 1MB, 2) } }
}

# npm Utilities
function npm-clean {
    Remove-Item -Recurse -Force node_modules
    Remove-Item package-lock.json
    npm cache clean --force
    npm install
}

# File Operations
function backup {
    param(
        [Parameter(Mandatory = $true)]
        [string]$source,
        [string]$dest = "$(Get-Date -Format 'yyyy-MM-dd')_backup"
    )
    Copy-Item -Path $source -Destination $dest -Recurse
}
function compress {
    param(
        [Parameter(Mandatory = $true)]
        [string]$path
    )
    Compress-Archive -Path $path -DestinationPath "$path.zip"
}

### Git Shortcuts
function gs { git status }
function ga { git add . }
# gc and gp are built-in read-only aliases (Get-Content / Get-ItemProperty) that would shadow functions with those names.
function gcmsg { param($m) git commit -m "$m" }
function gpush { git push }
function g { __zoxide_z github }
function gcl { git clone @args }
function gcom {
    git add .
    git commit -m "$args"
}
function lazyg {
    git add .
    git commit -m "$args"
    git push
}
function glog { git log --oneline --graph --decorate }
function gbr { git branch }
function gch { param([string]$branch) git checkout $branch }
function gpl { git pull }

# Quick Access to System Information
function sysinfo { Get-ComputerInfo }

# Networking Utilities (Clears the DNS cache and prints a confirmation message.)
function flushdns {
    Clear-DnsClientCache
    Write-Host "DNS has been flushed"
}

### Clipboard Utilities
function cpy { Set-Clipboard $args[0] }
function pst { Get-Clipboard }

### Other Utilities
function .. { Set-Location .. }
function ... { Set-Location ..\.. }
function .... { Set-Location ..\..\.. }
function Open-Home { Set-Location -Path ~ }
Set-Alias -Name home -Value Open-Home
function Open-Here { explorer.exe . }
Set-Alias -Name here -Value Open-Here
function Open-RecycleBin { explorer.exe shell:RecycleBinFolder }
Set-Alias -Name trash -Value Open-RecycleBin
function Copy-Path-To-Clipboard { (pwd).Path | Set-Clipboard }
Set-Alias -Name cpath -Value Copy-Path-To-Clipboard
function Open-Project { Set-Location -Path "~/Documents/Project" }
Set-Alias -Name rr -Value Open-Project
function Open-Download { Set-Location -Path "~/Downloads" }
Set-Alias -Name dd -Value Open-Download
function Open-Desktop { Set-Location -Path "~/Desktop" }
Set-Alias -Name dt -Value Open-Desktop

# Enhanced PowerShell Experience
Set-PSReadLineOption -Colors @{
    Command   = 'Yellow'
    Parameter = 'Green'
    String    = 'DarkCyan'
}

$PSROptions = @{
    ContinuationPrompt = '  '
    Colors             = @{
        Parameter        = $PSStyle.Foreground.Magenta
        Selection        = $PSStyle.Background.Black
        InLinePrediction = $PSStyle.Foreground.BrightYellow + $PSStyle.Background.BrightBlack
    }
}
Set-PSReadLineOption @PSROptions
Set-PSReadLineKeyHandler -Chord 'Ctrl+f' -Function ForwardWord
Set-PSReadLineKeyHandler -Chord 'Enter' -Function ValidateAndAcceptLine

# Register Argument Completer for dotnet command
$scriptblock = {
    param($wordToComplete, $commandAst, $cursorPosition)
    dotnet complete --position $cursorPosition $commandAst.ToString() |
    ForEach-Object {
        [System.Management.Automation.CompletionResult]::new($_, $_, 'ParameterValue', $_)
    }
}
Register-ArgumentCompleter -Native -CommandName dotnet -ScriptBlock $scriptblock

# Apply the oh-my-posh theme: a theme saved by Set-PoshTheme wins; otherwise keep a theme that profile.ps1
# (which runs before this profile) already initialized; otherwise use the default cobalt2 theme.
function Get-Theme {
    param([switch]$Force)

    if (-not (Get-Command oh-my-posh -ErrorAction SilentlyContinue)) {
        function global:prompt {
            if ($isAdmin) { "[" + (Get-Location) + "] # " } else { "[" + (Get-Location) + "] $ " }
        }
        return
    }

    $theme = Join-Path (Split-Path $PROFILE) 'theme.omp.json'
    if (-not (Test-Path $theme)) {
        if ((Get-Module -Name oh-my-posh-core) -and -not $Force) { return }

        # Prefer the locally installed theme; fetching the remote URL adds ~0.3-0.9 s to every start.
        $theme = if ($env:POSH_THEMES_PATH) { Join-Path $env:POSH_THEMES_PATH 'cobalt2.omp.json' }
        if (-not $theme -or -not (Test-Path $theme)) {
            $theme = 'https://raw.githubusercontent.com/JanDeDobbeleer/oh-my-posh/main/themes/cobalt2.omp.json'
        }
    }
    oh-my-posh init pwsh --config $theme | Invoke-Expression
}
Get-Theme

# Switch the oh-my-posh theme for this and future sessions; run without a name to go back to the default theme.
# The theme is saved next to $PROFILE as theme.omp.json, which Update-Profile never touches.
function Set-PoshTheme {
    param([ValidatePattern('^[\w-]+$')][string]$Name)

    $customTheme = Join-Path (Split-Path $PROFILE) 'theme.omp.json'
    if (-not $Name) {
        Remove-Item $customTheme -ErrorAction SilentlyContinue
        Get-Theme -Force
        Write-Host "Theme reset to default." -ForegroundColor Green
        return
    }

    $tempTheme = Join-Path $env:TEMP "$Name.omp.json"
    try {
        Invoke-RestMethod "https://raw.githubusercontent.com/willychen0146/powershell-profile/main/themes/$Name.omp.json" -OutFile $tempTheme -TimeoutSec 5
        $null = Get-Content $tempTheme -Raw | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        # Not in this repository (or offline): fall back to the themes shipped with oh-my-posh.
        Remove-Item $tempTheme -ErrorAction SilentlyContinue
        $localTheme = if ($env:POSH_THEMES_PATH) { Join-Path $env:POSH_THEMES_PATH "$Name.omp.json" }
        if (-not $localTheme -or -not (Test-Path $localTheme)) {
            Write-Error "Theme '$Name' was not found in the repository themes folder or in `$env:POSH_THEMES_PATH."
            return
        }
        Copy-Item -Path $localTheme -Destination $tempTheme
    }
    Move-Item -Path $tempTheme -Destination $customTheme -Force
    Get-Theme -Force
    Write-Host "Theme set to $Name." -ForegroundColor Green
}

## Final Line to set prompt (zoxide is installed by setup.ps1)
if (Get-Command zoxide -ErrorAction SilentlyContinue) {
    Invoke-Expression (& { (zoxide init --cmd cd powershell | Out-String) })
    Set-Alias -Name z -Value __zoxide_z -Option AllScope -Scope Global -Force
    Set-Alias -Name zi -Value __zoxide_zi -Option AllScope -Scope Global -Force
}

# Help Function
function Show-Help {
    # No colors when the user opted out (NO_COLOR or $PSStyle.OutputRendering = 'PlainText').
    $h, $c, $r = if ($PSStyle.OutputRendering -eq 'PlainText') { '', '', '' } else { ($PSStyle.Bold + $PSStyle.Foreground.Cyan), $PSStyle.Foreground.Yellow, $PSStyle.Reset }
    @"
${h}PowerShell Profile Help${r}

${h}Profile${r}
  ${c}Show-Help${r}                 Show this help
  ${c}Edit-Profile, ep${r}          Edit personal profile.ps1 (kept across updates)
  ${c}. reload-profile${r}          Reload the profile into the current session
  ${c}Update-Profile${r}            Update this profile from the repository
  ${c}Update-PowerShell${r}         Upgrade PowerShell with winget when newer
  ${c}Set-PoshTheme [name]${r}      Switch oh-my-posh theme; no name = default

${h}Git${r}
  ${c}gs${r}                        git status
  ${c}ga${r}                        git add .
  ${c}gcmsg <message>${r}           git commit -m <message>
  ${c}gcom <message>${r}            git add . + commit
  ${c}lazyg <message>${r}           git add . + commit + push
  ${c}gpush${r}                     git push
  ${c}gpl${r}                       git pull
  ${c}gcl <url> [dir]${r}           git clone
  ${c}glog${r}                      git log --oneline --graph --decorate
  ${c}gbr${r}                       git branch
  ${c}gch <branch>${r}              git checkout <branch>
  ${c}g${r}                         Jump to the github directory (zoxide)

${h}Navigation${r}
  ${c}z <dir>, cd <dir>${r}         Jump to a directory (zoxide)
  ${c}zi, cdi${r}                   Pick a directory interactively (zoxide)
  ${c}.. / ... / ....${r}           Go up 1 / 2 / 3 directories
  ${c}home / docs / dd${r}          Go to ~ / Documents / Downloads
  ${c}dtop, dt${r}                  Go to Desktop
  ${c}rr${r}                        Go to ~/Documents/Project
  ${c}mkcd <dir>${r}                Create a directory and enter it
  ${c}here${r}                      Open the current folder in Explorer
  ${c}trash${r}                     Open the Recycle Bin

${h}Files${r}
  ${c}touch <file>${r}              Create a file or update its timestamp
  ${c}nf <name>${r}                 Create a new file in the current directory
  ${c}ff <name>${r}                 Find files recursively by name
  ${c}la, ll${r}                    List all files, including hidden
  ${c}head <path> [n]${r}           Show the first n lines (default 10)
  ${c}tail <path> [n] [-f]${r}      Show the last n lines (default 10); -f follows
  ${c}grep <regex> [dir]${r}        Search files or pipeline input for a regex
  ${c}sed <file> <find> <repl>${r}  Replace text in a file
  ${c}unzip <file>${r}              Extract a zip into the current directory
  ${c}compress <path>${r}           Zip a file or folder to <path>.zip
  ${c}backup <src> [dest]${r}       Copy to dest (default yyyy-MM-dd_backup)
  ${c}cpath${r}                     Copy the current path to the clipboard
  ${c}cpy <text> / pst${r}          Copy to / paste from the clipboard

${h}System${r}
  ${c}admin, su [command]${r}       Elevated terminal; optionally run a command
  ${c}which <name>${r}              Show the path of a command
  ${c}export <name> <value>${r}     Set an environment variable
  ${c}pgrep <name>${r}              List processes by name
  ${c}pkill <name>, k9 <name>${r}   Kill processes by name
  ${c}df / diskspace${r}            Show volumes / disk usage
  ${c}ram${r}                       Show memory usage
  ${c}sysinfo${r}                   Show detailed system information
  ${c}flushdns${r}                  Clear the DNS cache
  ${c}Get-PubIP${r}                 Show the public IP address
  ${c}npm-clean${r}                 Remove node_modules + lock file, reinstall
  ${c}winutil${r}                   Run the Chris Titus Tech WinUtil script
  ${c}appsync${r}                   Back up / restore winget apps (AppSync)
"@
}
Write-Host "Use 'Show-Help' to display help"

