#!/bin/sh
# SPDX-License-Identifier: MIT
# Builds VermilionTrust.kext natively on macOS with the Command Line Tools.
# Usage: ./build.sh <MacKernelSDK> <Lilu.kext from a DEBUG release (its Contents/Resources holds the SDK)>
# phxtrust_list.inc must exist (./gen_list.sh).
set -eu
MKSDK=${1:?usage: build.sh <MacKernelSDK> <Lilu DEBUG kext>}
LILU=${2:?usage: build.sh <MacKernelSDK> <Lilu DEBUG kext>}/Contents/Resources
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
BUILD=${TRUST_BUILD_DIR:-$HERE/build}
OUT="$BUILD/VermilionTrust.kext"
VER=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$HERE/Info.plist")
[ -f "$LILU/Headers/kern_api.hpp" ] || { echo "no Lilu SDK in $LILU" >&2; exit 1; }
set -- -arch x86_64 -mmacosx-version-min=11.0 -mkernel -fno-builtin -fno-common -nostdinc \
  -I"$MKSDK/Headers" -I"$LILU" -DKERNEL -DKERNEL_PRIVATE -DDRIVER_PRIVATE -DAPPLE -DNeXT -Os -Wall \
  "-ffile-prefix-map=$ROOT=/vermilion" "-fdebug-prefix-map=$ROOT=/vermilion" \
  "-ffile-prefix-map=$HOME=/build" "-fdebug-prefix-map=$HOME=/build" \
  -DPRODUCT_NAME=VermilionTrust "-DMODULE_VERSION=$VER"
if [ ! -f "$HERE/phxtrust_list.inc" ]; then
    [ -n "${TRUST_INCLUDE_DIR:-}" ] && [ -f "$TRUST_INCLUDE_DIR/phxtrust_list.inc" ] || {
        echo "missing phxtrust_list.inc: run ./gen_list.sh" >&2; exit 1;
    }
    set -- "$@" -iquote "$TRUST_INCLUDE_DIR"
fi
mkdir -p "$OUT/Contents/MacOS"
clang -x c "$@" -c "$HERE/kmod_info.c" -o "$BUILD/kmod_info.o"
set -- "$@" -std=c++17 -fapple-kext -fno-rtti -fno-exceptions -Wno-unused-function
clang++ "$@" -c "$LILU/Library/plugin_start.cpp" -o "$BUILD/plugin_start.o"
clang++ "$@" -c "$HERE/VermilionTrust.cpp" -o "$BUILD/VermilionTrust.o"
clang++ -arch x86_64 -mmacosx-version-min=11.0 -nostdlib -Xlinker -kext \
  -L"$MKSDK/Library/x86_64" -lkmod -lcc_kext \
  "$BUILD/kmod_info.o" "$BUILD/plugin_start.o" "$BUILD/VermilionTrust.o" \
  -o "$OUT/Contents/MacOS/VermilionTrust"
cp "$HERE/Info.plist" "$OUT/Contents/Info.plist"
echo "built $OUT ($VER)"
