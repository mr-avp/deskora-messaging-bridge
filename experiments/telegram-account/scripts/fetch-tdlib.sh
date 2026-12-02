#!/usr/bin/env bash
# Сборка закреплённых upstream-исходников для macOS arm64, без глобальной установки.
set -euo pipefail
umask 077

CACHE_DIR="${1:-${SPIKE_CACHE_DIR:-}}"
if [[ -z "$CACHE_DIR" || "$(uname -m)" != "arm64" ]]; then
  echo "usage (macOS arm64): $0 <cache-dir>" >&2
  exit 2
fi
mkdir -p "$CACHE_DIR"
CACHE_DIR="$(cd "$CACHE_DIR" && pwd -P)"

TD_COMMIT=e7ac61dd69409c31b3c8c7367b33b07eecce701f
TD_VERSION=1.8.71
TD_LAYER=234
TD_URL=https://github.com/tdlib/td.git
OSSL_VER=3.6.4
OSSL_SHA=9bffaa1ad1e07b354c21bd3324ec02fa15579f45a7d0494b3e74bc449b7333ef
OSSL_URL="https://github.com/openssl/openssl/releases/download/openssl-$OSSL_VER/openssl-$OSSL_VER.tar.gz"
JOBS=4
export MACOSX_DEPLOYMENT_TARGET=14.0

TD_SRC="$CACHE_DIR/upstream"
if [[ ! -d "$TD_SRC/.git" ]]; then
  git -C "$CACHE_DIR" init -q upstream
fi
if ! git -C "$TD_SRC" rev-parse --verify HEAD >/dev/null 2>&1; then
  git -C "$TD_SRC" fetch --depth 1 "$TD_URL" "$TD_COMMIT"
  git -C "$TD_SRC" checkout --detach FETCH_HEAD
fi
[[ "$(git -C "$TD_SRC" rev-parse HEAD)" == "$TD_COMMIT" ]]
[[ -z "$(git -C "$TD_SRC" status --porcelain --untracked-files=no)" ]]
grep -Eq "^project\\(TDLib VERSION ${TD_VERSION//./\\.} LANGUAGES" "$TD_SRC/CMakeLists.txt"
grep -Fq "MTPROTO_LAYER = $TD_LAYER;" "$TD_SRC/td/telegram/Version.h"

OSSL_ARCHIVE="$CACHE_DIR/openssl-$OSSL_VER.tar.gz"
OSSL_SRC="$CACHE_DIR/openssl-$OSSL_VER"
if [[ ! -f "$OSSL_ARCHIVE" ]]; then
  curl -fLSs --connect-timeout 20 --max-time 120 "$OSSL_URL" -o "$OSSL_ARCHIVE.download"
  mv "$OSSL_ARCHIVE.download" "$OSSL_ARCHIVE"
fi
printf '%s  %s\n' "$OSSL_SHA" "$OSSL_ARCHIVE" | shasum -a 256 -c
if [[ ! -d "$OSSL_SRC" ]]; then
  tar -xzf "$OSSL_ARCHIVE" -C "$CACHE_DIR"
fi
(
  cd "$OSSL_SRC"
  if [[ ! -f Makefile ]]; then
    ./Configure darwin64-arm64-cc no-shared no-tests no-apps
  fi
  make -j "$JOBS" build_libs
) >"$CACHE_DIR/openssl-build.log" 2>&1 || { tail -30 "$CACHE_DIR/openssl-build.log" >&2; exit 1; }

# gperf используется только во время генерации MIME-таблицы.
GPERF_URL=https://ftp.gnu.org/gnu/gperf/gperf-3.3.tar.gz
GPERF_SHA=fd87e0aba7e43ae054837afd6cd4db03a3f2693deb3619085e6ed9d8d9604ad8
GPERF_ARCHIVE="$CACHE_DIR/gperf-3.3.tar.gz"
GPERF_SRC="$CACHE_DIR/gperf-3.3"
if [[ ! -f "$GPERF_ARCHIVE" ]]; then
  curl -fLSs --connect-timeout 20 --max-time 90 "$GPERF_URL" -o "$GPERF_ARCHIVE.download"
  mv "$GPERF_ARCHIVE.download" "$GPERF_ARCHIVE"
