#!/bin/sh
# Called by the WD app installer: install.sh <source path> <destination path>
SRC_PATH="$1"
DEST_PATH="$2"

mv "$SRC_PATH" "$DEST_PATH"

APP_PATH="$DEST_PATH/Tailscale"
cd "$APP_PATH" || exit 0

. "$APP_PATH/lib.sh"

# The login data is stored outside the app folder (see lib.sh) so that updating or
# reinstalling the app does not log the NAS out. remove.sh leaves a "removed_at" stamp:
#  - recent stamp  -> this is an update/reinstall, keep the data
#  - old stamp     -> leftover of a real uninstall (purge job never ran, e.g. reboot): start clean
case "$DATA_DIR" in
    */.Tailscale_data) ;;
    *) DATA_DIR="" ;;
esac
if [ -n "$DATA_DIR" ] && [ -f "$DATA_DIR/removed_at" ]; then
    _then=$(cat "$DATA_DIR/removed_at" 2>/dev/null)
    case "$_then" in ''|*[!0-9]*) _then=0 ;; esac
    if [ $(( $(date +%s) - _then )) -gt 1800 ]; then
        rm -rf "$DATA_DIR"
    else
        rm -f "$DATA_DIR/removed_at"
    fi
fi

migrate_data
# Diagnostic trail of what the WD installer does (useful for bug reports).
echo "$(date '+%Y-%m-%dT%H:%M:%S%z') install.sh $*" >> "$DATA_DIR/hooks.log"

if [ -f "$DATA_DIR/tailscaled.state" ]; then
    log "Found existing login data; the NAS stays logged in."
fi

# Download the build matching this device's CPU. If this fails (e.g. no internet
# during installation) the installation still succeeds: daemon.sh repeats the
# attempt on every start and whenever it detects missing/broken binaries.
if ensure_binaries; then
    log "Installation complete."
else
    log "Tailscale binaries could not be installed yet; will retry automatically when the service starts."
fi

exit 0
