#!/bin/sh
APP_PATH="$1"

CMD_FILE="/tmp/tailscale_cmd"
DATA_DIR="$APP_PATH/tailscale_lib"
SETTINGS_FILE="$DATA_DIR/settings.conf"
LOG_FILE="$DATA_DIR/tailscale.log"
DAEMON_LOG="$DATA_DIR/tailscaled.log"

TS_BIN="$APP_PATH/tailscale"
TSD_BIN="$APP_PATH/tailscaled"

mkdir -p "$DATA_DIR"

log() {
    printf '%s: %s\n' "$(date -Iseconds)" "$1" >> "$LOG_FILE"
    if [ -f "$LOG_FILE" ] && [ "$(wc -c < "$LOG_FILE" 2>/dev/null || echo 0)" -gt 2097152 ]; then
        tail -n 500 "$LOG_FILE" > "$LOG_FILE.tmp" && mv "$LOG_FILE.tmp" "$LOG_FILE"
    fi
}

start_ts() {
    if pidof tailscaled >/dev/null 2>&1; then
        log "Tailscale already running."
        return
    fi

    log "Starting Tailscale..."
    ln -sf "$DATA_DIR" /var/lib/tailscale
    ln -sf "$TSD_BIN" /usr/bin/tailscaled
    ln -sf "$TS_BIN" /usr/bin/tailscale

    nohup "$TSD_BIN" --statedir="$DATA_DIR" >> "$DAEMON_LOG" 2>&1 &
    sleep 4

    "$TS_BIN" up >> "$DAEMON_LOG" 2>&1 &
    echo "ENABLED" > "$SETTINGS_FILE"
}

stop_ts() {
    log "Stopping Tailscale..."
    "$TS_BIN" down >> "$DAEMON_LOG" 2>&1 || true
    killall tailscaled >/dev/null 2>&1 || true
    echo "DISABLED" > "$SETTINGS_FILE"
}

update_ts() {
    log "--- UPDATE REQUESTED ---"
    UPDATE_LOG="/tmp/tailscale_update_capture.log"
    "$TS_BIN" update --yes > "$UPDATE_LOG" 2>&1 || true
    cat "$UPDATE_LOG" >> "$DAEMON_LOG"

    if grep -q "Tailscale binaries updated successfully" "$UPDATE_LOG"; then
        NEW_VER=$("$TS_BIN" --version | head -n 1 | tr -d '[:space:]')
        XML_FILE="$APP_PATH/apkg.xml"
        if [ -f "$XML_FILE" ] && [ -n "$NEW_VER" ]; then
            sed -i "s|<version>.*</version>|<version>$NEW_VER</version>|g" "$XML_FILE"
        fi
        stop_ts
        sleep 2
        start_ts
    elif grep -q "no update needed" "$UPDATE_LOG"; then
        log "System is already up to date."
    else
        log "Update finished with non-standard status; check tailscaled.log."
    fi

    rm -f "$UPDATE_LOG"
    log "Update finished!"
}

[ -f "$SETTINGS_FILE" ] || echo "ENABLED" > "$SETTINGS_FILE"

if [ "$(cat "$SETTINGS_FILE")" = "ENABLED" ]; then
    start_ts
else
    log "Skipping startup (disabled by user)."
fi

while true; do
    if [ -f "$CMD_FILE" ]; then
        CMD=$(tr -d '[:space:]' < "$CMD_FILE")
        rm -f "$CMD_FILE"
        log "Received Web Command: '$CMD'"
        case "$CMD" in
            START)   start_ts ;;
            STOP)    stop_ts ;;
            RESTART) stop_ts; sleep 2; start_ts ;;
            UPDATE)  update_ts ;;
            *)       log "Unknown command: '$CMD'" ;;
        esac
    fi
    sleep 2
done
