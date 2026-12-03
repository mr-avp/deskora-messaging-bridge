#!/usr/bin/env bash
# Единая сборка MessagingBridge + TDLib (account v2) в persistent output.
# Bundle ID: local.messaging-bridge. Не трогает dist/, установленное приложение и secrets.
set -euo pipefail
cd "$(dirname "$0")/.."

TD_CACHE="${TD_CACHE:-$HOME/.local/share/messaging-bridge-builds/deps/telegram-tdlib.e7ac61dd}"
TD_LIB="$TD_CACHE/libtdjson.dylib"
MANIFEST="$TD_CACHE/manifest.json"

[[ -f "$MANIFEST" && -f "$TD_LIB" ]] || { echo "ERROR: no prebuilt TDLib in $TD_CACHE" >&2; exit 2; }
EXPECTED_SHA="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["tdlib_sha256"])' "$MANIFEST")"
ACTUAL_SHA="$(shasum -a 256 "$TD_LIB" | awk '{print $1}')"
[[ "$ACTUAL_SHA" == "$EXPECTED_SHA" ]] || { echo "ERROR: libtdjson SHA mismatch" >&2; exit 1; }

OUT_ROOT="${1:-$HOME/.local/share/messaging-bridge-builds/outputs}"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$(printf '%04x' $((RANDOM % 65536)))"
OUT_DIR="$OUT_ROOT/messaging-bridge-unified-$STAMP"
APP="$OUT_DIR/MessagingBridge.app"
SCRATCH="$OUT_DIR/swiftpm-arm64"
[[ ! -e "$OUT_DIR" ]] || { echo "ERROR: $OUT_DIR exists" >&2; exit 2; }
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources"

# Bundle real, signed codecs; no runtime PATH or Homebrew dependencies.
scripts/build-sticker-tools.sh "${STICKER_TOOLS_BUILD_DIR:-$OUT_DIR/sticker-tools}" "$APP"

if LC_ALL=C grep -aFq '/.local/share/messaging-bridge-builds/' "$TD_LIB" 2>/dev/null || LC_ALL=C grep -aFq '/.hermes/cache/' "$TD_LIB" 2>/dev/null; then
  TD_BUILD="$OUT_DIR/tdlib-build"
  COMMIT="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["tdlib_commit"])' "$MANIFEST")"
  FLAGS="-ffile-prefix-map=$TD_CACHE/= -ffile-prefix-map=$(dirname "$TD_BUILD")/= -g0"
  OFFLINE='(version 1)(allow default)(deny network*)'
  sandbox-exec -p "$OFFLINE" cmake -G Ninja -S "$TD_CACHE/upstream" -B "$TD_BUILD" \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
    -DOPENSSL_ROOT_DIR="$TD_CACHE/openssl-3.6.4" -DOPENSSL_USE_STATIC_LIBS=TRUE \
    -DGPERF_EXECUTABLE="$TD_CACHE/gperf-3.3/src/gperf" -DTD_GIT_COMMIT_HASH="$COMMIT" \
    "-DCMAKE_C_FLAGS=$FLAGS" "-DCMAKE_CXX_FLAGS=$FLAGS"
  sandbox-exec -p "$OFFLINE" cmake --build "$TD_BUILD" --target tdjson -j 7
  TD_LIB="$TD_BUILD/libtdjson.dylib"
fi

echo "== Swift build (arm64) =="
swift build -c release --arch arm64 --scratch-path "$SCRATCH"
BIN_DIR="$(swift build -c release --arch arm64 --scratch-path "$SCRATCH" --show-bin-path)"
BIN="$BIN_DIR/MessagingBridge"
[[ "$(lipo -archs "$BIN")" == "arm64" ]] || { echo 'ERROR: Mach-O is not arm64' >&2; exit 1; }

