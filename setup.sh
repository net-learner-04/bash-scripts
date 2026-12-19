#!/bin/bash

clear

PACKAGES_LIST=(
    "btop" "mdadm" "tmux" "vim" "git" "tree" "bash-completion"
    "curl" "wget" "tar" "unzip" "policycoreutils-python-utils"
    "smartmontools" "fail2ban" "net-tools" "nmap" "tcpdump"
    "traceroute" "bind-utils" "iperf3" "socat" "sysstat" "iotop"
    "lsof" "strace" "rsync" "pciutils" "nvme-cli" "jq" "at"
    "mokutil" "efibootmgr" "parted" "xfsprogs" "createrepo_c" "firewalld"
)

die() { echo "$*" >&2; exit 1; }
if [[ $EUID != 0 || -n $SUDO_USER ]]; then
    die "You must log in directly as the root user."
fi
STATE_DIR=/var/lib/bash-scripts
install -d -m 700 "$STATE_DIR" || exit 1
DONE="$STATE_DIR/setup_done"
SUMMARY="$STATE_DIR/summary.txt"
if [[ -f $DONE || -f ./setup_done ]]; then
    read -r -p "Already done. Continue? (y/n): " answer
    [[ $answer == y ]] || exit 1
fi

OS_NAME=$(awk -F'=' '$1=="ID" {print $2}' /etc/os-release | tr -d '"')

if [ "$OS_NAME" != "rocky" ]
then
    echo "Cannot run because the operating system is not Rocky Linux."
    exit 1
fi


echo "Set the hostname."

read -r -p "Enter the hostname (You can skip by pressing Enter.): " hostname

if [ -z "$hostname" ]
then
    echo "Hostname is empty. skipping."
else
    if hostnamectl set-hostname "$hostname"
    then
        echo "Hostname set to $hostname"
    else
        die "Failed to set hostname."
    fi
fi


echo "set the timezone."

timedatectl set-timezone Asia/Seoul || exit 1


echo "set the locale."

localectl set-locale LANG=en_US.UTF-8 || exit 1


read -r -p "Would you like to enable additional software package \
repositories for your Linux distribution? (y/n): " epel_answer

if [ "$epel_answer" == "y" ]
then
    echo "Enable the EPEL repository."
    dnf install epel-release -y || die "EPEL installation failed."
fi
dnf update -y || die "System update failed. Check network and repositories."

FAILED_PACKAGES=()
for pkg in "${PACKAGES_LIST[@]}"; do
    dnf install -y "$pkg" || FAILED_PACKAGES+=("$pkg")
