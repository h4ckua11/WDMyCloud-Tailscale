#!/bin/sh
# Supervisor for tailscaled on WD MyCloud devices.
#  - starts tailscaled (kernel TUN if available, userspace networking otherwise)
#  - executes commands sent from the web UI
#  - watches tailscaled and restarts it when it dies or loses the control server
APP_PATH="$1"
[ -n "$APP_PATH" ] || APP_PATH=$(cd "$(dirname "$0")" && pwd)

if [ ! -f "$APP_PATH/lib.sh" ]; then
    echo "lib.sh not found in $APP_PATH" >&2
    exit 1
fi
. "$APP_PATH/lib.sh"

CMD_FILE="/tmp/tailscale_cmd"
PID_FILE="/tmp/tailscale_daemon.pid"
SETTINGS_FILE="$DATA_DIR/settings.conf"
DAEMON_LOG="$DATA_DIR/tailscaled.log"
STATE_FILE="$DATA_DIR/ts_state"            # read by the web UI
STATUS_JSON="/tmp/tailscale_status.json"
UP_LOG="/tmp/tailscale_up.log"
FORCE_USERSPACE="$DATA_DIR/force_userspace"
STATUS_PUB="$DATA_DIR/status.json"          # copy of the last good status, read by the web UI
CONFIG_FILE="$DATA_DIR/config.conf"         # connection settings (no secrets)
CONFIG_NEW="/tmp/tailscale_config_new"      # settings submitted by the web UI (may hold an auth key)
APPLIED_FILE="$DATA_DIR/applied_server"     # login server the node is currently registered with
BUSY_FILE="$DATA_DIR/busy"                  # "<epoch> <message>" while a long operation runs

CHECK_EVERY_TICKS=15       # one tick = 2 s  -> health check every 30 s
UNRESPONSIVE_LIMIT=3       # checks in a row where tailscaled does not answer
OFFLINE_LIMIT=6            # checks in a row without control server (~3 min)
HEALTHY_RESET=4            # healthy checks in a row that reset the restart back-off
MAX_LOG_BYTES=2097152

migrate_data
mkdir -p "$STAGE_DIR" "$CACHE_DIR"
# We are running, so the app is installed: cancel any pending purge scheduled by remove.sh.
rm -f "$DATA_DIR/busy" "$DATA_DIR/removed_at"
# The stored app-update result may be left over from an older install (the data folder
# survives updates): forget it so the version is checked again right after start.
rm -f "$DATA_DIR/app_update" "$DATA_DIR/app_update_checked"
# Keep every temporary/cache file off the (tiny) firmware root filesystem.
export TMPDIR="$STAGE_DIR" XDG_CACHE_HOME="$CACHE_DIR"

# --- single instance -------------------------------------------------------
if [ -f "$PID_FILE" ]; then
    _old=$(cat "$PID_FILE" 2>/dev/null)
    if [ -n "$_old" ] && [ "$_old" != "$$" ] && kill -0 "$_old" 2>/dev/null \
        && grep -q daemon.sh "/proc/$_old/cmdline" 2>/dev/null; then
        exit 0
    fi
fi
echo $$ > "$PID_FILE"
trap 'rm -f "$PID_FILE"; exit 0' TERM INT

# --- helpers ---------------------------------------------------------------
rotate_log() {
    [ -f "$1" ] || return 0
    if [ "$(wc -c < "$1" 2>/dev/null || echo 0)" -gt "$MAX_LOG_BYTES" ]; then
        tail -n 500 "$1" > "$1.tmp" && mv "$1.tmp" "$1"
    fi
}

is_enabled() {
    [ "$(cat "$SETTINGS_FILE" 2>/dev/null)" = "ENABLED" ]
}

json_state()      { sed -n 's/.*"BackendState": *"\([^"]*\)".*/\1/p' "$STATUS_JSON" | head -n 1; }
json_authurl()    { sed -n 's/.*"AuthURL": *"\([^"]*\)".*/\1/p' "$STATUS_JSON" | head -n 1; }
json_self_online() { awk '/"Self"/{s=1} s && /"Online"/{gsub(/[ ,]/,"",$2); print $2; exit}' "$STATUS_JSON"; }

