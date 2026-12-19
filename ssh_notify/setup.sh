#!/bin/bash

# Keep notification data beside setup.sh, independent of the caller's directory.
umask 077
die() { echo "$*" >&2; exit 1; }
(( EUID == 0 )) || die "Run setup as root."
if (( $# > 1 )) || [[ $# == 1 && $1 != --change-webhook ]]; then
    die "Usage: bash setup.sh [--change-webhook]"
fi
setup_path=$(realpath -e -- "${BASH_SOURCE[0]}") || exit 1
NOTIFY_DIR=$(dirname -- "$setup_path") || exit 1
NOTIFY_SCRIPT="$NOTIFY_DIR/ssh_notify.sh"
WEBHOOK_PATH="$NOTIFY_DIR/discord_webhook.conf"
LOG_PATH="$NOTIFY_DIR/ssh_notify.log"
PAM_SSHD=/etc/pam.d/sshd
# Previous versions stored these outside the checkout.
legacy_dir=/etc/ssh_notify
legacy_script=/usr/local/bin/ssh_notify.sh
legacy_log=/var/log/ssh_notify.log

for tool in curl jq restorecon selinuxenabled; do
    command -v "$tool" >/dev/null || die "Install $tool first."
done
[[ -f $PAM_SSHD && ! -L $PAM_SSHD ]] || die "Expected a regular sshd PAM configuration."
[[ -f $NOTIFY_SCRIPT && ! -L $NOTIFY_SCRIPT ]] && bash -n "$NOTIFY_SCRIPT" ||
    die "Missing or invalid $NOTIFY_SCRIPT."
[[ $NOTIFY_DIR != *[[:cntrl:]]* && $NOTIFY_DIR != *'#'* && $NOTIFY_DIR != *'['* &&
   $NOTIFY_DIR != *']'* && $NOTIFY_DIR != *\\* ]] || die "Path contains unsupported PAM characters."

# Do not run a checkout writable by a normal user as root on every SSH connection.
owner=$(stat -c %u -- "$NOTIFY_DIR") || exit 1
group=$(id -g "$owner") || exit 1
if [[ $owner != 0 ]]; then
    [[ $owner == "${SUDO_UID:-0}" ]] || die "Run sudo bash setup.sh as the owner of $NOTIFY_DIR."
    [[ -x /usr/bin/setpriv ]] || die "Install util-linux first."
    runner="/usr/bin/setpriv --reuid=$owner --regid=$group --clear-groups --no-new-privs "
else
    runner=""
    path=$NOTIFY_SCRIPT
    while :; do
        read -r uid mode < <(stat -c '%u %a' -- "$path") || exit 1
        [[ $uid == 0 ]] && (( (8#$mode & 0022) == 0 )) ||
            die "Unsafe root hook path: $path. Use a private checkout owned by the user running sudo."
        [[ $path != / ]] || break
        path=$(dirname -- "$path")
    done
fi
# Brackets keep paths containing spaces together in PAM module arguments.
hook="${runner}/bin/bash -p [$NOTIFY_SCRIPT]"
echo "Notification directory: $NOTIFY_DIR (UID $owner)"
for file in "$WEBHOOK_PATH" "$LOG_PATH"; do
    [[ ! -L $file && ( ! -e $file || ( -f $file && $(stat -c %h -- "$file") == 1 ) ) ]] ||
        die "Expected a regular private file: $file"
done

private_file() {
    chmod 600 -- "$1" && chown "$owner:$group" -- "$1" || die "Cannot protect $1."
}

stage=$(mktemp -d "$NOTIFY_DIR/.install.XXXXXXXX") || exit 1
pam_tmp=""
cleanup() {
    rm -f -- "$stage/config"
    rmdir -- "$stage"
    [[ -z $pam_tmp ]] || rm -f -- "$pam_tmp"
}
trap cleanup EXIT

valid_webhook() {
    [[ $1 =~ ^https://discord\.com/api/webhooks/[0-9]+/[A-Za-z0-9._-]+$ ]]
}

# Reuse either supported config format without sourcing it or prompting again.
webhook=""
config=$WEBHOOK_PATH
if [[ ! -e $config && -f $legacy_dir/discord_webhook.conf && ! -L $legacy_dir/discord_webhook.conf ]]; then
    config="$legacy_dir/discord_webhook.conf"
fi
if [[ -f $config && $1 != --change-webhook ]]; then
    mapfile -t lines < "$config" || die "Cannot read existing configuration."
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
    echo "Reusing existing webhook. To replace it, run setup.sh --change-webhook."
else
    echo "A Discord webhook URL is required. Input will be hidden."
    while :; do
        read -rs -p "Discord webhook URL: " webhook || die "No URL received. Configuration unchanged."
        echo
        valid_webhook "$webhook" && break
        echo "Invalid Discord webhook URL. Try again." >&2
    done
    printf 'DISCORD_WEBHOOK="%s"\n' "$webhook" > "$stage/config" || exit 1
fi
unset webhook

# Label only the three managed files, leaving the checkout and its parents alone.
if selinuxenabled; then
    command -v semanage >/dev/null || die "Install policycoreutils-python-utils first."
    set_label() {
        local path=$1 label=$2 pattern="" char i
        for ((i=0; i<${#path}; i++)); do
            char=${path:i:1}
            [[ '.^$*+?(){}|' == *"$char"* ]] && pattern+='\'
            pattern+="$char"
        done
        [[ $(matchpathcon -n "$path") == *":$label:"* ]] ||
            semanage fcontext -a -t "$label" "$pattern" ||
            die "Check the SELinux file context for $path."
    }
    set_label "$NOTIFY_SCRIPT" bin_t
    set_label "$WEBHOOK_PATH" etc_t
    set_label "$LOG_PATH" var_log_t
fi

if [[ -f $stage/config ]]; then
    mv -fT -- "$stage/config" "$WEBHOOK_PATH" || die "Cannot save webhook configuration."
elif [[ $config != "$WEBHOOK_PATH" ]]; then
    mv -T -- "$config" "$WEBHOOK_PATH" || die "Cannot migrate webhook configuration."
fi
private_file "$WEBHOOK_PATH"
echo "Webhook configuration: $WEBHOOK_PATH"

for old in "$legacy_dir/ssh_notify.log" "$legacy_log"; do
    [[ $old != "$LOG_PATH" && -f $old && ! -L $old ]] || continue
    destination=$LOG_PATH
    if [[ -e $LOG_PATH ]]; then
        destination=$(mktemp "$LOG_PATH.previous.XXXXXXXX") || exit 1
    fi
    mv -T -- "$old" "$destination" || die "Cannot migrate the previous log."
    private_file "$destination"
    echo "Previous log moved to $destination"
done
touch "$LOG_PATH" || exit 1
private_file "$LOG_PATH"
restorecon "$WEBHOOK_PATH" "$NOTIFY_SCRIPT" "$LOG_PATH" || die "Cannot label notification files."

# Run before other modules tear down the session. Keep pam_selinux.so close
# ahead of the hooks and pam_selinux.so open after them.
pam_tmp=$(mktemp /etc/pam.d/.sshd.XXXXXXXX) || exit 1
cp --preserve=all "$PAM_SSHD" "$pam_tmp" || exit 1
awk -v path="$NOTIFY_SCRIPT" -v old="$legacy_script" -v previous="$legacy_dir/ssh_notify.sh" -v hook="$hook" '
    function hooks() {
        print "session optional pam_exec.so quiet seteuid type=open_session " hook
        print "session optional pam_exec.so quiet seteuid type=close_session " hook
    }
    $1 == "session" && $2 == "optional" && $3 == "pam_exec.so" {
        if (index($0, "/bin/bash -p [" path "]")) next
        for (i=4; i<=NF; i++) {
            if ($i ~ /^\//) {
                if ($i == old || $i == previous || $i == path) next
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
    exec {original}< "$PAM_SSHD" || exit 1
    cat "$PAM_SSHD" > "$backup" || die "PAM backup failed."
    mv -fT -- "$pam_tmp" "$PAM_SSHD" || die "PAM update failed."
    pam_tmp=""
    if ! restorecon "$PAM_SSHD"; then
        cat <&"$original" > "$PAM_SSHD" && restorecon "$PAM_SSHD" || die "Restore $backup manually."
        die "Cannot label PAM file. Previous configuration restored."
    fi
    exec {original}<&-
    echo "Previous PAM configuration: $backup"
fi
# Bring along archives created by the previous installer without overwriting local files.
if [[ $legacy_dir != "$NOTIFY_DIR" && -d $legacy_dir && ! -L $legacy_dir ]]; then
    for archive in "$legacy_dir"/sshd.pam.bak.???????? "$legacy_dir"/ssh_notify.log.previous.????????; do
        [[ -f $archive && ! -L $archive ]] || continue
        target="$NOTIFY_DIR/${archive##*/}"
        if [[ -e $target || -L $target ]]; then
            target=$(mktemp "$target.XXXXXXXX") || exit 1
        fi
        mv -T -- "$archive" "$target" || die "Cannot migrate $archive."
        chmod 600 -- "$target" || exit 1
    done
fi
echo "Installed SSH notifications in $NOTIFY_DIR"
echo "Keep this session open. Test login and exit in a new, independent SSH connection."
printf 'Check events with: sudo tail -f %q\n' "$LOG_PATH"
