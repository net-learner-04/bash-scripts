#!/bin/bash

# Install a private, self-contained notification directory, never a PAM hook
# pointing at the user's writable Git checkout.
umask 077
die() { echo "$*" >&2; exit 1; }
(( EUID == 0 )) || die "Run setup as root."
if (( $# > 1 )) || [[ $# == 1 && $1 != --change-webhook ]]; then
    die "Usage: bash setup.sh [--change-webhook]"
fi
SOURCE_DIR=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd) || exit 1
SOURCE="$SOURCE_DIR/ssh_notify.sh"
NOTIFY_DIR=/etc/ssh_notify
NOTIFY_SCRIPT="$NOTIFY_DIR/ssh_notify.sh"
WEBHOOK_PATH="$NOTIFY_DIR/discord_webhook.conf"
LOG_PATH="$NOTIFY_DIR/ssh_notify.log"
OLD_LOG=/var/log/ssh_notify.log
OLD_SCRIPT=/usr/local/bin/ssh_notify.sh
PAM_SSHD=/etc/pam.d/sshd

for tool in curl jq restorecon selinuxenabled; do
    command -v "$tool" >/dev/null || die "Install $tool first."
done
[[ -f $SOURCE && ! -L $SOURCE ]] && bash -n "$SOURCE" || die "Missing or invalid $SOURCE."
[[ -f $PAM_SSHD && ! -L $PAM_SSHD ]] || die "Expected a regular sshd PAM configuration."
[[ ! -L $NOTIFY_DIR ]] || die "Unexpected directory symlink."
install -d -m 700 -o root -g root "$NOTIFY_DIR" || die "Cannot prepare notification directory."
for file in "$WEBHOOK_PATH" "$LOG_PATH" "$NOTIFY_SCRIPT" "$OLD_LOG"; do
    [[ ! -L $file && ( ! -e $file || -f $file ) ]] || die "Unexpected path: $file"
done

stage=$(mktemp -d "$NOTIFY_DIR/.install.XXXXXXXX") || exit 1
pam_tmp=""
cleanup() {
    rm -f -- "$stage/config" "$stage/script"
    rmdir -- "$stage"
    [[ -z $pam_tmp ]] || rm -f -- "$pam_tmp"
}
trap cleanup EXIT

valid_webhook() {
    [[ $1 =~ ^https://discord\.com/api/webhooks/[0-9]+/[A-Za-z0-9._-]+$ ]]
}

# Reuse either supported config format without sourcing it or prompting again.
webhook=""
if [[ -f $WEBHOOK_PATH && $1 != --change-webhook ]]; then
    mapfile -t lines < "$WEBHOOK_PATH" || die "Cannot read existing configuration."
    if (( ${#lines[@]} == 1 )); then
        webhook=${lines[0]}
        legacy='^DISCORD_WEBHOOK="([^"]+)"$'
        if [[ $webhook =~ $legacy ]]; then
            webhook=${BASH_REMATCH[1]}
        fi
    fi
    unset lines
fi

if valid_webhook "$webhook"; then
    chmod 600 "$WEBHOOK_PATH" && chown root:root "$WEBHOOK_PATH" || exit 1
    echo "Using $WEBHOOK_PATH. To replace the URL, run setup.sh --change-webhook."
else
    echo "A Discord webhook URL is required. Input will be hidden."
    while :; do
        read -rs -p "Discord webhook URL: " webhook || die "No URL received. Configuration unchanged."
        echo
        valid_webhook "$webhook" && break
        echo "Invalid Discord webhook URL. Try again." >&2
    done
    printf 'DISCORD_WEBHOOK="%s"\n' "$webhook" > "$stage/config" || exit 1
    chmod 600 "$stage/config" && chown root:root "$stage/config" || exit 1
fi
unset webhook
install -m 700 -o root -g root "$SOURCE" "$stage/script" || exit 1

# Preserve the normal script and log labels after moving them under /etc.
if selinuxenabled; then
    command -v semanage >/dev/null || die "Install policycoreutils-python-utils first."
    set_label() {
        local path=$1 label=$2 pattern=$3
        [[ $(matchpathcon -n "$path") == *":$label:"* ]] ||
            semanage fcontext -a -t "$label" "$pattern" ||
            die "Check the SELinux file context for $path."
    }
    set_label "$NOTIFY_SCRIPT" bin_t '/etc/ssh_notify/ssh_notify\.sh'
    set_label "$LOG_PATH" var_log_t '/etc/ssh_notify/ssh_notify\.log'
fi

if [[ -f $stage/config ]]; then
    mv -fT -- "$stage/config" "$WEBHOOK_PATH" || die "Cannot save webhook configuration."
    echo "Saved webhook configuration to $WEBHOOK_PATH."
fi
mv -fT -- "$stage/script" "$NOTIFY_SCRIPT" || exit 1
if [[ -f $OLD_LOG ]]; then
    destination=$LOG_PATH
    if [[ -e $LOG_PATH ]]; then
        destination=$(mktemp "$LOG_PATH.previous.XXXXXXXX") || exit 1
    fi
    mv -T -- "$OLD_LOG" "$destination" || die "Cannot migrate the previous log."
    chown root:root "$destination" && chmod 600 "$destination" || exit 1
    echo "Previous log moved to $destination"
fi
touch "$LOG_PATH" && chown root:root "$LOG_PATH" && chmod 600 "$LOG_PATH" || exit 1
restorecon "$NOTIFY_DIR" "$WEBHOOK_PATH" "$NOTIFY_SCRIPT" "$LOG_PATH" || die "Cannot label notification files."

# Run before other modules tear down the session. Keep pam_selinux.so close
# ahead of the hooks and pam_selinux.so open after them.
pam_tmp=$(mktemp /etc/pam.d/.sshd.XXXXXXXX) || exit 1
cp --preserve=all "$PAM_SSHD" "$pam_tmp" || exit 1
awk -v path="$NOTIFY_SCRIPT" -v old="$OLD_SCRIPT" '
    function hooks() {
        print "session optional pam_exec.so quiet seteuid type=open_session " path
        print "session optional pam_exec.so quiet seteuid type=close_session " path
    }
    $1 == "session" && $2 == "optional" && $3 == "pam_exec.so" {
        for (i=4; i<=NF; i++) {
            if ($i ~ /^\//) {
                if ($i == old || $i == path) next
                break
            }
        }
    }
    {
        line[++count]=$0
        if ($1 == "session" && !first) first=count
        if ($1 == "session" && $3 == "pam_selinux.so" && $4 == "close") after=count
    }
    END {
        if (!after && !first) exit 1
        for (i=1; i<=count; i++) {
            if (!after && i == first) hooks()
            print line[i]
            if (i == after) hooks()
        }
    }
' "$PAM_SSHD" > "$pam_tmp" || die "Cannot identify the sshd PAM session stack."
if ! cmp -s "$PAM_SSHD" "$pam_tmp"; then
    backup=$(mktemp "$NOTIFY_DIR/sshd.pam.bak.XXXXXXXX") || exit 1
    cp --preserve=all "$PAM_SSHD" "$backup" || die "PAM backup failed."
    mv -fT -- "$pam_tmp" "$PAM_SSHD" || die "PAM update failed."
    pam_tmp=""
    if ! restorecon "$PAM_SSHD"; then
        cp --preserve=all "$backup" "$PAM_SSHD" || die "Restore $backup manually."
        die "Cannot label PAM file. Previous configuration restored."
    fi
    echo "Previous PAM configuration: $backup"
fi
echo "Installed SSH notifications in $NOTIFY_DIR"
echo "Keep this session open. Test login and exit in a new, independent SSH connection."
echo "Check events with: sudo tail -f $LOG_PATH"
