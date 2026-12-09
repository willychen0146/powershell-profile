### NoMercySusie's Profile setup
### Version 2.0

# Everything runs inside a script block so that, under "irm ... | iex", functions and variables do not
# leak into the caller's session and "return" exits only this script (a bare "break" would not).
& {
    # The profile and this script use PowerShell 7 features. This file must stay parseable by
    # Windows PowerShell 5.1 so that this message is shown instead of a parse error.
    if ($PSVersionTable.PSVersion.Major -lt 7) {
        Write-Warning "Please run this script in PowerShell 7 (pwsh). Install it with: winget install --id Microsoft.PowerShell -e"
        return
    }

    # Ensure this script run in Administrator mode
    if (-NOT ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole] "Administrator")) {
        Write-Warning "Please run this script as an Administrator!"
        return
    }

    # Install a package with winget. Returns $true when installed or already installed.
    function Install-WingetPackage {
        param ([string]$Id)

        $arguments = "install --id $Id -e --accept-source-agreements --accept-package-agreements"
        $exitCode = (Start-Process -FilePath winget -ArgumentList $arguments -NoNewWindow -Wait -PassThru).ExitCode
        # 0x8A15002B = no applicable update found, 0x8A150061 = package already installed
        if ($exitCode -notin 0, -1978335189, -1978335135) {
            Write-Error "Failed to install $Id (winget exit code $exitCode)."
            return $false
        }
        # Refresh PATH so newly installed tools can be used in this session
        $env:Path = [System.Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [System.Environment]::GetEnvironmentVariable("Path", "User")
        Write-Host "$Id installed successfully."
        return $true
    }

    # Function to install Nerd Fonts. Returns $true when the font is installed.
    function Install-NerdFonts {
        param (
            [string]$FontName = "JetBrainsMono",
            [string]$FontDisplayName = "JetBrainsMono NF",
            [string]$Version = "3.2.1"
        )

        try {
            Add-Type -AssemblyName System.Drawing
            $fontFamilies = (New-Object System.Drawing.Text.InstalledFontCollection).Families.Name
            if ($fontFamilies -notcontains "${FontDisplayName}") {
                $fontZipUrl = "https://github.com/ryanoasis/nerd-fonts/releases/download/v${Version}/${FontName}.zip"
                $zipFilePath = "$env:TEMP\${FontName}.zip"
                $extractPath = "$env:TEMP\${FontName}"

                Invoke-WebRequest -Uri $fontZipUrl -OutFile $zipFilePath

                Expand-Archive -Path $zipFilePath -DestinationPath $extractPath -Force
                $destination = (New-Object -ComObject Shell.Application).Namespace(0x14)
                Get-ChildItem -Path $extractPath -Recurse -Filter "*.ttf" | ForEach-Object {
                    If (-not(Test-Path "C:\Windows\Fonts\$($_.Name)")) {
                        $destination.CopyHere($_.FullName, 0x10)
                    }
                }

                Remove-Item -Path $extractPath -Recurse -Force
                Remove-Item -Path $zipFilePath -Force
                Write-Host "Font ${FontDisplayName} installed successfully"
            } else {
                Write-Host "Font ${FontDisplayName} already installed"
            }
            return $true
        }
        catch {
            Write-Error "Failed to download or install ${FontDisplayName} font. Error: $_"
            return $false
        }
    }

    # Function to check if Neovim is installed
    function Test-NeovimInstalled {
        return [bool](Get-Command nvim -ErrorAction SilentlyContinue)
    }

    # Function to check if git is installed
    function Test-GitInstalled {
        return [bool](Get-Command git -ErrorAction SilentlyContinue)
    }

    # Function to install NvChad
    function Install-NvChad {
        $nvimConfigPath = "$env:LOCALAPPDATA\nvim"
        $nvimDataPath = "$env:LOCALAPPDATA\nvim-data"
        $timestamp = Get-Date -Format "yyyyMMddHHmmss"
        $nvimConfigBackup = "$nvimConfigPath.backup.$timestamp"
        $nvimDataBackup = "$nvimDataPath.backup.$timestamp"

        try {
            # Backup existing Neovim config and data if they exist
            if (Test-Path $nvimConfigPath) {
                Rename-Item -Path $nvimConfigPath -NewName (Split-Path $nvimConfigBackup -Leaf) -Force
                Write-Host "Existing Neovim configuration backed up to $nvimConfigBackup."
            }

            if (Test-Path $nvimDataPath) {
                Rename-Item -Path $nvimDataPath -NewName (Split-Path $nvimDataBackup -Leaf) -Force
                Write-Host "Existing Neovim data backed up to $nvimDataBackup."
            }

            # Clone NvChad starter repository using the official command
            Write-Host "NvChad starter repository cloning, and Neovim will be launched to complete the setup, please wait..."
            git clone https://github.com/NvChad/starter $nvimConfigPath
            if ($LASTEXITCODE -ne 0) {
                throw "git clone failed with exit code $LASTEXITCODE"
            }
            nvim
            Write-Host "NvChad installed successfully."
        }
        catch {
            Write-Error "Failed to install NvChad. Error: $_"

            # Restore backups if installation fails
            if (Test-Path $nvimConfigBackup) {
                Remove-Item -Path $nvimConfigPath -Force -Recurse -ErrorAction SilentlyContinue
                Rename-Item -Path $nvimConfigBackup -NewName "nvim" -Force
                Write-Host "Restored previous Neovim configuration from backup."
            }
            if (Test-Path $nvimDataBackup) {
                Remove-Item -Path $nvimDataPath -Force -Recurse -ErrorAction SilentlyContinue
                Rename-Item -Path $nvimDataBackup -NewName "nvim-data" -Force
                Write-Host "Restored previous Neovim data from backup."
            }
        }
    }

    # Profile creation or update. Download first so a failed download never leaves the user without a profile.
    $profileDir = Split-Path -Path $PROFILE
    $tempProfile = Join-Path $env:TEMP "Microsoft.PowerShell_profile.ps1"
    try {
        $null = New-Item -Path $profileDir -ItemType Directory -Force
        Invoke-RestMethod https://github.com/willychen0146/powershell-profile/raw/main/Microsoft.PowerShell_profile.ps1 -OutFile $tempProfile

        if (-not (Test-Path -Path $PROFILE -PathType Leaf)) {
            Copy-Item -Path $tempProfile -Destination $PROFILE
            Write-Host "The profile @ [$PROFILE] has been created."
        }
        elseif ((Get-FileHash $PROFILE).Hash -eq (Get-FileHash $tempProfile).Hash) {
            Write-Host "The profile @ [$PROFILE] is already up to date."
        }
        else {
            # Backup the old profile with a timestamp so re-running setup never overwrites an earlier backup
            $backup = Join-Path $profileDir "oldprofile.$(Get-Date -Format 'yyyyMMddHHmmss').ps1"
            Move-Item -Path $PROFILE -Destination $backup
            Copy-Item -Path $tempProfile -Destination $PROFILE
            Write-Host "The profile @ [$PROFILE] has been created and old profile backed up as $backup."
        }
    }
    catch {
        Write-Error "Failed to create or update the profile. Error: $_"
    }
    finally {
        Remove-Item -Path $tempProfile -ErrorAction SilentlyContinue
    }

    # Font Install
    $fontInstalled = Install-NerdFonts -FontName "JetBrainsMono" -FontDisplayName "JetBrainsMono NF"

    # Oh My Posh Install
    $null = Install-WingetPackage -Id JanDeDobbeleer.OhMyPosh

    ### Install the useful tools

    # Choco install
    if (-not (Get-Command choco -ErrorAction SilentlyContinue)) {
        try {
            Set-ExecutionPolicy Bypass -Scope Process -Force; [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor 3072; iex ((New-Object System.Net.WebClient).DownloadString('https://community.chocolatey.org/install.ps1'))
            Write-Host "Chocolatey installed successfully."
        }
        catch {
            Write-Error "Failed to install Chocolatey. Error: $_"
        }
    }

    # Terminal Icons Install
    if (-not (Get-Module -ListAvailable -Name Terminal-Icons)) {
        try {
            Install-Module -Name Terminal-Icons -Repository PSGallery -Force
            Write-Host "Terminal Icons module installed successfully."
        }
        catch {
            Write-Error "Failed to install Terminal Icons module. Error: $_"
        }
    }

    # zoxide Install
    $null = Install-WingetPackage -Id ajeetdsouza.zoxide

    # Install Git if not present
    if (-not (Test-GitInstalled)) {
        if (-not (Install-WingetPackage -Id Git.Git)) { return }
    }

    # Install Neovim if not present
    if (-not (Test-NeovimInstalled)) {
        if (-not (Install-WingetPackage -Id Neovim.Neovim)) { return }
    }

    # Install NvChad if Neovim is installed and NvChad is not set up yet
    if ((Test-NeovimInstalled) -and -not (Test-Path "$env:LOCALAPPDATA\nvim\lua\chadrc.lua")) {
        Install-NvChad
    }

    # Final check and message to the user
    if ((Test-Path -Path $PROFILE) -and $fontInstalled -and (Test-NeovimInstalled)) {
        Write-Host "Setup completed successfully. Please restart your PowerShell session to apply changes."
        Write-Host "NvChad has been installed. Launch Neovim to complete the setup."
    } else {
        Write-Warning "Setup completed with errors. Please check the error messages above."
    }
}
