#!/bin/bash

# Must copy or move ssh_notify.sh file's location.
# absolute path: /usr/local/bin/ssh_notify.sh


WEBHOOK_PATH="/etc/ssh_notify/discord_webhook.conf"

LOG_DIR="/var/log"
LOG_PATH="$LOG_DIR/ssh_notify.log"

TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S')

umask 077
[[ $PAM_SERVICE == sshd ]] || exit 0
log() {
    printf '%s %s\n' "$TIMESTAMP" "$*" >> "$LOG_PATH"
}
for tool in curl jq; do
    if ! command -v "$tool" >/dev/null; then
        log "Missing dependency: $tool"
        exit 0
    fi
done

# Accept both a plain URL and the old quoted assignment as data only.
if [[ ! -f $WEBHOOK_PATH || -L $WEBHOOK_PATH || $(stat -c '%u:%a' "$WEBHOOK_PATH") != 0:600 ]]; then
    log "Webhook config missing or unsafe. Expected a root-owned file with mode 600."
    exit 0
fi
mapfile -t lines < "$WEBHOOK_PATH" || exit 0
legacy='^DISCORD_WEBHOOK="([^"]+)"$'
DISCORD_WEBHOOK=${lines[0]}
if [[ $DISCORD_WEBHOOK =~ $legacy ]]; then
    DISCORD_WEBHOOK=${BASH_REMATCH[1]}
fi
if [[ ${#lines[@]} != 1 || ! $DISCORD_WEBHOOK =~ ^https://discord\.com/api/webhooks/[0-9]+/[A-Za-z0-9._-]+$ ]]; then
    log "Invalid Discord webhook configuration."
    exit 0
fi

# Determine event type (login or logout)
if [ "$PAM_TYPE" == "open_session" ]
then
    TITLE="New SSH Login Detected"
    COLOR="3066993"
elif [ "$PAM_TYPE" == "close_session" ]
then
    TITLE="SSH Session Closed"
    COLOR="9807270"
else
    exit 0
fi

# Fallback for missing SSH username
if [ "$PAM_USER" == "" ]
then
    USERNAME="UNKNOWN USER NAME"
else
    USERNAME=$PAM_USER
fi

# Fallback for missing remote IP address
if [ "$PAM_RHOST" == "" ]
then
    IP_ADDR="UNKNOWN IP ADDRESS"
else
    IP_ADDR=$PAM_RHOST
fi

SERVER_HOSTNAME=$(hostname)
ISO_TIME=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

# Build Discord embed JSON payload using jq
EMBEDS=$(
jq -n \
  --arg title "$TITLE" \
  --argjson color "$COLOR" \
  --arg username "$USERNAME" \
  --arg ip "$IP_ADDR" \
  --arg server "$SERVER_HOSTNAME" \
  --arg time "$TIMESTAMP" \
  --arg timestamp "$ISO_TIME" \
'{
  embeds: [
    {
      title: $title,
      color: $color,
      fields: [
        {
          name: "User",
          value: $username,
          inline: true
        },
        {
          name: "IP Address",
          value: $ip,
          inline: true
        },
        {
          name: "Server",
          value: $server,
          inline: true
        },
        {
          name: "Time",
          value: $time,
          inline: false
        }
      ],
      footer: {
        text: "ssh_notify script"
      },
      timestamp: $timestamp
    }
  ]
}') || { log "Cannot construct JSON payload."; exit 0; }

# Keep the webhook token out of the process command line.
STATUS=$(curl -q -s -o /dev/null -w "%{http_code}" --max-time 5 \
    -H "Content-Type: application/json" -d "$EMBEDS" \
    --config - <<< "url = \"$DISCORD_WEBHOOK\"")
if [[ $? == 0 && ( $STATUS == 200 || $STATUS == 204 ) ]]; then
    log "Discord notification sent ($PAM_TYPE)."
else
    log "Discord notification failed ($PAM_TYPE, status: $STATUS)."
fi
# Notification failures must not prevent a login.
exit 0
