<#
.SYNOPSIS
    Restore an SD card from an image set produced by sd-backup.ps1.

.DESCRIPTION
    Windows wrapper around sd-restore.sh. Verifies checksums, rewrites the
    partition table (including the MBR disk id, so PARTUUIDs and therefore
    boot still work), then restores each partition.

    The target card must be at least as large as the card that was imaged.

.EXAMPLE
    .\sd-restore.ps1 -ImageDir D:\Backup\SDCards\vc4-old-card_20261209-2100_121220160204
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$ImageDir,
    [string]$HardwareId = "",
    [string]$BusId      = "",
    [string]$Distro     = "Ubuntu",
    [switch]$Yes,
    [switch]$Verify,
    [string]$Usbipd     = "C:\Program Files\usbipd-win\usbipd.exe"
)

$ErrorActionPreference = "Continue"

. (Join-Path $PSScriptRoot 'sd-imaging-common.ps1')

if (-not $ImageDir) {
    Write-Host @"
Usage:
  .\sd-restore.ps1 <image-set-folder> [-Verify] [-Yes] [-HardwareId <vid:pid>] [-BusId <bus>]
  .\sd-restore.ps1 "D:\Backup\My Backups\Backup 001" -Verify

  -Verify   check the image set against a local sparse file. No card or reader is used.
  -Yes      skip the confirmation before writing to the card.

Example:
  .\sd-restore.ps1 "D:\Backup\VC4\RatOS 2.1 RC3-21\vc4-old-card_20261209-210807_121220160204" -Verify
"@
    exit 0
}

function ConvertTo-WslPath([string]$p) {
    $full = [IO.Path]::GetFullPath($p)
    $drive = $full.Substring(0, 1).ToLower()
    "/mnt/$drive" + ($full.Substring(2) -replace '\\', '/')
}

# ------------------------------------------------------------------ preflight
if ($ImageDir) {
    if (-not [IO.Path]::IsPathRooted($ImageDir)) { $ImageDir = Join-Path 'D:\Backup\VC4' $ImageDir }
    $ImageDir = [IO.Path]::GetFullPath($ImageDir)
}

if ($ImageDir -and -not (Test-Path (Join-Path $ImageDir 'manifest.txt'))) {
    throw "$ImageDir does not look like a backup set (no manifest.txt)"
}

if ($Verify) {
    Write-Host "Verifying $ImageDir against a local sparse file."
    Write-Host "No card and no reader are involved."
    Write-Host ""
    $wslImage  = ConvertTo-WslPath $ImageDir
    $wslScript = ConvertTo-WslPath (Join-Path $PSScriptRoot 'sd-restore.sh')
    & wsl -d $Distro -u root -- bash -lc "sed -i 's/\r$//' '$wslScript'" | Out-Host
    & wsl -d $Distro -u root -- bash $wslScript $wslImage --verify
    exit $LASTEXITCODE
}

if (-not (Test-Path $Usbipd)) { throw "usbipd not installed" }

$BusId = Resolve-Reader -BusId $BusId -HardwareId $HardwareId -Usbipd $Usbipd

Write-Host "Image  : $ImageDir"
Write-Host ""

# ------------------------------------------------------------------- handout
# Force-bound: Windows cannot see the card, so nothing to eject here. WSL does the checks.

# Start the distro first: usbipd can only attach while WSL is running.
& wsl -d $Distro -u root -- true 2>&1 | Out-Null
Write-Host "Attaching reader to WSL..."
Invoke-Usbipd $Usbipd @('attach', '--wsl', '--busid', $BusId)
Start-Sleep -Seconds 2

$wslImage = ConvertTo-WslPath $ImageDir
$wslScript = ConvertTo-WslPath (Join-Path $PSScriptRoot 'sd-restore.sh')

& wsl -d $Distro -u root -- bash -lc "sed -i 's/\r$//' '$wslScript'" | Out-Host

$wslArgs = @('-d', $Distro, '-u', 'root', '--', 'bash', $wslScript, $wslImage)
if ($Yes) { $wslArgs += '--yes' }

Write-Host "Running restore in WSL..."
& wsl @wslArgs
$rc = $LASTEXITCODE

Write-Host ""
Write-Host "Detaching reader from WSL..."
Invoke-Usbipd $Usbipd @('detach', '--busid', $BusId)
Start-Sleep -Seconds 2

if ($rc -ne 0) { throw "Restore failed (exit $rc)" }
Write-Host "Restore finished."
