#!/bin/bash

# path: /usr/local/bin/setup_ssh_notify.sh

# Ensure this script is run with root privileges (required to modify PAM config)
if [ "$(id -u)" -ne 0 ]
then
    echo "This script must be run as root."
    exit 1
fi

PAM_SSHD="/etc/pam.d/sshd"
NOTIFY_SCRIPT="/usr/local/bin/ssh_notify.sh"
PAM_LINE="session optional pam_exec.so $NOTIFY_SCRIPT"
WEBHOOK_DIR="/etc/ssh_notify"
WEBHOOK_PATH="$WEBHOOK_DIR/discord_webhook.conf"

die() { echo "$*" >&2; exit 1; }
umask 077
for tool in curl jq restorecon; do
    command -v "$tool" >/dev/null || die "Install $tool first."
done
[[ -f $PAM_SSHD && ! -L $PAM_SSHD ]] || die "Expected a regular sshd PAM configuration."
[[ -f $NOTIFY_SCRIPT && ! -L $NOTIFY_SCRIPT ]] || die "Copy ssh_notify.sh to $NOTIFY_SCRIPT first."
[[ ! -L $WEBHOOK_DIR && ! -L $WEBHOOK_PATH ]] || die "Unexpected symlink in webhook configuration."
bash -n "$NOTIFY_SCRIPT" || die "Invalid notification script."
[[ $(stat -c %u "$NOTIFY_SCRIPT") == 0 ]] || die "Install the notification script as root."

read -rs -p "Enter your Discord webhook URL: " DISCORD_WEBHOOK_INPUT || exit 1
echo
[[ $DISCORD_WEBHOOK_INPUT =~ ^https://discord\.com/api/webhooks/[0-9]+/[A-Za-z0-9._-]+$ ]] ||
    die "Invalid Discord webhook URL."

chmod 755 "$NOTIFY_SCRIPT" && restorecon "$NOTIFY_SCRIPT" || die "Script preparation failed."
install -d -m 700 -o root -g root "$WEBHOOK_DIR" || die "Cannot prepare config directory."
config_tmp=$(mktemp "$WEBHOOK_DIR/.webhook.XXXXXXXX") || exit 1
pam_tmp=""
cleanup() {
    [[ -z $config_tmp ]] || rm -f -- "$config_tmp"
    [[ -z $pam_tmp ]] || rm -f -- "$pam_tmp"
}
trap cleanup EXIT
# Keep the assignment format readable by earlier versions of the notifier.
printf 'DISCORD_WEBHOOK="%s"\n' "$DISCORD_WEBHOOK_INPUT" > "$config_tmp" || exit 1
unset DISCORD_WEBHOOK_INPUT
chmod 600 "$config_tmp" && chown root:root "$config_tmp" || exit 1
mv -fT -- "$config_tmp" "$WEBHOOK_PATH" || die "Cannot save webhook configuration."
config_tmp=""
restorecon "$WEBHOOK_DIR" "$WEBHOOK_PATH" || die "Cannot label webhook configuration."

# Replace only our own PAM rule and leave other session modules intact.
pam_tmp=$(mktemp /etc/pam.d/.sshd.XXXXXXXX) || exit 1
cp --preserve=all "$PAM_SSHD" "$pam_tmp" || exit 1
awk -v path="$NOTIFY_SCRIPT" -v rule="$PAM_LINE" '
    $1 == "session" && $2 == "optional" && $3 == "pam_exec.so" && $4 == path {next}
    {print}
    END {print rule}
' "$PAM_SSHD" > "$pam_tmp" || die "Cannot prepare PAM update."
if ! cmp -s "$PAM_SSHD" "$pam_tmp"; then
    backup=$(mktemp /etc/pam.d/sshd.bak.XXXXXXXX) || exit 1
    cp --preserve=all "$PAM_SSHD" "$backup" || die "PAM backup failed."
    mv -fT -- "$pam_tmp" "$PAM_SSHD" || die "PAM update failed."
    pam_tmp=""
    if ! restorecon "$PAM_SSHD"; then
        cp --preserve=all "$backup" "$PAM_SSHD" || die "Restore $backup manually."
        die "Cannot label PAM file. Previous configuration restored."
    fi
    echo "Previous PAM configuration: $backup"
fi
echo "Setup complete. Test a new SSH session in a separate terminal."
