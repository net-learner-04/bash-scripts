#!/bin/bash

# Installed by setup.sh in the root-owned notification directory.
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 077
NOTIFY_DIR=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd) || exit 0
# Support the previous install path during migration.
[[ $NOTIFY_DIR != /usr/local/bin ]] || NOTIFY_DIR=/etc/ssh_notify
WEBHOOK_PATH="$NOTIFY_DIR/discord_webhook.conf"
LOG_PATH="$NOTIFY_DIR/ssh_notify.log"

[[ $PAM_SERVICE == sshd ]] || exit 0
case "$PAM_TYPE" in
    open_session)  TITLE="New SSH Login Detected"; COLOR=3066993 ;;
    close_session) TITLE="SSH Session Closed"; COLOR=9807270 ;;
    *) exit 0 ;;
esac

log() {
    local message="event=$PAM_TYPE pid=$$ $*"
    if ! printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$message" 2>/dev/null >> "$LOG_PATH"; then
        logger -t ssh_notify -- "$message"
    fi
}

log "received"
TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S')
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
mapfile -t lines < "$WEBHOOK_PATH" || { log "Cannot read webhook config."; exit 0; }
legacy='^DISCORD_WEBHOOK="([^"]+)"$'
DISCORD_WEBHOOK=${lines[0]}
if [[ $DISCORD_WEBHOOK =~ $legacy ]]; then
    DISCORD_WEBHOOK=${BASH_REMATCH[1]}
fi
if [[ ${#lines[@]} != 1 || ! $DISCORD_WEBHOOK =~ ^https://discord\.com/api/webhooks/[0-9]+/[A-Za-z0-9._-]+$ ]]; then
    log "Invalid Discord webhook configuration."
    exit 0
fi

USERNAME=${PAM_USER:-unknown}
IP_ADDR=${PAM_RHOST:-unknown}
SERVER_HOSTNAME=$(hostname) || SERVER_HOSTNAME=unknown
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

# Request server confirmation. Never put the token on the command line or in logs.
STATUS=$(curl -q -s -o /dev/null -w "%{http_code}" --max-time 5 \
    -H "Content-Type: application/json" -d "$EMBEDS" \
    --config - <<< "url = \"$DISCORD_WEBHOOK?wait=true\"")
result=$?
if [[ $result == 0 && ( $STATUS == 200 || $STATUS == 204 ) ]]; then
    log "sent http=$STATUS"
else
    log "failed curl=$result http=${STATUS:-000}"
fi
# Notification failures must not prevent a login or logout.
exit 0
