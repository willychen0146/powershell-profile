BeforeAll {
    . (Join-Path $PSScriptRoot '..' 'toolkit' 'AppSync.ps1') -Command None

    function New-TestProfile {
        param([object]$Content, [string]$Name = 'profile.json')
        $file = Join-Path $TestDrive $Name
        ConvertTo-Json -InputObject $Content -Depth 8 | Set-Content -LiteralPath $file -Encoding utf8
        $file
    }

    function New-NativeProfile {
        param([object[]]$Packages, [string]$Source = 'winget')
        @{
            '$schema' = 'https://aka.ms/winget-packages.schema.2.0.json'
            Sources   = @(@{ Packages = $Packages; SourceDetails = @{ Name = $Source } })
        }
    }

    function Get-TestSetting {
        @{
            LogDir            = Join-Path $TestDrive 'logs'
            SnapshotDir       = Join-Path $TestDrive 'snapshots'
            ExclusionFile     = Join-Path $TestDrive 'exclusions.txt'
            IdPattern         = '^[A-Za-z0-9][A-Za-z0-9.+_-]{0,127}$'
            VersionPattern    = '^[A-Za-z0-9][A-Za-z0-9.+_-]{0,63}$'
            Sources           = @('winget', 'msstore')
            MaxProfileBytes   = 1MB
            DefaultExclusions = @()
        }
    }
}

Describe 'Import-AppSyncProfile' {
    It 'keeps valid packages and rejects option-like or malformed Ids' {
        $file = New-TestProfile (New-NativeProfile @(
                @{ PackageIdentifier = 'Git.Git'; Version = '2.55.0.3'; Name = 'Git' }
                @{ PackageIdentifier = '--override' }
                @{ PackageIdentifier = 'Bad Id' }
                @{ PackageIdentifier = 'Foo;calc' }
            ))

        $result = Import-AppSyncProfile -Path $file

        $result.Packages.Id | Should -Be 'Git.Git'
        $result.Packages[0].Name | Should -Be 'Git'
        $result.Rejected.Count | Should -Be 3
        $result.Rejected.Reason | Should -Be @('Invalid package Id', 'Invalid package Id', 'Invalid package Id')
    }

    It 'rejects unsupported sources' {
        $file = New-TestProfile (New-NativeProfile @(@{ PackageIdentifier = 'Contoso.App' }) -Source 'contoso-feed')

        $result = Import-AppSyncProfile -Path $file

        $result.Packages | Should -BeNullOrEmpty
        $result.Rejected[0].Reason | Should -BeLike 'Unsupported source*'
    }

    It 'drops version ranges instead of rejecting the package' {
        $file = New-TestProfile (New-NativeProfile @(@{ PackageIdentifier = 'JetBrains.IntelliJIDEA.Community'; Version = '> 2025.3' }))

        $result = Import-AppSyncProfile -Path $file

        $result.Packages[0].Id | Should -Be 'JetBrains.IntelliJIDEA.Community'
        $result.Packages[0].Version | Should -Be ''
    }

    It 'reads the legacy single-item array written by the old export script' {
        $file = New-TestProfile @(@{ Name = 'Git.Git'; Id = 'Git.Git'; Version = '2.47.0'; Source = 'winget' })

        $result = Import-AppSyncProfile -Path $file

        $result.Packages.Count | Should -Be 1
        $result.Packages[0].Id | Should -Be 'Git.Git'
        $result.Packages[0].Version | Should -Be '2.47.0'
    }

    It 'rejects plain http URLs' {
        { Import-AppSyncProfile -Uri 'http://example.com/apps.json' } | Should -Throw '*https*'
    }

    It 'rejects files over 1 MB' {
        $file = Join-Path $TestDrive 'big.json'
        Set-Content -LiteralPath $file -Value ('x' * (1MB + 1)) -NoNewline

        { Import-AppSyncProfile -Path $file } | Should -Throw '*1 MB*'
    }
}