# ts_state -> BackendState (Running, Starting, NeedsLogin, Stopped, ...),
# empty if tailscaled does not answer. Leaves the raw JSON in $STATUS_JSON.
ts_state() {
    rm -f "$STATUS_JSON"
    run_with_timeout 8 "$TS_BIN" status --json --peers=false > "$STATUS_JSON" 2>/dev/null
    if [ -z "$(json_state)" ]; then
        run_with_timeout 8 "$TS_BIN" status --json > "$STATUS_JSON" 2>/dev/null
    fi
    json_state
}

# Publish the state (and the matching status JSON) for the web UI.
publish_state() {
    echo "$1" > "$STATE_FILE"
    if [ -n "$1" ] && [ -s "$STATUS_JSON" ]; then
        cp "$STATUS_JSON" "$STATUS_PUB.tmp" 2>/dev/null && mv -f "$STATUS_PUB.tmp" "$STATUS_PUB"
    else
        rm -f "$STATUS_PUB"
    fi
}

busy()   { echo "$(date +%s) $1" > "$BUSY_FILE"; }
unbusy() { rm -f "$BUSY_FILE"; }

# --- connection settings ---------------------------------------------------
# Values are validated here again (the web UI validates too) because they end up
# as arguments of a root process. They are never interpolated into a shell string.
RE_SERVER='^https?://[A-Za-z0-9._-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$'
RE_AUTHKEY='^[A-Za-z0-9_.-]{8,200}$'
RE_HOST='^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$'
RE_ROUTES='^[0-9A-Fa-f:./]+(,[0-9A-Fa-f:./]+)*$'
RE_FLAG='^[01]$'

# cfg_get FILE KEY REGEX -> value if present and valid, else nothing.
cfg_get() {
    _v=$(sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n 1 | tr -d '\r')
    if [ -n "$_v" ] && printf '%s\n' "$_v" | grep -Eq "$3"; then
        printf '%s\n' "$_v"
    elif [ -n "$_v" ]; then
        log "Ignoring invalid value for $2 in settings."
    fi
}

link_binaries() {
    # Make `tailscale` usable from an ssh shell and keep the default state path valid.
    [ -d /var/lib/tailscale ] && [ ! -L /var/lib/tailscale ] || ln -sfn "$DATA_DIR" /var/lib/tailscale 2>/dev/null
    ln -sf "$TSD_BIN" /usr/bin/tailscaled 2>/dev/null
    ln -sf "$TS_BIN" /usr/bin/tailscale 2>/dev/null
    # A manual `tailscale update` caches the ~40 MB download in ~/.cache, which is on the
    # tiny firmware partition. Redirect it to the data volume.
    for _h in /home/root /root; do
        if [ -d "$_h" ] && [ ! -e "$_h/.cache/tailscale-update" ]; then
            mkdir -p "$_h/.cache" 2>/dev/null && ln -sfn "$CACHE_DIR" "$_h/.cache/tailscale-update" 2>/dev/null
        fi
    done
}

# tun_arg -> prints "--tun=userspace-networking" if the kernel has no usable TUN.
tun_arg() {
    if [ -f "$FORCE_USERSPACE" ]; then
        echo "--tun=userspace-networking"
        return
    fi
    if [ ! -c /dev/net/tun ]; then
        modprobe tun >/dev/null 2>&1 || insmod tun >/dev/null 2>&1
        if [ ! -c /dev/net/tun ] && grep -qw tun /proc/misc 2>/dev/null; then
            mkdir -p /dev/net && mknod /dev/net/tun c 10 200 2>/dev/null
        fi
    fi
    [ -c /dev/net/tun ] || echo "--tun=userspace-networking"
}

launch_tailscaled() {
    # $1 is intentionally unquoted: it is either empty or a single flag.
    # shellcheck disable=SC2086
    nohup "$TSD_BIN" --statedir="$DATA_DIR" $1 >> "$DAEMON_LOG" 2>&1 &
}

