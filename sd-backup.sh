#!/usr/bin/env bash
# sd-backup.sh - used-block backup of a USB-attached SD card.
#
# Usage:
#   sd-backup.sh <output-root> [name] [--only pN[,pN...]]
#
# Run as root inside WSL. Writes one .img.zst per partition, a partition
# table dump, and a manifest describing how to restore it.
#
# Images are produced with partclone -a1 (CRC32 per block), so corruption
# is detected during restore rather than silently written to the card.

set -uo pipefail

OUTROOT="${1:-}"
ONLY=""

shift 1 2>/dev/null || true
while [ $# -gt 0 ]; do
    case "$1" in
        --only) ONLY="$2"; shift 2 ;;
        *) echo "Unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [ -z "$OUTROOT" ]; then
    echo "usage: sd-backup.sh <output-root> [name] [--only pN[,pN]]" >&2
    exit 2
fi

die() { echo "ERROR: $*" >&2; exit 1; }

# ---------------------------------------------------------------- find card
for i in $(seq 1 20); do
    # multi-slot readers show one disk per slot; an empty slot has size 0
    mapfile -t cards < <(lsblk -dbno NAME,TRAN,SIZE | awk '$2=="usb" && $3>0{print $1}')
    [ "${#cards[@]}" -ge 1 ] && break
    sleep 1
done

if [ "${#cards[@]}" -eq 0 ]; then
    die "no USB-attached disk visible; is the reader attached to WSL?"
fi
if [ "${#cards[@]}" -gt 1 ]; then
    die "${#cards[@]} USB disks visible (${cards[*]}); attach exactly one"
fi

DEV="/dev/${cards[0]}"
echo "Card device : $DEV"

if lsblk -no MOUNTPOINT "$DEV" | grep -q '[^[:space:]]'; then
    die "$DEV has mounted partitions; unmount/eject before imaging"
fi

SIZE_BYTES=$(blockdev --getsize64 "$DEV")
SERIAL=$(lsblk -dno SERIAL "$DEV" | tr -d '[:space:]')
MODEL=$(lsblk -dno MODEL "$DEV" | sed 's/[[:space:]]*$//')
[ -z "$SERIAL" ] && SERIAL="noserial"

DEST="$OUTROOT"
case "$DEST" in
    ""|/|/mnt|/mnt/[a-z]|/mnt/[a-z]/) die "refusing to use $DEST as the output folder" ;;
esac
if [ -e "$DEST" ] && [ -n "$(ls -A "$DEST" 2>/dev/null)" ]; then
    die "$DEST already exists and is not empty; choose a new folder (nothing was changed)"
fi
mkdir -p "$DEST" || die "cannot create $DEST"
echo "Destination : $DEST"
echo

# ------------------------------------------------------------ record source
sfdisk -d "$DEV" > "$DEST/partitions.sfdisk" 2>/dev/null \
    || die "sfdisk dump failed"
blkid "$DEV" > "$DEST/blkid.txt" 2>/dev/null
lsblk -o NAME,SIZE,FSTYPE,LABEL,PARTUUID "$DEV" > "$DEST/lsblk.txt" 2>/dev/null

# --------------------------------------------------------------- per part
tool_for() {
    case "$1" in
        ext2|ext3|ext4) echo partclone.ext4 ;;
        vfat|fat|fat12|fat16|fat32) echo partclone.vfat ;;
        exfat) echo partclone.exfat ;;
        ntfs) echo partclone.ntfs ;;
        *) echo "" ;;
    esac
}

declare -a MANIFEST
MANIFEST+=("# sd-backup manifest")
MANIFEST+=("# source device : $DEV")
MANIFEST+=("# model         : $MODEL")
MANIFEST+=("# serial        : $SERIAL")
MANIFEST+=("# size_bytes    : $SIZE_BYTES")
MANIFEST+=("# created       : $(date -Is)")
MANIFEST+=("# host          : $(uname -srm)")
MANIFEST+=("# partclone     : $(partclone.ext4 --version 2>&1 | head -1)")
MANIFEST+=("# format        : pN|fstype|label|image|tool")
MANIFEST+=("")

mapfile -t PARTS < <(lsblk -lnpo NAME,TYPE "$DEV" | awk '$2=="part"{print $1}')
[ "${#PARTS[@]}" -eq 0 ] && die "no partitions found on $DEV"

for part in "${PARTS[@]}"; do
    pnum=${part##*[!0-9]}
    [ -n "$ONLY" ] && ! echo ",$ONLY," | grep -q ",p$pnum," && continue

    fstype=$(blkid -o value -s TYPE "$part" 2>/dev/null)
    label=$(blkid -o value -s LABEL "$part" 2>/dev/null | tr ' ' '_')
    tool=$(tool_for "${fstype:-}")

    if [ -z "$tool" ]; then
        echo "skip  $part ($fstype): no partclone handler"
        MANIFEST+=("p$pnum|${fstype:-unknown}|${label:-}|SKIPPED|")
        continue
    fi

    img="p${pnum}-${label:-nolabel}-${fstype}.img.zst"
    echo "clone $part ($fstype, label '${label:-none}') -> $img"

    # partclone issues small reads; card readers are latency-bound, so give the
    # block device a large readahead. Measured 206s -> 149s on a 520MB partition.
    oldra=$(blockdev --getra "$part")
    blockdev --setra 8192 "$part" 2>/dev/null

    start=$(date +%s)

    "$tool" -c -a1 -s "$part" -o - 2> "$DEST/p${pnum}.partclone.log" \
        | zstd -3 -T0 -q -o "$DEST/$img"
    rc=${PIPESTATUS[0]}

    secs=$(( $(date +%s) - start ))
    blockdev --setra "$oldra" "$part" 2>/dev/null
    if [ "$rc" -ne 0 ]; then
        echo "FAIL  $part exited $rc (see p${pnum}.partclone.log)" >&2
        exit 1
    fi

    echo "done  $img  ($(du -h "$DEST/$img" | cut -f1) in ${secs}s)"
    MANIFEST+=("p$pnum|$fstype|${label:-}|$img|$(basename "$tool")")
    echo
done

printf '%s\n' "${MANIFEST[@]}" > "$DEST/manifest.txt"

( cd "$DEST" && sha256sum ./*.zst > SHA256SUMS )

echo "--- manifest ---"
cat "$DEST/manifest.txt"
echo
echo "--- sizes ---"
du -h "$DEST"/*.zst 2>/dev/null
echo
echo "Backup complete: $DEST"