Describe 'Get-AppSyncExclusion' {
    It 'adds user patterns and keeps defaults marked with !' {
        $file = Join-Path $TestDrive 'exclusions.txt'
        Set-Content -LiteralPath $file -Value '# comment', 'Contoso.*', '!Microsoft.Edge', ''

        $patterns = Get-AppSyncExclusion -Path $file

        $patterns | Should -Contain 'Contoso.*'
        $patterns | Should -Contain 'Microsoft.VCRedist.*'
        $patterns | Should -Not -Contain 'Microsoft.Edge'
    }
}

Describe 'Compare-AppSyncState' {
    It 'marks each package Missing, UpdateAvailable, UpToDate, Excluded or Rejected' {
        $desired = [pscustomobject]@{
            Packages = @(
                [pscustomobject]@{ Id = 'Contoso.Missing'; Name = 'Missing'; Version = ''; Source = 'winget' }
                [pscustomobject]@{ Id = 'Contoso.Old'; Name = 'Old'; Version = '1.0'; Source = 'winget' }
                [pscustomobject]@{ Id = 'Contoso.Current'; Name = 'Current'; Version = '2.0'; Source = 'winget' }
                [pscustomobject]@{ Id = 'Microsoft.VCRedist.2015+.x64'; Name = 'VC'; Version = ''; Source = 'winget' }
            )
            Rejected = @([pscustomobject]@{ Id = '--override'; Name = '--override'; Source = 'winget'; Reason = 'Invalid package Id' })
        }
        $inventory = @(
            [pscustomobject]@{ Id = 'Contoso.Old'; InstalledVersion = '1.0'; IsUpdateAvailable = $true; Managed = $true }
            [pscustomobject]@{ Id = 'Contoso.Current'; InstalledVersion = '2.0'; IsUpdateAvailable = $false; Managed = $true }
            # Not matched to a source, so it must not count as installed.
            [pscustomobject]@{ Id = 'Contoso.Missing'; InstalledVersion = '0.1'; IsUpdateAvailable = $false; Managed = $false }
        )

        $rows = Compare-AppSyncState -Desired $desired -Inventory $inventory -Exclusion 'Microsoft.VCRedist.*'
        $status = @{}
        foreach ($row in $rows) { $status[$row.Id] = $row.Status }

        $status['Contoso.Missing'] | Should -Be 'Missing'
        $status['Contoso.Old'] | Should -Be 'UpdateAvailable'
        $status['Contoso.Current'] | Should -Be 'UpToDate'
        $status['Microsoft.VCRedist.2015+.x64'] | Should -Be 'Excluded'
        $status['--override'] | Should -Be 'Rejected'
    }
}

Describe 'Resolve-AppSyncAction' {
    It 'returns <Expected> for <Status> (NoUpgrade=<NoUpgrade>, pinned=<Pinned>)' -TestCases @(
        @{ Status = 'Missing'; Version = ''; NoUpgrade = $false; Pinned = $false; Expected = 'Install' }
        @{ Status = 'UpdateAvailable'; Version = ''; NoUpgrade = $false; Pinned = $false; Expected = 'Upgrade' }
        @{ Status = 'UpdateAvailable'; Version = ''; NoUpgrade = $true; Pinned = $false; Expected = 'Skip' }
        @{ Status = 'UpdateAvailable'; Version = '1.0'; NoUpgrade = $false; Pinned = $true; Expected = 'Skip' }
        @{ Status = 'UpToDate'; Version = ''; NoUpgrade = $false; Pinned = $false; Expected = 'Skip' }
        @{ Status = 'Rejected'; Version = ''; NoUpgrade = $false; Pinned = $false; Expected = 'Skip' }
    ) {
        $row = [pscustomobject]@{ Status = $Status; ProfileVersion = $Version }
        Resolve-AppSyncAction -Row $row -NoUpgrade:$NoUpgrade -UsePinnedVersion:$Pinned | Should -Be $Expected
    }
}

