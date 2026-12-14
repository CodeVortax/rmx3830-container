#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
APP=$(cd "$(dirname "$0")" && pwd)
SDK=${ANDROID_SDK_ROOT:-${ANDROID_HOME:-}}
PLATFORM=${ANDROID_PLATFORM:-android-34}
TOOLS=${BUILD_TOOLS_VERSION:-34.0.0}
OUT=${OUT_APK:-$ROOT/out/RMX3830-Container.apk}
[[ -n "$SDK" ]] || { echo "Set ANDROID_SDK_ROOT or ANDROID_HOME" >&2; exit 1; }
find_tool() { for p in "$SDK/build-tools/$TOOLS/$1" "$SDK/build-tools/$TOOLS/$1.exe" "${PREFIX:-}/bin/$1"; do [[ -x "$p" ]] && { echo "$p"; return; }; done; echo "missing $1" >&2; exit 1; }
AAPT2=$(find_tool aapt2); D8=$(find_tool d8); ZIPALIGN=$(find_tool zipalign); APKSIGNER=$(find_tool apksigner)
JAR="$SDK/platforms/$PLATFORM/android.jar"; [[ -f "$JAR" ]] || { echo "missing $JAR" >&2; exit 1; }
command -v javac >/dev/null || { echo "javac is required" >&2; exit 1; }
BUILD="$APP/build"; rm -rf "$BUILD"; mkdir -p "$BUILD/gen" "$BUILD/classes" "$BUILD/dex" "$(dirname "$OUT")"
ASSETS="$BUILD/assets"; mkdir -p "$ASSETS"
for script in check_kernel.sh make_layout.sh setup_guest.sh container_ctl.sh guards.sh; do
    cp "$ROOT/bin/$script" "$ASSETS/$script"
done
if [[ -f "$ROOT/out/root_switch" ]]; then
    cp "$ROOT/out/root_switch" "$ASSETS/root_switch"
fi
if [[ -f "$ROOT/out/key_watcher" ]]; then
    cp "$ROOT/out/key_watcher" "$ASSETS/key_watcher"
fi
"$AAPT2" compile --dir "$APP/res" -o "$BUILD/res.zip"
"$AAPT2" link -I "$JAR" --manifest "$APP/AndroidManifest.xml" --java "$BUILD/gen" -o "$BUILD/base.apk" "$BUILD/res.zip" -A "$ASSETS"
javac -source 8 -target 8 -cp "$JAR" -d "$BUILD/classes" "$APP/src/com/rmx3830/container/MainActivity.java" "$BUILD/gen/com/rmx3830/container/R.java"
"$D8" --lib "$JAR" --output "$BUILD/dex" "$BUILD/classes/com/rmx3830/container"/*.class
(cd "$BUILD/dex" && zip -u "$BUILD/base.apk" classes.dex)
"$ZIPALIGN" -f -p 4 "$BUILD/base.apk" "$BUILD/aligned.apk"
KS="$APP/debug.keystore"; [[ -f "$KS" ]] || keytool -genkeypair -keystore "$KS" -storepass android -alias androiddebugkey -keypass android -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=RMX3830 Container"
"$APKSIGNER" sign --ks "$KS" --ks-pass pass:android --ks-key-alias androiddebugkey --key-pass pass:android --out "$OUT" "$BUILD/aligned.apk"
echo "APK: $OUT"
