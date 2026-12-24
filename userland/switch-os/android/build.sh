#!/usr/bin/env bash
# Build nx_clamp_slot_a (static aarch64 Linux) and SwitchToIos.apk
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${OUT_DIR:-$SCRIPT_DIR/out}"
mkdir -p "$OUT_DIR/classes"

# 1. Compile freestanding static aarch64 GPT Slot-A retry clamper (strict LUN 4 0:0:0:4 guard)
clang --target=aarch64-linux-gnu -O2 -Wall -Wextra -Werror \
    -ffreestanding -fno-builtin -nostdlib -static -fuse-ld=lld \
    "$SCRIPT_DIR/nx_clamp_slot_a.c" -o "$OUT_DIR/nx_clamp_slot_a"
echo "Built $OUT_DIR/nx_clamp_slot_a"

# 2. Build SwitchToIos.apk if ANDROID_SDK_ROOT (with build-tools/34.0.0 & platforms/android-34) is set
if [ -n "${ANDROID_SDK_ROOT:-}" ]; then
    BT="${ANDROID_BUILD_TOOLS:-$ANDROID_SDK_ROOT/build-tools/34.0.0}"
    ANDROID_JAR="${ANDROID_JAR:-$ANDROID_SDK_ROOT/platforms/android-34/android.jar}"
    APP="$SCRIPT_DIR/app"

    "$BT/aapt2" compile --dir "$APP/res" -o "$OUT_DIR/res.zip"
    "$BT/aapt2" link -I "$ANDROID_JAR" --manifest "$APP/AndroidManifest.xml" -o "$OUT_DIR/base.apk" "$OUT_DIR/res.zip"

    javac --release 11 -cp "$ANDROID_JAR" -d "$OUT_DIR/classes" \
        "$APP/src/com/nx789j/switchios/MainActivity.java" \
        "$APP/src/com/nx789j/switchios/SwitchIosTileService.java"
    "$BT/d8" --min-api 31 --lib "$ANDROID_JAR" --output "$OUT_DIR" \
        "$OUT_DIR/classes/com/nx789j/switchios/"*.class

    cp "$OUT_DIR/base.apk" "$OUT_DIR/unsigned.apk"
    (cd "$OUT_DIR" && zip -q -u unsigned.apk classes.dex)
    "$BT/zipalign" -f -p 4 "$OUT_DIR/unsigned.apk" "$OUT_DIR/aligned.apk"

    KS="${KEYSTORE:-$OUT_DIR/debug.keystore}"
    if [ ! -f "$KS" ]; then
        keytool -genkeypair -noprompt -keystore "$KS" -alias switchios \
            -keyalg RSA -keysize 2048 -validity 10000 \
            -storepass android -keypass android -dname "CN=NX789J SwitchOS, O=Local"
    fi
    "$BT/apksigner" sign --ks "$KS" --ks-key-alias switchios \
        --ks-pass "pass:${KEYSTORE_PASS:-android}" --key-pass "pass:${KEY_PASS:-android}" \
        --out "$OUT_DIR/SwitchToIos.apk" "$OUT_DIR/aligned.apk"
    echo "Built $OUT_DIR/SwitchToIos.apk"
else
    echo "NOTE: Set ANDROID_SDK_ROOT to also package SwitchToIos.apk"
fi
