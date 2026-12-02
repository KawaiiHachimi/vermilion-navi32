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
gpu_check="$work/check"
if [ "${METAL_TEST_QUALIFIED:-0}" = 1 ]; then
    gpu_check="$work/metaltest"
    case ",$(sysctl -n debug.phxbo_vram_proc)," in
        *,metaltest,*) ;;
        *) echo "metaltest is outside the active VRAM placement list" >&2; exit 1 ;;
    esac
    sysctl -n debug.phxbo_vram_stat | grep -Eq '^mode=1 .*selftest=1 broken=0$' || {
        echo "VRAM placement is not qualified on this boot" >&2; exit 1;
    }
fi

for source in "$src/test_copy_compat.c" "$src/test_pool_range.c"; do
    xcrun clang -O2 -I "$include" "$source" -o "$work/check"
    "$work/check"
done
xcrun clang -arch x86_64 -O2 -I "$include" "$src/test_msaa_transfers.c" -o "$gpu_check"
"$gpu_check" "$plugin"

for source in "$src"/*.m; do
    set -- -framework Foundation -framework Metal -framework IOKit
    case "${source##*/}" in
        test_drawable_metadata.m) set -- "$@" -framework IOSurface -framework CoreImage -framework QuartzCore -framework CoreGraphics ;;
    esac
    echo "== ${source##*/}"
    xcrun clang -arch x86_64 -mmacosx-version-min=26.0 -O2 -fobjc-arc "$source" "$@" -o "$gpu_check"
    "$gpu_check" "$plugin"
done
echo "Metal regression tests passed"