done
if (( ${#FAILED_PACKAGES[@]} )); then
    printf 'Installation failed: %s\n' "${FAILED_PACKAGES[@]}"
    read -r -p "Retry failed packages? (y/n): " answer
    if [[ $answer == y ]]; then
        retry=("${FAILED_PACKAGES[@]}")
        FAILED_PACKAGES=()
        for pkg in "${retry[@]}"; do
            dnf install -y "$pkg" || FAILED_PACKAGES+=("$pkg")
        done
    fi
fi

for cmd in sshd semanage firewall-cmd ss; do
    command -v "$cmd" >/dev/null || die "Missing required command: $cmd"
done
case $(getenforce) in
    Enforcing|Permissive) ;;
    *) die "Enable SELinux and reboot before configuring SSH." ;;
esac
sshd -t || die "Existing SSH configuration is invalid."
systemctl is-active --quiet sshd || die "Start sshd before configuring SSH."
systemctl is-active --quiet firewalld || die "Start firewalld before configuring SSH."

read -r -p "New Linux account name: " username || exit 1
[[ $username =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "Invalid account name."
if id "$username" &>/dev/null; then
    id -nG "$username" | grep -qw wheel && [[ $(id -u "$username") != 0 ]] || die "Account already exists."
    read -r -p "Keep this existing wheel account unchanged and continue? (y/n): " reuse
    [[ $reuse == y ]] || exit 1
else
    useradd -m -d "/home/$username" "$username" || die "Account creation failed."
    passwd "$username" || die "Password setup failed."
    passwd -w 5 -n 3 -x 31 "$username" || die "Password policy setup failed."
    usermod -aG wheel "$username" || die "Failed to grant wheel membership."
fi

# Validate the effective configuration, including included files.
SSH_CONF=/etc/ssh/sshd_config
zone=$(firewall-cmd --get-default-zone) || die "Cannot read firewalld zone."
firewall-cmd --get-active-zones || exit 1
read -r -p "SSH firewalld zone [$zone]: " selected_zone || exit 1
zone=${selected_zone:-$zone}
firewall-cmd --zone="$zone" --list-all || exit 1
listeners=$(ss -H -ltn) || exit 1
while :; do
    RAND_NUMBER=$(shuf -i 1024-65535 -n 1) || exit 1
    grep -q ":$RAND_NUMBER " <<< "$listeners" || break
done

backup=$(mktemp /etc/ssh/sshd_config.backup.XXXXXXXX) || exit 1
cp -p "$SSH_CONF" "$backup" || exit 1
candidate=$(mktemp /etc/ssh/sshd_config.test.XXXXXXXX) || exit 1
trap 'rm -f -- "$candidate"' EXIT
awk -v port="$RAND_NUMBER" '
    BEGIN {print "Port " port; print "PermitRootLogin no"}
    tolower($1) == "match" {in_match=1}
    !in_match && tolower($1) ~ /^(port|permitrootlogin)$/ {next}
    {print}
' "$backup" > "$candidate" || exit 1
sshd -t -f "$candidate" || die "Proposed SSH configuration failed validation."
effective=$(sshd -T -f "$candidate") || exit 1
[[ $(awk '$1 == "port" {print $2}' <<< "$effective") == "$RAND_NUMBER" ]] &&
    grep -qx 'permitrootlogin no' <<< "$effective" ||
    die "Conflicting SSH settings. Check included files."

added_selinux=0
added_runtime=0
added_permanent=0
changed_sshd=0
rollback_ssh() {
    trap - EXIT INT TERM HUP
    rm -f -- "$candidate"
    if (( changed_sshd )); then
        if ! cp -p "$backup" "$SSH_CONF" || ! sshd -t || ! systemctl reload sshd; then
            die "SSH recovery failed. Keep this session open and restore $backup."
        fi
    fi
    if (( added_runtime )); then
        firewall-cmd --zone="$zone" --remove-port="$RAND_NUMBER/tcp" || echo "Check runtime firewall rules." >&2
    fi
    if (( added_permanent )); then
        firewall-cmd --permanent --zone="$zone" --remove-port="$RAND_NUMBER/tcp" || echo "Check permanent firewall rules." >&2
    fi
    if (( added_selinux )); then
        semanage port -d -p tcp "$RAND_NUMBER" || echo "Check SELinux port rules." >&2
    fi
    die "SSH changes cancelled. Previous configuration: $backup"
}
trap rollback_ssh EXIT
trap 'exit 1' INT TERM HUP
semanage port -a -t ssh_port_t -p tcp "$RAND_NUMBER" || exit 1
added_selinux=1
if ! firewall-cmd --zone="$zone" --query-port="$RAND_NUMBER/tcp" >/dev/null; then
    firewall-cmd --zone="$zone" --add-port="$RAND_NUMBER/tcp" || exit 1
    added_runtime=1
fi
changed_sshd=1
cat "$candidate" > "$SSH_CONF" && sshd -t && systemctl reload sshd || exit 1
echo "Keep this session open. Test a second SSH login as $username on port $RAND_NUMBER."
read -r -p "Did the new login succeed? (y/n): " verified || exit 1
[[ $verified == y ]] || exit 1
if ! firewall-cmd --permanent --zone="$zone" --query-port="$RAND_NUMBER/tcp" >/dev/null; then
    firewall-cmd --permanent --zone="$zone" --add-port="$RAND_NUMBER/tcp" || exit 1
    added_permanent=1
fi
trap - EXIT INT TERM HUP
rm -f -- "$candidate"
echo "SSH configuration saved. Backup: $backup"

read -r -p "Would you like to set a bootloader password? (y/n): " boot_answer

if [[ $boot_answer == y ]]; then
    if command -v grub2-set-password >/dev/null; then
        grub2-set-password || die "GRUB password setup failed."
    else
        grub2-setpassword || die "GRUB password setup failed."
    fi
fi

PORT_RANGE=unchanged
PORT_SETTING=""
read -r -p "Apply recommended kernel/network security hardening (sysctl)? (y/n): " sysctl_answer

if [ "$sysctl_answer" == 'y' ]
then
    echo "Apply sysctl hardening settings."

    read -r -p "Do you want to change the local port range? (y/n): " port_change_answer

    if [[ $port_change_answer == y ]]; then
        read -r -p "Local port range (default: 32768 60999): " PORT_RANGE
        PORT_RANGE=${PORT_RANGE:-"32768 60999"}
        [[ $PORT_RANGE =~ ^([1-9][0-9]{0,4})[[:space:]]+([1-9][0-9]{0,4})$ ]] ||
            die "Specify two port numbers."
        low=${BASH_REMATCH[1]}
        high=${BASH_REMATCH[2]}
        (( low < high && high <= 65535 )) || die "Invalid port range."
        PORT_SETTING="net.ipv4.ip_local_port_range = $low $high"
    fi

    SYSCTL_CONF="/etc/sysctl.d/99-hardening.conf"
    cat << EOF > "$SYSCTL_CONF" || exit 1
# Disable TCP timestamps (prevents remote uptime fingerprinting, etc.)
net.ipv4.tcp_timestamps = 0

# Enable SYN cookies to defend against SYN flood attacks
net.ipv4.tcp_syncookies = 1

# Ignore all ICMP echo (ping) requests
net.ipv4.icmp_echo_ignore_all = 1

# Ignore ICMP requests sent to broadcast addresses (prevents Smurf attacks)
net.ipv4.icmp_echo_ignore_broadcasts = 1

# Timeout (seconds) for sockets in FIN-WAIT state - frees up resources faster
net.ipv4.tcp_fin_timeout = 30

# Idle time (seconds) before sending the first TCP keepalive probe
net.ipv4.tcp_keepalive_time = 600

# Range of local ports available for outgoing connections (adjust per environment)
$PORT_SETTING

# Disable packet forwarding unless this host is a router
net.ipv4.ip_forward = 0
EOF
    sysctl -p "$SYSCTL_CONF" || die "Failed to apply sysctl settings."
fi

if [[ $(getenforce) != Enforcing ]]; then
    setenforce 1 || die "Cannot enable SELinux enforcement."
fi
sed -i 's/^SELINUX=.*/SELINUX=enforcing/' /etc/selinux/config || exit 1

{
echo "========== Setup Summary =========="
echo

echo "Hostname"
hostnamectl --static
echo

echo "User"
echo "  $username"
echo

echo "Timezone"
echo "  $(timedatectl show --property=Timezone --value)"
echo

echo "Locale"
echo "  $(localectl status | grep "System Locale")"
echo

echo "SSH Port"
echo "  $RAND_NUMBER"
echo

echo "SELinux"
echo "  $(getenforce)"
echo

echo "EPEL"
rpm -q epel-release || echo "  Not installed"
echo

echo "Bootloader Password"
if [ "$boot_answer" = "y" ]
then
    echo "  Configured"
else
    echo "  Skipped"
fi
echo

echo "Sysctl Hardening"
if [ "$sysctl_answer" = "y" ]
then
    echo "  Applied"
    echo "  Local Port Range : $PORT_RANGE"
else
    echo "  Skipped"
fi
echo

echo "Installed Packages"

for PKG in "${PACKAGES_LIST[@]}"
do
    rpm -q "$PKG" &>/dev/null &&
        echo "  [OK] $PKG" ||
        echo "  [FAIL] $PKG"
done

echo

echo "Failed Packages"

if [ "${#FAILED_PACKAGES[@]}" -eq 0 ]
then
    echo "  None"
else
    for PKG in "${FAILED_PACKAGES[@]}"
    do
        echo "  $PKG"
    done
fi

echo
echo "=================================="

} | tee "$SUMMARY" || exit 1
echo "Summary: $SUMMARY"
(( ${#FAILED_PACKAGES[@]} == 0 )) || die "Setup incomplete. Review failed packages."
touch "$DONE" || exit 1
