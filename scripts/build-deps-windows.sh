#!/usr/bin/env bash

set -eu
export GIT_TERMINAL_PROMPT=0

# Produce the Windows command line tools the app needs: ffmpeg.exe, ffprobe.exe
# and jpegoptim.exe.
#
# Like scripts/build-deps.sh this only compiles SVT-AV1 from source (it is the
# heavy AV1 encoder and benefits from LTO); every other codec (x264, libvpx,
# opus, dav1d, libwebp) is taken as a prebuilt STATIC mingw-w64 library from
# MSYS2 rather than rebuilt. FFmpeg itself is built SHARED (--enable-shared) so
# ffmpeg.exe and ffprobe.exe load the same avcodec/avformat/... DLLs instead of
# each embedding a duplicate copy. Only the encoders/muxers the app uses are
# enabled to keep the DLLs small. The exes + FFmpeg DLLs are bundled into the
# app by scripts/build-windows.ps1
# (tools/ inside _internal, the PyInstaller onedir base dir).
#
# Must run on Linux with the mingw-w64 toolchain + zstd (see .devops/Dockerfile.wine).

# Shared feature set + verification logic (REQUIRED_*, verify_ffmpeg, dirs).
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=scripts/deps-common.sh
source "$SCRIPT_DIR/deps-common.sh"

# Windows build: launch ffmpeg.exe through Wine (it's a console app, no Xvfb).
FFMPEG_PROBE=(wine)

# Prebuilt static libraries pulled from MSYS2 (mingw64 repo). Note the x264 library/headers/.pc
# live in the "libx264" package (the "x264" package is just the CLI executable).
MSYS2_MIRROR="https://mirror.msys2.org/mingw/mingw64"
MSYS2_PACKAGES="libx264 libvpx opus dav1d libwebp"

# pkg-config modules that must resolve after extraction (single source of truth;
# used by both the existence check and the diagnostics dump below). These are
# the .pc names, which differ from the MSYS2 package names above.
REQUIRED_PC_MODULES=(x264 vpx opus dav1d libwebp)

# Pinned jpegoptim release (official Windows build).
JPEGOPTIM_VERSION="1.5.6"
JPEGOPTIM_URL="https://github.com/tjko/jpegoptim/releases/download/v${JPEGOPTIM_VERSION}/jpegoptim-${JPEGOPTIM_VERSION}-x64-windows.zip"

CROSS="x86_64-w64-mingw32-"

deps_init_dirs "${1:-$PWD/tools}"
FFMPEG_INSTALL="$TOOLS_DIR/ffmpeg-install"
mkdir -p "$DEPS_PREFIX"
MSYS2_LISTING="$WORK_DIR/msys2-listing.html"

# Fetch the newest MSYS2 mingw64 package for $1 and extract it
# (static libs, headers and .pc files) into $DEPS_PREFIX.
msys2_fetch() {
    local pkg="$1"
    local file

    file=$(grep -oE "mingw-w64-x86_64-${pkg}-[0-9][^\"]*\.pkg\.tar\.zst" "$MSYS2_LISTING" | sort -V | tail -n1)
    if [ -z "$file" ]; then
        echo "ERROR: could not find an MSYS2 package for '$pkg'." >&2
        exit 1
    fi

    echo "Fetching prebuilt MSYS2 lib: $file"
    curl -fsSL -o "$WORK_DIR/$file" "$MSYS2_MIRROR/$file"
    # MSYS2 archives are rooted at mingw64/; strip it into $DEPS_PREFIX.
    tar --zstd -xf "$WORK_DIR/$file" -C "$DEPS_PREFIX" --strip-components=1
    rm -f "$WORK_DIR/$file"
}

# Prebuilt static codec libraries (everything except SVT-AV1)
echo "Fetching MSYS2 package listing..."
curl -fsSL -o "$MSYS2_LISTING" "$MSYS2_MIRROR/"
for pkg in $MSYS2_PACKAGES; do
    msys2_fetch "$pkg"
done

# The MSYS2 .pc files hardcode prefix=/mingw64; repoint them at $DEPS_PREFIX so
# pkg-config (and FFmpeg's configure) resolve our extracted tree.
find "$DEPS_PREFIX" -name '*.pc' -exec sed -i "s#prefix=/mingw64#prefix=$DEPS_PREFIX#g" {} +

