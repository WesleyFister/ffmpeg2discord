#!/usr/bin/env bash

set -eu
export GIT_TERMINAL_PROMPT=0

# Shared feature set + verification logic (REQUIRED_*, verify_ffmpeg, dirs).
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=scripts/deps-common.sh
source "$SCRIPT_DIR/deps-common.sh"

# Native build: run ffmpeg directly (no Wine), libs from FFMPEG_LIBDIR.
FFMPEG_PROBE=()

# --check mode: verify an already-built ffmpeg (e.g. the bundled one from
# build-appimage.sh) instead of building anything.
if [ "${1:-}" = "--check" ]; then
    if [ -z "${2:-}" ]; then
        echo "Usage: ${0##*/} --check <ffmpeg-binary> [library-dir]" >&2
        exit 2
    fi
    verify_ffmpeg "$2" "${3:-$(dirname "$2")/../lib}"
    echo "OK: $2 provides every encoder and muxer that src/encoder.py needs."
    exit 0
fi

deps_init_dirs "${1:-$PWD/tools}"

# Built first so its headers/pkgconfig files are in place for FFmpeg's configure.
echo "Compiling SVT-AV1 from source..."
git clone --depth 1 https://github.com/AOMediaCodec/SVT-AV1.git "$WORK_DIR/svtav1_src"
cmake -S "$WORK_DIR/svtav1_src" -B "$WORK_DIR/svtav1_build" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$DEPS_PREFIX" \
    -DBUILD_SHARED_LIBS=ON \
    -DSVT_AV1_LTO=ON \
    -DSVT_AV1_PGO=ON
cmake --build "$WORK_DIR/svtav1_build" -j"$(nproc)"
cmake --install "$WORK_DIR/svtav1_build"
rm -rf "$WORK_DIR/svtav1_src"

echo "Compiling FFmpeg from source..."
# Fall back to the GitHub mirror if git.ffmpeg.org is unreachable.
git clone --depth 1 https://git.ffmpeg.org/ffmpeg.git "$WORK_DIR/ffmpeg_src" ||
    git clone --depth 1 https://github.com/FFmpeg/FFmpeg.git "$WORK_DIR/ffmpeg_src"

# Minimal shared build: only the required encoders/muxers stay enabled (smaller
# binary), and --enable-shared/--disable-static so the libs can be bundled later.
cd "$WORK_DIR/ffmpeg_src"
./configure \
    --prefix="$WORK_DIR/ffmpeg-install" \
    --extra-cflags="-I$DEPS_PREFIX/include" \
    --extra-ldflags="-L$DEPS_PREFIX/lib" \
    --enable-gpl \
    --enable-shared \
    --disable-static \
    --enable-libx264 \
    --enable-libvpx \
    --enable-libopus \
    --enable-libsvtav1 \
    --enable-libdav1d \
    --enable-libwebp \
    --disable-encoders \
    --enable-encoder="$(configure_list "$REQUIRED_ENCODERS")" \
    --disable-muxers \
    --enable-muxer="$(configure_list "$REQUIRED_MUXERS")" \
    --disable-debug \
    --disable-doc \
    --disable-network \
    --disable-avdevice \
    --disable-hwaccels
make -j"$(nproc)"
make install

# Final layout: binaries in $TOOLS_DIR, shared libs in $DEPS_PREFIX/lib --
# the dir build-appimage.sh's DEP_SEARCH_PATHS points at.
mkdir -p "$DEPS_PREFIX/lib"
mv "$WORK_DIR/ffmpeg-install/bin/ffmpeg" "$TOOLS_DIR/ffmpeg"
mv "$WORK_DIR/ffmpeg-install/bin/ffprobe" "$TOOLS_DIR/ffprobe"
mv "$WORK_DIR/ffmpeg-install/lib/"*.so* "$DEPS_PREFIX/lib/"
chmod +x "$TOOLS_DIR/ffmpeg" "$TOOLS_DIR/ffprobe"
verify_ffmpeg "$TOOLS_DIR/ffmpeg" "$DEPS_PREFIX/lib"

echo "Built ffmpeg and ffprobe in $TOOLS_DIR (shared libraries in $DEPS_PREFIX/lib)."