Describe 'Install-AppSyncPackage -WhatIf' {
    BeforeAll {
        Mock Get-AppSyncSetting { Get-TestSetting }
    }

    It 'reports what would change without writing a log or snapshot' {
        $rows = @(
            [pscustomobject]@{ Id = 'Contoso.Missing'; Name = 'Missing'; Source = 'winget'; ProfileVersion = ''; Status = 'Missing' }
            [pscustomobject]@{ Id = 'Contoso.Old'; Name = 'Old'; Source = 'winget'; ProfileVersion = ''; Status = 'UpdateAvailable' }
            [pscustomobject]@{ Id = 'Contoso.Current'; Name = 'Current'; Source = 'winget'; ProfileVersion = ''; Status = 'UpToDate' }
        )

        $results = $rows | Install-AppSyncPackage -WhatIf

        $results.Status | Should -Be @('WhatIf', 'WhatIf', 'Skipped')
        $results.Action | Should -Be @('Install', 'Upgrade', 'Skip')
        Join-Path $TestDrive 'logs' | Should -Not -Exist
        Join-Path $TestDrive 'snapshots' | Should -Not -Exist
    }
}

Describe 'Export-AppSyncProfile' {
    It 'writes the native winget format that Import-AppSyncProfile reads back' {
        $package = [pscustomobject]@{ PackageIdentifier = 'Git.Git'; Version = '2.55.0.3'; Name = 'Git' }
        $preview = [pscustomobject]@{
            Document  = [pscustomobject]@{
                '$schema' = 'https://aka.ms/winget-packages.schema.2.0.json'
                Sources   = @([pscustomobject]@{ Packages = @($package); SourceDetails = [pscustomobject]@{ Name = 'winget' } })
            }
            Packages  = @([pscustomobject]@{ Id = 'Git.Git'; Name = 'Git'; Version = '2.55.0.3'; Source = 'winget' })
            Excluded  = @()
            Unmanaged = @()
        }
        $file = Join-Path $TestDrive 'out\apps.json'

        $summary = Export-AppSyncProfile -Path $file -InputObject $preview
        $raw = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json
        $imported = Import-AppSyncProfile -Path $file

        $summary.Exported | Should -Be 1
        $raw.'$schema' | Should -Be 'https://aka.ms/winget-packages.schema.2.0.json'
        $raw.Sources[0].Packages[0].PackageIdentifier | Should -Be 'Git.Git'
        $imported.Packages[0].Id | Should -Be 'Git.Git'
        $imported.Packages[0].Name | Should -Be 'Git'
        $imported.Packages[0].Version | Should -Be '2.55.0.3'
        $imported.Packages[0].Source | Should -Be 'winget'
    }
}

Describe 'Get-AppSyncUndoPlan' {
    BeforeAll {
        Mock Get-AppSyncSetting { Get-TestSetting }
    }

    It 'only uninstalls successful installs that were not undone yet, and lists upgrades separately' {
        $runId = '20260101-120000'
        foreach ($entry in @(
                [pscustomobject]@{ RunId = $runId; Action = 'Install'; Id = 'Contoso.A'; Source = 'winget'; Status = 'Ok' }
                [pscustomobject]@{ RunId = $runId; Action = 'Install'; Id = 'Contoso.B'; Source = 'winget'; Status = 'InstallError' }
                [pscustomobject]@{ RunId = $runId; Action = 'Install'; Id = 'Contoso.C'; Source = 'winget'; Status = 'Ok' }
                [pscustomobject]@{ RunId = $runId; Action = 'Upgrade'; Id = 'Contoso.D'; Source = 'winget'; Status = 'Ok' }
                [pscustomobject]@{ RunId = $runId; Action = 'Uninstall'; Id = 'Contoso.C'; Source = 'winget'; Status = 'Ok' }
            )) {
            Write-AppSyncLog -RunId $runId -Entry $entry
        }

        $plan = Get-AppSyncUndoPlan -RunId $runId

        @($plan.Uninstall.Id) | Should -Be @('Contoso.A')
        @($plan.Upgraded.Id) | Should -Be @('Contoso.D')
    }

    It 'rejects run ids that could point outside the log folder' {
        { Read-AppSyncJournal -RunId '..\..\secrets' } | Should -Throw
    }
}
