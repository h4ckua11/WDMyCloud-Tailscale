#!/bin/sh
APP_PATH="$1"
PURGE_DELAY="${PURGE_DELAY:-900}"

sh "$APP_PATH/stop.sh" "$APP_PATH" > /dev/null 2>&1

[ -L /var/lib/tailscale ] && rm -f /var/lib/tailscale
rm -f /var/www/Tailscale
rm -f /home/root/.cache/tailscale-update /root/.cache/tailscale-update
rm -f /tmp/tailscale_daemon.pid /tmp/tailscale_cmd

# The WD installer runs this script both for a real uninstall and when the app is
# updated/reinstalled, and does not tell us which. So the login data (outside the app
# folder, see lib.sh) is kept and only purged if no installation claims it within
# PURGE_DELAY seconds. install.sh cancels the purge by deleting "removed_at".
if [ -f "$APP_PATH/lib.sh" ]; then
    . "$APP_PATH/lib.sh"
    migrate_data
    case "$DATA_DIR" in
        */.Tailscale_data)
            if [ -d "$DATA_DIR" ]; then
                echo "$(date '+%Y-%m-%dT%H:%M:%S%z') remove.sh $*" >> "$DATA_DIR/hooks.log"
                date +%s > "$DATA_DIR/removed_at"
                nohup sh -c 'sleep "$2"; [ -f "$1/removed_at" ] && rm -rf "$1"' sh "$DATA_DIR" "$PURGE_DELAY" > /dev/null 2>&1 &
            fi
            ;;
    esac
fi

rm -rf "$APP_PATH"
