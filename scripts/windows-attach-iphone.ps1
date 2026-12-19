<#
.SYNOPSIS
    Attach (or detach) a USB-C connected iPhone to WSL2 via usbipd-win.

.DESCRIPTION
    Finds the connected Apple iPhone in `usbipd list`, binds it if not yet shared,
    and attaches it to the default (or specified) WSL2 distribution.

.EXAMPLE
    .\scripts\windows-attach-iphone.ps1
    .\scripts\windows-attach-iphone.ps1 -BusId 1-5
    .\scripts\windows-attach-iphone.ps1 -Detach
    .\scripts\windows-attach-iphone.ps1 -List
#>

[CmdletBinding()]
param(
    [string]$BusId,
    [string]$Distro = "Ubuntu-24.04",
    [switch]$Detach,
    [switch]$List,
    [switch]$AutoAttach
)

$ErrorActionPreference = "Stop"

$usbipd = Get-Command usbipd -ErrorAction SilentlyContinue
if (-not $usbipd) {
    Write-Host "[ERROR] 'usbipd' not found in PATH." -ForegroundColor Red
    Write-Host "Run .\scripts\windows-setup-usbipd.ps1 in an Administrator PowerShell first," -ForegroundColor Yellow
    Write-Host "then open a new terminal window." -ForegroundColor Yellow
    exit 1
}

if ($List) {
    usbipd list
    exit 0
}

$rawList = usbipd list
$lines = $rawList -split "`r?`n"

if (-not $BusId) {
    # Match lines like: "1-5    05ac:12a8  Apple Mobile Device USB Composite Device, Apple iPhone   Not shared"
    $appleMatches = @()
    foreach ($line in $lines) {
        if ($line -match '^\s*(\d+-\d+(?:\.\d+)*)\s+(05ac:[0-9a-fA-F]{4})\s+(.+?)\s{2,}(Not shared|Shared|Attached|Persisted)\s*$') {
            $appleMatches += [PSCustomObject]@{
                BusId  = $Matches[1]
                VidPid = $Matches[2]
                Device = $Matches[3].Trim()
                State  = $Matches[4].Trim()
            }
        }
    }

    if ($appleMatches.Count -eq 0) {
        Write-Host "[!] No Apple USB device (VID 05ac) detected." -ForegroundColor Yellow
        Write-Host "    - Make sure iPhone 17 Pro Max is unlocked and connected via a data-capable USB-C cable." -ForegroundColor White
        Write-Host "    - Current USB devices:" -ForegroundColor White
        usbipd list
        exit 1
    }

    if ($appleMatches.Count -gt 1) {
        Write-Host "[!] Multiple Apple USB devices detected. Please pass -BusId <BUSID>:" -ForegroundColor Yellow
        $appleMatches | Format-Table -AutoSize
        exit 1
    }

    $target = $appleMatches[0]
    $BusId = $target.BusId
    Write-Host "[*] Found Apple device: $($target.Device) [$($target.VidPid)] on BUSID $BusId (State: $($target.State))" -ForegroundColor Cyan
} else {
    $target = $null
    foreach ($line in $lines) {
        if ($line -match "^\s*$([regex]::Escape($BusId))\s+([0-9a-fA-F]{4}:[0-9a-fA-F]{4})\s+(.+?)\s{2,}(Not shared|Shared|Attached|Persisted)\s*$") {
            $target = [PSCustomObject]@{
                BusId  = $BusId
                VidPid = $Matches[1]
                Device = $Matches[2].Trim()
                State  = $Matches[3].Trim()
            }
        }
    }
}

if ($Detach) {
    Write-Host "[*] Detaching BUSID $BusId from WSL2..." -ForegroundColor Cyan
    usbipd detach --busid $BusId
    Write-Host "[OK] Detached $BusId." -ForegroundColor Green
    exit 0
}

# Bind if currently Not shared (requires Administrator privileges once per device)
if ($target -and $target.State -eq "Not shared") {
    $isAdmin = (New-Object Security.Principal.WindowsPrincipal(
        [Security.Principal.WindowsIdentity]::GetCurrent()
    )).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

    if (-not $isAdmin) {
        Write-Host "[!] First-time 'usbipd bind' for BUSID $BusId requires Administrator privileges." -ForegroundColor Yellow
        Write-Host "    Run this once in an Administrator PowerShell:" -ForegroundColor Yellow
        Write-Host "      usbipd bind --busid $BusId" -ForegroundColor White
        Write-Host "    After binding once, future 'attach' calls do NOT need Administrator privileges." -ForegroundColor White
        exit 1
    }

    Write-Host "[*] Binding BUSID $BusId..." -ForegroundColor Cyan
    usbipd bind --busid $BusId
}

if ($target -and $target.State -eq "Attached") {
    Write-Host "[OK] BUSID $BusId is already attached to WSL2." -ForegroundColor Green
} else {
    # Ensure WSL2 VM is awake before attaching
    Write-Host "[*] Ensuring WSL2 ($Distro) is running..." -ForegroundColor Cyan
    wsl -d $Distro -- true

    Write-Host "[*] Attaching BUSID $BusId to WSL2..." -ForegroundColor Cyan
    $attachArgs = @("attach", "--wsl", "--busid", $BusId)
    if ($AutoAttach) {
        $attachArgs += "--auto-attach"
    }
    & usbipd @attachArgs
    if ($LASTEXITCODE -ne 0) {
        Write-Host "[ERROR] usbipd attach failed (exit $LASTEXITCODE)." -ForegroundColor Red
        Write-Host "    If blocked by firewall, allow TCP port 3240 or see docs/wsl-xtool-setup.md." -ForegroundColor Yellow
        exit $LASTEXITCODE
    }
    Write-Host "[OK] Attached BUSID $BusId to WSL2." -ForegroundColor Green
}

Write-Host "[*] Checking device visibility inside WSL2 ($Distro)..." -ForegroundColor Cyan
wsl -d $Distro -- bash -lc "lsusb | grep -i apple || true; if command -v idevice_id >/dev/null 2>&1; then idevice_id -l || true; fi"