# wait_ready SECONDS -> 0 once tailscaled answers, 1 if it dies or times out.
wait_ready() {
    _i=0
    while [ "$_i" -lt "$1" ]; do
        pidof tailscaled >/dev/null 2>&1 || return 1
        [ -n "$(ts_state)" ] && return 0
        sleep 1
        _i=$((_i + 1))
    done
    return 1
}

kill_tailscaled() {
    if [ -n "$UP_PID" ] && kill -0 "$UP_PID" 2>/dev/null; then
        kill "$UP_PID" 2>/dev/null
    fi
    _pids=$(pidof tailscaled 2>/dev/null)
    [ -n "$_pids" ] || return 0
    # shellcheck disable=SC2086
    kill $_pids 2>/dev/null
    _i=0
    while [ "$_i" -lt 10 ] && pidof tailscaled >/dev/null 2>&1; do
        sleep 1
        _i=$((_i + 1))
    done
    _pids=$(pidof tailscaled 2>/dev/null)
    # shellcheck disable=SC2086
    [ -z "$_pids" ] || kill -9 $_pids 2>/dev/null
    return 0
}

# bring_up -> run `tailscale up` (needed after first install, after `down`/logout
# or when the settings change) and surface the login URL in the log.
# Without saved settings this is a plain `tailscale up`, as before.
PENDING_AUTHKEY=""
bring_up() {
    if [ -n "$UP_PID" ] && kill -0 "$UP_PID" 2>/dev/null; then
        kill "$UP_PID" 2>/dev/null
    fi

    set -- up
    if [ -f "$CONFIG_FILE" ]; then
        set -- up --reset
        _srv=$(cfg_get "$CONFIG_FILE" LOGIN_SERVER "$RE_SERVER")
        _host=$(cfg_get "$CONFIG_FILE" HOSTNAME "$RE_HOST")
        _routes=$(cfg_get "$CONFIG_FILE" ADVERTISE_ROUTES "$RE_ROUTES")
        [ -z "$_srv" ]    || set -- "$@" "--login-server=$_srv"
        [ -z "$_host" ]   || set -- "$@" "--hostname=$_host"
        [ -z "$_routes" ] || set -- "$@" "--advertise-routes=$_routes"
        [ "$(cfg_get "$CONFIG_FILE" EXIT_NODE "$RE_FLAG")" = "1" ]     && set -- "$@" --advertise-exit-node
        [ "$(cfg_get "$CONFIG_FILE" ACCEPT_ROUTES "$RE_FLAG")" = "1" ] && set -- "$@" --accept-routes
        if [ "$(cfg_get "$CONFIG_FILE" ACCEPT_DNS "$RE_FLAG")" = "1" ]; then
            set -- "$@" --accept-dns=true
        else
            set -- "$@" --accept-dns=false
        fi
    fi
    [ -z "$PENDING_AUTHKEY" ] || set -- "$@" "--authkey=$PENDING_AUTHKEY"

    : > "$UP_LOG"
    "$TS_BIN" "$@" >> "$UP_LOG" 2>&1 &
    UP_PID=$!
    PENDING_AUTHKEY=""
    _i=0
    while [ "$_i" -lt 15 ]; do
        _url=$(grep -o 'https://[^ ]*' "$UP_LOG" 2>/dev/null | head -n 1)
        if [ -n "$_url" ]; then
            log "Login required. Open this URL to authenticate the NAS: $_url"
            LAST_AUTH_URL="$_url"
            break
        fi
        kill -0 "$UP_PID" 2>/dev/null || break
        sleep 1
        _i=$((_i + 1))
    done
    cat "$UP_LOG" >> "$DAEMON_LOG" 2>/dev/null
    if ! kill -0 "$UP_PID" 2>/dev/null; then
        wait "$UP_PID" 2>/dev/null || log "'tailscale up' reported an error: $(head -n 1 "$UP_LOG")"
    fi
}

