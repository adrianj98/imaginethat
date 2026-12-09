#!/bin/bash
# Builds build/libstable-diffusion.dylib: stable-diffusion.cpp (MIT) with the
# Metal backend, which runs the AI photo edits. The app loads it at run time
# and works without it, so nothing else in the build depends on this.
#
# The source is fetched at a pinned commit into build/sdcpp-src. Its C API
# changes between commits, so move the pin, CSDBridge/stable-diffusion.h and
# CSDBridge/sdbridge.c together. Needs cmake and git.
#
# SDCPP_SRC=/path/to/checkout uses an existing checkout of that commit.
set -euo pipefail

COMMIT=baf0da07f2366407f088f8af3b4bd1538d7c5393
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/libstable-diffusion.dylib"
STAMP="$ROOT/build/libstable-diffusion.commit"
SRC="${SDCPP_SRC:-$ROOT/build/sdcpp-src}"

if [ -f "$OUT" ] && [ "$(cat "$STAMP" 2>/dev/null)" = "$COMMIT" ]; then
    echo "libstable-diffusion.dylib is up to date ($COMMIT)"
    exit 0
fi
command -v cmake >/dev/null || { echo "cmake is needed (brew install cmake)" >&2; exit 1; }

mkdir -p "$ROOT/build"
if [ ! -d "$SRC/.git" ]; then
    git init -q "$SRC"
    git -C "$SRC" remote add origin https://github.com/leejet/stable-diffusion.cpp
fi
if [ "$(git -C "$SRC" rev-parse HEAD 2>/dev/null)" != "$COMMIT" ]; then
    git -C "$SRC" fetch -q --depth 1 origin "$COMMIT"
    git -C "$SRC" checkout -q FETCH_HEAD
fi
git -C "$SRC" submodule update -q --init --recursive --depth 1 ggml

BUILD="$ROOT/build/sdcpp-build"
cmake -S "$SRC" -B "$BUILD" -DCMAKE_BUILD_TYPE=Release \
    -DSD_METAL=ON -DSD_BUILD_SHARED_LIBS=ON -DSD_BUILD_EXAMPLES=OFF \
    -DSD_WEBP=OFF -DSD_WEBM=OFF -DSD_OPENSSL=OFF \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 >/dev/null
cmake --build "$BUILD" --config Release -j "${SDLIB_JOBS:-4}"

LIB="$(find "$BUILD" -name 'libstable-diffusion*.dylib' -type f | head -1)"
[ -n "$LIB" ] || { echo "the build produced no libstable-diffusion dylib" >&2; exit 1; }
cp "$LIB" "$OUT"
install_name_tool -id @rpath/libstable-diffusion.dylib "$OUT"
echo "$COMMIT" > "$STAMP"
echo "built $OUT"
