<#
.SYNOPSIS
    AppSync: export, preview, restore and roll back winget apps on Windows 11.

.DESCRIPTION
    Without parameters AppSync opens a WPF window. With -Command it runs headless:
      Export    Save this PC's winget apps to a profile (native "winget export" format, so "winget import" can read it too).
      Diff      Compare a profile with this PC. Changes nothing.
      Restore   Install missing apps and upgrade installed ones. Supports -WhatIf. Needs -AcceptPackageAgreements.
      Rollback  Uninstall the apps that an earlier Restore run installed (-RunId). Upgrades cannot be undone.
      None      Only define the functions (used by tests).
    Data (snapshots, logs, exclusions.txt) lives in %LOCALAPPDATA%\AppSync.

.EXAMPLE
    irm https://raw.githubusercontent.com/willychen0146/powershell-profile/main/toolkit/AppSync.ps1 | iex

.EXAMPLE
    .\AppSync.ps1 -Command Restore -Path .\apps.json -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateSet('Gui', 'Export', 'Diff', 'Restore', 'Rollback', 'None')]
    [string]$Command = 'Gui',

    # Profile file or https:// URL. Export writes to it; Diff, Restore and Gui read from it.
    [string]$Path,

    # Run to undo with -Command Rollback (see the History tab or %LOCALAPPDATA%\AppSync\logs).
    [string]$RunId,

    [switch]$NoUpgrade,
    [switch]$UsePinnedVersion,

    [ValidateSet('Default', 'User', 'Machine')]
    [string]$Scope = 'Default',

    [switch]$CreateRestorePoint,
    [switch]$NoSnapshot,
    [switch]$NoExclusion,
    [switch]$AcceptPackageAgreements
)

# This file must stay parseable by Windows PowerShell 5.1 (no ??, ?:, && or ||) so that this message is shown instead of a parse error.
if ($PSVersionTable.PSVersion.Major -lt 7 -or ($PSVersionTable.PSVersion.Major -eq 7 -and $PSVersionTable.PSVersion.Minor -lt 4) -or -not $IsWindows) {
    Write-Warning 'AppSync needs PowerShell 7.4 or later on Windows. Install it with: winget install --id Microsoft.PowerShell -e'
    return
}

#region Engine

function Get-AppSyncSetting {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    $root = Join-Path $env:LOCALAPPDATA 'AppSync'
    @{
        DataRoot          = $root
        SnapshotDir       = Join-Path $root 'snapshots'
        LogDir            = Join-Path $root 'logs'
        ExclusionFile     = Join-Path $root 'exclusions.txt'
        # Profiles are untrusted input: only plain winget/msstore Ids and versions are ever passed on.
        IdPattern         = '^[A-Za-z0-9][A-Za-z0-9.+_-]{0,127}$'
        VersionPattern    = '^[A-Za-z0-9][A-Za-z0-9.+_-]{0,63}$'
        Sources           = @('winget', 'msstore')
        MaxProfileBytes   = 1MB
        # Runtimes and OS components: dependencies pull them in, and restoring them by hand only adds noise.
        DefaultExclusions = @(
            'Microsoft.AppInstaller'
            'Microsoft.Edge'
            'Microsoft.EdgeWebView2Runtime'
            'Microsoft.VCRedist.*'
            'Microsoft.VCLibs.*'
            'Microsoft.UI.Xaml.*'
            'Microsoft.WindowsAppRuntime.*'
            'Microsoft.DotNet.Runtime.*'
            'Microsoft.DotNet.DesktopRuntime.*'
            'Microsoft.DotNet.AspNetCore.*'
            'Microsoft.DotNet.HostingBundle.*'
            'Microsoft.DotNet.Native.*'
        )
    }
}

function Test-AppSyncAdmin {
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Initialize-AppSyncDependency {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        # Install the module without asking (the GUI asks first).
        [switch]$Force
    )

    if (-not (Get-Command -Name winget -CommandType Application -ErrorAction SilentlyContinue)) {
        throw 'winget was not found. Install or update "App Installer" from the Microsoft Store, then try again.'
    }
    $minimum = [version]'1.12.0'
    if (-not (Get-Module -ListAvailable -Name Microsoft.WinGet.Client | Where-Object { $_.Version -ge $minimum })) {
        $question = 'AppSync needs the Microsoft.WinGet.Client module (published by Microsoft on the PowerShell Gallery). Install it for the current user?'
        if (-not ($Force -or $PSCmdlet.ShouldContinue($question, 'Install Microsoft.WinGet.Client'))) {
            throw 'Microsoft.WinGet.Client is required. Install it with: Install-PSResource Microsoft.WinGet.Client -Scope CurrentUser'
        }
        if ($PSCmdlet.ShouldProcess('Microsoft.WinGet.Client (current user)', 'Install module from PSGallery')) {
            Install-PSResource -Name Microsoft.WinGet.Client -Version '[1.12.0,2.0.0)' -Scope CurrentUser -Repository PSGallery -TrustRepository -ErrorAction Stop
        }
    }
    Import-Module -Name Microsoft.WinGet.Client -MinimumVersion $minimum -ErrorAction Stop
}

function Get-AppSyncExclusion {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [string]$Path = (Get-AppSyncSetting).ExclusionFile
    )

    $patterns = @((Get-AppSyncSetting).DefaultExclusions)
    if (Test-Path -LiteralPath $Path) {
        foreach ($line in Get-Content -LiteralPath $Path -Encoding utf8) {
            $line = $line.Trim()
            if (-not $line -or $line.StartsWith('#')) { continue }
            if ($line.StartsWith('!')) {
                $keep = $line.Substring(1)
                $patterns = @($patterns | Where-Object { $_ -ne $keep })
            }
            else {
                $patterns += $line
            }
        }
    }
    $patterns
}

function Test-AppSyncExcluded {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [string]$Id,

        [AllowEmptyCollection()]
        [string[]]$Pattern = @()
    )

    foreach ($item in $Pattern) {
        if ($Id -like $item) { return $true }
    }
    $false
}

function Get-AppSyncInventory {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    foreach ($package in Get-WinGetPackage -ErrorAction Stop) {
        # Entries without a source (ARP\Machine\X64\..., MSIX\...) were not matched to any winget source and cannot be reinstalled by winget.
        $origin = if ($package.Source) { $package.Source } else { (($package.Id -split '\\') | Select-Object -First 3) -join ' ' }
        [pscustomobject]@{
            Id                = [string]$package.Id
            Name              = [string]$package.Name
            InstalledVersion  = [string]$package.InstalledVersion
            Source            = [string]$package.Source
            IsUpdateAvailable = [bool]$package.IsUpdateAvailable
            Managed           = [bool]$package.Source
            Origin            = $origin
        }
    }
}

function Get-AppSyncExportPreview {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [switch]$NoExclusion
    )

    # winget export writes the native format that "winget import" understands; only its JSON is read, never its localized text output.
    $temp = Join-Path ([IO.Path]::GetTempPath()) "appsync-export-$([guid]::NewGuid()).json"
    try {
        $null = winget export -o $temp --include-versions --accept-source-agreements --disable-interactivity 2>&1
        if (-not (Test-Path -LiteralPath $temp)) { throw "winget export failed (exit code $LASTEXITCODE)." }
        $document = Get-Content -LiteralPath $temp -Raw -Encoding utf8 | ConvertFrom-Json
    }
    finally {
        Remove-Item -LiteralPath $temp -ErrorAction SilentlyContinue
    }

    $inventory = @(Get-AppSyncInventory)
    $names = @{}
    foreach ($item in $inventory) { if ($item.Managed) { $names[$item.Id] = $item.Name } }
    $patterns = if ($NoExclusion) { @() } else { @(Get-AppSyncExclusion) }

    $packages = [System.Collections.Generic.List[object]]::new()
    $excluded = [System.Collections.Generic.List[object]]::new()
    foreach ($source in @($document.Sources)) {
        $kept = foreach ($package in @($source.Packages)) {
            $id = [string]$package.PackageIdentifier
            $name = if ($names[$id]) { $names[$id] } else { $id }
            $row = [pscustomobject]@{ Id = $id; Name = $name; Version = [string]$package.Version; Source = [string]$source.SourceDetails.Name }
            if (Test-AppSyncExcluded -Id $id -Pattern $patterns) {
                $excluded.Add($row)
                continue
            }
            $packages.Add($row)
            # Name is an extra property; winget import ignores it (verified with winget 1.30).
            [pscustomobject]@{ PackageIdentifier = $id; Version = $package.Version; Name = $name }
        }
        $source.Packages = @($kept)
    }
    $document.Sources = @($document.Sources | Where-Object { $_.Packages.Count -gt 0 })

    [pscustomobject]@{
        Document  = $document
        Packages  = $packages.ToArray()
        Excluded  = $excluded.ToArray()
        # MSIX\Microsoft* entries are Windows inbox and Store apps that come back with Windows; listing them only hides the real manual installs.
        Unmanaged = @($inventory | Where-Object { -not $_.Managed -and $_.Id -notlike 'MSIX\Microsoft*' } | Sort-Object Name)
    }
}

