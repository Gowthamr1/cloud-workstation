<#
.SYNOPSIS
    Configures a GitHub-hosted Windows Server 2025 runner as a hardened RDP workstation.
.DESCRIPTION
    - Creates or updates the local `workstation` administrator account using WORKSTATION_PASSWORD.
    - Enables Remote Desktop with NLA + TLS required, and disables idle disconnect timeouts.
    - Disables broad built-in Remote Desktop firewall rules until Tailscale connects.
    - Configures power settings and basic desktop defaults (show file extensions).
    - Optionally installs desktop apps (Google Chrome, VS Code) via Chocolatey.
#>
[CmdletBinding()]
param(
    [switch]$InstallApps,
    [switch]$EnablePersistence
)

$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($env:WORKSTATION_PASSWORD)) {
    throw 'WORKSTATION_PASSWORD secret is missing or empty.'
}

$username = 'workstation'

Write-Host 'Creating/updating workstation user...'
$securePassword = ConvertTo-SecureString -String $env:WORKSTATION_PASSWORD -AsPlainText -Force
# Clear plaintext password from environment as early as possible.
Remove-Item Env:WORKSTATION_PASSWORD -ErrorAction SilentlyContinue

try {
    $existingUser = Get-LocalUser -Name $username -ErrorAction SilentlyContinue
    if ($existingUser) {
        Set-LocalUser -Name $username -Password $securePassword -PasswordNeverExpires $true
        Enable-LocalUser -Name $username
    } else {
        New-LocalUser `
            -Name $username `
            -Password $securePassword `
            -FullName 'Cloud Workstation' `
            -Description 'RDP workstation user' `
            -PasswordNeverExpires `
            -AccountNeverExpires | Out-Null
    }
} catch {
    throw "Failed to configure local user '$username'. Windows Server enforces password complexity (minimum length, mix of uppercase/lowercase/digits/symbols). Error: $($_.Exception.Message)"
} finally {
    $securePassword.Dispose()
}

foreach ($group in @('Administrators', 'Remote Desktop Users')) {
    try {
        $alreadyMember = Get-LocalGroupMember -Group $group -ErrorAction Stop |
            Where-Object { $_.Name -like "*\$username" }
        if (-not $alreadyMember) {
            Add-LocalGroupMember -Group $group -Member $username
        }
    } catch {
        # Fallback in case Get-LocalGroupMember hits an orphaned SID.
        & net.exe localgroup $group $username /add 2>&1 | Out-Null
        $output = & net.exe localgroup $group 2>&1 | Out-String
        if ($output -notmatch "(?m)^\s*$([regex]::Escape($username))\s*$") {
            throw "Failed to add '$username' to group '$group': $($_.Exception.Message)"
        }
    }
}

Write-Host 'Configuring Remote Desktop (NLA + TLS required)...'
# Allow RDP connections.
Set-ItemProperty -Path 'HKLM:\System\CurrentControlSet\Control\Terminal Server' -Name 'fDenyTSConnections' -Value 0 -Type DWord
# Allow multiple/normal session behavior and disable automatic idle disconnects.
Set-ItemProperty -Path 'HKLM:\System\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' -Name 'UserAuthentication' -Value 1 -Type DWord
Set-ItemProperty -Path 'HKLM:\System\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' -Name 'SecurityLayer' -Value 2 -Type DWord
Set-ItemProperty -Path 'HKLM:\System\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' -Name 'fInheritMaxIdleTime' -Value 0 -Type DWord
Set-ItemProperty -Path 'HKLM:\System\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' -Name 'MaxIdleTime' -Value 0 -Type DWord
Set-ItemProperty -Path 'HKLM:\System\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' -Name 'fInheritMaxDisconnectionTime' -Value 0 -Type DWord
Set-ItemProperty -Path 'HKLM:\System\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' -Name 'MaxDisconnectionTime' -Value 0 -Type DWord
Set-ItemProperty -Path 'HKLM:\System\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' -Name 'fInheritMaxConnectionTime' -Value 0 -Type DWord
Set-ItemProperty -Path 'HKLM:\System\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' -Name 'MaxConnectionTime' -Value 0 -Type DWord

# Keep built-in Remote Desktop inbound rules disabled until the workflow restricts RDP to Tailscale.
$builtInRules = Get-NetFirewallRule -DisplayGroup 'Remote Desktop' -Direction Inbound -ErrorAction SilentlyContinue
if ($builtInRules) {
    $builtInRules | Disable-NetFirewallRule -ErrorAction SilentlyContinue
}

# Ensure Remote Desktop services are enabled (workflow restarts TermService after firewall rules are in place).
Set-Service -Name TermService -StartupType Automatic
Set-Service -Name UmRdpService -StartupType Manual -ErrorAction SilentlyContinue

Write-Host 'Configuring power and desktop defaults...'
powercfg /change standby-timeout-ac 0 | Out-Null
powercfg /change hibernate-timeout-ac 0 | Out-Null
powercfg /change monitor-timeout-ac 0 | Out-Null