# apply_config -> take the settings submitted by the web UI, store them, and reconnect.
apply_config() {
    log "Applying new connection settings..."
    if [ ! -f "$CONFIG_NEW" ]; then
        log "No settings were received."
        return 1
    fi
    _tmp="$CONFIG_FILE.tmp"
    : > "$_tmp"
    for _kv in LOGIN_SERVER:"$RE_SERVER" HOSTNAME:"$RE_HOST" ADVERTISE_ROUTES:"$RE_ROUTES" \
               EXIT_NODE:"$RE_FLAG" ACCEPT_ROUTES:"$RE_FLAG" ACCEPT_DNS:"$RE_FLAG"; do
        _k=${_kv%%:*}
        _re=${_kv#*:}
        _val=$(cfg_get "$CONFIG_NEW" "$_k" "$_re")
        [ -z "$_val" ] || echo "$_k=$_val" >> "$_tmp"
    done
    # The auth key is only kept in memory for this login and never written to disk.
    PENDING_AUTHKEY=$(cfg_get "$CONFIG_NEW" AUTH_KEY "$RE_AUTHKEY")
    rm -f "$CONFIG_NEW"
    mv -f "$_tmp" "$CONFIG_FILE"
    chmod 644 "$CONFIG_FILE" 2>/dev/null

    echo "ENABLED" > "$SETTINGS_FILE"
    if ! pidof tailscaled >/dev/null 2>&1; then
        start_ts || { log "Settings saved, but tailscaled could not be started."; return 1; }
    fi

    _new_srv=$(cfg_get "$CONFIG_FILE" LOGIN_SERVER "$RE_SERVER")
    _old_srv=$(cat "$APPLIED_FILE" 2>/dev/null)
    if [ "$_new_srv" != "$_old_srv" ] && [ "$(ts_state)" != "NeedsLogin" ]; then
        log "Login server changed (${_old_srv:-Tailscale} -> ${_new_srv:-Tailscale}); logging out of the old one."
        run_with_timeout 20 "$TS_BIN" logout >> "$DAEMON_LOG" 2>&1
    fi
    echo "$_new_srv" > "$APPLIED_FILE"
    bring_up
    publish_state "$(ts_state)"
    log "Settings applied."
    return 0
}

logout_ts() {
    log "Logging out of the tailnet..."
    if ! pidof tailscaled >/dev/null 2>&1; then
        log "Logout skipped: tailscaled is not running."
        return 1
    fi
    run_with_timeout 20 "$TS_BIN" logout >> "$DAEMON_LOG" 2>&1 \
        && log "Logged out. A new login URL will appear shortly." \
        || log "Logout failed; see tailscaled.log."
    publish_state "$(ts_state)"
}

# --- start / stop ----------------------------------------------------------
start_ts() {
    if pidof tailscaled >/dev/null 2>&1; then
        log "Tailscale already running."
        return 0
    fi

    log "Starting Tailscale..."
    # Record the intent first: if the start fails, the watchdog keeps retrying.
    echo "ENABLED" > "$SETTINGS_FILE"
    if ! ensure_binaries; then
        log "Cannot start: no working Tailscale binaries (see messages above). Will retry."
        return 1
    fi
    link_binaries

    _arg=$(tun_arg)
    [ -z "$_arg" ] || log "No kernel TUN device: using userspace networking."
    launch_tailscaled "$_arg"

    if ! wait_ready 30 && [ -z "$_arg" ]; then
        log "tailscaled did not come up with the kernel TUN device; retrying with userspace networking."
        kill_tailscaled
        launch_tailscaled "--tun=userspace-networking"
        if wait_ready 30; then
            touch "$FORCE_USERSPACE"
        fi
    fi

    _state=$(ts_state)
    if [ -z "$_state" ]; then
        log "tailscaled failed to start. Last output: $(tail -n 3 "$DAEMON_LOG" 2>/dev/null | tr '\n' ' ')"
        kill_tailscaled
        publish_state ""
        return 1
    fi

    case "$_state" in
        Running|Starting|NeedsMachineAuth) ;;
        *) bring_up ;;
    esac

    [ -f "$APPLIED_FILE" ] || cfg_get "$CONFIG_FILE" LOGIN_SERVER "$RE_SERVER" > "$APPLIED_FILE" 2>/dev/null
    publish_state "$(ts_state)"
    log "Tailscale started."
    return 0
}

