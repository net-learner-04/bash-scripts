#!/bin/bash

if [ "$EUID" -ne 0 ]; then
    echo "Run as root."
    exit 1
fi

clear; echo

cat << "EOF"
 ______  ___ ___  __ __  __ __                                
|      ||   |   ||  |  ||  |  |                               
|      || _   _ ||  |  ||  |  |                               
|_|  |_||  \_/  ||  |  ||_   _|                               
  |  |  |   |   ||  :  ||     |                               
  |  |  |   |   ||     ||  |  |                               
  |__|  |___|___| \__,_||__|__|                               
                                                              
         ____     ___   ____  ____ _____ ______    ___  ____  
        |    \   /  _] /    ||    / ___/|      |  /  _]|    \ 
        |  D  ) /  [_ |   __| |  (   \_ |      | /  [_ |  D  )
        |    / |    _]|  |  | |  |\__  ||_|  |_||    _]|    / 
        |    \ |   [_ |  |_ | |  |/  \ |  |  |  |   [_ |    \ 
        |  .  \|     ||     | |  |\    |  |  |  |     ||  .  \
        |__|\_||_____||___,_||____|\___|  |__|  |_____||__|\_|
                                                              
EOF

sleep 2

read -r -p "Enter the absolute path of the script to be executed: " FILE_PATH; echo

read -r -p "Does the command you want to run require root privileges? (y/n): " USER_CHECK; echo

die() { echo "$*" >&2; exit 1; }
case "$USER_CHECK" in
    y) LOGIN_USER=root ;;
    n)
        LOGIN_USER=${SUDO_USER:-}
        if [[ -z $LOGIN_USER || $LOGIN_USER == root ]]; then
            read -r -p "Non-root account to run the service: " LOGIN_USER || exit 1
        fi
        [[ $LOGIN_USER =~ ^[a-zA-Z_][a-zA-Z0-9_-]*$ ]] || die "Invalid username."
        uid=$(id -u "$LOGIN_USER") || die "Unknown account."
        [[ $uid != 0 ]] || die "Choose a non-root account."
        ;;
    *) die "Enter y or n." ;;
esac

[[ $FILE_PATH == /* && -f $FILE_PATH ]] || die "Enter an absolute file path."
FILE_PATH=$(realpath -e -- "$FILE_PATH") || exit 1
WORKING_DIR=$(dirname -- "$FILE_PATH")
read -r -p "Interpreter (e.g. python3): " COMMAND_NAME || exit 1
TMUX_PATH=$(type -P tmux) || die "tmux is not installed."
COMMAND_NAME=$(type -P -- "$COMMAND_NAME") || die "Interpreter not found."
[[ $COMMAND_NAME == /* ]] || die "Enter an absolute interpreter path or command name."
[[ -f $COMMAND_NAME && -x $COMMAND_NAME ]] || die "Interpreter is not executable."
for path in "$FILE_PATH" "$COMMAND_NAME" "$TMUX_PATH"; do
    [[ $path =~ ^/[a-zA-Z0-9_./+\ -]+$ ]] || die "Unsupported characters in path: $path"
done
runuser -u "$LOGIN_USER" -- test -r "$FILE_PATH" || die "Account cannot read script."
runuser -u "$LOGIN_USER" -- test -x "$COMMAND_NAME" || die "Account cannot run interpreter."

read -r -p "Enter a tmux session name: " SESSION_NAME || exit 1
[[ $SESSION_NAME =~ ^[a-zA-Z0-9_][a-zA-Z0-9_-]{0,63}$ ]] || die "Invalid session name."
unit="$SESSION_NAME.service"
SYSTEMD_FILE_PATH="/etc/systemd/system/$unit"
state=$(systemctl show --property=LoadState --value "$unit") ||
    [[ $state == not-found ]] || die "Cannot query systemd."
[[ $state == not-found && ! -e $SYSTEMD_FILE_PATH && ! -L $SYSTEMD_FILE_PATH ]] ||
    die "Service already exists. Choose another name."

# Pass the command and file as separate tmux arguments, including paths with spaces.
(
    set -o noclobber
    cat << EOF > "$SYSTEMD_FILE_PATH"
[Unit]
Description=Auto Start Tmux Session on Boot
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
User=$LOGIN_USER
WorkingDirectory=$WORKING_DIR
ExecStart="$TMUX_PATH" new-session -d -s "$SESSION_NAME" "$COMMAND_NAME" "$FILE_PATH"
ExecStop="$TMUX_PATH" kill-session -t "=$SESSION_NAME"

[Install]
WantedBy=multi-user.target
EOF
) || die "Cannot create service file."

if systemctl daemon-reload && systemctl enable --now "$unit"; then
    echo "Registered $unit for $LOGIN_USER."
else
    echo "Service registration failed." >&2
    read -r -p "Remove the newly created service? (y/n): " SELECT
    if [[ $SELECT == y ]]; then
        systemctl disable "$unit" || die "Failed to disable $unit."
        rm -f -- "$SYSTEMD_FILE_PATH" && systemctl daemon-reload || exit 1
    fi
    exit 1
fi
