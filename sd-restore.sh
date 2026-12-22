#!/usr/bin/env bash
# sd-restore.sh - restore an image set produced by sd-backup.sh, or verify it.
#
# Usage:
#   sd-restore.sh <image-dir> [--yes]     restore onto the attached card
#   sd-restore.sh <image-dir> --verify    prove the image is restorable, using
#                                         a sparse file on local disk, no card
#
# Restore rewrites the partition table from partitions.sfdisk (which carries the
# MBR disk id, so PARTUUIDs survive) and then restores each partition.
#
# The target card must be at least as large as the card that was backed up,
# because the partition table is reproduced literally.

set -uo pipefail

die() { echo "ERROR: $*" >&2; exit 1; }

SRCDIR=""
MODE=card
CONFIRM=""

for a in "$@"; do
    case "$a" in
        --verify) MODE=verify ;;
        --yes)    CONFIRM=--yes ;;
        -*)       die "unknown option: $a" ;;
        *)        if [ -z "$SRCDIR" ]; then SRCDIR="$a"; else die "unexpected argument: $a"; fi ;;
    esac
done

[ -n "$SRCDIR" ] && [ -d "$SRCDIR" ] || die "usage: sd-restore.sh <image-dir> [--yes|--verify]"
[ -f "$SRCDIR/manifest.txt" ]       || die "$SRCDIR/manifest.txt missing"
[ -f "$SRCDIR/partitions.sfdisk" ]  || die "$SRCDIR/partitions.sfdisk missing"

NEED_BYTES=$(awk -F': *' '/^# size_bytes/{print $2}' "$SRCDIR/manifest.txt" | tr -d '[:space:]')

partdev_for() {   # $1 = disk device, $2 = partition number
    case "$1" in
        *[0-9]) echo "${1}p$2" ;;    # mmcblk0 -> mmcblk0p3
        *)      echo "${1}${2}"  ;;  # sde     -> sde3
    esac
}

fsck_for() {      # $1 = partclone tool name
    case "$1" in
        partclone.ext4)  echo fsck.ext4  ;;
        partclone.ext2)  echo fsck.ext2  ;;
        partclone.ext3)  echo fsck.ext3  ;;
        partclone.vfat)  echo fsck.fat   ;;
        *)               echo ""         ;;
    esac
}

# Restore one image. Progress is deliberately left on the terminal: piping
# partclone through anything at all (tail, grep) buffers its stderr until the
# process exits, which makes a long restore look hung.
restore_one() {   # $1 = image file, $2 = tool, $3 = target, $4 = log label
    local start secs rc
    echo "--- restore $1 -> $3 ---"
    start=$(date +%s)
    zstd -dc "$SRCDIR/$1" | "$2" -r -s - -o "$3" --no_block_detail
    rc=${PIPESTATUS[1]}
    secs=$(( $(date +%s) - start ))
    [ "$rc" -ne 0 ] && die "restore of $4 failed (exit $rc)"
    echo "done in ${secs}s"
    echo
}

# Walk the manifest's data lines: pN|fstype|label|image|tool
manifest_rows() {
    while IFS='|' read -r pnum fstype label img tool; do
        case "$pnum" in \#*|"") continue ;; esac
        [ -z "$tool" ]       && continue
        [ "$tool" = "SKIPPED" ] && continue
        echo "${pnum#p}|$fstype|$label|$img|$tool"
    done < "$SRCDIR/manifest.txt"
}

