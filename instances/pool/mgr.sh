#!/bin/bash
# redroid-inst -- template-based redroid multi-instance manager (G98).
#
# State is one directory per instance under $ROOT:
#   <name>/instance.env          NAME/INDEX/PORT/WIDTH/HEIGHT/FPS
#   <name>/docker-compose.yaml   rendered from template/
#   <name>/data.img              24G ext4 sparse image, loop-mounted at
#   <name>/data/                 ... and bind-mounted to the guest as /data
#
# Indices 0/1 are the legacy hand-built instances (redroid, redroid2) and
# are NOT managed here. Managed instances start at index 2; the adb port
# is 5555+index. Telephony identity (IMEI/IMSI/ICCID) is derived from the
# index and written to persist.l4.modem.* on first boot.
set -u
ROOT=${REDROID_INST_ROOT:-/vol1/redroid-inst}
TMPL=$ROOT/template
IMG_SIZE=24G

die() { echo "ERR: $*" >&2; exit 1; }
load_env() {
    local f="$ROOT/$1/instance.env"
    [ -f "$f" ] || die "no such instance: $1"
    . "$f"
}
is_mounted() { mountpoint -q "$ROOT/$1/data"; }
wait_boot() {
    local i b
    for i in $(seq 1 60); do
        b=$(docker exec "$1" getprop sys.boot_completed 2>/dev/null)
        [ "$b" = "1" ] && return 0
        sleep 3
    done
    return 1
}
identity_for() {  # $1=index -> "imei imsi iccid"
    printf '35332805%07d 4600012345%05d 8986001234567890%04d' "$1" "$1" "$1"
}

cmd_create() {
    local name=$1 index=$2 width=${3:-1920} height=${4:-1080} fps=${5:-60} dpi=${6:-420}
    [ -n "$name" ] && [ -n "$index" ] || die "usage: mgr.sh create <name> <index> [w h fps dpi]"
    [ -d "$ROOT/$name" ] && die "instance exists: $name"
    [ "$index" -ge 2 ] 2>/dev/null || die "index must be >= 2 (0/1 are legacy)"
    local port=$((5555 + index))
    ss -tln | grep -q ":$port " && die "adb port $port already in use"
    mkdir -p "$ROOT/$name/data"
    truncate -s $IMG_SIZE "$ROOT/$name/data.img"
    mkfs.ext4 -q -L "$name" "$ROOT/$name/data.img" || die "mkfs failed"
    cat > "$ROOT/$name/instance.env" <<ENV
NAME=$name
INDEX=$index
PORT=$port
WIDTH=$width
HEIGHT=$height
FPS=$fps
DPI=$dpi
ENV
    sed -e "s/__NAME__/$name/g" -e "s/__ADB_PORT__/$port/g" \
        -e "s#__DATA_DIR__#$ROOT/$name/data#g" -e "s#__ROOT__#$ROOT#g" \
        -e "s/__WIDTH__/$width/g" -e "s/__HEIGHT__/$height/g" -e "s/__FPS__/$fps/g" \
        -e "s/__DPI__/$dpi/g" \
        "$TMPL/docker-compose.yaml.tmpl" > "$ROOT/$name/docker-compose.yaml"
    echo "created $name: index=$index adb=:$port ${width}x${height}@$fps ${dpi}dpi data=$IMG_SIZE"
}

cmd_start() {
    load_env "$1"
    is_mounted "$NAME" || mount -o loop,rw,noatime "$ROOT/$NAME/data.img" "$ROOT/$NAME/data" \
        || die "data mount failed"
    (cd "$ROOT/$NAME" && docker compose up -d) || die "compose up failed"
    wait_boot "$NAME" || die "$NAME: boot timeout"
    # First boot with a fresh identity? Write persist props and reboot once
    # so the L4 modem picks them up at rild start.
    local want cur
    want=$(identity_for "$INDEX")
    cur=$(docker exec "$NAME" getprop persist.l4.modem.imei 2>/dev/null)
    if [ "$cur" != "${want%% *}" ]; then
        set -- $want
        docker exec "$NAME" setprop persist.l4.modem.imei "$1"
        docker exec "$NAME" setprop persist.l4.modem.imsi "$2"
        docker exec "$NAME" setprop persist.l4.modem.iccid "$3"
        echo "$NAME: identity set (imei $1), restarting once"
        (cd "$ROOT/$NAME" && docker compose restart) >/dev/null
        wait_boot "$NAME" || die "$NAME: reboot-after-identity timeout"
    fi
    echo "$NAME up: adb :$PORT boot=1"
}

cmd_stop() {
    load_env "$1"
    (cd "$ROOT/$NAME" && docker compose down) 2>/dev/null || true
    is_mounted "$NAME" && umount "$ROOT/$NAME/data" || true
    echo "$NAME stopped"
}

cmd_destroy() {
    load_env "$1"
    docker inspect "$NAME" >/dev/null 2>&1 && die "$NAME: container still exists, stop it first"
    is_mounted "$NAME" && umount "$ROOT/$NAME/data" || true
    rm -rf "$ROOT/$NAME"
    echo "$NAME destroyed (image deleted)"
}

cmd_status() {
    if [ $# -ge 1 ]; then
        load_env "$1"
        local st boot sim
        st=$(docker inspect -f '{{.State.Status}}' "$NAME" 2>/dev/null || echo absent)
        boot=$(docker exec "$NAME" getprop sys.boot_completed 2>/dev/null || echo -)
        sim=$(docker exec "$NAME" getprop gsm.sim.state 2>/dev/null || echo -)
        echo "$NAME idx=$INDEX adb=:$PORT ${WIDTH}x${HEIGHT}@$FPS container=$st boot=$boot sim=$sim"
    else
        docker ps -a --format '{{.Names}}\t{{.Status}}\t{{.Ports}}' | grep -E '^(redroid|vm|inst)' || true
        for d in "$ROOT"/*/; do
            [ -f "$d/instance.env" ] || continue
            cmd_status "$(basename "$d")"
        done
    fi
}

case "${1:-}" in
    create)  shift; cmd_create "$@" ;;
    start)   cmd_start "$2" ;;
    stop)    cmd_stop "$2" ;;
    restart) cmd_stop "$2"; cmd_start "$2" ;;
    destroy) cmd_destroy "$2" ;;
    status)  shift; cmd_status "$@" ;;
    list)    cmd_status ;;
    *) echo "usage: mgr.sh {create <name> <index> [w h fps]|start|stop|restart|destroy|status [name]|list}" >&2; exit 2 ;;
esac