# Show file extensions for new user profiles (applies when `workstation` first signs in).
$hiveLoaded = $false
try {
    & reg.exe load 'HKU\TempDefault' 'C:\Users\Default\NTUSER.DAT' 2>&1 | Out-Null
    if ($LASTEXITCODE -eq 0) {
        $hiveLoaded = $true
        & reg.exe add 'HKU\TempDefault\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' /v HideFileExt /t REG_DWORD /d 0 /f 2>&1 | Out-Null
        & reg.exe add 'HKU\TempDefault\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' /v TaskbarDa /t REG_DWORD /d 0 /f 2>&1 | Out-Null
    } else {
        Write-Warning 'Could not load Default user hive; skipping Explorer defaults.'
    }
} catch {
    Write-Warning "Skipping Default profile tweaks: $($_.Exception.Message)"
} finally {
    if ($hiveLoaded) {
        [GC]::Collect()
        [GC]::WaitForPendingFinalizers()
        Start-Sleep -Milliseconds 300
        & reg.exe unload 'HKU\TempDefault' 2>&1 | Out-Null
    }
}

if ($InstallApps) {
    Write-Host 'Installing optional desktop apps...'

    # Install Google Chrome directly from Google (avoids frequent Chocolatey checksum lag)
    # and verify Google's Authenticode signature before installing.
    Write-Host 'Installing Google Chrome...'
    $chromeMsi = Join-Path $env:TEMP 'googlechromestandaloneenterprise64.msi'
    try {
        Invoke-WebRequest -Uri 'https://dl.google.com/dl/chrome/install/googlechromestandaloneenterprise64.msi' -OutFile $chromeMsi -UseBasicParsing
        $sig = Get-AuthenticodeSignature -FilePath $chromeMsi
        if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'Google LLC') {
            throw "Unexpected signature on Chrome installer: $($sig.Status) / $($sig.SignerCertificate.Subject)"
        }
        $proc = Start-Process -FilePath 'msiexec.exe' -ArgumentList @('/i', "`"$chromeMsi`"", '/qn', '/norestart') -Wait -PassThru
        if ($proc.ExitCode -ne 0) {
            Write-Warning "Google Chrome MSI exited with code $($proc.ExitCode). Continuing..."
        } else {
            Write-Host 'Google Chrome installed successfully (signature verified).'
        }
    } catch {
        Write-Warning "Google Chrome install failed: $($_.Exception.Message). Continuing..."
    } finally {
        Remove-Item -Path $chromeMsi -Force -ErrorAction SilentlyContinue
    }

    if (Get-Command choco -ErrorAction SilentlyContinue) {
        Write-Host 'Installing vscode...'
        & choco install vscode -y --no-progress --limit-output
        if ($LASTEXITCODE -ne 0) {
            Write-Warning "Chocolatey failed to install 'vscode' (exit code $LASTEXITCODE). Continuing..."
        }
        $global:LASTEXITCODE = 0
    } else {
        Write-Warning 'Chocolatey not found; skipping VS Code installation.'
    }
} else {
    Write-Host 'Skipping optional desktop app installation (install_apps=false).'
}

if ($EnablePersistence) {
    Write-Host 'Installing rclone and WinFsp for Google Drive persistence...'
    if (Get-Command choco -ErrorAction SilentlyContinue) {
        foreach ($pkg in @('rclone', 'winfsp')) {
            Write-Host "Installing $pkg..."
            & choco install $pkg -y --no-progress --limit-output
            if ($LASTEXITCODE -ne 0) {
                throw "Chocolatey failed to install '$pkg' (exit code $LASTEXITCODE)."
            }
        }
    } else {
        throw 'Chocolatey is required to install rclone and WinFsp.'
    }

    # Prepare local persistent directories outside C:\Users\workstation so Windows ProfileList stays clean.
    foreach ($dir in @('C:\ProgramData\cloud-workstation', 'C:\Workstation', 'C:\Workstation\Workspace', 'C:\Workstation\Documents', 'C:\Workstation\Downloads', 'C:\Workstation\VSCodeUser', 'C:\Workstation\UserProfile')) {
        if (-not (Test-Path $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
    }

    # Restrict C:\ProgramData\cloud-workstation to SYSTEM, Administrators, and workstation.
    & icacls.exe 'C:\ProgramData\cloud-workstation' /inheritance:r /grant:r 'SYSTEM:(OI)(CI)F' 'Administrators:(OI)(CI)F' "${username}:(OI)(CI)M" | Out-Null
    & icacls.exe 'C:\Workstation' /grant:r "${username}:(OI)(CI)M" | Out-Null
}

Write-Host 'Checking preinstalled tools...'
$os = Get-CimInstance Win32_OperatingSystem
Write-Host "OS: $($os.Caption) (Build $($os.BuildNumber))"
foreach ($cmd in @('git', 'python', 'node', 'npm', 'pwsh')) {
    $found = Get-Command $cmd -ErrorAction SilentlyContinue
    if ($found) {
        Write-Host "  $cmd -> $($found.Source)"
    }
}

Write-Host 'Workstation setup completed.'
Write-Host 'RDP firewall access will be opened strictly on Tailscale after it connects.'