fi
printf '%s  %s\n' "$GPERF_SHA" "$GPERF_ARCHIVE" | shasum -a 256 -c
if [[ ! -d "$GPERF_SRC" ]]; then
  tar -xzf "$GPERF_ARCHIVE" -C "$CACHE_DIR"
fi
(
  cd "$GPERF_SRC"
  if [[ ! -f Makefile ]]; then
    ./configure
  fi
  make -j "$JOBS"
) >"$CACHE_DIR/gperf-build.log" 2>&1 || { tail -30 "$CACHE_DIR/gperf-build.log" >&2; exit 1; }

# -O1 и отключённый LTO ограничивают время и память сборки.
TD_BUILD="$CACHE_DIR/tdlib-build"
PATH="$GPERF_SRC/src:$PATH" cmake -S "$TD_SRC" -B "$TD_BUILD" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_CXX_FLAGS_RELEASE="-O1 -DNDEBUG" \
  -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
  -DTD_ENABLE_LTO=OFF -DTDUTILS_MIME_TYPE=ON -DBUILD_TESTING=OFF \
  -DOPENSSL_USE_STATIC_LIBS=TRUE -DOPENSSL_ROOT_DIR="$OSSL_SRC" \
  -DOPENSSL_INCLUDE_DIR="$OSSL_SRC/include" \
  -DOPENSSL_SSL_LIBRARY="$OSSL_SRC/libssl.a" -DOPENSSL_CRYPTO_LIBRARY="$OSSL_SRC/libcrypto.a" \
  >"$CACHE_DIR/tdlib-configure.log" 2>&1 || { tail -30 "$CACHE_DIR/tdlib-configure.log" >&2; exit 1; }
cmake --build "$TD_BUILD" --target tdjson --parallel "$JOBS" \
  >"$CACHE_DIR/tdlib-build.log" 2>&1 || { tail -40 "$CACHE_DIR/tdlib-build.log" >&2; exit 1; }

TD_LIB="$CACHE_DIR/libtdjson.dylib"
cp "$TD_BUILD/libtdjson.dylib" "$TD_LIB"
install_name_tool -id @rpath/libtdjson.dylib "$TD_LIB"
codesign --force --sign - "$TD_LIB"
codesign --verify --strict "$TD_LIB"
[[ "$(lipo -archs "$TD_LIB")" == "arm64" ]]
# Статические OpenSSL и TDLib, системные dylib допускаются.
otool -L "$TD_LIB" | awk 'NR > 2 && $1 !~ /^\/usr\/lib\// && $1 !~ /^\/System\/Library\// { print; failed=1 } END { exit failed }'

TD_SHA="$(shasum -a 256 "$TD_LIB" | awk '{print $1}')"
python3 - "$CACHE_DIR" "$TD_LIB" "$TD_SHA" "$TD_URL" "$TD_COMMIT" "$TD_VERSION" "$TD_LAYER" "$OSSL_URL" "$OSSL_VER" "$OSSL_SHA" "$GPERF_URL" "$GPERF_SHA" <<'PY'
import json
import sys
from pathlib import Path

(cache, library, library_sha, td_url, commit, version, layer, openssl_url,
 openssl_version, openssl_sha, gperf_url, gperf_sha) = sys.argv[1:]
manifest = {
    "tdlib_library": library, "tdlib_sha256": library_sha, "tdlib_source": td_url,
    "tdlib_commit": commit, "tdlib_version": version, "mtproto_layer": int(layer),
    "openssl_source": openssl_url, "openssl_version": openssl_version, "openssl_sha256": openssl_sha,
    "gperf_source": gperf_url, "gperf_sha256": gperf_sha,
    "architecture": "arm64", "macos_deployment_target": "14.0",
}
Path(cache, "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
print(json.dumps(manifest, indent=2))
PY