# Fail early (with a clear message) if any required module is still missing.
for pc in "${REQUIRED_PC_MODULES[@]}"; do
    if ! pkg-config --exists "$pc"; then
        echo "ERROR: required pkg-config module '$pc' not found under $DEPS_PREFIX." >&2
        echo "The MSYS2 package layout may have changed; check MSYS2_PACKAGES." >&2
        exit 1
    fi
done

# We link statically, so drop the MSYS2 import libraries (*.dll.a). Otherwise
# the mingw linker prefers them over the real static archives (*.a) and the
# FFmpeg configure link test fails (e.g. "dav1d not found").
find "$DEPS_PREFIX/lib" -name '*.dll.a' -delete

# Diagnostics: show exactly what FFmpeg's pkg-config based detection will see.
echo "pkg-config diagnostics"
echo "PKG_CONFIG_PATH=$PKG_CONFIG_PATH"
pkg-config --version
for pc in "${REQUIRED_PC_MODULES[@]}"; do
    printf '  %s: ' "$pc"
    pkg-config --exists --print-errors "$pc" && echo OK || echo FAIL
done
echo "  dav1d cflags/libs: $(pkg-config --cflags --libs dav1d)"

# Directly reproduce FFmpeg's dav1d compile+link test so any error is visible.
cat > "$WORK_DIR/dav1d_probe.c" <<'EOF'
#include <dav1d/dav1d.h>
int main(void) { dav1d_version(); return 0; }
EOF
echo "dav1d compile+link probe"
# shellcheck disable=SC2046  # intentional: split pkg-config flags into args
if ${CROSS}gcc "$WORK_DIR/dav1d_probe.c" \
        $(pkg-config --cflags --static dav1d) \
        $(pkg-config --libs --static dav1d) \
        -o "$WORK_DIR/dav1d_probe.exe"; then
    echo "  dav1d probe: OK"
else
    echo "  dav1d probe: FAILED (see errors above)"
fi

# SVT-AV1 (the only codec built from source, LTO optimized)
echo "Cross-compiling SVT-AV1 for Windows..."
git clone --depth 1 https://github.com/AOMediaCodec/SVT-AV1.git "$WORK_DIR/svtav1_src"
cmake -S "$WORK_DIR/svtav1_src" -B "$WORK_DIR/svtav1_build" \
    -DCMAKE_SYSTEM_NAME=Windows \
    -DCMAKE_C_COMPILER="${CROSS}gcc" \
    -DCMAKE_CXX_COMPILER="${CROSS}g++" \
    -DCMAKE_RC_COMPILER="${CROSS}windres" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$DEPS_PREFIX" \
    -DBUILD_SHARED_LIBS=OFF \
    -DSVT_AV1_LTO=ON \
    -DSVT_AV1_PGO=OFF \
    -DBUILD_TESTING=OFF
cmake --build "$WORK_DIR/svtav1_build" -j"$(nproc)"
cmake --install "$WORK_DIR/svtav1_build"
rm -rf "$WORK_DIR/svtav1_src"

# FFmpeg (slim, static)
echo "Cross-compiling FFmpeg for Windows..."
git clone --depth 1 https://git.ffmpeg.org/ffmpeg.git "$WORK_DIR/ffmpeg_src" ||
    git clone --depth 1 https://github.com/FFmpeg/FFmpeg.git "$WORK_DIR/ffmpeg_src"
cd "$WORK_DIR/ffmpeg_src"
# Shared build so ffmpeg.exe/ffprobe.exe load one copy of the FFmpeg DLLs; only
# the encoders/muxers the app uses are enabled to keep them small. Gotchas:
#   --pkg-config=pkg-config: --cross-prefix otherwise looks for a missing
#     x86_64-w64-mingw32-pkg-config and silently disables all detection.
#   --pkg-config-flags=--static: codec libs are static, so pkg-config must emit
#     their private deps too (e.g. libwebp needs -lsharpyuv).
#   --defsym ftime64=_ftime64: UCRT-built x264 refs ftime64, Debian mingw msvcrt
#     has _ftime64.
#   -static-libgcc/-static-libstdc++ fold the gcc/g++ runtimes into the DLLs;
#     libwinpthread stays dynamic and is bundled below.
if ! ./configure \
    --cross-prefix="$CROSS" \
    --arch=x86_64 \
    --target-os=mingw32 \
    --prefix="$FFMPEG_INSTALL" \
    --extra-cflags="-I$DEPS_PREFIX/include" \
    --extra-ldflags="-L$DEPS_PREFIX/lib -Wl,--defsym,ftime64=_ftime64" \
    --extra-libs="-static-libgcc -static-libstdc++ -lstdc++ -lwinpthread -lm" \
    --pkg-config=pkg-config \
    --pkg-config-flags="--static" \
    --enable-gpl \
    --enable-shared --disable-static \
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
    --disable-ffplay \
    --disable-debug \
    --disable-doc \
    --disable-network \
    --disable-avdevice \
    --disable-hwaccels; then
    echo "ERROR: FFmpeg configure failed. Last config.log entries:" >&2
    tail -n 80 ffbuild/config.log 1>&2 || true
    exit 1
