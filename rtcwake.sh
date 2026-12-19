#!/bin/bash

# Verify Root Permissions.
if [ "$EUID" -ne 0 ]; then
    echo "Run as root."
    exit 1
fi

clear; echo

cat << "EOF"                                                   
 ____    __           __      __            __                
/\  _`\ /\ \__       /\ \  __/\ \          /\ \               
\ \ \L\ \ \ ,_\   ___\ \ \/\ \ \ \     __  \ \ \/'\      __   
 \ \ ,  /\ \ \/  /'___\ \ \ \ \ \ \  /'__`\ \ \ , <    /'__`\ 
  \ \ \\ \\ \ \_/\ \__/\ \ \_/ \_\ \/\ \L\.\_\ \ \\`\ /\  __/ 
   \ \_\ \_\ \__\ \____\\ `\___x___/\ \__/.\_\\ \_\ \_\ \____\
    \/_/\/ /\/__/\/____/ '\/__//__/  \/__/\/_/ \/_/\/_/\/____/
                                                                                                                                         
EOF

sleep 2

CURRENT_DATE=$(date +"%Y-%m-%d")
CURRENT_TIME=$(date +"%H:%M:%S")

echo "Current date: $CURRENT_DATE $CURRENT_TIME"; echo

echo "When should the computer shut down?"
read -r -p "Type 'now' or an exact time later today, format -> HH:MM:SS: " OFF_TIME; echo

if [ "$OFF_TIME" != "now" ]; then
    # Check the shutdown time format matches HH:MM:SS
    if ! [[ "$OFF_TIME" =~ ^[0-9]{2}:[0-9]{2}:[0-9]{2}$ ]]; then
        echo "Invalid time format. Please use HH:MM:SS."
        exit 1
    fi

    # Check the shutdown time isn't already in the past/
    NOW_EPOCH=$(date +%s)

    OFF_EPOCH=$(date -d "$CURRENT_DATE $OFF_TIME" +%s 2>/dev/null)

    if [ -z "$OFF_EPOCH" ]; then
        echo "Invalid time value. Please check and try again."
        exit 1
    fi

    if [ "$OFF_EPOCH" -lt "$NOW_EPOCH" ]; then
        echo "The shutdown time can't be in the past."
        exit 1
    fi
fi

echo "Enter the date the computer should wake up."
read -r -p "Enter 'today' or an exact date format. format -> YYYY-MM-DD : " ON_DATE; echo

if [ "$ON_DATE" = "today" ]; then
    ON_DATE="$CURRENT_DATE"
else
    # Check the format matches YYYY-MM-DD
    if ! [[ "$ON_DATE" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
        echo "Invalid date format. Please use YYYY-MM-DD."
        exit 1
    fi
    
    # Check that it's an actual, real calendar date.
    if ! date -d "$ON_DATE" >/dev/null 2>&1; then
        echo "That date doesn't exist. Please check and try again."
        exit 1
    fi
fi

echo "Enter the time the computer should wake up"
read -r -p "format -> HH:MM:SS, (ex: 09:00:00): " ON_TIME; echo

# Check the time format matches HH:MM:SS
if ! [[ "$ON_TIME" =~ ^[0-9]{2}:[0-9]{2}:[0-9]{2}$ ]]; then
    echo "Invalid time format. Please use HH:MM:SS."
    exit 1
fi

# Check the full wake-up datetime isn't in the past
NOW_EPOCH=$(date +%s)

WAKE_EPOCH=$(date -d "$ON_DATE $ON_TIME" +%s 2>/dev/null)

if [ -z "$WAKE_EPOCH" ]; then
    echo "Invalid time value. Please check and try again."
    exit 1
fi

if (( WAKE_EPOCH <= NOW_EPOCH )); then
    echo "The wake-up time must be in the future." >&2
    exit 1
fi

command -v rtcwake >/dev/null || { echo "rtcwake is not installed." >&2; exit 1; }
if [[ $OFF_TIME == now ]]; then
    rtcwake -m off -t "$WAKE_EPOCH" || { echo "rtcwake failed." >&2; exit 1; }
    exit 0
fi

if (( OFF_EPOCH <= NOW_EPOCH || WAKE_EPOCH <= OFF_EPOCH )); then
    echo "Shutdown must be in the future and before wake-up." >&2
    exit 1
fi

command -v at >/dev/null || { echo "Install the at package first." >&2; exit 1; }
if ! systemctl is-active --quiet atd; then
    systemctl enable --now atd || { echo "Cannot start atd." >&2; exit 1; }
fi

# at queues by minute. Wait for the intended second and skip stale jobs.
at_time=$(date -d "@$OFF_EPOCH" +%Y%m%d%H%M) || exit 1
if ! at -M -t "$at_time" << EOF
delay=\$(( $OFF_EPOCH - \$(date +%s) ))
if [ "\$delay" -gt 0 ]; then sleep "\$delay" || exit 1; fi
[ "\$(date +%s)" -lt "$WAKE_EPOCH" ] || exit 1
rtcwake -m off -t "$WAKE_EPOCH"
EOF
then
    echo "Failed to queue shutdown." >&2
    exit 1
fi
echo "Shutdown job queued for $CURRENT_DATE $OFF_TIME. Requested wake-up: $ON_DATE $ON_TIME."
