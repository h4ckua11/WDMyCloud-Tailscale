#!/bin/sh
APP_PATH="$1"

ln -sfn "$APP_PATH/web" /var/www/Tailscale

sh "$APP_PATH/stop.sh" "$APP_PATH"

nohup sh "$APP_PATH/daemon.sh" "$APP_PATH" > /dev/null 2>&1 &
exit 0
