#!/bin/bash
# Host-side virtual battery injector for an F6-profile redroid instance.
#
# redroid has no power_supply node, so BatteryService reports level=0 /
# present=false. "dumpsys battery set" works, but running those setters from a
# guest-side magisk service.d script makes the container exit (observed on
# this box). Host-side `docker exec` with a few seconds between each setter is
# safe. This script is idempotent and meant to be run from a systemd timer so
# the virtual battery survives instance restarts.
#
# Deploy: copy to /usr/local/bin/bat-inject.sh on the box, enable bat-inject.timer.
C=${1:-vm3}
docker inspect -f '{{.State.Status}}' "$C" 2>/dev/null | grep -q '^running$' || exit 0
L=$(docker exec "$C" dumpsys battery get level 2>/dev/null | tr -d '\r')
P=$(docker exec "$C" dumpsys battery get present 2>/dev/null | tr -d '\r')
if [ "$L" = "78" ] && [ "$P" = "true" ]; then exit 0; fi
for i in $(seq 1 20); do
  B=$(docker exec "$C" getprop sys.boot_completed 2>/dev/null | tr -d '\r')
  [ "$B" = "1" ] && break
  sleep 3
done
[ "$B" = "1" ] || exit 0
sleep 5
# present last: early boot can reset it, so set it after the others settle.
for kv in "level 78" "status 3" "temp 253" "counter 3200000" "present 1"; do
  docker exec "$C" dumpsys battery set $kv >/dev/null 2>&1
  sleep 3
done
