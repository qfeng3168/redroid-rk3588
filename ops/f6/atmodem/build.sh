#!/bin/bash
# Build the L4 AT modem replacement on the G98 box.
#
# Why: stock /vol1/redroid/l4/modem/l4-modemd (75KB, no source) is missing
# AT+CNUM / AT+CCID, answers AT+CRSM with 148,4 (no IMSI), and collapses the
# compound AT+COPS query to one line. That leaves gsm.operator.* empty and
# the framework telephony subscription unbuildable. This replacement speaks
# the same AT dialect plus the missing commands, and reads SIM/eSIM identity
# from persist.l4.{modem,esim}.* so identity is data-driven.
#
# Run ON THE BOX (needs /root/aospless toolchain). Output is written next to
# this script as l4-atmodemd; deploy via apply-profile.sh.
set -euo pipefail

STAGE=/root/aospless
SRC="$(cd "$(dirname "$0")" && pwd)/atmodem.c"
OUT="$(cd "$(dirname "$0")" && pwd)/l4-atmodemd"

if [ ! -x "$STAGE/aospext_cc" ]; then
    echo "ERROR: $STAGE/aospext_cc not found (box-only toolchain)" >&2
    exit 1
fi

CC=$(cat "$STAGE/build_flags/exec.cc")
FLAGS=$(cat "$STAGE/build_flags/exec.cflags" | sed "s|\[BASE_DIR\]|$STAGE|g")
LINK=$(cat "$STAGE/build_flags/exec.link_args" | sed "s|\[BASE_DIR\]|$STAGE|g; s|//|/|g")
# clang newer than the flag snapshot needs this opt-in explicitly
EXTRA="-enable-trivial-auto-var-init-zero-knowing-it-will-be-removed-from-clang"

OBJ="${OUT%.atmodemd}.o"
echo "CC  $SRC"
$CC $EXTRA $FLAGS -c "$SRC" -o "$OBJ"
echo "LD  $OUT"
clang $EXTRA $LINK "$OBJ" \
    -Wl,--dynamic-linker,/system/bin/linker64 -nostdlib -o "$OUT"

file "$OUT"
echo "BUILD_OK $OUT ($(stat -c%s "$OUT") bytes)"
