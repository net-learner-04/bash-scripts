#!/bin/bash

# Verify Root Permissions.
if [ "$EUID" -ne 0 ]; then
    echo "Run as root."
    exit 1
fi

clear; echo

cat << "EOF"
 ______     ______     ______     ______     ______  
/\  == \   /\  ___\   /\  ___\   /\  ___\   /\__  _\ 
\ \  __<   \ \  __\   \ \___  \  \ \  __\   \/_/\ \/ 
 \ \_\ \_\  \ \_____\  \/\_____\  \ \_____\    \ \_\ 
  \/_/ /_/   \/_____/   \/_____/   \/_____/     \/_/ 
                                                     
EOF

sleep 2

# Show a list of currently connected block disks.
echo "=== List of disks on the current system ==="; echo
lsblk -o NAME,SIZE,TYPE,MOUNTPOINT
echo; echo "==========================================="; echo

# Receive Input for Target Disk.
read -r -p "Enter the name of the disk you want to initialize (ex: sdb, nvme1n1): " DISK_NAME
TARGET="/dev/$DISK_NAME"

die() { echo "$*" >&2; exit 1; }

# Reject partitions, aliases, active volumes and any mounted descendants.
check_target() {
    [[ $DISK_NAME =~ ^[[:alnum:]_-]+$ && -b $TARGET ]] || die "Invalid block device."
    local tree name type mountpoint swaps root_dev root_chain
    [[ $(lsblk -dnro TYPE "$TARGET") == disk ]] || die "Select a whole disk."
    root_dev=$(findmnt -nro MAJ:MIN /) || die "Cannot identify the system disk."
    root_chain=$(lsblk -snro KNAME "/dev/block/$root_dev") || die "Cannot identify system disk parents."
    [[ -n $root_chain ]] || die "Missing system disk information."
    if grep -Fxq "$DISK_NAME" <<< "$root_chain"; then
        die "Refusing to erase a system disk."
    fi
    tree=$(lsblk -nro KNAME,TYPE,MOUNTPOINTS "$TARGET") || die "Cannot inspect disk."
    [[ -n $tree ]] || die "Empty disk information."
    swaps=$(swapon --show=NAME --noheadings --raw) || die "Cannot inspect swap devices."
    while read -r name type mountpoint; do
        [[ $type == disk || $type == part ]] || die "Active volume detected: $name"
        [[ -z $mountpoint ]] || die "Unmount $name manually before continuing."
        if grep -Fxq "/dev/$name" <<< "$swaps"; then
            die "Active swap detected on $name."
        fi
    done <<< "$tree"
}

check_target
identity=$(lsblk -dnro MAJ:MIN,SIZE,MODEL,SERIAL "$TARGET") || die "Cannot identify target."
[[ -n $identity ]] || die "Missing disk identity."
echo "Selected disk: $TARGET $identity"
lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINTS "$TARGET" || exit 1
echo "All data on $TARGET will be permanently deleted."
read -r -p "Type the full device path to confirm: " CONFIRM
[[ $CONFIRM == "$TARGET" ]] || die "Cancelled."

check_target
[[ $(lsblk -dnro MAJ:MIN,SIZE,MODEL,SERIAL "$TARGET") == "$identity" ]] || die "Disk changed."
if [[ $DISK_NAME =~ ^nvme[0-9]+n[0-9]+$ ]]; then
    # Refuse controllers that can apply format or secure erase to all namespaces.
    controller=$(nvme id-ctrl "$TARGET" -o json) || die "Cannot inspect NVMe controller."
    fna=$(jq -er '.fna | numbers' <<< "$controller") || die "Missing format attributes."
    [[ $fna =~ ^[0-9]+$ ]] && (( (fna & 3) == 0 )) || die "Cannot guarantee single-namespace erase."
    nvme format "$TARGET" -s 1 || die "NVMe format failed."
else
    blkdiscard "$TARGET" || die "Discard failed."
fi

echo "Initialization completed."
read -r -p "Create an XFS file system on $TARGET? (y/n): " MAKE_FS
[[ $MAKE_FS == y ]] || exit 0
partprobe "$TARGET" && udevadm settle || die "Partition table refresh failed."
check_target
mkfs.xfs -f "$TARGET" || die "XFS creation failed."
UUID=$(blkid -s UUID -o value "$TARGET") || die "UUID lookup failed."
[[ -n $UUID ]] || die "Missing UUID."

read -r -p "Mount directory (e.g. /mnt/storage): " MP
[[ $MP == /* && $MP != *[[:space:]]* && $MP != *\\* ]] || die "Invalid mount directory."
MP=$(realpath -m -- "$MP") || exit 1
[[ $MP != / && $MP != *[[:space:]]* && $MP != *\\* ]] || die "Unsafe mount path."
mkdir -p -- "$MP" || exit 1
! mountpoint -q "$MP" || die "Already mounted."
contents=$(find "$MP" -mindepth 1 -maxdepth 1 -print -quit) || exit 1
[[ -z $contents ]] || die "Mount directory must be empty."
if ! awk -v src="UUID=$UUID" -v mp="$MP" '$1 == src || $2 == mp {exit 1}' /etc/fstab; then
    die "Check /etc/fstab for an existing UUID or mount point."
fi

backup=$(mktemp /etc/fstab.bak.XXXXXXXX) || exit 1
cp -p /etc/fstab "$backup" || die "Backup failed."
if ! printf '\nUUID=%s %s xfs defaults 0 0\n' "$UUID" "$MP" >> /etc/fstab ||
   ! findmnt --verify --tab-file /etc/fstab || ! mount "$MP"; then
    cp -p "$backup" /etc/fstab || die "Restore /etc/fstab manually from $backup."
    die "Mount failed. Restored /etc/fstab."
fi
echo "$TARGET mounted at $MP. Previous fstab saved as $backup."