stop_ts() {
    log "Stopping Tailscale..."
    echo "DISABLED" > "$SETTINGS_FILE"
    if pidof tailscaled >/dev/null 2>&1; then
        run_with_timeout 15 "$TS_BIN" down >> "$DAEMON_LOG" 2>&1
    fi
    kill_tailscaled
    publish_state ""
}

# --- update ----------------------------------------------------------------
# Own implementation instead of `tailscale update`: downloads onto the data volume,
# verifies, picks the build for this CPU, and rolls back when the new version
# does not come up.
update_ts() {
    log "--- UPDATE REQUESTED ---"
    _arch=$(detect_arch) || { log "Update aborted: unknown CPU architecture (uname -m: $(uname -m))."; return 1; }
    _tb=$(latest_tarball "$_arch")
    if [ -z "$_tb" ]; then
        log "Update aborted: cannot reach pkgs.tailscale.com (check the NAS internet/DNS)."
        return 1
    fi
    _new=$(tarball_version "$_tb")
    _cur=$(current_version)
    if [ "$_cur" = "$_new" ] && binary_ok "$TS_BIN" && binary_ok "$TSD_BIN"; then
        log "Already up to date ($_cur)."
        return 0
    fi

    log "Updating Tailscale ${_cur:-<broken install>} -> $_new ($_arch)..."
    if ! install_binaries "$_tb"; then
        log "Update failed; the installed version was not changed."
        return 1
    fi

    if is_enabled; then
        kill_tailscaled
        if start_ts; then
            commit_binaries
        else
            log "Version $_new does not start on this device; rolling back to ${_cur:-previous binaries}."
            kill_tailscaled
            rollback_binaries
            start_ts
            return 1
        fi
    else
        commit_binaries
    fi

    log "Update finished: now running $_new."
    return 0
}

# --- watchdog --------------------------------------------------------------
RESTARTS=0
LAST_RESTART=0
BAD=0
OFFLINE=0
HEALTHY=0
POSTPONE_LOGGED=0
LAST_AUTH_URL=""
UP_PID=""

# Back-off between automatic restarts: 0, 30 s, 60 s, 120 s ... capped at 30 min.
backoff_delay() {
    _d=0
    _n=0
    while [ "$_n" -lt "$RESTARTS" ]; do
        if [ "$_d" -eq 0 ]; then _d=30; else _d=$((_d * 2)); fi
        _n=$((_n + 1))
    done
    [ "$_d" -gt 1800 ] && _d=1800
    echo "$_d"
}

heal() {
    _now=$(date +%s)
    _delay=$(backoff_delay)
    _wait=$((LAST_RESTART + _delay - _now))
    if [ "$_wait" -gt 0 ]; then
        if [ "$POSTPONE_LOGGED" -eq 0 ]; then
            log "Auto-recovery ($1): next restart in ${_wait}s (back-off)."
            POSTPONE_LOGGED=1
        fi
        return
    fi

    RESTARTS=$((RESTARTS + 1))
    LAST_RESTART=$_now
    BAD=0
    OFFLINE=0
    HEALTHY=0
    POSTPONE_LOGGED=0
    log "Auto-recovery ($1): restarting tailscaled (attempt $RESTARTS)."
    kill_tailscaled
    start_ts
}

healthy() {
    BAD=0
    OFFLINE=0
    HEALTHY=$((HEALTHY + 1))
    if [ "$HEALTHY" -ge "$HEALTHY_RESET" ] && [ "$RESTARTS" -gt 0 ]; then
        RESTARTS=0
        log "Connection stable again."
    fi
}

