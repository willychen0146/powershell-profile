$outputPath = "./data/InstalledWingetApps.json"
$tempExport = Join-Path $env:TEMP "winget-export.json"

# Export installed winget packages as structured JSON (no column-width parsing or truncation)
winget export -o $tempExport --source winget --include-versions --accept-source-agreements --disable-interactivity

if (-not (Test-Path $tempExport)) {
    Write-Error "winget export failed to create $tempExport"
    exit 1
}

$exportData = Get-Content -Path $tempExport -Raw -Encoding UTF8 | ConvertFrom-Json
Remove-Item -Path $tempExport -Force

$apps = foreach ($source in $exportData.Sources) {
    foreach ($pkg in $source.Packages) {
        [PSCustomObject]@{
            Name    = $pkg.PackageIdentifier
            Id      = $pkg.PackageIdentifier
            Version = $pkg.Version
            Source  = $source.SourceDetails.Name
        }
    }
}

# Deduplicate by Id
$uniqueApps = @($apps | Sort-Object -Property Id -Unique)

$outDir = Split-Path -Path $outputPath -Parent
if ($outDir -and -not (Test-Path $outDir)) {
    New-Item -ItemType Directory -Path $outDir -Force | Out-Null
}

# -InputObject prevents PowerShell 5.1 from unwrapping a 1-item array into a bare object
ConvertTo-Json -InputObject @($uniqueApps) -Depth 3 | Out-File -FilePath $outputPath -Encoding utf8
Write-Host "Exported $($uniqueApps.Count) unique winget apps to $outputPath"