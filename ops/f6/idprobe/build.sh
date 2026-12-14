#!/bin/bash
# Build the IDProbe test APK: reads device identity via the real public
# TelephonyManager / SubscriptionManager API on a redroid instance.
# Run on the HOST (needs Android SDK build-tools + platform android-34).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SDK="${ANDROID_HOME:-/Users/q81801/tools/android-sdk}"
BT="$SDK/build-tools/34.0.0"
JAR="$SDK/platforms/android-34/android.jar"
WORK="$HERE/build"
OUT="$HERE/idprobe.apk"

rm -rf "$WORK"; mkdir -p "$WORK/classes" "$WORK/dex"

"$BT/aapt2" compile --legacy -I "$JAR" -o "$WORK/base.apk" "$HERE/res/values/strings.xml" 2>/dev/null || true
# If no resources to compile, create a minimal resource apk via aapt2 link below.
javac -source 8 -target 8 -classpath "$JAR" -d "$WORK/classes" "$HERE/src/com/example/idprobe/MainActivity.java" 2>&1 | head -20
"$BT/d8" --lib "$JAR" --output "$WORK/dex" "$WORK/classes/com/example/idprobe/"*.class 2>&1 | head -10

# manifest + android.jar (no res); aapt2 link needs at least one resource dir.
"$BT/aapt2" link -I "$JAR" --manifest "$HERE/AndroidManifest.xml" \
    -o "$WORK/res.apk" --java "$WORK/gen" --min-sdk-version 30 --target-sdk-version 33 2>&1 | head -10
cp "$WORK/res.apk" "$WORK/app.apk"
(cd "$WORK/dex" && zip -q "$WORK/app.apk" classes.dex)

"$BT/zipalign" -f -p 4 "$WORK/app.apk" "$OUT"
# debug-sign so it can be installed on userdebug redroid
"$BT/apksigner" sign --debug --key "$HOME/.android/debug.keystore" \
    --cert "$HOME/.android/debug.keystore" "$OUT" 2>/dev/null || \
"$BT/apksigner" sign --debug "$OUT" 2>/dev/null || true

ls -la "$OUT"
echo "BUILD_OK $OUT"