check_health() {
    if ! pidof tailscaled >/dev/null 2>&1; then
        publish_state ""
        heal "tailscaled is not running"
        return
    fi

    _state=$(ts_state)
    publish_state "$_state"

    case "$_state" in
        "")
            BAD=$((BAD + 1))
            HEALTHY=0
            log "tailscaled does not respond ($BAD/$UNRESPONSIVE_LIMIT)."
            [ "$BAD" -ge "$UNRESPONSIVE_LIMIT" ] && heal "tailscaled is unresponsive"
            ;;
        Running|Starting)
            BAD=0
            if [ "$_state" = "Starting" ] \
                || [ "$(json_self_online)" = "false" ] \
                || grep -qi 'coordination server' "$STATUS_JSON" 2>/dev/null; then
                OFFLINE=$((OFFLINE + 1))
                HEALTHY=0
                [ "$OFFLINE" -eq 1 ] && log "Connection to the Tailscale control server looks broken; watching."
                [ "$OFFLINE" -ge "$OFFLINE_LIMIT" ] && heal "control server unreachable"
            else
                [ "$OFFLINE" -gt 0 ] && log "Connection to the control server is back."
                healthy
            fi
            ;;
        NeedsLogin)
            BAD=0
            OFFLINE=0
            _url=$(json_authurl)
            if [ -n "$_url" ]; then
                if [ "$_url" != "$LAST_AUTH_URL" ]; then
                    log "Login required. Open this URL to authenticate the NAS: $_url"
                    LAST_AUTH_URL="$_url"
                fi
            elif [ -z "$UP_PID" ] || ! kill -0 "$UP_PID" 2>/dev/null; then
                bring_up
            fi
            ;;
        Stopped|NoState)
            # We are supposed to be running but tailscaled is idle: reconnect.
            log "tailscaled is idle ($_state) although the service is enabled; running 'tailscale up'."
            bring_up
            ;;
        *)
            BAD=0
            OFFLINE=0
            ;;
    esac
}

# --- main ------------------------------------------------------------------
[ -f "$SETTINGS_FILE" ] || echo "ENABLED" > "$SETTINGS_FILE"

if is_enabled; then
    start_ts || LAST_RESTART=$(date +%s)
else
    log "Skipping startup (disabled by user)."
fi

NEXT_APP_CHECK=0
TICK=0
while true; do
    if [ -f "$CMD_FILE" ]; then
        CMD=$(tr -d '[:space:]' < "$CMD_FILE")
        rm -f "$CMD_FILE"
        log "Received Web Command: '$CMD'"
        case "$CMD" in
            START)   busy "Starting..."; RESTARTS=0; LAST_RESTART=0; start_ts ;;
            STOP)    busy "Stopping..."; stop_ts ;;
            RESTART) busy "Restarting..."; stop_ts; sleep 2; RESTARTS=0; LAST_RESTART=0; start_ts ;;
            UPDATE)  busy "Updating Tailscale..."; update_ts ;;
            APPLY)   busy "Applying settings..."; apply_config ;;
            LOGOUT)  busy "Logging out..."; logout_ts ;;
            CHECKAPP) busy "Checking for app updates..."; check_app_update || log "Could not check for app updates (GitHub unreachable)." ;;
            *)       log "Unknown command: '$CMD'" ;;
        esac
        unbusy
        TICK=0
    fi

    TICK=$((TICK + 1))
    if [ "$TICK" -ge "$CHECK_EVERY_TICKS" ]; then
        TICK=0
        rotate_log "$LOG_FILE"
        rotate_log "$DAEMON_LOG"
        # Once a day (in the background, so a slow connection never blocks the watchdog).
        _now=$(date +%s)
        _last=$(cat "$DATA_DIR/app_update_checked" 2>/dev/null)
        if [ $((_now - ${_last:-0})) -ge 86400 ] && [ "$_now" -ge "$NEXT_APP_CHECK" ]; then
            NEXT_APP_CHECK=$((_now + 3600))       # a failed check is retried after an hour
            check_app_update >/dev/null 2>&1 &
        fi
        if is_enabled; then
            check_health
        fi
    fi
    sleep 2
done