echo "== Assemble bundle =="
cp "$BIN" "$APP/Contents/MacOS/MessagingBridge"
strip -S "$APP/Contents/MacOS/MessagingBridge"
RESOURCE_BUNDLE="MessagingBridge.app/Contents/Resources/MessagingBridge_MessagingBridge.bundle"
cp -R "$BIN_DIR/MessagingBridge_MessagingBridge.bundle" "$APP/Contents/Resources/"
LOCALIZATIONS="$RESOURCE_BUNDLE"
if [[ -d "$OUT_DIR/$RESOURCE_BUNDLE/Contents/Resources" ]]; then
  LOCALIZATIONS="$RESOURCE_BUNDLE/Contents/Resources"
fi
for lang in ru en; do
  plutil -lint "$OUT_DIR/$LOCALIZATIONS/$lang.lproj/Localizable.strings"
done
cp Resources/MessagingBridge.icns "$APP/Contents/Resources/MessagingBridge.icns"
cp Sources/MessagingBridge/Resources/TrayIcon.png "$APP/Contents/Resources/TrayIcon.png"

cp "$TD_LIB" "$APP/Contents/Frameworks/libtdjson.dylib"
chmod 644 "$APP/Contents/Frameworks/libtdjson.dylib"
strip -S "$APP/Contents/Frameworks/libtdjson.dylib"
install_name_tool -id @rpath/libtdjson.dylib "$APP/Contents/Frameworks/libtdjson.dylib"
codesign --force --sign - "$APP/Contents/Frameworks/libtdjson.dylib"

python3 - "$MANIFEST" "$APP/Contents/Resources/tdlib-build-manifest.json" "$APP/Contents/Frameworks/libtdjson.dylib" <<'PYTHON'
import hashlib, json, sys
with open(sys.argv[1]) as source:
    metadata = json.load(source)
metadata["tdlib_library"] = "Contents/Frameworks/libtdjson.dylib"
with open(sys.argv[3], "rb") as library:
    metadata["tdlib_sha256"] = hashlib.sha256(library.read()).hexdigest()
with open(sys.argv[2], "w") as output:
    json.dump(metadata, output, indent=2)
PYTHON

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.messaging-bridge</string>
<key>CFBundleName</key><string>Deskora Messaging Bridge</string>
<key>CFBundleDevelopmentRegion</key><string>ru</string>
<key>CFBundleDisplayName</key><string>Deskora Messaging Bridge</string>
<key>CFBundleExecutable</key><string>MessagingBridge</string>
<key>CFBundleIconFile</key><string>MessagingBridge</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>0.1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST

if LC_ALL=C grep -aFrq "/.local/share/messaging-bridge-builds/" "$APP" 2>/dev/null || LC_ALL=C grep -aFrq "/.hermes/cache/" "$APP" 2>/dev/null; then
  echo "ERROR: absolute cache path leaked into the app" >&2
  exit 1
fi

echo "== Sign + verify =="
codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP"
plutil -lint "$APP/Contents/Info.plist" >/dev/null
[[ "$(lipo -archs "$APP/Contents/MacOS/MessagingBridge")" == "arm64" ]]
[[ "$(lipo -archs "$APP/Contents/Frameworks/libtdjson.dylib")" == "arm64" ]]

swiftc experiments/telegram-account/Sources/TelegramAccountCore/*.swift \
  scripts/AccountBundleCheck.swift -o "$OUT_DIR/check-bundle"
"$OUT_DIR/check-bundle" "$APP"

(
  cd "$OUT_DIR"
  shasum -a 256 \
    "MessagingBridge.app/Contents/Info.plist" \
    "$LOCALIZATIONS/ru.lproj/Localizable.strings" \
    "$LOCALIZATIONS/en.lproj/Localizable.strings" \
    "MessagingBridge.app/Contents/MacOS/MessagingBridge" \
    "MessagingBridge.app/Contents/Frameworks/libtdjson.dylib" \
    "MessagingBridge.app/Contents/Helpers/StickerConverter" \
    "MessagingBridge.app/Contents/Helpers/StickerFFmpeg" \
    > artifacts.sha256
)
cat "$OUT_DIR/artifacts.sha256"
printf 'APP_PATH=%s\n' "$APP"
printf 'CHECKS_PATH=%s\n' "$OUT_DIR/artifacts.sha256"
