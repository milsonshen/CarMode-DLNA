#!/bin/bash
# Build CarModeDLNA.dylib, inject it into the CarMode IPA, re-sign, repackage.
#
# Runs on a macOS GitHub runner (needs Xcode for the iPhoneOS SDK + ldid).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="${WORK:-$RUNNER_TEMP/carmode-patch}"
SRC_ZIP="${SRC_ZIP:-}"
OUT="${OUT:-$ROOT/dist/CarMode-DLNA.ipa}"

echo "==> work dir: $WORK"
mkdir -p "$WORK"
cd "$WORK"

# ---------------------------------------------------------------- 1. get IPA
if [ -z "$SRC_ZIP" ]; then
  SRC_ZIP="$WORK/original.ipa"
  echo "==> downloading original CarMode IPA"
  curl -fL --retry 3 -o "$SRC_ZIP" \
    "https://raw.githubusercontent.com/tanzhiping01/CarMode/main/releases/CarMode-3.0-ios.ipa"
fi
ls -l "$SRC_ZIP"

# ------------------------------------------------------------- 2. build dylib
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
echo "==> SDK: $SDK"

SRC="$ROOT/ios/CarModeDLNA/CarModeDLNA.m"
DYLIB="$WORK/CarModeDLNA.dylib"

xcrun --sdk iphoneos clang \
  -arch arm64 \
  -dynamiclib \
  -fobjc-arc \
  -O2 \
  -miphoneos-version-min=16.4 \
  -isysroot "$SDK" \
  -framework Foundation \
  -framework UIKit \
  -framework VideoToolbox \
  -framework CoreMedia \
  -framework CoreVideo \
  -framework CoreGraphics \
  -framework QuartzCore \
  -Wl,-install_name,@executable_path/Frameworks/CarModeDLNA.dylib \
  -o "$DYLIB" \
  "$SRC"

echo "==> dylib built:"
ls -l "$DYLIB"
file "$DYLIB" || true

# ----------------------------------------------------------------- 3. unpack
echo "==> unpacking IPA"
rm -rf payload
unzip -q "$SRC_ZIP" -d payload
APP="payload/Payload/CarMode.app"
[ -d "$APP" ] || { echo "CarMode.app not found"; exit 1; }
rm -rf payload/__MACOSX

BIN="$APP/CarMode"
[ -f "$BIN" ] || { echo "CarMode binary not found"; exit 1; }

# --------------------------------------------------------------- 4. inject LC
echo "==> injecting LC_LOAD_DYLIB"
mkdir -p "$APP/Frameworks"
cp "$DYLIB" "$APP/Frameworks/CarModeDLNA.dylib"

PY=python3
"$PY" "$ROOT/ios/CarModeDLNA/inject_dylib.py" \
  "$BIN" \
  "@executable_path/Frameworks/CarModeDLNA.dylib"

"$PY" "$ROOT/ios/CarModeDLNA/verify_inject.py" "$BIN"

# --------------------------------------------------------------- 5. re-sign
echo "==> re-signing"
if ! command -v ldid >/dev/null 2>&1; then
  echo "ldid missing"; exit 1
fi

# Keep the original entitlements so local-network / bluetooth prompts stay valid.
if [ -f "$ROOT/ios/CarModeDLNA/CarMode.entitlements.plist" ]; then
  ENT="$ROOT/ios/CarModeDLNA/CarMode.entitlements.plist"
  ldid -S"$ENT" "$APP/Frameworks/CarModeDLNA.dylib"
else
  ldid -S "$APP/Frameworks/CarModeDLNA.dylib"
fi

# Every Mach-O inside the bundle must be signed ad-hoc for TrollStore to accept it.
find "$APP" -type f -perm -111 | while read -r f; do
  if file "$f" | grep -q "Mach-O"; then
    echo "    sign $(basename "$f")"
    if [ -f "$ROOT/ios/CarModeDLNA/CarMode.entitlements.plist" ]; then
      ldid -S"$ROOT/ios/CarModeDLNA/CarMode.entitlements.plist" "$f" || ldid -S "$f"
    else
      ldid -S "$f" || true
    fi
  fi
done

# ----------------------------------------------------------------- 6. pack
echo "==> packaging"
mkdir -p "$(dirname "$OUT")"
rm -f "$OUT"
( cd payload && zip -qry "$OUT" Payload )
echo "==> done: $OUT"
ls -l "$OUT"
shasum -a 256 "$OUT"
