# sd-imaging-common.ps1 - reader selection for sd-backup.ps1 and sd-restore.ps1.
# Dot-sourced by both scripts.

# Storage readers as usbipd lists them: the full line for each.
function Get-StorageReaderLines([string]$Usbipd) {
    @(& $Usbipd list 2>&1 | ForEach-Object { "$_" } |
        Where-Object { $_ -match '^\s*\S+\s+[0-9a-fA-F]{4}:[0-9a-fA-F]{4}\s' -and $_ -match 'Storage' })
}

# Run usbipd quietly. Its normal progress text is not shown; only a failure
# (non-zero exit code) stops the script, with usbipd's own message.
function Invoke-Usbipd([string]$Exe, [string[]]$Arguments) {
    $out = @(& $Exe @Arguments 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { throw ("usbipd " + ($Arguments -join ' ') + " failed: " + ($out -join ' ')) }
}

# Choose the reader to use, and return its bus ID.
#  -BusId       used as given (must be a storage reader in usbipd list)
#  -HardwareId  narrows the choice to readers of that make and model
# Then the one force-bound reader is used. Several force-bound readers is an error:
# identical readers share a hardware ID, so only -BusId can pick one.
function Resolve-Reader([string]$BusId, [string]$HardwareId, [string]$Usbipd) {
    $lines = @(Get-StorageReaderLines $Usbipd)
    if ($BusId) {
        if (-not ($lines | Where-Object { $_ -match ('^\s*' + [regex]::Escape($BusId) + '\s') })) {
            throw "No storage reader at bus $BusId in usbipd list."
        }
        return $BusId
    }
    if ($HardwareId) {
        $lines = @($lines | Where-Object { $_ -match ('\s' + [regex]::Escape($HardwareId.ToLower()) + '\s') })
    }
    $forced = @($lines | Where-Object { $_ -match 'Shared \(forced\)' })
    if ($forced.Count -eq 1) { return ($forced[0].Trim() -split '\s+')[0] }
    if ($forced.Count -gt 1) {
        throw "Found $($forced.Count) force-bound readers. Pass -HardwareId to narrow them to one model, or -BusId <bus> to choose one."
    }
    if ($lines | Where-Object { $_ -match 'Attached' }) {
        throw "The reader is attached to WSL. Detach it in the GUI if nothing is using it, then run again. Nothing was changed."
    }
    if ($lines.Count -eq 0) {
        throw "No storage reader found in usbipd list. Plug the reader in, or pass -HardwareId or -BusId."
    }
    throw "The reader is not force-bound. Bind it in the GUI with force, then run again. Nothing was changed."
}
