#!/bin/bash

# Verify Root Permissions.
if [ "$EUID" -ne 0 ]; then
    echo "Run as root."
    exit 1
fi

clear; echo

cat << "EOF"
  ____             _      _____                   
 |  _ \           | |    |  __ \                  
 | |_) | __ _  ___| | __ | |  | | ___   ___  _ __ 
 |  _ < / _` |/ __| |/ / | |  | |/ _ \ / _ \| '__|
 | |_) | (_| | (__|   <  | |__| | (_) | (_) | |   
 |____/ \__,_|\___|_|\_\ |_____/ \___/ \___/|_|   
           _____ _               _                
          / ____| |             | |               
         | |    | |__   ___  ___| | _____ _ __    
         | |    | '_ \ / _ \/ __| |/ / _ \ '__|   
         | |____| | | |  __/ (__|   <  __/ |      
          \_____|_| |_|\___|\___|_|\_\___|_|      
                                                  
EOF
echo; echo

sleep 2

GREEN='\033[0;32m'
RED='\033[0;31m'
NC='\033[0m'

check_status=0
unavailable() {
    printf '%bUnable to check %s.%b\n' "$RED" "$1" "$NC" >&2
    check_status=1
}

# Names are hints for manual review, not an integrity check.
if [[ -d /boot/efi/EFI && -r /boot/efi/EFI ]]; then
    shopt -s nullglob dotglob
    for entry in /boot/efi/EFI/*; do
        name=${entry##*/}
        case ${name,,} in
            rocky|boot|ubuntu|debian|fedora|opensuse|arch|microsoft) echo "Known EFI name: $name" ;;
            *) echo "Review EFI entry: $name" ;;
        esac
    done
    shopt -u nullglob dotglob
else
    unavailable "EFI directory"
fi

if boots=$(efibootmgr -v); then
    echo "Review firmware boot entries:"
    entries=$(grep -Ei '^Boot[[:xdigit:]]{4}' <<< "$boots") || unavailable "firmware entries"
    while read -r entry; do
        [[ -n $entry ]] || continue
        if [[ ${entry,,} =~ ^boot[[:xdigit:]]{4}\*?[[:space:]]+(rocky|shim|grub|redhat|centos|fedora|windows\ boot\ manager|uefi\ os|nvme|sata|usb)([[:space:]]|$) ]]; then
            echo "Known boot label: $entry"
        else
            echo "Review boot label: $entry"
        fi
    done <<< "$entries"
else
    unavailable "firmware entries"
fi

if state=$(LC_ALL=C mokutil --sb-state); then
    case "$state" in
        "SecureBoot enabled") echo -e "${GREEN}Secure Boot is enabled.${NC}" ;;
        "SecureBoot disabled"*) echo -e "${RED}Secure Boot is disabled.${NC}" ;;
        *) echo "$state"; unavailable "Secure Boot status" ;;
    esac
else
    unavailable "Secure Boot status"
fi

if sockets=$(ss -tulpn); then
    echo "Review listening sockets and their owning processes:"
    printf '%s\n' "$sockets"
    while read -r process; do
        case "$process" in
            systemd|sshd|nginx|apache|httpd|mysql|mysqld|postgres|postgresql|docker|chronyd) ;;
            *) echo "Review listening process: $process" ;;
        esac
    done < <(grep -oP '\("\K[^"]+' <<< "$sockets" | sort -u)
else
    unavailable "listening sockets"
fi

if ! command -v rkhunter >/dev/null; then
    dnf install -qy epel-release && dnf install -qy rkhunter || exit 1
fi

# File properties must only be updated after independently verifying the system.
echo "Updating rkhunter data files..."
rkhunter --update
update_status=$?
# rkhunter returns 2 when updates were installed.
if (( update_status != 0 && update_status != 2 )); then
    unavailable "rkhunter updates"
fi

echo "Executing rkhunter check..."
rkhunter --check --sk || exit $?
exit "$check_status"
