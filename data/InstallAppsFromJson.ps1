try {
    $appsToInstall = Get-Content -Path "./data/InstalledWingetApps.json" -Raw -Encoding UTF8 | ConvertFrom-Json
}
catch {
    Write-Error "Error reading JSON file: $_"
    exit 1
}

$commonArgs = @(
    "--exact"
    "--silent"
    "--disable-interactivity"
    "--accept-package-agreements"
    "--accept-source-agreements"
)

foreach ($app in $appsToInstall) {
    winget list --id $app.Id --exact --accept-source-agreements --disable-interactivity | Out-Null

    if ($LASTEXITCODE -eq 0) {
        Write-Host "Application '$($app.Name)' is already installed. Checking for updates..."
        winget upgrade --id $app.Id @commonArgs

        if ($LASTEXITCODE -eq 0) {
            Write-Host "Updated '$($app.Name)'."
        }
        elseif ($LASTEXITCODE -eq -1978335189) {
            # 0x8A15002B: No available upgrade found
            Write-Host "'$($app.Name)' is up-to-date."
        }
        else {
            Write-Warning "Upgrade skipped or failed for '$($app.Name)' (exit code: $LASTEXITCODE)."
        }
    }
    else {
        Write-Host "Installing '$($app.Name)'..."
        winget install --id $app.Id @commonArgs

        if ($LASTEXITCODE -ne 0) {
            Write-Warning "Failed to install '$($app.Name)' (exit code: $LASTEXITCODE). Skipping..."
        }
    }
}

exit 0