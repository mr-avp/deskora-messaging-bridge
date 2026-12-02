#!/bin/bash
# Build the app's offline arm64 sticker decoder from pinned upstream sources.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="${1:?pass the build directory}"
APP="${2:-}"
if [[ -n "$APP" ]]; then APP="$(cd "$APP" && pwd -P)"; fi
mkdir -p "$OUTPUT"
cd "$OUTPUT"
OUTPUT="$PWD"
SOURCES="$OUTPUT/sources"
TOOLS="$OUTPUT/tools"
mkdir -p "$SOURCES" "$TOOLS"

source_archive() {
  local name="$1" url="$2" sha="$3" archive="$SOURCES/$1.tar${4}"
  if [[ ! -f "$archive" ]]; then
    curl -fsSL --proto '=https' --proto-redir '=https' "$url" -o "$archive.part"
    mv "$archive.part" "$archive"
  fi
  printf '%s  %s\n' "$sha" "$archive" | shasum -a 256 -c -
  if [[ ! -d "$SOURCES/$name" ]]; then
    mkdir "$SOURCES/$name.extract"
    tar -xf "$archive" -C "$SOURCES/$name.extract" --strip-components=1
    mv "$SOURCES/$name.extract" "$SOURCES/$name"
  fi
}

source_archive ffmpeg https://ffmpeg.org/releases/ffmpeg-8.1.1.tar.xz \
  b6863adde98898f42602017462871b5f6333e65aec803fdd7a6308639c52edf3 .xz
source_archive libvpx https://codeload.github.com/webmproject/libvpx/tar.gz/d168454ecd099805c675d4a98c66f4891373302a \
  5f6519823db1cc67fba023dc5dcf33abcd3fbab65d7e3c6f1d8ff00917a8c1c6 .gz
source_archive libwebp https://codeload.github.com/webmproject/libwebp/tar.gz/4fa21912338357f89e4fd51cf2368325b59e9bd9 \
  923f3382a47a2af185c3240c954cf004428b237bd7317413a95146d01eb4b94b .gz
source_archive rlottie https://codeload.github.com/Samsung/rlottie/tar.gz/ea06d2f29ba01b8d06c00a838d107f5e484ae59b \
  a89e071a3455ccbf8f61af67aad0657259ae9aabdf3afe3a0670954370cdd37a .gz

export MACOSX_DEPLOYMENT_TARGET=14.0
JOBS="${STICKER_BUILD_JOBS:-6}"
cmake_flags=(-G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64
             -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DBUILD_SHARED_LIBS=OFF)
cmake -S "$SOURCES/rlottie" -B "$OUTPUT/rlottie" "${cmake_flags[@]}" \
  -DCMAKE_CXX_FLAGS=-U__ARM_NEON__ -DLOTTIE_MODULE=OFF -DLOTTIE_THREAD=OFF -DLOTTIE_CACHE=OFF
cmake -S "$SOURCES/libwebp" -B "$OUTPUT/libwebp" "${cmake_flags[@]}" \
  -DWEBP_BUILD_ANIM_UTILS=OFF -DWEBP_BUILD_CWEBP=OFF -DWEBP_BUILD_DWEBP=OFF \
  -DWEBP_BUILD_GIF2WEBP=OFF -DWEBP_BUILD_IMG2WEBP=OFF -DWEBP_BUILD_VWEBP=OFF \
  -DWEBP_BUILD_WEBPINFO=OFF -DWEBP_BUILD_LIBWEBPMUX=OFF -DWEBP_BUILD_WEBPMUX=OFF \
  -DWEBP_BUILD_EXTRAS=OFF -DWEBP_USE_THREAD=OFF
cmake --build "$OUTPUT/rlottie" --target rlottie -j "$JOBS" &
rlottie_pid=$!
cmake --build "$OUTPUT/libwebp" --target webpdemux -j "$JOBS" &
webp_pid=$!
mkdir -p "$OUTPUT/libvpx" "$OUTPUT/ffmpeg"
(
  cd "$OUTPUT/libvpx"
  "$SOURCES/libvpx/configure" --target=arm64-darwin20-gcc --prefix=../prefix \
    --disable-examples --disable-tools --disable-unit-tests --disable-docs \
    --disable-vp8 --disable-vp9-encoder --disable-webm-io --size-limit=512x512
  make -j "$JOBS"
  make install
)
(
  cd "$OUTPUT/ffmpeg"
  ../sources/ffmpeg/configure \
    --disable-autodetect --disable-everything --disable-network --disable-doc --disable-debug \
    --disable-ffplay --disable-ffprobe --disable-avdevice \
    --enable-static --disable-shared --enable-libvpx --enable-decoder=libvpx_vp9 \
    --enable-encoder=gif --enable-demuxer=matroska --enable-muxer=gif --enable-protocol=file \
    --enable-filter=format,fps,scale,split,palettegen,paletteuse,trim,setpts \
    --extra-cflags="-I../prefix/include -g0" --extra-ldflags="-L../prefix/lib" \
    --extra-version=bridge --disable-version-tracking
  rm -f ffmpeg ffmpeg_g
  make -j "$JOBS" ffmpeg
  cp ffmpeg "$TOOLS/StickerFFmpeg"
)
wait "$rlottie_pid"
wait "$webp_pid"

xcrun clang++ -arch arm64 -std=c++17 -O2 -fobjc-arc \
  -I"$SOURCES/rlottie/inc" -I"$SOURCES/libwebp/src" "$ROOT/scripts/StickerConverter.mm" \
  "$OUTPUT/rlottie/librlottie.a" "$OUTPUT/libwebp/libwebpdemux.a" \
  "$OUTPUT/libwebp/libwebp.a" "$OUTPUT/libwebp/libsharpyuv.a" \
  -framework Foundation -framework CoreGraphics -framework ImageIO -lz -o "$TOOLS/StickerConverter"
for tool in "$TOOLS/StickerConverter" "$TOOLS/StickerFFmpeg"; do
  strip -S "$tool"
  [[ "$(lipo -archs "$tool")" == arm64 ]]
done

if [[ -n "$APP" ]]; then
  HELPERS="$APP/Contents/Helpers"
  LICENSES="$APP/Contents/Resources/StickerLicenses"
  mkdir -p "$HELPERS" "$LICENSES"/{ffmpeg,libvpx,libwebp,rlottie}
  cp "$TOOLS"/Sticker{Converter,FFmpeg} "$HELPERS/"
  cp "$SOURCES/ffmpeg/COPYING.LGPLv2.1" "$LICENSES/ffmpeg/"
  cp "$SOURCES/libvpx"/{LICENSE,PATENTS} "$LICENSES/libvpx/"
  cp "$SOURCES/libwebp"/{COPYING,PATENTS} "$LICENSES/libwebp/"
  cp "$SOURCES/rlottie/COPYING" "$SOURCES/rlottie"/licenses/* "$LICENSES/rlottie/"
  cp "$ROOT/docs/STICKER_CONVERTER.md" "$LICENSES/README.md"
  mkdir -p "$LICENSES/source"/{docs,scripts}
  cp "$ROOT/docs/STICKER_CONVERTER.md" "$LICENSES/source/docs/"
  cp "$ROOT/scripts/"{build-sticker-tools.sh,StickerConverter.mm} "$LICENSES/source/scripts/"
  for tool in "$HELPERS"/Sticker{Converter,FFmpeg}; do
    codesign --force --sign - "$tool"
  done
fi
