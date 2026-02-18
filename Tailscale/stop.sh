#!/bin/sh
APP_PATH=$1
TS_BIN="$APP_PATH/tailscale"

pkill -f "$APP_PATH/daemon.sh"

$TS_BIN down > /dev/null 2>&1

killall tailscaled


rm -f /usr/bin/tailscale
rm -f /usr/bin/tailscaled
rm -f /var/lib/tailscale