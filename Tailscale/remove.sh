#!/bin/sh
APP_PATH=$1

nohup sh "$APP_PATH/stop.sh" "$APP_PATH" > /dev/null

rm -rf /var/lib/tailscale
rm -rf /var/lib/tailscaled
rm -rf /var/www/Tailscale

rm -rf "$APP_PATH"