#!/usr/bin/env bash
# Собирает только артефакты спайка в изолированном кэше. Не запускает приложение,
# не трогает корневой Package.swift, dist/ и исходники моста.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CACHE_DIR="${1:-${SPIKE_CACHE_DIR:-}}"
if [[ -z "$CACHE_DIR" || ! -f "$CACHE_DIR/manifest.json" ]]; then
  echo "Сначала запустите scripts/fetch-tdlib.sh <cache-dir>" >&2
  exit 2
fi
TD_LIB="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["tdlib_library"])' "$CACHE_DIR/manifest.json")"
EXPECTED_SHA="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["tdlib_sha256"])' "$CACHE_DIR/manifest.json")"
if [[ "$(shasum -a 256 "$TD_LIB" | awk '{print $1}')" != "$EXPECTED_SHA" ]]; then
  echo "SHA256 libtdjson не совпал с manifest.json" >&2
  exit 1
fi
OUT="$CACHE_DIR/out"
APP_NAME=TelegramAccountSpike.app
ARCHIVE="$CACHE_DIR/TelegramAccountSpike-arm64.zip"
if [[ -e "$CACHE_DIR/$APP_NAME" || -e "$ARCHIVE" ]]; then
  echo "Артефакт уже существует. Выберите новый кэш для новой сборки" >&2
  exit 2
fi
mkdir -p "$OUT"

SOURCES=("$ROOT"/Sources/TelegramAccountCore/*.swift)
TARGET="arm64-apple-macosx14.0"

echo "== Сборка offline-пробы =="
swiftc -j 4 -O -target "$TARGET" "${SOURCES[@]}" "$ROOT/Sources/tdlib-probe/main.swift" -o "$OUT/tdlib-probe"

echo "== Сборка GUI .app =="
STAGING="$(mktemp -d "$CACHE_DIR/bundle.XXXXXXXX")"
APP="$STAGING/$APP_NAME"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources"
cp "$TD_LIB" "$APP/Contents/Frameworks/libtdjson.dylib"
cp "$CACHE_DIR/upstream/LICENSE_1_0.txt" "$APP/Contents/Resources/TDLib-LICENSE.txt"
cp "$CACHE_DIR/openssl-3.6.4/LICENSE.txt" "$APP/Contents/Resources/OpenSSL-LICENSE.txt"
cp "$CACHE_DIR/manifest.json" "$APP/Contents/Resources/tdlib-build-manifest.json"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Telegram Account Spike</string>
  <key>CFBundleDisplayName</key><string>TDLib Account Spike</string>
  <key>CFBundleIdentifier</key><string>local.mr-avp.telegram-account-spike-v2</string>
  <key>CFBundleExecutable</key><string>TelegramAccountSpike</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.2</string>
  <key>CFBundleVersion</key><string>2</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><false/>
</dict>
</plist>
PLIST

swiftc -j 4 -O -parse-as-library -target "$TARGET" "${SOURCES[@]}" \
  "$ROOT/Sources/TelegramAccountApp/main.swift" \
  -o "$APP/Contents/MacOS/TelegramAccountSpike" \
  -framework SwiftUI -framework AppKit -framework Security \
  -Xlinker -rpath -Xlinker @executable_path/../Frameworks

codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP"
[[ "$(lipo -archs "$APP/Contents/MacOS/TelegramAccountSpike")" == "arm64" ]]
mv "$APP" "$CACHE_DIR/$APP_NAME"
APP="$CACHE_DIR/$APP_NAME"
rmdir "$STAGING"
ditto -c -k --keepParent "$APP" "$ARCHIVE"

echo "== Контрольные суммы =="
shasum -a 256 "$ARCHIVE" "$OUT/tdlib-probe" "$APP/Contents/MacOS/TelegramAccountSpike" \
  "$APP/Contents/Frameworks/libtdjson.dylib" | tee "$CACHE_DIR/artifacts.sha256"
echo "APP_PATH=$APP"
echo "ARCHIVE_PATH=$ARCHIVE"
echo "PROBE_PATH=$OUT/tdlib-probe"
