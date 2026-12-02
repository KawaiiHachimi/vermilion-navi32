#!/bin/sh
# SPDX-License-Identifier: MIT
# Run the production Metal entry points on an Intel Mac with NMXAccel.
set -eu
case "${1:-}" in
    -h|--help) echo "usage: $0 [path/to/NVMTLDriver.bundle]"; exit 0 ;;
esac
[ "$#" -le 1 ] || { echo "usage: $0 [path/to/NVMTLDriver.bundle]" >&2; exit 2; }
root=$(cd "$(dirname "$0")/../.." && pwd)
bundle=${1:-/Library/GPUBundles/NVMTLDriver.bundle}
plugin=$(cd "$bundle/Contents/MacOS" && pwd)/NVMTLDriver
[ -x "$plugin" ] || { echo "cannot find the bundle executable: $plugin" >&2; exit 2; }
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
src=$root/tests/plugin
include=$root/src/metal-plugin

xcrun clang -O2 -I "$include" "$src/test_copy_compat.c" -o "$work/check"
"$work/check"
xcrun clang -arch x86_64 -O2 -I "$include" "$src/test_msaa_transfers.c" -o "$work/check"
"$work/check" "$plugin"

for source in "$src"/*.m; do
    set -- -framework Foundation -framework Metal -framework IOKit
    case "${source##*/}" in
        test_drawable_metadata.m) set -- "$@" -framework IOSurface -framework CoreImage -framework QuartzCore -framework CoreGraphics ;;
    esac
    echo "== ${source##*/}"
    xcrun clang -arch x86_64 -mmacosx-version-min=26.0 -O2 -fobjc-arc "$source" "$@" -o "$work/check"
    "$work/check" "$plugin"
done
echo "Metal regression tests passed"