function Export-AppSyncProfile {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [switch]$NoExclusion,

        # Output of Get-AppSyncExportPreview; scanned now when omitted.
        [psobject]$InputObject
    )

    if (-not $InputObject) { $InputObject = Get-AppSyncExportPreview -NoExclusion:$NoExclusion }
    $fullPath = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($Path)
    if ($PSCmdlet.ShouldProcess($fullPath, 'Write app profile')) {
        $directory = Split-Path -Path $fullPath -Parent
        if (-not (Test-Path -LiteralPath $directory)) { $null = New-Item -ItemType Directory -Path $directory -Force }
        $InputObject.Document | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $fullPath -Encoding utf8
    }
    [pscustomobject]@{
        Path      = $fullPath
        Exported  = @($InputObject.Packages).Count
        Excluded  = @($InputObject.Excluded).Count
        Unmanaged = @($InputObject.Unmanaged).Count
    }
}

function Import-AppSyncProfile {
    [CmdletBinding(DefaultParameterSetName = 'Path')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, Position = 0, ParameterSetName = 'Path')]
        [string]$Path,

        [Parameter(Mandatory, ParameterSetName = 'Uri')]
        [uri]$Uri
    )

    $setting = Get-AppSyncSetting
    if ($PSCmdlet.ParameterSetName -eq 'Uri') {
        if (-not $Uri.IsAbsoluteUri -or $Uri.Scheme -ne 'https') { throw "Only https:// profile URLs are allowed: $Uri" }
        $response = Invoke-WebRequest -Uri $Uri -TimeoutSec 30 -MaximumRedirection 3 -ErrorAction Stop
        $text = if ($response.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($response.Content) } else { [string]$response.Content }
        $location = $Uri.AbsoluteUri
    }
    else {
        $item = Get-Item -LiteralPath $Path -ErrorAction Stop
        if ($item.Length -gt $setting.MaxProfileBytes) { throw "Profile is larger than 1 MB: $($item.FullName)" }
        $text = Get-Content -LiteralPath $item.FullName -Raw -Encoding utf8
        $location = $item.FullName
    }
    if ($text.Length -gt $setting.MaxProfileBytes) { throw "Profile is larger than 1 MB: $location" }

    # Data only: parsed as JSON, never executed.
    $data = $text | ConvertFrom-Json -NoEnumerate -ErrorAction Stop
    $entries = if ($data -is [System.Collections.IList]) {
        # Legacy array written by the old data/ExportInstalledApps.ps1.
        foreach ($item in $data) { [pscustomobject]@{ Id = $item.Id; Name = $item.Name; Version = $item.Version; Source = $item.Source } }
    }
    elseif ($data.PSObject.Properties['Sources']) {
        foreach ($source in @($data.Sources)) {
            foreach ($package in @($source.Packages)) {
                [pscustomobject]@{ Id = $package.PackageIdentifier; Name = $package.Name; Version = $package.Version; Source = $source.SourceDetails.Name }
            }
        }
    }
    else {
        throw "Unrecognized profile format: $location"
    }

    $packages = [System.Collections.Generic.List[object]]::new()
    $rejected = [System.Collections.Generic.List[object]]::new()
    $seen = @{}
    foreach ($entry in $entries) {
        $id = [string]$entry.Id
        $source = if ($entry.Source) { [string]$entry.Source } else { 'winget' }
        $name = ([string]$entry.Name) -replace '[\x00-\x1f\x7f]', ''
        if ($name.Length -gt 256) { $name = $name.Substring(0, 256) }
        if (-not $name) { $name = $id }

        $reason = if ($id -notmatch $setting.IdPattern) { 'Invalid package Id' }
        elseif ($source -notin $setting.Sources) { "Unsupported source '$source'" }
        if ($reason) {
            $shownId = $id -replace '[\x00-\x1f\x7f]', ''
            if ($shownId.Length -gt 128) { $shownId = $shownId.Substring(0, 128) }
            $rejected.Add([pscustomobject]@{ Id = $shownId; Name = $name; Version = ''; Source = ($source -replace '[\x00-\x1f\x7f]', ''); Reason = $reason })
            continue
        }
        if ($seen.ContainsKey($id)) { continue }
        $seen[$id] = $true

        # Versions are only used with -UsePinnedVersion; ranges such as "> 2025.3" or "Unknown" are dropped, not rejected.
        $version = [string]$entry.Version
        if ($version -notmatch $setting.VersionPattern -or $version -eq 'Unknown') { $version = '' }
        $packages.Add([pscustomobject]@{ Id = $id; Name = $name; Version = $version; Source = $source })
    }

    [pscustomobject]@{
        Source   = $location
        Packages = $packages.ToArray()
        Rejected = $rejected.ToArray()
    }
}

function Compare-AppSyncState {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        # Output of Import-AppSyncProfile.
        [Parameter(Mandatory)]
        [psobject]$Desired,

        # Defaults to Get-AppSyncInventory.
        [psobject[]]$Inventory,

        # Defaults to Get-AppSyncExclusion.
        [AllowEmptyCollection()]
        [string[]]$Exclusion
    )

    if (-not $PSBoundParameters.ContainsKey('Inventory')) { $Inventory = @(Get-AppSyncInventory) }
    if (-not $PSBoundParameters.ContainsKey('Exclusion')) { $Exclusion = @(Get-AppSyncExclusion) }

    $installed = @{}
    foreach ($item in $Inventory) {
        if ($item.Managed -and -not $installed.ContainsKey($item.Id)) { $installed[$item.Id] = $item }
    }
    foreach ($package in @($Desired.Packages)) {
        $current = $installed[$package.Id]
        $status = if (Test-AppSyncExcluded -Id $package.Id -Pattern $Exclusion) { 'Excluded' }
        elseif (-not $current) { 'Missing' }
        elseif ($current.IsUpdateAvailable) { 'UpdateAvailable' }
        else { 'UpToDate' }
        [pscustomobject]@{
            Id               = $package.Id
            Name             = $package.Name
            Source           = $package.Source
            ProfileVersion   = $package.Version
            InstalledVersion = if ($current) { $current.InstalledVersion } else { '' }
            Status           = $status
            Reason           = ''
        }
    }
    foreach ($item in @($Desired.Rejected)) {
        [pscustomobject]@{
            Id               = $item.Id
            Name             = $item.Name
            Source           = $item.Source
            ProfileVersion   = ''
            InstalledVersion = ''
            Status           = 'Rejected'
            Reason           = $item.Reason
        }
    }
}

function Resolve-AppSyncAction {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        # A row from Compare-AppSyncState (Status, ProfileVersion).
        [Parameter(Mandatory)]
        [psobject]$Row,

        [switch]$NoUpgrade,
        [switch]$UsePinnedVersion
    )

    switch ($Row.Status) {
        'Missing' { 'Install' }
        # A pinned app keeps its version: never upgrade it past the pin.
        'UpdateAvailable' { if ($NoUpgrade -or ($UsePinnedVersion -and $Row.ProfileVersion)) { 'Skip' } else { 'Upgrade' } }
        default { 'Skip' }
    }
}

function Write-AppSyncLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^\d{8}-\d{6}$')]
        [string]$RunId,

        [Parameter(Mandatory)]
        [psobject]$Entry
    )

    $directory = (Get-AppSyncSetting).LogDir
    if (-not (Test-Path -LiteralPath $directory)) { $null = New-Item -ItemType Directory -Path $directory -Force }
    $line = $Entry | Select-Object -Property @{ Name = 'Time'; Expression = { (Get-Date).ToString('o') } }, * | ConvertTo-Json -Compress
    Add-Content -LiteralPath (Join-Path $directory "$RunId.jsonl") -Value $line -Encoding utf8
}

function Read-AppSyncJournal {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^\d{8}-\d{6}$')]
        [string]$RunId
    )

    $file = Join-Path (Get-AppSyncSetting).LogDir "$RunId.jsonl"
    if (-not (Test-Path -LiteralPath $file)) { throw "No AppSync log found for run $RunId." }
    Get-Content -LiteralPath $file -Encoding utf8 | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json }
}

function Get-AppSyncRun {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $setting = Get-AppSyncSetting
    if (-not (Test-Path -LiteralPath $setting.LogDir)) { return }
    $files = Get-ChildItem -LiteralPath $setting.LogDir -Filter '*.jsonl' | Where-Object { $_.BaseName -match '^\d{8}-\d{6}$' } | Sort-Object Name -Descending
    foreach ($file in $files) {
        $entries = @(Read-AppSyncJournal -RunId $file.BaseName)
        $snapshot = Join-Path $setting.SnapshotDir "$($file.BaseName).json"
        [pscustomobject]@{
            RunId       = $file.BaseName
            Installed   = @($entries | Where-Object { $_.Action -eq 'Install' -and $_.Status -eq 'Ok' }).Count
            Upgraded    = @($entries | Where-Object { $_.Action -eq 'Upgrade' -and $_.Status -eq 'Ok' }).Count
            Uninstalled = @($entries | Where-Object { $_.Action -eq 'Uninstall' -and $_.Status -eq 'Ok' }).Count
            Failed      = @($entries | Where-Object { $_.Action -in 'Install', 'Upgrade', 'Uninstall' -and $_.Status -notin 'Ok', 'Cancelled' }).Count
            Snapshot    = if (Test-Path -LiteralPath $snapshot) { $snapshot } else { '' }
            Log         = $file.FullName
        }
    }
}

function New-AppSyncSnapshot {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [ValidatePattern('^\d{8}-\d{6}$')]
        [string]$RunId = (Get-Date -Format 'yyyyMMdd-HHmmss')
    )

    $snapshotPath = Join-Path (Get-AppSyncSetting).SnapshotDir "$RunId.json"
    if ($PSCmdlet.ShouldProcess($snapshotPath, 'Save snapshot of installed apps')) {
        Export-AppSyncProfile -Path $snapshotPath -NoExclusion -Confirm:$false
    }
}