# --------------------------------------------------------------------- verify
# Restores every partition into its own slice of one sparse file using loop
# devices with offsets taken from partitions.sfdisk. Same code path as a real
# restore, but nothing outside local storage is touched.
if [ "$MODE" = verify ]; then
    [ -n "$NEED_BYTES" ] || die "manifest has no size_bytes line"
    command -v losetup >/dev/null || die "losetup not available"

    NEED_FREE=$(( NEED_BYTES + 512*1024*1024 ))
    AVAIL=$(df -B1 --output=avail "$SRCDIR" | tail -1 | tr -d '[:space:]')
    if [ "$AVAIL" -lt "$NEED_FREE" ]; then
        die "not enough free space next to the image: need $(( NEED_FREE / 1024 / 1024 )) MB, have $(( AVAIL / 1024 / 1024 )) MB"
    fi

    WORK="$SRCDIR/.verify"
    if [ -e "$WORK" ]; then
        echo "Removing leftover $WORK from an earlier run"
        rm -rf -- "$WORK" || die "could not clear $WORK"
    fi
    mkdir -p "$WORK" || die "cannot create $WORK"
    SPARSE="$WORK/card.img"
    LOOP=""
    cleanup() {
        [ -n "$LOOP" ] && losetup -d "$LOOP" 2>/dev/null
        rm -rf "$WORK"
    }
    trap cleanup EXIT

    echo "VERIFY MODE - no card is touched."
    grep -E '^# (model|serial|created|size_bytes)' "$SRCDIR/manifest.txt"
    echo
    echo "Sparse file : $SPARSE ($NEED_BYTES bytes, allocated on demand)"
    printf '%s\n' "Region      : $(df -h "$WORK" | tail -1)"
    echo

    truncate -s "$NEED_BYTES" "$SPARSE" || die "truncate failed"

    echo "--- verifying image checksums ---"
    ( cd "$SRCDIR" && sha256sum -c SHA256SUMS ) || die "checksum mismatch; image is corrupt"
    echo

    fails=0
    while IFS='|' read -r n fstype label img tool; do
        # match the device whose name ends in exactly this partition number
        # (sde3, mmcblk0p3, nvme0n1p3) so that p1 does not match sda11
        line=$(awk -v n="$n" '$1 ~ ("[^0-9]" n "$") { print; exit }' \
                   "$SRCDIR/partitions.sfdisk")
        if [ -z "$line" ]; then
            echo "skip p$n: no entry in partitions.sfdisk"
            fails=$((fails + 1)); continue
        fi
        start=$(echo "$line" | sed 's/.*start= *\([0-9]*\).*/\1/')
        size=$(echo "$line" | sed 's/.*size= *\([0-9]*\).*/\1/')

        LOOP=$(losetup --find --show \
                   --offset $(( start * 512 )) --sizelimit $(( size * 512 )) \
                   "$SPARSE") || die "losetup failed for p$n"

        restore_one "$img" "$tool" "$LOOP" "p$n"

        fk=$(fsck_for "$tool")
        if [ -n "$fk" ]; then
            echo "--- fsck p$n ($label, $fstype) ---"
            if "$fk" -fn "$LOOP" > "$WORK/fsck.$n.log" 2>&1; then
                echo "fsck clean: $(tail -1 "$WORK/fsck.$n.log")"
            else
                echo "FSCK FAILED for p$n:"
                tail -12 "$WORK/fsck.$n.log"
                fails=$((fails + 1))
            fi
        fi

        case "$fstype" in
            ext2|ext3|ext4|vfat|fat|fat32)
                mkdir -p "$WORK/mnt"
                if mount -o ro "$LOOP" "$WORK/mnt" 2>/dev/null; then
                    nfiles=$(find "$WORK/mnt" -type f 2>/dev/null | wc -l)
                    used=$(du -sh "$WORK/mnt" 2>/dev/null | cut -f1)
                    echo "contents: $nfiles files, $used, label '$(blkid -o value -s LABEL "$LOOP" 2>/dev/null)'"
                    echo "sample  : $(ls "$WORK/mnt" 2>/dev/null | head -6 | tr '\n' ' ')"
                    umount "$WORK/mnt"
                else
                    echo "contents: cannot mount read-only, skipped"
                fi
                ;;
        esac

        losetup -d "$LOOP"; LOOP=""
        echo
    done < <(manifest_rows)

    if [ "$fails" -eq 0 ]; then
        echo "RESULT: all partitions verified - image is restorable"
        exit 0
    fi
    die "$fails problem(s) found; do not trust this image set"
fi

# ----------------------------------------------------------------- card mode
# A multi-slot reader shows one disk per slot; an empty slot has size 0. Count only slots with media.
mapfile -t cards < <(lsblk -dbno NAME,TRAN,SIZE | awk '$2=="usb" && $3>0{print $1}')
[ "${#cards[@]}" -eq 1 ] || die "expected exactly 1 USB disk with a card, found ${#cards[@]}"
DEV="/dev/${cards[0]}"

if lsblk -no MOUNTPOINT "$DEV" | grep -q '[^[:space:]]'; then
    die "$DEV has mounted partitions; unmount/eject before restoring"
fi

TARGET_BYTES=$(blockdev --getsize64 "$DEV")

echo "Source image : $SRCDIR"
echo "Target device: $DEV  ($(numfmt --to=iec "$TARGET_BYTES") bytes)"
echo "Required size: $(numfmt --to=iec "${NEED_BYTES:-0}") bytes"
echo "Current partitions on $DEV (these will be replaced):"
lsblk -o NAME,SIZE,FSTYPE,LABEL,MODEL "$DEV" | sed 's/^/  /'
echo
grep -E '^# (model|serial|created)' "$SRCDIR/manifest.txt"
echo

if [ -n "${NEED_BYTES:-}" ] && [ "$TARGET_BYTES" -lt "$NEED_BYTES" ]; then
    die "target card is smaller than the card that was imaged; refusing"
fi

echo "--- verifying checksums ---"
( cd "$SRCDIR" && sha256sum -c SHA256SUMS ) || die "checksum mismatch; image is corrupt"
echo

if [ "$CONFIRM" != "--yes" ]; then
    # Only prompt when the restore would remove something: partitions on the card
    # that the backup does not contain. A plain restore onto a blank or matching card
    # runs straight through.
    BACKUP_PARTS=$(manifest_rows | cut -d'|' -f1 | tr -d 'p' | sort -n)
    CARD_PARTS=$(lsblk -lnpo NAME,TYPE "$DEV" | awk '$2=="part"{print $1}' | sed 's/.*[^0-9]\([0-9]*\)$/\1/' | sort -n)
    EXTRA=$(comm -13 <(echo "$BACKUP_PARTS") <(echo "$CARD_PARTS") | grep -v '^$' || true)
    if [ -n "$EXTRA" ]; then
        echo "WARNING: $DEV has partition(s) not in this backup: $(echo $EXTRA | sed 's/ /, p/g; s/^/p/')"
        echo "The restore will REMOVE them from the partition table, and their data will be lost."
        echo "This will DESTROY the contents of $DEV."
        printf "Type 'erase %s' to continue: " "$DEV"
        read -r answer
        [ "$answer" = "erase $DEV" ] || die "aborted"
    else
        echo "Nothing on $DEV needs keeping; continuing without a prompt."
    fi
fi

echo "--- writing partition table ---"
sfdisk --force --no-reread "$DEV" < "$SRCDIR/partitions.sfdisk" || die "sfdisk failed"
partprobe "$DEV" 2>/dev/null
udevadm settle 2>/dev/null
sleep 2

while IFS='|' read -r n fstype label img tool; do
    restore_one "$img" "$tool" "$(partdev_for "$DEV" "$n")" "p$n"
done < <(manifest_rows)

sync
echo "Restore complete. Remove the card and boot it to verify."
