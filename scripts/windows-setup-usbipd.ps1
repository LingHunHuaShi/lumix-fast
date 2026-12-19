<#
.SYNOPSIS
    Windows-side setup helper for LumixFast local iOS builds (WSL2 + usbipd-win).

.DESCRIPTION
    1. Installs usbipd-win (requires Administrator privileges / UAC).
    2. Ensures WSL2 Ubuntu-24.04 distribution is installed.
    3. Optional -RelayMode: configures Windows -> WSL2 portproxy for Apple Mobile Device Service
       (port 27015) as a Plan B fallback if usbipd encounters AFCClient.Error.muxError.

.EXAMPLE
    # Run in an Administrator PowerShell:
    .\scripts\windows-setup-usbipd.ps1

.EXAMPLE
    # Also enable Plan B port-27015 relay (for Apple Mobile Device Service / iTunes):
    .\scripts\windows-setup-usbipd.ps1 -RelayMode
#>

[CmdletBinding()]
param(
    [string]$Distro = "Ubuntu-24.04",
    [switch]$RelayMode,
    [switch]$SkipDistro
)

$ErrorActionPreference = "Stop"

function Test-IsAdministrator {
    $principal = New-Object Security.Principal.WindowsPrincipal(
        [Security.Principal.WindowsIdentity]::GetCurrent()
    )
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

Write-Host "=== LumixFast Windows -> WSL2 iOS Build Environment Setup ===" -ForegroundColor Cyan

# 1. Check / Install usbipd-win
$usbipdCmd = Get-Command usbipd -ErrorAction SilentlyContinue
if ($usbipdCmd) {
    $ver = (& usbipd --version 2>$null)
    Write-Host "[OK] usbipd-win already installed: $ver ($($usbipdCmd.Source))" -ForegroundColor Green
} else {
    if (-not (Test-IsAdministrator)) {
        Write-Host "[!] Installing usbipd-win requires Administrator privileges (UAC)." -ForegroundColor Yellow
        Write-Host "    Please re-run this script in an Administrator PowerShell, or run:" -ForegroundColor Yellow
        Write-Host "      winget install --interactive --exact dorssel.usbipd-win" -ForegroundColor White
        exit 1
    }

    Write-Host "[*] Installing dorssel.usbipd-win via winget..." -ForegroundColor Cyan
    $winget = Get-Command winget -ErrorAction SilentlyContinue
    if ($winget) {
        winget install --exact --id dorssel.usbipd-win --accept-package-agreements --accept-source-agreements
        if ($LASTEXITCODE -ne 0) {
            Write-Host "[!] winget returned exit code $LASTEXITCODE. You can also install manually from:" -ForegroundColor Yellow
            Write-Host "    https://github.com/dorssel/usbipd-win/releases/latest" -ForegroundColor White
            exit $LASTEXITCODE
        }
    } else {
        Write-Host "[!] winget not found. Please download usbipd-win MSI from:" -ForegroundColor Red
        Write-Host "    https://github.com/dorssel/usbipd-win/releases/latest" -ForegroundColor White
        exit 1
    }

    Write-Host "[OK] usbipd-win installed. NOTE: Open a NEW terminal window for 'usbipd' to appear in PATH." -ForegroundColor Green
}

# 2. Check / Install WSL2 Ubuntu-24.04
if (-not $SkipDistro) {
    $distros = (& wsl --list --quiet 2>$null) -replace "`0", "" | Where-Object { $_.Trim() -ne "" }
    if ($distros -contains $Distro) {
        Write-Host "[OK] WSL2 distribution '$Distro' is already installed." -ForegroundColor Green
    } else {
        Write-Host "[*] Installing WSL2 distribution '$Distro'..." -ForegroundColor Cyan
        wsl --install -d $Distro --no-launch --web-download
        if ($LASTEXITCODE -ne 0) {
            Write-Host "[!] wsl --install failed with code $LASTEXITCODE" -ForegroundColor Red
            exit $LASTEXITCODE
        }
        Write-Host "[OK] '$Distro' installed." -ForegroundColor Green
    }
}

# 3. Optional Plan B: Apple Mobile Device Service (27015) relay for muxError fallback
if ($RelayMode) {
    if (-not (Test-IsAdministrator)) {
        Write-Host "[!] -RelayMode requires Administrator privileges to add Firewall + portproxy rules." -ForegroundColor Red
        exit 1
    }

    $amds = Get-Service "Apple Mobile Device Service" -ErrorAction SilentlyContinue
    if (-not $amds -or $amds.Status -ne "Running") {
        Write-Host "[!] 'Apple Mobile Device Service' is not running. Install Apple Devices / iTunes from Microsoft Store first." -ForegroundColor Yellow
    } else {
        Write-Host "[OK] Apple Mobile Device Service is running." -ForegroundColor Green
    }

    Write-Host "[*] Detecting WSL2 host gateway IP..." -ForegroundColor Cyan
    $wslHostIp = (& wsl -d $Distro -- sh -c "ip route list default | awk '{print `$3}'" 2>$null).Trim()
    if (-not $wslHostIp) {
        Write-Host "[!] Could not detect WSL2 host gateway IP. Make sure '$Distro' can start." -ForegroundColor Red
        exit 1
    }
    Write-Host "    WSL2 host gateway IP: $wslHostIp" -ForegroundColor White

    $ruleName = "WSL-USBMUXD-27015"
    $existingRule = Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue
    if (-not $existingRule) {
        New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Protocol TCP -LocalPort 27015 -Action Allow | Out-Null
        Write-Host "[OK] Added Windows Firewall inbound rule '$ruleName' (TCP 27015)." -ForegroundColor Green
    } else {
        Write-Host "[OK] Firewall rule '$ruleName' already exists." -ForegroundColor Green
    }

    netsh interface portproxy delete v4tov4 listenport=27015 listenaddress=$wslHostIp 2>$null | Out-Null
    netsh interface portproxy add v4tov4 listenport=27015 listenaddress=$wslHostIp connectaddress=127.0.0.1 connectport=27015 | Out-Null
    Write-Host "[OK] Portproxy configured: ${wslHostIp}:27015 -> 127.0.0.1:27015" -ForegroundColor Green
    Write-Host "    Inside WSL2, run:" -ForegroundColor Yellow
    Write-Host '      export USBMUXD_SOCKET_ADDRESS="$(ip route list default | awk ''{print $3}''):27015"' -ForegroundColor White
    Write-Host "      idevice_id -l" -ForegroundColor White
}

Write-Host ""
Write-Host "=== Next Steps ===" -ForegroundColor Cyan
Write-Host "1. Open WSL2 and run the Linux toolchain installer:" -ForegroundColor White
Write-Host "     wsl -d $Distro -- bash /mnt/e/code-workspace/Lumix-App/scripts/wsl-install-xtool.sh" -ForegroundColor Yellow
Write-Host "2. Connect iPhone 17 Pro Max via USB-C and attach it to WSL2:" -ForegroundColor White
Write-Host "     .\scripts\windows-attach-iphone.ps1" -ForegroundColor Yellow
