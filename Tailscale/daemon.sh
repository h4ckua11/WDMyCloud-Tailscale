#!/bin/sh
APP_PATH=$1

# --- CONFIGURATION ---
CMD_FILE="/tmp/tailscale_cmd"

# Directories & Files
DATA_DIR="$APP_PATH/tailscale_lib"
SETTINGS_FILE="$DATA_DIR/settings.conf"
LOG_FILE="$DATA_DIR/tailscale.log"

# Binaries
TS_BIN="$APP_PATH/tailscale"
TSD_BIN="$APP_PATH/tailscaled"

mkdir -p "$DATA_DIR"

# --- HELPER FUNCTIONS ---

log() {
    echo "$(date -Iseconds): $1" >> "$LOG_FILE"
    tail -n 1000 "$LOG_FILE" > "$LOG_FILE.tmp" && mv "$LOG_FILE.tmp" "$LOG_FILE"
}

start_ts() {
    if pidof tailscaled > /dev/null; then
        log "Tailscale already running."
        return
    fi

    log "Starting Tailscale..."
    
    # Refresh Symlinks
    ln -sf "$DATA_DIR" /var/lib/tailscale
    ln -sf "$TSD_BIN" /usr/bin/tailscaled
    ln -sf "$TS_BIN" /usr/bin/tailscale

    # Start Daemon
    nohup $TSD_BIN --statedir="$DATA_DIR" >> "$LOG_FILE" 2>&1 &
    
    sleep 5
    
    $TS_BIN up >> "$LOG_FILE" 2>&1 &
    
    echo "ENABLED" > "$SETTINGS_FILE"
}

stop_ts() {
    log "Stopping Tailscale..."
    killall tailscaled
    
    echo "DISABLED" > "$SETTINGS_FILE"
}

update_ts() {
    log "--- UPDATE REQUESTED ---"
    
    UPDATE_LOG="/tmp/tailscale_update_capture.log"
    
    log "Running tailscale update check..."
    
    "$TS_BIN" update --yes > "$UPDATE_LOG" 2>&1
    
    cat "$UPDATE_LOG" >> "$LOG_FILE"
    
    if grep -q "Tailscale binaries updated successfully" "$UPDATE_LOG"; then
        log "Update confirmed! Performing upgrade steps..."
        
        NEW_VER=$("$TS_BIN" --version | head -n 1)
        
        NEW_VER=$(echo "$NEW_VER" | tr -d '[:space:]')
        
        log "New Version Detected: $NEW_VER"
        
        XML_FILE="$APP_PATH/apkg.xml"
        if [ -f "$XML_FILE" ]; then
            sed -i "s|<version>.*</version>|<version>$NEW_VER</version>|g" "$XML_FILE"
            log "Updated apkg.xml to version $NEW_VER"
        else
            log "Warning: apkg.xml not found, skipping XML version update."
        fi
        
        log "Restarting Tailscale to load new binaries..."
        stop_ts
        sleep 3
        start_ts
        
    elif grep -q "no update needed" "$UPDATE_LOG"; then
        log "System is already up to date. No restart required."
        
    else
        log "Update process finished with unexpected status. Check logs above."
    fi
    
    rm -f "$UPDATE_LOG"

    log "Update finished!"
}

# --- INITIAL BOOT CHECK ---

if [ ! -f "$SETTINGS_FILE" ]; then
    echo "ENABLED" > "$SETTINGS_FILE"
fi

PREFERENCE=$(cat "$SETTINGS_FILE")

if [ "$PREFERENCE" = "ENABLED" ]; then
    start_ts
else
    log "Skipping startup (disabled by user)."
fi

# --- MAIN LOOP ---

while true; do
    if [ -f "$CMD_FILE" ]; then
        CMD=$(cat "$CMD_FILE" | tr -d '[:space:]')
        rm -f "$CMD_FILE"

        log "Received Web Command: '$CMD'"

        case "$CMD" in
            START)
                start_ts
                ;;
            STOP)
                stop_ts
                ;;
            RESTART)
                stop_ts
                sleep 2
                start_ts
                ;;
            UPDATE)
                update_ts
                ;;
            *)
                log "Unknown command: '$CMD'"
                ;;
        esac
    fi
    sleep 2
done