#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CACHE_DIR="${1:-${SPIKE_CACHE_DIR:-}}"
if [[ -z "$CACHE_DIR" || ! -f "$CACHE_DIR/manifest.json" ]]; then
  echo "Сначала scripts/fetch-tdlib.sh <cache-dir>" >&2
  exit 2
fi
FRAMEWORKS="$CACHE_DIR/TelegramAccountSpike.app/Contents/Frameworks"
TD_LIB="$FRAMEWORKS/libtdjson.dylib"
PINNED_TDLIB_VERSION="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["tdlib_version"])' "$CACHE_DIR/manifest.json")"
PINNED_TDLIB_COMMIT="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["tdlib_commit"])' "$CACHE_DIR/manifest.json")"
OFFLINE_SANDBOX=(/usr/bin/sandbox-exec
  -D "OLD_SUPPORT=$HOME/Library/Application Support/TelegramAccountSpike"
  -D "NEW_SUPPORT=$HOME/Library/Application Support/TelegramAccountSpike-v2"
  -p '(version 1) (allow default) (deny network*)
      (deny file-read* file-write* (subpath (param "OLD_SUPPORT")) (subpath (param "NEW_SUPPORT")))')
echo "== Тесты машины состояний и форм запросов (синтетические фикстуры) =="
swift test --jobs 4 --package-path "$ROOT" --scratch-path "$CACHE_DIR/swiftpm" 2>&1 | tee "$CACHE_DIR/tests.log"

echo "== Статические ограничения =="
"$ROOT/scripts/check-guards.sh" | tee "$CACHE_DIR/guards.log"

echo "== Offline-проба реального TDLib (execute + getOption версии и коммита, сетевой sandbox) =="
TDLIB_JSON_LIB="$TD_LIB" PINNED_TDLIB_VERSION="$PINNED_TDLIB_VERSION" PINNED_TDLIB_COMMIT="$PINNED_TDLIB_COMMIT" \
  "${OFFLINE_SANDBOX[@]}" "$CACHE_DIR/out/tdlib-probe" \
  > "$CACHE_DIR/probe.log" 2> "$CACHE_DIR/probe.stderr.log"
cat "$CACHE_DIR/probe.log"
for marker in PROBE_OK SHAPE_CHECK_OK CORRELATION_SHAPE_OK PHONE_SETTINGS_PARSE_OK LEGACY_REJECTED_OK LOG_SUPPRESSION_OK TYPED_FIELDS_OK STARTUP_UPDATE_OK GET_OPTION_RESPONSE_OK; do
  grep -q "$marker" "$CACHE_DIR/probe.log"
done
if [[ -s "$CACHE_DIR/probe.stderr.log" ]]; then
  echo "TEST_FAIL: stderr офлайн-пробы не пуст" >&2
  exit 1
fi
if grep -qE 'SYNTHETIC_PROBE_HASH_7C1|SYNTHETIC_PROBE_PASSWORD|SYNTHETIC_EMAIL_CODE|synthetic@example.invalid|SPIKE_VERSION_PROBE|SYNTHETIC_VERSION_EXTRA|SYNTHETIC_TEXT|\+10000000000' \
   "$CACHE_DIR/probe.log" "$CACHE_DIR/probe.stderr.log"; then
  echo "TEST_FAIL: синтетический секрет попал в вывод пробы" >&2
  exit 1
fi
echo "PROBE_STDERR_CLEAN: нативный лог пуст, синтетические значения в выводе отсутствуют"
echo "== Нативная инициализация (синтетическая БД, сетевой sandbox) =="
NATIVE_PROBE="$CACHE_DIR/out/tdlib-native-init"
NATIVE_DB="$(mktemp -d "$CACHE_DIR/native-db.XXXXXXXX")"
swiftc -j 4 -O -target arm64-apple-macosx14.0 "$ROOT"/Sources/TelegramAccountCore/*.swift \
  "$ROOT/Tests/NativeInitialization/main.swift" -o "$NATIVE_PROBE" \
  -Xlinker -rpath -Xlinker "$FRAMEWORKS"
"${OFFLINE_SANDBOX[@]}" "$NATIVE_PROBE" "$FRAMEWORKS/libtdjson.dylib" "$NATIVE_DB" \
  > "$CACHE_DIR/native-init.log" 2> "$CACHE_DIR/native-init.stderr.log"
if [[ -s "$CACHE_DIR/native-init.stderr.log" ]]; then
  echo "TEST_FAIL: stderr нативной пробы не пуст" >&2
  exit 1
fi
for marker in NATIVE_NETWORK_DENIED_OK NATIVE_REJECTED_400 NATIVE_INT32_OVERFLOW_REJECTED_400 NATIVE_NESTED_REJECTED_400 NATIVE_INIT_ACCEPTED NATIVE_INIT_OK; do
  grep -q "^$marker" "$CACHE_DIR/native-init.log"
done
if grep -qE 'SYNTHETIC_NATIVE_HASH|SYNTHETIC_BLOCKED_DB|SYNTHETIC_BLOCKED_BINLOG|SYNTHETIC DB' \
   "$CACHE_DIR/native-init.log" "$CACHE_DIR/native-init.stderr.log"; then
  echo "TEST_FAIL: синтетические данные попали в вывод нативной пробы" >&2
  exit 1
fi
cat "$CACHE_DIR/native-init.log"
echo "ALL_OK"
