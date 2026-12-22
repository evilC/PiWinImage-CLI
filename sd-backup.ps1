<#
.SYNOPSIS
    Back up a USB-attached SD card using partclone inside WSL (used blocks only).

.DESCRIPTION
    Windows wrapper around sd-backup.sh. Ejects the card from Windows, hands the
    reader to WSL via usbipd, runs the backup, then gives the card back.

    One-time requirement: usbipd must be installed (winget install --exact
    dorssel.usbipd-win) and the reader bound once with administrator rights.
    This script will self-elevate if a bind is still needed.

.EXAMPLE
    .\sd-backup.ps1 "D:\Backup\My Backups\Backup 001" -Only "p1,p2"
    .\sd-backup.ps1 "D:\Backup\My Backups\Backup 002" -Only "p3"
#>
[CmdletBinding()]
param(
    [string]$HardwareId = "",
    [string]$BusId      = "",
    [Parameter(Position = 0)]
    [string]$OutDir,
    [string]$Distro     = "Ubuntu",
    [string]$Only       = "",
    [string]$Usbipd     = "C:\Program Files\usbipd-win\usbipd.exe"
)

# "Continue", not "Stop": native tools (usbipd, wsl, partclone) write progress
# and warnings to stderr, and PowerShell 5.1 turns captured stderr into error
# records. With "Stop" that aborts the script on cosmetic output. Every real
# failure below is checked explicitly via $LASTEXITCODE or a throw.
$ErrorActionPreference = "Continue"

. (Join-Path $PSScriptRoot 'sd-imaging-common.ps1')

if (-not $OutDir) {
    Write-Host @"
Usage:
  .\sd-backup.ps1 <output-folder> [-Only "p3[,p4]"] [-HardwareId <vid:pid>] [-BusId <bus>]

  A full path (D:\...) is used as given.
  The folder must not exist yet, or must be empty; the script stops rather than overwrite it.

Example:
  .\sd-backup.ps1 "D:\Backup\My Backups\Backup 001"
"@
    exit 0
}

if ($OutDir) {
    if (-not [IO.Path]::IsPathRooted($OutDir)) { $OutDir = Join-Path (Get-Location).Path $OutDir }
    $OutDir = [IO.Path]::GetFullPath($OutDir)
    if (Test-Path -LiteralPath $OutDir) {
        $existing = @(Get-ChildItem -LiteralPath $OutDir -Force -ErrorAction SilentlyContinue).Count
        if ($existing -gt 0) {
            Write-Host "$OutDir already exists and is not empty. Choose a new folder; nothing was changed."
            exit 1
        }
    }
}

function ConvertTo-WslPath([string]$p) {
    $full = [IO.Path]::GetFullPath($p)
    $drive = $full.Substring(0, 1).ToLower()
    "/mnt/$drive" + ($full.Substring(2) -replace '\\', '/')
}

# ------------------------------------------------------------------ preflight
if (-not (Test-Path $Usbipd)) { throw "usbipd not installed: winget install --exact dorssel.usbipd-win" }

$BusId = Resolve-Reader -BusId $BusId -HardwareId $HardwareId -Usbipd $Usbipd

Write-Host "Reader : bus $BusId"
Write-Host "Output : $OutDir"
Write-Host ""

# ------------------------------------------------------------------- handout
# Force-bound: Windows cannot see the card, so nothing to eject. WSL does the checks.

# Start the distro first: usbipd can only attach while WSL is running.
& wsl -d $Distro -u root -- true 2>&1 | Out-Null
Write-Host "Attaching reader to WSL..."
Invoke-Usbipd $Usbipd @('attach', '--wsl', '--busid', $BusId)
Start-Sleep -Seconds 2

$wslOut = ConvertTo-WslPath $OutDir
$wslScript = ConvertTo-WslPath (Join-Path $PSScriptRoot 'sd-backup.sh')

# bash needs LF endings and a POSIX path; normalise line endings defensively
& wsl -d $Distro -u root -- bash -lc "sed -i 's/\r$//' '$wslScript'; mkdir -p '$wslOut'" | Out-Host

$wslArgs = @('-d', $Distro, '-u', 'root', '--', 'bash', $wslScript, $wslOut)
if ($Only) { $wslArgs += @('--only', $Only) }

Write-Host "Running backup in WSL..."
$sw = [Diagnostics.Stopwatch]::StartNew()
& wsl @wslArgs
$rc = $LASTEXITCODE
$sw.Stop()

# ------------------------------------------------------------------- handout back
Write-Host ""
Write-Host "Detaching reader from WSL..."
Invoke-Usbipd $Usbipd @('detach', '--busid', $BusId)
Start-Sleep -Seconds 2

if ($rc -ne 0) { throw "Backup failed (exit $rc) after $([math]::Round($sw.Elapsed.TotalMinutes,1)) min" }
Write-Host "Backup finished in $([math]::Round($sw.Elapsed.TotalMinutes,1)) min."