function New-AppSyncRestorePoint {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param(
        [string]$Description = 'AppSync'
    )

    if (-not (Test-AppSyncAdmin)) {
        Write-Warning 'A restore point needs an elevated PowerShell session; skipped.'
        return $false
    }
    if (-not $PSCmdlet.ShouldProcess('Windows', "Create restore point '$Description'")) { return $false }
    # Checkpoint-Computer is not native to PowerShell 7, so call the CIM class directly. Type 0 = application install, event 100 = begin change.
    $arguments = @{ Description = $Description; RestorePointType = [uint32]0; EventType = [uint32]100 }
    $outcome = Invoke-CimMethod -Namespace root/default -ClassName SystemRestore -MethodName CreateRestorePoint -Arguments $arguments -ErrorAction Stop
    if ($outcome.ReturnValue -ne 0) {
        Write-Warning "Could not create a restore point (code $($outcome.ReturnValue)). Check that System Protection is on for the system drive."
        return $false
    }
    Write-Verbose 'Restore point requested. Windows skips it when another one was created in the last 24 hours.'
    $true
}

function Install-AppSyncPackage {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    [OutputType([pscustomobject])]
    param(
        # Rows from Compare-AppSyncState.
        [Parameter(Mandatory, ValueFromPipeline)]
        [psobject[]]$InputObject,

        [switch]$NoUpgrade,
        [switch]$UsePinnedVersion,

        [ValidateSet('Default', 'User', 'Machine')]
        [string]$Scope = 'Default',

        [switch]$CreateRestorePoint,
        [switch]$NoSnapshot,

        # Cancel to stop after the current package. A running installer is never killed.
        [System.Threading.CancellationToken]$CancellationToken = [System.Threading.CancellationToken]::None
    )

    begin {
        $runId = Get-Date -Format 'yyyyMMdd-HHmmss'
        $started = $false
    }
    process {
        foreach ($row in $InputObject) {
            $action = Resolve-AppSyncAction -Row $row -NoUpgrade:$NoUpgrade -UsePinnedVersion:$UsePinnedVersion
            $result = [pscustomobject]@{
                RunId          = $runId
                Action         = $action
                Id             = $row.Id
                Name           = $row.Name
                Source         = $row.Source
                Version        = ''
                Status         = 'Skipped'
                RebootRequired = $false
                Message        = $row.Status
            }
            if ($action -eq 'Skip') { $result; continue }
            if ($CancellationToken.IsCancellationRequested) {
                $result.Status = 'Cancelled'
                $result.Message = 'Stopped before this package.'
                $result
                continue
            }

            $version = if ($action -eq 'Install' -and $UsePinnedVersion -and $row.ProfileVersion) { $row.ProfileVersion } else { '' }
            $result.Version = $version
            $target = if ($version) { "$($row.Id) $version ($($row.Source))" } else { "$($row.Id) ($($row.Source))" }
            if (-not $PSCmdlet.ShouldProcess($target, $action)) {
                $result.Status = 'WhatIf'
                $result.Message = ''
                $result
                continue
            }

            if (-not $started) {
                $started = $true
                Write-AppSyncLog -RunId $runId -Entry ([pscustomobject]@{ RunId = $runId; Action = 'RunStart'; Status = 'Ok'; Message = "NoUpgrade=$NoUpgrade UsePinnedVersion=$UsePinnedVersion Scope=$Scope" })
                if (-not $NoSnapshot) {
                    Write-Progress -Id 1 -Activity 'AppSync' -Status 'Saving a snapshot of the installed apps...'
                    try {
                        $null = New-AppSyncSnapshot -RunId $runId -Confirm:$false
                    }
                    catch {
                        throw "Could not save a snapshot, so nothing was changed: $($_.Exception.Message) Use -NoSnapshot to skip the snapshot."
                    }
                }
                if ($CreateRestorePoint) {
                    Write-Progress -Id 1 -Activity 'AppSync' -Status 'Creating a system restore point...'
                    $null = New-AppSyncRestorePoint -Description "AppSync $runId" -Confirm:$false
                }
            }

            Write-Progress -Id 1 -Activity 'AppSync' -Status "$action $($row.Id)..."
            # Never pass -Override, -Custom, -Location, -AllowHashMismatch or -Force: installer arguments never come from a profile.
            $arguments = @{ Id = $row.Id; MatchOption = 'Equals'; Mode = 'Silent'; ErrorAction = 'Stop' }
            if ($row.Source) { $arguments.Source = $row.Source }
            try {
                $outcome = if ($action -eq 'Install') {
                    if ($version) { $arguments.Version = $version }
                    if ($Scope -eq 'User') { $arguments.Scope = 'User' }
                    elseif ($Scope -eq 'Machine') { $arguments.Scope = 'System' }
                    Install-WinGetPackage @arguments
                }
                else {
                    Update-WinGetPackage @arguments
                }
                $result.Status = [string]$outcome.Status
                $result.RebootRequired = [bool]$outcome.RebootRequired
                $result.Message = if ($outcome.Succeeded()) { '' } else { [string]$outcome.ErrorMessage() }
            }
            catch {
                $result.Status = 'Error'
                $result.Message = $_.Exception.Message
            }
            Write-AppSyncLog -RunId $runId -Entry $result
            $result
        }
    }
    end {
        Write-Progress -Id 1 -Activity 'AppSync' -Completed
    }
}

function Get-AppSyncUndoPlan {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^\d{8}-\d{6}$')]
        [string]$RunId
    )

    $entries = @(Read-AppSyncJournal -RunId $RunId)
    $removed = @{}
    foreach ($entry in $entries) { if ($entry.Action -eq 'Uninstall' -and $entry.Status -eq 'Ok') { $removed[$entry.Id] = $true } }
    [pscustomobject]@{
        RunId     = $RunId
        Uninstall = @($entries | Where-Object { $_.Action -eq 'Install' -and $_.Status -eq 'Ok' -and -not $removed[$_.Id] })
        Upgraded  = @($entries | Where-Object { $_.Action -eq 'Upgrade' -and $_.Status -eq 'Ok' })
    }
}

function Undo-AppSyncRun {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^\d{8}-\d{6}$')]
        [string]$RunId,

        [System.Threading.CancellationToken]$CancellationToken = [System.Threading.CancellationToken]::None
    )

    $plan = Get-AppSyncUndoPlan -RunId $RunId
    if ($plan.Upgraded) { Write-Warning "Upgrades cannot be undone: $(@($plan.Upgraded.Id) -join ', ')" }
    if (-not $plan.Uninstall) {
        Write-Warning "Run $RunId has no installs left to undo."
        return
    }
    foreach ($entry in $plan.Uninstall) {
        $result = [pscustomobject]@{
            RunId          = $RunId
            Action         = 'Uninstall'
            Id             = $entry.Id
            Name           = $entry.Name
            Source         = $entry.Source
            Version        = ''
            Status         = 'Cancelled'
            RebootRequired = $false
            Message        = ''
        }
        if ($CancellationToken.IsCancellationRequested) { $result; continue }
        if (-not $PSCmdlet.ShouldProcess("$($entry.Id) ($($entry.Source))", 'Uninstall')) {
            $result.Status = 'WhatIf'
            $result
            continue
        }
        Write-Progress -Id 1 -Activity 'AppSync' -Status "Uninstall $($entry.Id)..."
        $arguments = @{ Id = $entry.Id; MatchOption = 'Equals'; Mode = 'Silent'; ErrorAction = 'Stop' }
        if ($entry.Source) { $arguments.Source = $entry.Source }
        try {
            $outcome = Uninstall-WinGetPackage @arguments
            $result.Status = [string]$outcome.Status
            $result.RebootRequired = [bool]$outcome.RebootRequired
            $result.Message = if ($outcome.Succeeded()) { '' } else { [string]$outcome.ErrorMessage() }
        }
        catch {
            $result.Status = 'Error'
            $result.Message = $_.Exception.Message
        }
        Write-AppSyncLog -RunId $RunId -Entry $result
        $result
    }
    Write-Progress -Id 1 -Activity 'AppSync' -Completed
}

#endregion

#region Gui

