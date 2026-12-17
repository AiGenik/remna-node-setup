#!/usr/bin/env bash
# Keep setup and the original watchdog (including its restarts) mutually exclusive.
set -euo pipefail
umask 077
exec 9>/run/lock/vps-psiphon-watchdog.lock
flock -n 9 || exit 0
/usr/local/libexec/vps-psiphon/tun ensure
exec /usr/local/sbin/vps-psiphon-watchdog
