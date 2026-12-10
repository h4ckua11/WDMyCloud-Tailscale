#!/bin/sh
APP_PATH=$1

rm -f /usr/bin/tailscale
rm -f /usr/bin/tailscaled
[ -L /var/lib/tailscale ] && rm -f /var/lib/tailscale
rm -f /tmp/tailscale_daemon.pid /tmp/tailscale_cmd