function Show-AppSyncGui {
    [CmdletBinding()]
    param(
        # Profile file or https:// URL to load on start.
        [string]$Path
    )

    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase

    # No custom colors: system brushes keep high contrast themes working. Glyphs come from Segoe Fluent Icons.
    $xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="AppSync - Windows app sync toolkit" Width="1120" Height="760" MinWidth="900" MinHeight="600"
        WindowStartupLocation="CenterScreen" FontSize="14">
  <Window.Resources>
    <Style x:Key="Glyph" TargetType="TextBlock">
      <Setter Property="FontFamily" Value="Segoe Fluent Icons, Segoe MDL2 Assets"/>
      <Setter Property="FontSize" Value="16"/>
      <Setter Property="VerticalAlignment" Value="Center"/>
      <Setter Property="Margin" Value="0,0,8,0"/>
    </Style>
  </Window.Resources>
  <Grid Margin="16">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>

    <Border x:Name="InfoBar" Visibility="Collapsed" Margin="0,0,0,12" Padding="12,8" BorderThickness="1" CornerRadius="4"
            BorderBrush="{DynamicResource {x:Static SystemColors.ActiveBorderBrushKey}}">
      <DockPanel>
        <TextBlock x:Name="InfoGlyph" DockPanel.Dock="Left" Style="{StaticResource Glyph}"/>
        <Button x:Name="InfoClose" DockPanel.Dock="Right" Margin="12,0,0,0" Padding="12,4" Content="Dismiss" AutomationProperties.Name="Dismiss message"/>
        <TextBlock x:Name="InfoText" VerticalAlignment="Center" TextWrapping="Wrap" AutomationProperties.LiveSetting="Assertive"/>
      </DockPanel>
    </Border>

    <TabControl x:Name="Tabs" Grid.Row="1">
      <TabItem Header="_Restore / sync">
        <Grid Margin="12">
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
          </Grid.RowDefinitions>

          <DockPanel Margin="0,0,0,12">
            <Button x:Name="OpenProfile" DockPanel.Dock="Left" Margin="0,0,8,0" Padding="12,6" AutomationProperties.Name="Open profile (Ctrl+O)">
              <StackPanel Orientation="Horizontal"><TextBlock Style="{StaticResource Glyph}" Text="&#xE8E5;"/><AccessText Text="_Open profile..."/></StackPanel>
            </Button>
            <Button x:Name="Rescan" DockPanel.Dock="Left" Margin="0,0,8,0" Padding="12,6" AutomationProperties.Name="Rescan installed apps (F5)">
              <StackPanel Orientation="Horizontal"><TextBlock Style="{StaticResource Glyph}" Text="&#xE72C;"/><AccessText Text="Resca_n"/></StackPanel>
            </Button>
            <Button x:Name="LoadUrl" DockPanel.Dock="Right" Padding="12,6" Content="_Load URL"/>
            <TextBox x:Name="UrlBox" DockPanel.Dock="Right" Width="300" Margin="0,0,8,0" VerticalContentAlignment="Center"/>
            <Label DockPanel.Dock="Right" Content="https _URL:" Target="{Binding ElementName=UrlBox}" VerticalAlignment="Center"/>
            <TextBlock x:Name="ProfileText" Margin="8,0" VerticalAlignment="Center" TextTrimming="CharacterEllipsis" Text="No profile loaded"/>
          </DockPanel>

          <DockPanel Grid.Row="1" Margin="0,0,0,8">
            <Label DockPanel.Dock="Left" Content="_Search:" Target="{Binding ElementName=SearchBox}" VerticalAlignment="Center"/>
            <TextBox x:Name="SearchBox" DockPanel.Dock="Left" Width="240" VerticalContentAlignment="Center"/>
            <Label DockPanel.Dock="Left" Margin="12,0,0,0" Content="S_tatus:" Target="{Binding ElementName=StatusFilter}" VerticalAlignment="Center"/>
            <ComboBox x:Name="StatusFilter" DockPanel.Dock="Left" Width="180" SelectedIndex="0" SelectedValuePath="Tag">
              <ComboBoxItem Content="All" Tag=""/>
              <ComboBoxItem Content="Will change" Tag="Action IN ('Install','Upgrade')"/>
              <ComboBoxItem Content="Missing" Tag="Status = 'Missing'"/>
              <ComboBoxItem Content="Update available" Tag="Status = 'UpdateAvailable'"/>
              <ComboBoxItem Content="Up to date" Tag="Status = 'UpToDate'"/>
              <ComboBoxItem Content="Excluded" Tag="Status = 'Excluded'"/>
              <ComboBoxItem Content="Rejected" Tag="Status = 'Rejected'"/>
            </ComboBox>
            <Button x:Name="SelectNone" DockPanel.Dock="Right" Padding="12,4" Content="Select none"/>
            <Button x:Name="SelectChanges" DockPanel.Dock="Right" Margin="0,0,8,0" Padding="12,4" Content="Select missing and updates"/>
            <Border/>
          </DockPanel>

          <Grid Grid.Row="2">
            <DataGrid x:Name="RestoreGrid" AutoGenerateColumns="False" CanUserAddRows="False" CanUserDeleteRows="False"
                      HeadersVisibility="Column" GridLinesVisibility="Horizontal" SelectionMode="Extended"
                      EnableRowVirtualization="True" AutomationProperties.Name="Apps in the profile">
              <DataGrid.Columns>
                <DataGridTemplateColumn Header="Select" Width="70" SortMemberPath="Selected">
                  <DataGridTemplateColumn.CellTemplate>
                    <DataTemplate>
                      <CheckBox HorizontalAlignment="Center" VerticalAlignment="Center"
                                IsChecked="{Binding Selected, Mode=TwoWay, UpdateSourceTrigger=PropertyChanged}"
                                AutomationProperties.Name="{Binding Id, StringFormat='Select {0}'}"/>
                    </DataTemplate>
                  </DataGridTemplateColumn.CellTemplate>
                </DataGridTemplateColumn>
                <DataGridTextColumn Header="Name" Binding="{Binding Name}" IsReadOnly="True" Width="2*"/>
                <DataGridTextColumn Header="Id" Binding="{Binding Id}" IsReadOnly="True" Width="2*"/>
                <DataGridTextColumn Header="Source" Binding="{Binding Source}" IsReadOnly="True" Width="Auto"/>
                <DataGridTextColumn Header="Profile version" Binding="{Binding ProfileVersion}" IsReadOnly="True" Width="Auto"/>
                <DataGridTextColumn Header="Installed" Binding="{Binding InstalledVersion}" IsReadOnly="True" Width="Auto"/>
                <DataGridTextColumn Header="Status" Binding="{Binding Status}" IsReadOnly="True" Width="Auto"/>
                <DataGridTextColumn Header="Action" Binding="{Binding Action}" IsReadOnly="True" Width="Auto"/>
                <DataGridTextColumn Header="Result" Binding="{Binding Result}" IsReadOnly="True" Width="2*"/>
              </DataGrid.Columns>
            </DataGrid>
            <TextBlock x:Name="EmptyText" HorizontalAlignment="Center" VerticalAlignment="Center" TextAlignment="Center" TextWrapping="Wrap" MaxWidth="520"
                       Text="No profile loaded. Open a profile (Ctrl+O), load one from an https URL, or use the Export tab to save this PC's apps first."/>
          </Grid>

          <TextBlock x:Name="SummaryText" Grid.Row="3" Margin="0,8,0,0" FontWeight="SemiBold"/>

          <WrapPanel Grid.Row="4" Margin="0,8,0,0">
            <CheckBox x:Name="UpgradeBox" Margin="0,0,24,8" VerticalAlignment="Center" IsChecked="True" Content="Up_grade installed apps (cannot be undone)"/>
            <CheckBox x:Name="PinBox" Margin="0,0,24,8" VerticalAlignment="Center" Content="Use _pinned versions from the profile"/>
            <Label Margin="0,0,0,8" Padding="0,0,8,0" VerticalAlignment="Center" Content="Install sc_ope:" Target="{Binding ElementName=ScopeBox}"/>
            <ComboBox x:Name="ScopeBox" Margin="0,0,24,8" Width="240" SelectedIndex="0" SelectedValuePath="Tag">
              <ComboBoxItem Content="Default (installer decides)" Tag="Default"/>
              <ComboBoxItem Content="Current user" Tag="User"/>
              <ComboBoxItem Content="All users (machine)" Tag="Machine"/>
            </ComboBox>
            <CheckBox x:Name="RestorePointBox" Margin="0,0,24,8" VerticalAlignment="Center" Content="Create a system restore _point first (administrator)"/>
          </WrapPanel>

          <DockPanel Grid.Row="5" Margin="0,4,0,0">
            <Button x:Name="ApplyButton" DockPanel.Dock="Right" Padding="16,6" IsEnabled="False" AutomationProperties.Name="Apply changes">
              <StackPanel Orientation="Horizontal"><TextBlock Style="{StaticResource Glyph}" Text="&#xE768;"/><AccessText Text="_Apply..."/></StackPanel>
            </Button>
            <Button x:Name="DryRunButton" DockPanel.Dock="Right" Margin="0,0,8,0" Padding="16,6" IsEnabled="False" AutomationProperties.Name="Dry run, changes nothing">
              <StackPanel Orientation="Horizontal"><TextBlock Style="{StaticResource Glyph}" Text="&#xE7B3;"/><AccessText Text="_Dry run"/></StackPanel>
            </Button>
            <CheckBox x:Name="ConsentBox" VerticalAlignment="Center">
              <TextBlock TextWrapping="Wrap" Text="I accept the license agreements of the apps AppSync installs or upgrades."/>
            </CheckBox>
          </DockPanel>
        </Grid>
      </TabItem>

      <TabItem Header="_Export">
        <Grid Margin="12">
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
          </Grid.RowDefinitions>
          <WrapPanel>
            <Button x:Name="ScanButton" Margin="0,0,8,8" Padding="12,6" AutomationProperties.Name="Scan this PC (Ctrl+E)">
              <StackPanel Orientation="Horizontal"><TextBlock Style="{StaticResource Glyph}" Text="&#xE72C;"/><AccessText Text="S_can this PC"/></StackPanel>
            </Button>
            <Button x:Name="SaveProfileButton" Margin="0,0,8,8" Padding="12,6" IsEnabled="False" AutomationProperties.Name="Save profile as">
              <StackPanel Orientation="Horizontal"><TextBlock Style="{StaticResource Glyph}" Text="&#xE74E;"/><AccessText Text="Sa_ve profile as..."/></StackPanel>
            </Button>
            <Button x:Name="SaveUnmanagedButton" Margin="0,0,8,8" Padding="12,6" IsEnabled="False" Content="Save _manual-install list as CSV..."/>
            <Button x:Name="EditExclusionsButton" Margin="0,0,8,8" Padding="12,6" Content="Edit e_xclusions..."/>
          </WrapPanel>
          <CheckBox x:Name="UseExclusionsBox" Grid.Row="1" Margin="0,4,0,12" IsChecked="True"
                    Content="Leave out runtimes and system components (built-in list plus your exclusions.txt)"/>
          <Grid Grid.Row="2">
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width="*"/>
              <ColumnDefinition Width="16"/>
              <ColumnDefinition Width="*"/>
            </Grid.ColumnDefinitions>
            <DockPanel>
              <TextBlock x:Name="ExportCount" DockPanel.Dock="Top" Margin="0,0,0,8" FontWeight="SemiBold" Text="Will be exported: scan first"/>
              <DataGrid x:Name="ExportGrid" AutoGenerateColumns="False" IsReadOnly="True" HeadersVisibility="Column" GridLinesVisibility="Horizontal"
                        AutomationProperties.Name="Apps that will be exported">
                <DataGrid.Columns>
                  <DataGridTextColumn Header="Name" Binding="{Binding Name}" Width="2*"/>
                  <DataGridTextColumn Header="Id" Binding="{Binding Id}" Width="2*"/>
                  <DataGridTextColumn Header="Version" Binding="{Binding Version}" Width="*"/>
                  <DataGridTextColumn Header="Source" Binding="{Binding Source}" Width="Auto"/>
                </DataGrid.Columns>
              </DataGrid>
            </DockPanel>
            <DockPanel Grid.Column="2">
              <TextBlock x:Name="UnmanagedCount" DockPanel.Dock="Top" FontWeight="SemiBold" Text="Not restorable by winget: scan first"/>
              <TextBlock DockPanel.Dock="Top" Margin="0,0,0,8" TextWrapping="Wrap" Text="winget cannot reinstall these apps. Reinstall them by hand on the new PC."/>
              <DataGrid x:Name="UnmanagedGrid" AutoGenerateColumns="False" IsReadOnly="True" HeadersVisibility="Column" GridLinesVisibility="Horizontal"
                        AutomationProperties.Name="Apps winget cannot reinstall">
                <DataGrid.Columns>
                  <DataGridTextColumn Header="Name" Binding="{Binding Name}" Width="2*"/>
                  <DataGridTextColumn Header="Version" Binding="{Binding InstalledVersion}" Width="*"/>
                  <DataGridTextColumn Header="Origin" Binding="{Binding Origin}" Width="*"/>
                </DataGrid.Columns>
              </DataGrid>
            </DockPanel>
          </Grid>
        </Grid>
      </TabItem>

      <TabItem Header="_History">
        <Grid Margin="12">
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
          </Grid.RowDefinitions>
          <WrapPanel>
            <Button x:Name="RefreshRunsButton" Margin="0,0,8,8" Padding="12,6" Content="Refresh"/>
            <Button x:Name="LoadSnapshotButton" Margin="0,0,8,8" Padding="12,6" Content="Load _snapshot into Restore tab"/>
            <Button x:Name="UndoRunButton" Margin="0,0,8,8" Padding="12,6" AutomationProperties.Name="Undo run, uninstall its installs">
              <StackPanel Orientation="Horizontal"><TextBlock Style="{StaticResource Glyph}" Text="&#xE7A7;"/><AccessText Text="_Undo run (uninstall)..."/></StackPanel>
            </Button>
            <Button x:Name="CopyReportButton" Margin="0,0,8,8" Padding="12,6" Content="Copy error _report"/>
            <Button x:Name="OpenDataButton" Margin="0,0,8,8" Padding="12,6" Content="Open data _folder"/>
          </WrapPanel>
          <DataGrid x:Name="RunGrid" Grid.Row="1" AutoGenerateColumns="False" IsReadOnly="True" SelectionMode="Single" HeadersVisibility="Column"
                    GridLinesVisibility="Horizontal" AutomationProperties.Name="Previous runs">
            <DataGrid.Columns>
              <DataGridTextColumn Header="Run" Binding="{Binding RunId}" Width="Auto"/>
              <DataGridTextColumn Header="Installed" Binding="{Binding Installed}" Width="Auto"/>
              <DataGridTextColumn Header="Upgraded" Binding="{Binding Upgraded}" Width="Auto"/>
              <DataGridTextColumn Header="Uninstalled" Binding="{Binding Uninstalled}" Width="Auto"/>
              <DataGridTextColumn Header="Failed" Binding="{Binding Failed}" Width="Auto"/>
              <DataGridTextColumn Header="Snapshot file" Binding="{Binding Snapshot}" Width="*"/>
            </DataGrid.Columns>
          </DataGrid>
          <TextBlock Grid.Row="2" Margin="0,8,0,0" TextWrapping="Wrap"
                     Text="Undo uninstalls only the apps AppSync installed in that run. Upgrades cannot be undone. A snapshot is the list of apps installed before the run."/>
        </Grid>
      </TabItem>
    </TabControl>

    <Expander Grid.Row="2" Margin="0,12,0,0" Header="Activity _log">
      <TextBox x:Name="LogBox" Height="140" IsReadOnly="True" TextWrapping="NoWrap" FontFamily="Cascadia Mono, Consolas"
               VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto" AutomationProperties.Name="Activity log"/>
    </Expander>

    <DockPanel Grid.Row="3" Margin="0,12,0,0">
      <ProgressBar x:Name="Progress" DockPanel.Dock="Left" Width="200" Height="8" VerticalAlignment="Center" AutomationProperties.Name="Progress"/>
      <Button x:Name="StopButton" DockPanel.Dock="Right" Padding="12,4" IsEnabled="False" AutomationProperties.Name="Stop after the current package">
        <StackPanel Orientation="Horizontal"><TextBlock Style="{StaticResource Glyph}" Text="&#xE71A;"/><TextBlock Text="Stop after current"/></StackPanel>
      </Button>
      <TextBlock x:Name="EnvText" DockPanel.Dock="Right" Margin="12,0" VerticalAlignment="Center"/>
      <TextBlock x:Name="StatusText" Margin="12,0" VerticalAlignment="Center" TextTrimming="CharacterEllipsis" Text="Ready" AutomationProperties.LiveSetting="Polite"/>
    </DockPanel>
  </Grid>
</Window>
'@
    $window = [System.Windows.Markup.XamlReader]::Parse($xaml)
    # Windows 11 Fluent theme; Window.ThemeMode exists from .NET 9 (PowerShell 7.5) and is still marked experimental.
    if ($window.GetType().GetProperty('ThemeMode')) { $window.ThemeMode = 'System' }

    $c = @{}
    foreach ($name in 'InfoBar', 'InfoGlyph', 'InfoText', 'InfoClose', 'Tabs', 'OpenProfile', 'Rescan', 'UrlBox', 'LoadUrl', 'ProfileText',
        'SearchBox', 'StatusFilter', 'SelectChanges', 'SelectNone', 'RestoreGrid', 'EmptyText', 'SummaryText', 'UpgradeBox', 'PinBox',
        'ScopeBox', 'RestorePointBox', 'ConsentBox', 'DryRunButton', 'ApplyButton', 'ScanButton', 'SaveProfileButton', 'SaveUnmanagedButton',
        'EditExclusionsButton', 'UseExclusionsBox', 'ExportCount', 'ExportGrid', 'UnmanagedCount', 'UnmanagedGrid', 'RefreshRunsButton',
        'LoadSnapshotButton', 'UndoRunButton', 'CopyReportButton', 'OpenDataButton', 'RunGrid', 'LogBox', 'Progress', 'StatusText', 'EnvText', 'StopButton') {
        $c[$name] = $window.FindName($name)
    }

    $settings = Get-AppSyncSetting
    $ui = @{ Job = $null; Cts = $null; CloseWhenDone = $false; Loading = $false; StartPath = $Path; ProfileLocation = $null; Export = $null; RowIndex = @{}; Total = 0; Done = 0; Failed = 0; Reboot = $false; DryRun = $false }

    $table = [System.Data.DataTable]::new('Packages')
    foreach ($name in 'Id', 'Name', 'Source', 'ProfileVersion', 'InstalledVersion', 'Status', 'Action', 'Result') {
        ($table.Columns.Add($name, [string])).DefaultValue = ''
    }
    ($table.Columns.Add('Selected', [bool])).DefaultValue = $false
    $c.RestoreGrid.ItemsSource = $table.DefaultView

    $addLog = {
        param([string]$Text)
        $c.LogBox.AppendText("[$(Get-Date -Format 'HH:mm:ss')] $Text`r`n")
        $c.LogBox.ScrollToEnd()
    }
    $announce = {
        param($Element)
        $peer = [System.Windows.Automation.Peers.UIElementAutomationPeer]::CreatePeerForElement($Element)
        if ($peer) { $peer.RaiseAutomationEvent([System.Windows.Automation.Peers.AutomationEvents]::LiveRegionChanged) }
    }
    $showInfo = {
        param([string]$Severity, [string]$Text)
        $glyphs = @{ Info = 0xE946; Warning = 0xE7BA; Error = 0xEA39; Success = 0xE73E }
        $c.InfoGlyph.Text = [string][char]$glyphs[$Severity]
        [System.Windows.Automation.AutomationProperties]::SetName($c.InfoGlyph, $Severity)
        $c.InfoText.Text = "${Severity}: $Text"
        $c.InfoBar.Visibility = 'Visible'
        & $addLog "${Severity}: $Text"
        & $announce $c.InfoText
    }
    $refreshSummary = {
        # Read rows through the indexer: a row the DataGrid is still editing only shows its new values there, not in DataTable.Select.
        $install = 0; $upgrade = 0; $rejected = 0
        foreach ($row in $table.Rows) {
            if ($row['Action'] -eq 'Install') { $install++ } elseif ($row['Action'] -eq 'Upgrade') { $upgrade++ }
            if ($row['Status'] -eq 'Rejected') { $rejected++ }
        }
        $c.SummaryText.Text = if ($table.Rows.Count) { "$install to install, $upgrade to upgrade, $($table.Rows.Count) apps in the profile, $rejected rejected" } else { '' }
        $c.EmptyText.Visibility = if ($table.Rows.Count) { 'Collapsed' } else { 'Visible' }
        $c.DryRunButton.IsEnabled = ($install + $upgrade) -gt 0 -and -not $ui.Job
        $c.ApplyButton.IsEnabled = ($install + $upgrade) -gt 0 -and [bool]$c.ConsentBox.IsChecked -and -not $ui.Job
    }
    $updateAction = {
        param($Row)
        $Row['Action'] = if ($Row['Selected']) {
            $state = [pscustomobject]@{ Status = $Row['Status']; ProfileVersion = $Row['ProfileVersion'] }
            Resolve-AppSyncAction -Row $state -NoUpgrade:(-not $c.UpgradeBox.IsChecked) -UsePinnedVersion:([bool]$c.PinBox.IsChecked)
        }
        else { '' }
    }
    $updateAllActions = {
        $ui.Loading = $true
        foreach ($row in $table.Rows) { & $updateAction $row }
        $ui.Loading = $false
        & $refreshSummary
    }
    $applyFilter = {
        $parts = @()
        $query = $c.SearchBox.Text.Trim()
        if ($query) {
            # Escape for DataView.RowFilter: quotes double up, LIKE wildcards go in brackets.
            $escaped = ($query -replace "'", "''") -replace '([\[\]\*%])', '[$1]'
            $parts += "(Id LIKE '%$escaped%' OR Name LIKE '%$escaped%')"
        }
        if ($c.StatusFilter.SelectedValue) { $parts += [string]$c.StatusFilter.SelectedValue }
        $table.DefaultView.RowFilter = $parts -join ' AND '
    }
    $fillTable = {
        param($Rows)
        $ui.Loading = $true
        $table.BeginLoadData()
        $table.Clear()
        $ui.RowIndex = @{}
        foreach ($item in $Rows) {
            $row = $table.NewRow()
            foreach ($name in 'Id', 'Name', 'Source', 'ProfileVersion', 'InstalledVersion', 'Status') { $row[$name] = [string]$item.$name }
            $row['Result'] = [string]$item.Reason
            $row['Selected'] = $item.Status -in 'Missing', 'UpdateAvailable'
            $table.Rows.Add($row)
            if ($item.Status -ne 'Rejected') { $ui.RowIndex[[string]$item.Id] = $row }
        }
        $table.EndLoadData()
        $ui.Loading = $false
        & $updateAllActions
    }
    $setBusy = {
        param([bool]$Busy, [string]$Text)
        $c.Tabs.IsEnabled = -not $Busy
        $c.Progress.IsIndeterminate = $Busy
        if (-not $Busy) { $c.Progress.Value = 0; $c.StopButton.IsEnabled = $false }
        if ($Text) { $c.StatusText.Text = $Text }
        & $refreshSummary
    }

    # Long work runs in a separate runspace with copies of the AppSync functions; a timer on the UI thread drains its output,
    # so no WPF object is touched from another thread and the window never freezes.
    $functionEntries = @(foreach ($command in Get-Command -CommandType Function -Name '*-AppSync*') {
            [System.Management.Automation.Runspaces.SessionStateFunctionEntry]::new($command.Name, $command.Definition)
        })
    $timer = [System.Windows.Threading.DispatcherTimer]::new()
    $timer.Interval = [timespan]::FromMilliseconds(200)
    $startJob = {
        param([string]$Activity, [scriptblock]$Work, [hashtable]$Parameters, [scriptblock]$OnResult, [scriptblock]$OnComplete, [switch]$Cancellable)
        $sessionState = [initialsessionstate]::CreateDefault()
        foreach ($entry in $functionEntries) { $sessionState.Commands.Add($entry) }
        $shell = [powershell]::Create($sessionState)
        $null = $shell.AddScript($Work.ToString())
        if ($Parameters) { $null = $shell.AddParameters($Parameters) }
        $inputData = [System.Management.Automation.PSDataCollection[psobject]]::new()
        $inputData.Complete()
        $output = [System.Management.Automation.PSDataCollection[psobject]]::new()
        $ui.Job = @{ Shell = $shell; Output = $output; OnResult = $OnResult; OnComplete = $OnComplete; Cancellable = [bool]$Cancellable }
        $ui.Job.Handle = $shell.BeginInvoke($inputData, $output)
        & $setBusy $true $Activity
        $c.StopButton.IsEnabled = [bool]$Cancellable
        & $addLog $Activity
        $timer.Start()
    }
    $timer.Add_Tick({
            $job = $ui.Job
            if (-not $job) { $timer.Stop(); return }
            $finished = $job.Handle.IsCompleted
            foreach ($record in $job.Shell.Streams.Progress.ReadAll()) {
                if ($record.ActivityId -eq 1 -and $record.StatusDescription -and $record.RecordType -ne 'Completed') { $c.StatusText.Text = $record.StatusDescription }
            }
            foreach ($record in $job.Shell.Streams.Warning.ReadAll()) { & $addLog "Warning: $($record.Message)" }
            foreach ($record in $job.Shell.Streams.Error.ReadAll()) { & $addLog "Error: $record" }
            foreach ($item in $job.Output.ReadAll()) { if ($job.OnResult) { & $job.OnResult $item } }
            if (-not $finished) { return }

            $timer.Stop()
            $failure = $null
            try { $null = $job.Shell.EndInvoke($job.Handle) }
            catch { $failure = if ($_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message } }
            $job.Shell.Dispose()
            $ui.Job = $null
            & $setBusy $false 'Ready'
            if ($job.OnComplete) { & $job.OnComplete $failure }
            if ($ui.CloseWhenDone) { $window.Close() }
        })

    $loadProfile = {
        param([string]$Location)
        & $startJob -Activity "Loading $Location and scanning installed apps..." -Parameters @{ Location = $Location } -Work {
            param($Location)
            $desired = if ($Location -match '^[a-z][a-z0-9+.-]*://') { Import-AppSyncProfile -Uri $Location } else { Import-AppSyncProfile -Path $Location }
            [pscustomobject]@{ Profile = $desired; Rows = @(Compare-AppSyncState -Desired $desired) }
        } -OnResult {
            param($result)
            $ui.ProfileLocation = $result.Profile.Source
            $c.ProfileText.Text = $result.Profile.Source
            & $fillTable $result.Rows
            $rejected = @($result.Profile.Rejected).Count
            if ($rejected) { & $showInfo Warning "Profile entries rejected: $rejected (invalid Id or unsupported source). They have status Rejected and never run." }
        } -OnComplete {
            param($failure)
            if ($failure) { & $showInfo Error "Could not load the profile: $failure" }
            else { $c.StatusText.Text = "Loaded $($table.Rows.Count) apps." }
        }
    }
    $openProfile = {
        $dialog = [Microsoft.Win32.OpenFileDialog]::new()
        $dialog.Filter = 'App profile (*.json)|*.json|All files (*.*)|*.*'
        if ($dialog.ShowDialog($window)) { & $loadProfile $dialog.FileName }
    }
    $rescan = { if ($ui.ProfileLocation) { & $loadProfile $ui.ProfileLocation } else { & $openProfile } }

    $runPlan = {
        param([switch]$DryRun)
        $rows = @(foreach ($row in $table.Rows) {
                if ($row['Action'] -notin 'Install', 'Upgrade') { continue }
                [pscustomobject]@{ Id = $row['Id']; Name = $row['Name']; Source = $row['Source']; ProfileVersion = $row['ProfileVersion']; Status = $row['Status']; Action = $row['Action'] }
            })
        if (-not $rows) { return }
        if (-not $DryRun) {
            $list = {
                param($Items)
                $lines = @($Items | Select-Object -First 20 | ForEach-Object { "  $($_.Id)" })
                if ($Items.Count -gt 20) { $lines += "  ...and $($Items.Count - 20) more" }
                $lines -join "`n"
            }
            $installs = @($rows | Where-Object Action -EQ 'Install')
            $upgrades = @($rows | Where-Object Action -EQ 'Upgrade')
            $message = "AppSync will make these changes:`n"
            if ($installs) { $message += "`nInstall ($($installs.Count)):`n$(& $list $installs)`n" }
            if ($upgrades) { $message += "`nUpgrade ($($upgrades.Count)), cannot be undone:`n$(& $list $upgrades)`n" }
            $message += "`nA snapshot of the installed apps is saved first. Installers run silently and may ask for administrator approval. Continue?"
            if ([System.Windows.MessageBox]::Show($window, $message, 'AppSync - confirm changes', 'YesNo', 'Warning', 'No') -ne 'Yes') { return }
        }
        $options = @{
            NoUpgrade          = -not $c.UpgradeBox.IsChecked
            UsePinnedVersion   = [bool]$c.PinBox.IsChecked
            Scope              = [string]$c.ScopeBox.SelectedValue
            CreateRestorePoint = [bool]$c.RestorePointBox.IsChecked
            WhatIf             = [bool]$DryRun
        }
        $ui.Cts = [System.Threading.CancellationTokenSource]::new()
        $ui.Total = $rows.Count
        $ui.Done = 0
        $ui.Failed = 0
        $ui.Reboot = $false
        $ui.DryRun = [bool]$DryRun
        $activity = if ($DryRun) { 'Dry run: nothing will change...' } else { "Applying $($rows.Count) changes..." }
        & $startJob -Cancellable -Activity $activity -Parameters @{ Rows = $rows; Options = $options; Token = $ui.Cts.Token } -Work {
            param($Rows, $Options, $Token)
            $Rows | Install-AppSyncPackage @Options -CancellationToken $Token
        } -OnResult {
            param($result)
            $ui.Done++
            $c.Progress.IsIndeterminate = $false
            $c.Progress.Value = 100 * $ui.Done / [math]::Max(1, $ui.Total)
            $c.StatusText.Text = "$($ui.Done) of $($ui.Total): $($result.Action) $($result.Id) - $($result.Status)"
            $row = $ui.RowIndex[[string]$result.Id]
            if ($row) {
                $row['Result'] = switch ($result.Status) {
                    'Ok' { if ($result.RebootRequired) { 'Done (restart needed)' } else { 'Done' } }
                    'WhatIf' { "Would $($result.Action.ToLowerInvariant())" }
                    'Cancelled' { 'Cancelled' }
                    'Skipped' { 'Skipped' }
                    default { "Failed: $($result.Status) $($result.Message)".Trim() }
                }
                if ($result.Status -eq 'Ok') {
                    $row['Status'] = 'UpToDate'
                    $row['Selected'] = $false
                }
            }
            if ($result.Status -notin 'Ok', 'WhatIf', 'Skipped', 'Cancelled') { $ui.Failed++ }
            if ($result.RebootRequired) { $ui.Reboot = $true }
            & $addLog "$($result.Action) $($result.Id): $($result.Status) $($result.Message)"
        } -OnComplete {
            param($failure)
            if ($failure) { & $showInfo Error "The run stopped: $failure" }
            elseif ($ui.Failed) { & $showInfo Warning "$($ui.Failed) of $($ui.Total) changes failed. They stay selected: select Apply again to retry, or check the History tab." }
            elseif ($ui.Reboot) { & $showInfo Warning 'Done. Restart Windows to finish some installs.' }
            elseif ($ui.DryRun) { & $showInfo Info 'Dry run finished. Nothing was changed; the Result column shows what Apply would do.' }
            else { & $showInfo Success "Done: $($ui.Total) changes applied." }
            $ui.Cts.Dispose()
            $ui.Cts = $null
            & $updateAllActions
            $c.RunGrid.ItemsSource = @(Get-AppSyncRun)
        }
    }

    $scanExport = {
        & $startJob -Activity 'Scanning installed apps (winget export)...' -Parameters @{ NoExclusion = -not $c.UseExclusionsBox.IsChecked } -Work {
            param($NoExclusion)
            Get-AppSyncExportPreview -NoExclusion:$NoExclusion
        } -OnResult {
            param($preview)
            $ui.Export = $preview
            $c.ExportGrid.ItemsSource = @($preview.Packages)
            $c.UnmanagedGrid.ItemsSource = @($preview.Unmanaged)
            $c.ExportCount.Text = "Will be exported: $(@($preview.Packages).Count) apps ($(@($preview.Excluded).Count) excluded)"
            $c.UnmanagedCount.Text = "Not restorable by winget: $(@($preview.Unmanaged).Count) apps"
            $c.SaveProfileButton.IsEnabled = $true
            $c.SaveUnmanagedButton.IsEnabled = @($preview.Unmanaged).Count -gt 0
        } -OnComplete {
            param($failure)
            if ($failure) { & $showInfo Error "Scan failed: $failure" } else { $c.StatusText.Text = 'Scan finished.' }
        }
    }

    $selectedRun = {
        $run = $c.RunGrid.SelectedItem
        if (-not $run) { & $showInfo Info 'Select a run in the list first.' }
        $run
    }

    $c.InfoClose.Add_Click({ $c.InfoBar.Visibility = 'Collapsed' })
    $c.OpenProfile.Add_Click({ & $openProfile })
    $c.Rescan.Add_Click({ & $rescan })
    $c.LoadUrl.Add_Click({ $url = $c.UrlBox.Text.Trim(); if ($url) { & $loadProfile $url } })
    $c.SearchBox.Add_TextChanged({ & $applyFilter })
    $c.StatusFilter.Add_SelectionChanged({ & $applyFilter })
    $c.SelectChanges.Add_Click({
            $ui.Loading = $true
            foreach ($row in $table.Rows) { $row['Selected'] = $row['Status'] -in 'Missing', 'UpdateAvailable' }
            & $updateAllActions
        })
    $c.SelectNone.Add_Click({
            $ui.Loading = $true
            foreach ($row in $table.Rows) { $row['Selected'] = $false }
            & $updateAllActions
        })
    $table.add_ColumnChanged({ if (-not $ui.Loading -and $_.Column.ColumnName -eq 'Selected') { & $updateAction $_.Row; & $refreshSummary } })
    # Checked/Unchecked (not Click) so keyboard, screen reader and UI Automation toggles count too.
    foreach ($box in $c.UpgradeBox, $c.PinBox) { $box.Add_Checked({ & $updateAllActions }); $box.Add_Unchecked({ & $updateAllActions }) }
    $c.ConsentBox.Add_Checked({ & $refreshSummary })
    $c.ConsentBox.Add_Unchecked({ & $refreshSummary })
    $c.DryRunButton.Add_Click({ & $runPlan -DryRun })
    $c.ApplyButton.Add_Click({ & $runPlan })
    $c.StopButton.Add_Click({
            if ($ui.Cts) { $ui.Cts.Cancel() }
            $c.StopButton.IsEnabled = $false
            $c.StatusText.Text = 'Stopping after the current package...'
        })

    $c.ScanButton.Add_Click({ & $scanExport })
    $c.SaveProfileButton.Add_Click({
            $dialog = [Microsoft.Win32.SaveFileDialog]::new()
            $dialog.Filter = 'App profile (*.json)|*.json'
            $dialog.FileName = "apps-$env:COMPUTERNAME-$(Get-Date -Format 'yyyyMMdd').json"
            if (-not $dialog.ShowDialog($window)) { return }
            try {
                $summary = Export-AppSyncProfile -Path $dialog.FileName -InputObject $ui.Export -Confirm:$false -ErrorAction Stop
                & $showInfo Success "Saved $($summary.Exported) apps to $($summary.Path)."
            }
            catch { & $showInfo Error "Could not save the profile: $($_.Exception.Message)" }
        })
    $c.SaveUnmanagedButton.Add_Click({
            $dialog = [Microsoft.Win32.SaveFileDialog]::new()
            $dialog.Filter = 'CSV file (*.csv)|*.csv'
            $dialog.FileName = "manual-installs-$env:COMPUTERNAME.csv"
            if (-not $dialog.ShowDialog($window)) { return }
            try {
                $ui.Export.Unmanaged | Select-Object Name, InstalledVersion, Origin, Id | Export-Csv -LiteralPath $dialog.FileName -NoTypeInformation -Encoding utf8
                & $showInfo Success "Saved the list to $($dialog.FileName)."
            }
            catch { & $showInfo Error "Could not save the list: $($_.Exception.Message)" }
        })
    $c.EditExclusionsButton.Add_Click({
            $file = $settings.ExclusionFile
            if (-not (Test-Path -LiteralPath $file)) {
                $null = New-Item -ItemType Directory -Path (Split-Path $file) -Force
                $lines = @(
                    '# AppSync exclusions: one winget Id wildcard per line, for example Contoso.*'
                    '# Start a line with ! to keep an app that is excluded by default, for example !Microsoft.Edge'
                    '# Built-in exclusions:'
                ) + @($settings.DefaultExclusions | ForEach-Object { "#   $_" })
                Set-Content -LiteralPath $file -Value $lines -Encoding utf8
            }
            Invoke-Item -LiteralPath $file
        })

    $c.RefreshRunsButton.Add_Click({ $c.RunGrid.ItemsSource = @(Get-AppSyncRun) })
    $c.LoadSnapshotButton.Add_Click({
            $run = & $selectedRun
            if (-not $run) { return }
            if (-not $run.Snapshot) { & $showInfo Info "Run $($run.RunId) has no snapshot."; return }
            $c.Tabs.SelectedIndex = 0
            & $loadProfile $run.Snapshot
        })
    $c.UndoRunButton.Add_Click({
            $run = & $selectedRun
            if (-not $run) { return }
            $plan = Get-AppSyncUndoPlan -RunId $run.RunId
            if (-not $plan.Uninstall) { & $showInfo Info "Run $($run.RunId) has no installs left to undo."; return }
            $message = "Uninstall these $(@($plan.Uninstall).Count) apps that AppSync installed in run $($run.RunId)?`n`n" +
            ((@($plan.Uninstall) | ForEach-Object { "  $($_.Id)" }) -join "`n") +
            "`n`nUninstallers run silently and some also remove app data."
            if ($plan.Upgraded) { $message += "`n`nThese upgrades from that run cannot be undone: $(@($plan.Upgraded.Id) -join ', ')" }
            if ([System.Windows.MessageBox]::Show($window, $message, 'AppSync - undo run', 'YesNo', 'Warning', 'No') -ne 'Yes') { return }
            $ui.Cts = [System.Threading.CancellationTokenSource]::new()
            $ui.Failed = 0
            & $startJob -Cancellable -Activity "Undoing run $($run.RunId)..." -Parameters @{ RunId = $run.RunId; Token = $ui.Cts.Token } -Work {
                param($RunId, $Token)
                Undo-AppSyncRun -RunId $RunId -CancellationToken $Token -Confirm:$false
            } -OnResult {
                param($result)
                if ($result.Status -notin 'Ok', 'Cancelled') { $ui.Failed++ }
                & $addLog "Uninstall $($result.Id): $($result.Status) $($result.Message)"
            } -OnComplete {
                param($failure)
                if ($failure) { & $showInfo Error "Undo stopped: $failure" }
                elseif ($ui.Failed) { & $showInfo Warning "$($ui.Failed) uninstalls failed. See the activity log." }
                else { & $showInfo Success 'Undo finished.' }
                $ui.Cts.Dispose()
                $ui.Cts = $null
                $c.RunGrid.ItemsSource = @(Get-AppSyncRun)
            }
        })
    $c.CopyReportButton.Add_Click({
            $run = & $selectedRun
            if (-not $run) { return }
            $failures = @(Read-AppSyncJournal -RunId $run.RunId | Where-Object { $_.Action -in 'Install', 'Upgrade', 'Uninstall' -and $_.Status -notin 'Ok', 'Cancelled' })
            $wingetVersion = winget --version
            $lines = @("AppSync run $($run.RunId)", "PowerShell $($PSVersionTable.PSVersion), winget $wingetVersion, Windows $([Environment]::OSVersion.Version)", '')
            $lines += if ($failures) { $failures | ForEach-Object { "$($_.Action) $($_.Id): $($_.Status) $($_.Message)" } } else { 'No failures.' }
            [System.Windows.Clipboard]::SetText($lines -join "`r`n")
            & $showInfo Success "Copied the report for run $($run.RunId) ($($failures.Count) failures)."
        })
    $c.OpenDataButton.Add_Click({
            $null = New-Item -ItemType Directory -Path $settings.DataRoot -Force
            Invoke-Item -LiteralPath $settings.DataRoot
        })

    $window.Add_PreviewKeyDown({
            if ($ui.Job) { return }
            $control = ([System.Windows.Input.Keyboard]::Modifiers -band [System.Windows.Input.ModifierKeys]::Control) -ne 0
            if ($_.Key -eq 'F5') { & $rescan; $_.Handled = $true }
            elseif ($control -and $_.Key -eq 'O') { & $openProfile; $_.Handled = $true }
            elseif ($control -and $_.Key -eq 'E') { $c.Tabs.SelectedIndex = 1; & $scanExport; $_.Handled = $true }
        })
    $window.Add_Closing({
            $job = $ui.Job
            if (-not $job) { return }
            if (-not $job.Cancellable) { $null = $job.Shell.BeginStop($null, $null); return }
            # Never kill an installer halfway: stop after the current package, then close.
            $_.Cancel = $true
            if ($ui.CloseWhenDone) { return }
            $answer = [System.Windows.MessageBox]::Show($window, 'AppSync is still changing apps. Stop after the current package and then close?', 'AppSync', 'YesNo', 'Question', 'No')
            if ($answer -eq 'Yes') {
                $ui.Cts.Cancel()
                $ui.CloseWhenDone = $true
                $c.StatusText.Text = 'Stopping after the current package, then closing...'
            }
        })
    $window.Dispatcher.Add_UnhandledException({
            & $showInfo Error "Unexpected error: $($_.Exception.Message)"
            $_.Handled = $true
        })

    $startUp = { if ($ui.StartPath) { & $loadProfile $ui.StartPath } }
    $window.Add_Loaded({
            $isAdmin = Test-AppSyncAdmin
            $c.RestorePointBox.IsEnabled = $isAdmin
            $c.RunGrid.ItemsSource = @(Get-AppSyncRun)
            if (-not (Get-Command -Name winget -CommandType Application -ErrorAction SilentlyContinue)) {
                & $showInfo Error 'winget was not found. Install or update "App Installer" from the Microsoft Store, then restart AppSync.'
                $c.Tabs.IsEnabled = $false
                return
            }
            $c.EnvText.Text = "winget $(winget --version) | PowerShell $($PSVersionTable.PSVersion) | $(if ($isAdmin) { 'Administrator' } else { 'Standard user' })"
            if (Get-Module -ListAvailable -Name Microsoft.WinGet.Client | Where-Object { $_.Version -ge [version]'1.12.0' }) { & $startUp; return }
            $question = 'AppSync needs the Microsoft.WinGet.Client PowerShell module (published by Microsoft on the PowerShell Gallery). Install it for your user account now?'
            if ([System.Windows.MessageBox]::Show($window, $question, 'AppSync', 'YesNo', 'Question', 'Yes') -ne 'Yes') {
                & $showInfo Error 'AppSync cannot work without Microsoft.WinGet.Client. Install it with: Install-PSResource Microsoft.WinGet.Client -Scope CurrentUser'
                $c.Tabs.IsEnabled = $false
                return
            }
            & $startJob -Activity 'Installing Microsoft.WinGet.Client...' -Work { Initialize-AppSyncDependency -Force -Confirm:$false } -OnComplete {
                param($failure)
                if ($failure) {
                    & $showInfo Error "Could not install Microsoft.WinGet.Client: $failure"
                    $c.Tabs.IsEnabled = $false
                }
                else {
                    & $showInfo Success 'Microsoft.WinGet.Client installed.'
                    & $startUp
                }
            }
        })

    $null = $window.ShowDialog()
    $timer.Stop()
}

