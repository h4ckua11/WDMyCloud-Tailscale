#!/bin/sh
# Stops the supervisor and tailscaled. Safe to run when nothing is running.
APP_PATH="$1"
PID_FILE="/tmp/tailscale_daemon.pid"

# Supervisor first, so it cannot restart tailscaled behind our back.
if [ -f "$PID_FILE" ]; then
    kill "$(cat "$PID_FILE" 2>/dev/null)" 2>/dev/null
    rm -f "$PID_FILE"
fi
pkill -f "$APP_PATH/daemon.sh" >/dev/null 2>&1

# Deliberately no `tailscale down` here: it persists a "stopped" state, which
# would make the next start need an interactive `tailscale up`.
PIDS=$(pidof tailscaled 2>/dev/null)
if [ -n "$PIDS" ]; then
    kill $PIDS 2>/dev/null
    i=0
    while [ "$i" -lt 10 ] && pidof tailscaled >/dev/null 2>&1; do
        sleep 1
        i=$((i + 1))
    done
    PIDS=$(pidof tailscaled 2>/dev/null)
    [ -z "$PIDS" ] || kill -9 $PIDS 2>/dev/null
fi

rm -f /usr/bin/tailscale /usr/bin/tailscaled
[ -L /var/lib/tailscale ] && rm -f /var/lib/tailscale
rm -f /tmp/tailscale_cmd /tmp/tailscale_up.log /tmp/tailscale_status.json
exit 0
