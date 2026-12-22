# PiWinImage-CLI

Back up and restore Raspberry Pi SD cards from Windows, copying only the blocks
actually in use rather than the whole card.

## One-time setup

### Install dependencies

* WSL
  The default WSL instance will be used

* usbipd-win
  This allows WSL access to USB devices
  `winget install --exact dorssel.usbipd-win`

* Linux dependencies
  Open a WSL prompt (Enter `wsl` at the command-line) and in that prompt type
  
  ```powershell
  apt update && apt install -y partclone zstd usbutils
  ```

* (Optional) Install a USBIPD GUI app
  I recommend  [WSL USB Manager](https://github.com/nickbeth/wsl-usb-manager). This will allow you to easily manage usbipd-win without needing to drop to a command-line

## Setup (Each time you use)

A force-bound reader is hidden from Windows, so inserting a card does not get it mounted.

## Use

The scripts only run when the reader is **force-bound and detached**:

usbipd has the following states - use either `usbipd list` or WSL USB Manager to show the current state of your reader:

* **Shared**
  Device is available for use in WSL **and** in windows.  

* **Shared (forced)** 
  Device is available for use in WSL **only**
  In this mode, it will not be available for use in normal windows (eg Explorer)
  We want this so that windows does not try to mount it.

* **Attached**
  Something in WSL has control of this device

To get the reader into the correct state, use the usbipd command line, or WSL USB Manager. Instructions are solely provided for WSL USB Manager:

* Bind: Right click the reader and select `Bind (Force)`

* Ensure detached: If device is currently attached, click detach

The intended workflow is to have **one** reader bound - if you have multiple bound, you will have to follow the instructions in the script to tell it which to use.

Then use the command-line for the script:

```powershell
# back up every partition into a new folder
.\sd-backup.ps1 "D:\Backup\VC4\RatOS 2.1 RC3-31 + EBB 003"

# back up only some partitions (quote the list)
.\sd-backup.ps1 "D:\Backup\VC4\RatOS 2.1 RC3-31 + EBB 003" -Only "p1,p2"

# restore a backup onto a card
.\sd-restore.ps1 "D:\Backup\VC4\RatOS 2.1 RC3-31 + EBB 003"

# restore without the confirmation prompt
.\sd-restore.ps1 "D:\Backup\VC4\RatOS 2.1 RC3-31 + EBB 003" -Yes

# check a backup can be restored, without touching any card
.\sd-restore.ps1 "D:\Backup\VC4\RatOS 2.1 RC3-31 + EBB 003" -Verify
```

### Output folder

- The first argument is the folder the backup goes into. The image files are written
  straight into it.
- The folder must not exist, or must be empty. If it has files in it, the backup stops
  and changes nothing.
- A relative path is taken from the folder you run the command in.

# 

### Restore prompt

A restore replaces the card's partition table. If the card has a partition that the
backup doesn't contain, the restore lists the partitions and asks you to type
`erase /dev/<device>` before it writes. That partition's data would be lost. A restore
onto a card whose partitions all match the backup runs without asking. `-Yes` skips
the prompt.

## What a backup folder contains

| File                      | Purpose                                                                           |
| ------------------------- | --------------------------------------------------------------------------------- |
| `partitions.sfdisk`       | the partition table of the whole card, including partitions left out with `-Only` |
| `pN-<label>-<fs>.img.zst` | one compressed image per partition                                                |
| `manifest.txt`            | model, serial, card size, and the partition map                                   |
| `SHA256SUMS`              | checksums of the image files                                                      |
| `blkid.txt`, `lsblk.txt`  | for reference                                                                     |
| `pN.partclone.log`        | partclone's own log                                                               |

## Caveats

- **The target card must be at least as large as the card that was backed up.** The
  restore refuses otherwise.
- **Don't run `raspi-config` → "expand filesystem" after shrinking a partition.** It
  will use the space you kept free.
- **A force-bound reader is hidden from Windows.** Win32DiskImager and Explorer can't
  use it until you unbind it in the GUI.
- **Eject a card cleanly after using it in Windows.** A card left mounted in Windows can
  end up with a dirty boot partition.
- **PowerShell may report exit code 1 on success.** Trust the script's own output
  (`RESULT:`, or the "finished" message), not the exit code.
- **Pass `-Only` as a quoted string.** `-Only p1,p2` without quotes makes PowerShell
  build a list, which the script rejects. Use `-Only "p1,p2"`.

## Troubleshooting

**"Reader is attached to WSL"**: detach it in the GUI if nothing is using it, then run again.

**"The reader is not force-bound"**: bind it in the GUI with force, then run again.

**"Found N force-bound readers"**: pass `-HardwareId` or `-BusId`, as described under
[Choosing the reader](#choosing-the-reader).

**"... already exists and is not empty"**: the output folder has files in it. Choose a
new folder, or move the files out. The script never deletes existing files.

**"No USB disk with media found"**: no card is seated, or the card isn't visible
through the reader. Check the card is pushed in.

**Verify passes but a card restore fails**: usually the target card is smaller than the
source, or the reader dropped off the bus during the write.