#endregion

#region Entry
# Keep this the last statement: a truncated download then fails to parse or only defines functions, and never changes anything.
switch ($Command) {
    'None' { }
    'Gui' { Show-AppSyncGui -Path $Path }
    'Export' {
        if (-not $Path) { throw 'Specify the file to write with -Path.' }
        Initialize-AppSyncDependency
        $summary = Export-AppSyncProfile -Path $Path -NoExclusion:$NoExclusion
        $summary
        if ($summary.Unmanaged) { Write-Warning "$($summary.Unmanaged) installed apps are not available from any winget source and were not exported. List them with: Get-AppSyncInventory | Where-Object { -not `$_.Managed }" }
    }
    'Diff' {
        if (-not $Path) { throw 'Specify the profile with -Path (file or https:// URL).' }
        Initialize-AppSyncDependency
        $desired = if ($Path -match '^[a-z][a-z0-9+.-]*://') { Import-AppSyncProfile -Uri $Path } else { Import-AppSyncProfile -Path $Path }
        Compare-AppSyncState -Desired $desired | Sort-Object Status, Id | Format-Table Status, Id, Name, InstalledVersion, ProfileVersion, Reason -AutoSize
    }
    'Restore' {
        if (-not $Path) { throw 'Specify the profile with -Path (file or https:// URL).' }
        if (-not $WhatIfPreference -and -not $AcceptPackageAgreements) {
            throw 'Restore installs and upgrades apps silently. Review it with -WhatIf, then add -AcceptPackageAgreements to accept the license agreements of those apps.'
        }
        Initialize-AppSyncDependency
        $desired = if ($Path -match '^[a-z][a-z0-9+.-]*://') { Import-AppSyncProfile -Uri $Path } else { Import-AppSyncProfile -Path $Path }
        foreach ($item in $desired.Rejected) { Write-Warning "Rejected $($item.Id): $($item.Reason)" }
        $options = @{ NoUpgrade = $NoUpgrade; UsePinnedVersion = $UsePinnedVersion; Scope = $Scope; CreateRestorePoint = $CreateRestorePoint; NoSnapshot = $NoSnapshot }
        $results = @(Compare-AppSyncState -Desired $desired | Install-AppSyncPackage @options)
        $results | Where-Object Status -NE 'Skipped' | Format-Table Action, Id, Status, RebootRequired, Message -AutoSize
        $failed = @($results | Where-Object { $_.Status -notin 'Ok', 'Skipped', 'WhatIf', 'Cancelled' })
        if ($failed) { Write-Warning "$($failed.Count) changes failed. Log: $(Join-Path (Get-AppSyncSetting).LogDir "$($failed[0].RunId).jsonl")" }
        if (@($results | Where-Object RebootRequired)) { Write-Warning 'Restart Windows to finish some installs.' }
        # exit only when run as a file: under iex or dot-sourcing it would close the caller's shell.
        if ($failed -and $PSCommandPath -and $MyInvocation.InvocationName -ne '.') { exit 1 }
    }
    'Rollback' {
        if (-not $RunId) { throw 'Specify the run to undo with -RunId (see %LOCALAPPDATA%\AppSync\logs).' }
        Initialize-AppSyncDependency
        Undo-AppSyncRun -RunId $RunId | Format-Table Action, Id, Status, Message -AutoSize
    }
}
#endregion
