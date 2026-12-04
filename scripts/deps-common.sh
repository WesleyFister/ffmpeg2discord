#!/usr/bin/env bash
# Shared helpers for the build-deps scripts. Source this file; do not execute it.
#
# It is the single source of truth for the required FFmpeg feature set and for
# the feature-verification logic, so build-deps.sh (native/Linux) and
# build-deps-windows.sh (cross/Wine) cannot drift apart.
#
# A sourcing script must, before calling verify_ffmpeg:
#   - set FFMPEG_PROBE to an array describing how to launch the binary
#     (empty for native, e.g. (wine) for the Windows build), and
#   - optionally set FFMPEG_LIBDIR to the directory holding ffmpeg's shared libs.
#
# verify_ffmpeg itself takes the ffmpeg binary as $1 and an optional library
# dir as $2 (which, when given, overrides FFMPEG_LIBDIR).

# Exact feature set the app needs (must match src/encoder.py).
# verify_ffmpeg fails the build if the finished ffmpeg can't provide any of it.
REQUIRED_ENCODERS="libx264 libvpx-vp9 libsvtav1 libopus aac mjpeg libwebp libwebp_anim"
REQUIRED_MUXERS="mp4 matroska webm ogg webp image2 image2pipe"

# "libvpx-vp9 libwebp_anim" -> "libvpx_vp9,libwebp_anim": the comma/underscore
# list form ./configure's --enable-encoder/--enable-muxer expect.
configure_list() {
    printf '%s' "$1" | tr ' -' ',_'
}

FFMPEG_BIN=""
FFMPEG_LIBDIR=""
FFMPEG_PROBE=()
missing=""

# Lay out TOOLS_DIR/DEPS_PREFIX/WORK_DIR and export PKG_CONFIG_PATH.
# $1 is the tools dir (defaults to $PWD/tools), matching the build scripts' "$1".
deps_init_dirs() {
    TOOLS_DIR="${1:-$PWD/tools}"
    mkdir -p "$TOOLS_DIR"
    TOOLS_DIR="$(cd "$TOOLS_DIR" && pwd)"

    DEPS_PREFIX="$TOOLS_DIR/deps"

    WORK_DIR="$(mktemp -d)"
    trap 'rm -rf "$WORK_DIR"' EXIT

    export PKG_CONFIG_PATH="$DEPS_PREFIX/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
}

# Note every name from the list in "${@:2}" that `ffmpeg $flag` doesn't offer.
check_available() {
    local flag=$1
    local name
    local list

    # FFMPEG_PROBE is empty for native runs and e.g. (wine) for the Windows
    # build; the ${arr[@]+...} guard keeps `set -u` happy on older bash.
    list=$(LD_LIBRARY_PATH="${FFMPEG_LIBDIR:-}" \
        ${FFMPEG_PROBE[@]+"${FFMPEG_PROBE[@]}"} \
        "$FFMPEG_BIN" -hide_banner "$flag" 2>/dev/null |
        awk '{print $2}')

    if [ -z "$list" ]; then
        echo "ERROR: '${FFMPEG_PROBE[*]} $FFMPEG_BIN $flag' produced no output, so the check cannot run." >&2
        if [ -n "${FFMPEG_LIBDIR:-}" ]; then
            echo "$FFMPEG_BIN cannot load its libraries from $FFMPEG_LIBDIR." >&2
        fi
        exit 1
    fi

    for name in "${@:2}"; do
        if ! printf '%s\n' "$list" | grep -qw -- "$name"; then
            missing="$missing $name"
        fi
    done
}

# Run the availability checks against the ffmpeg at $1 (libs loaded from $2, or
# FFMPEG_LIBDIR if $2 is omitted) and exit nonzero if anything required is missing.
verify_ffmpeg() {
    FFMPEG_BIN=$1
    FFMPEG_LIBDIR="${2:-${FFMPEG_LIBDIR:-}}"
    missing=""

    # shellcheck disable=SC2086
    check_available -encoders $REQUIRED_ENCODERS
    # shellcheck disable=SC2086
    check_available -muxers $REQUIRED_MUXERS

    if [ -n "$missing" ]; then
        echo "ERROR: $FFMPEG_BIN is missing:$missing" >&2
        echo "Compare REQUIRED_ENCODERS/REQUIRED_MUXERS in scripts/deps-common.sh with src/encoder.py." >&2
        exit 1
    fi
}