fi
make -j"$(nproc)"
make install

# Leave the build dir before deleting it (otherwise getcwd() fails and Wine
# cannot start for the verify step below).
cd "$TOOLS_DIR"

# Final layout: the exes plus the shared FFmpeg DLLs they load (avcodec, ...).
cp "$FFMPEG_INSTALL/bin/ffmpeg.exe"  "$TOOLS_DIR/ffmpeg.exe"
cp "$FFMPEG_INSTALL/bin/ffprobe.exe" "$TOOLS_DIR/ffprobe.exe"
cp "$FFMPEG_INSTALL/bin/"*.dll "$TOOLS_DIR/"

# The shared FFmpeg DLLs import libwinpthread-1.dll (FFmpeg's build adds
# -lwinpthread itself, so it stays dynamic). Bundle it next to the FFmpeg DLLs so
# both the Wine verify below and the shipped app can resolve it.
WINPTHREAD_DLL="$("${CROSS}gcc" -print-file-name=libwinpthread-1.dll)"
if [ ! -f "$WINPTHREAD_DLL" ]; then
    WINPTHREAD_DLL="$(find /usr/x86_64-w64-mingw32 /usr/lib/gcc -name 'libwinpthread-1.dll' 2>/dev/null | head -n1)"
fi
if [ -f "$WINPTHREAD_DLL" ]; then
    cp "$WINPTHREAD_DLL" "$TOOLS_DIR/"
    echo "Bundled libwinpthread-1.dll from $WINPTHREAD_DLL"
else
    echo "ERROR: could not locate libwinpthread-1.dll to bundle." >&2
    exit 1
fi
rm -rf "$WORK_DIR/ffmpeg_src"

# Strip debug/symbol data from the binaries we built (not the downloaded
# jpegoptim.exe) to shrink the bundled app. --strip-unneeded keeps the
# dynamic symbols the Windows loader needs, so the DLLs still load.
echo "Stripping ffmpeg.exe, ffprobe.exe and the FFmpeg DLLs..."
for f in "$TOOLS_DIR/ffmpeg.exe" "$TOOLS_DIR/ffprobe.exe" "$TOOLS_DIR"/*.dll; do
    "${CROSS}strip" --strip-unneeded "$f" 2>/dev/null || true
done

# jpegoptim.exe (official Windows release)
echo "Downloading jpegoptim ${JPEGOPTIM_VERSION} for Windows..."
curl -fsSL -o "$WORK_DIR/jpegoptim.zip" "$JPEGOPTIM_URL"
unzip -o "$WORK_DIR/jpegoptim.zip" -d "$WORK_DIR/jpegoptim"
JPEGOPTIM_EXE="$(find "$WORK_DIR/jpegoptim" -type f -iname 'jpegoptim.exe' | head -n1)"
if [ -z "$JPEGOPTIM_EXE" ]; then
    echo "ERROR: jpegoptim.exe not found in the downloaded archive." >&2
    exit 1
fi
cp "$JPEGOPTIM_EXE" "$TOOLS_DIR/jpegoptim.exe"

# Smoke-test ffmpeg.exe under Wine before the full feature check. Fatal: if the
# exe cannot start (e.g. a missing runtime DLL) the build is broken, so print the
# loader diagnostics and abort instead of failing later with a vague error.
echo "Smoke-testing ffmpeg.exe under Wine..."
if ! wine "$TOOLS_DIR/ffmpeg.exe" -version >/dev/null 2>&1; then
    echo "ERROR: ffmpeg.exe failed to start under Wine. DLL load diagnostics:" >&2
    WINEDEBUG=+loaddll wine "$TOOLS_DIR/ffmpeg.exe" -version 2>&1 \
        | grep -iE 'err:|not found|fail|missing' | head -n 40 >&2 || true
    exit 1
fi

# Verify the ffmpeg.exe we just built provides everything needed
verify_ffmpeg "$TOOLS_DIR/ffmpeg.exe"

echo "Built ffmpeg.exe, ffprobe.exe and jpegoptim.exe in $TOOLS_DIR."
