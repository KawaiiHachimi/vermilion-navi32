#!/bin/sh
# SPDX-License-Identifier: MIT
# plugin.sh: the Metal driver plugin NVMTLDriver (src/metal-plugin; NVMTLDevice.m includes the rest) -> $VERMILION_OUT,
# ad-hoc signed (WindowServer refuses an unsigned plugin and falls back to the firmware framebuffer).
# Deployment target 26.0 (macOS Tahoe 26.7.1); an API newer than 26 used without @available is a build error.
# PLUGIN_DEFS: extra -D flags, e.g. PLUGIN_DEFS=-DNVMTL_DIAG for the measurement build.
# NAVI32_SMALL_BUFFER_POOL=1 builds a release that can pool small device-local
# buffers on a qualified RX 7800 XT. Both release staging and direct builds use it.
usage() {
    echo "usage: $0 [--stage-bundle TEMPLATE.bundle NEW-OUTPUT.bundle | --install-bundle SOURCE.bundle [--target INSTALLED.bundle]]"
}
if [ "$#" -gt 0 ]; then
    case "$1" in
        --stage-bundle)
            [ "$#" -eq 3 ] || { usage >&2; exit 2; }
            exec python3 "$(dirname "$0")/stage_plugin.py" "$2" "$3" ;;
        --install-bundle)
            shift
            exec /usr/bin/python3 -E -s -B "$(dirname "$0")/install_plugin.py" "$@" ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
fi
. "$(dirname "$0")/lib.sh"
VKH=${VULKAN_HEADERS:-$ROOT/deps/Vulkan-Headers/include}
[ -f "$VKH/vulkan/vulkan_core.h" ] || { echo "plugin.sh: set VULKAN_HEADERS to the include directory containing vulkan/vulkan_core.h" >&2; exit 1; }
VKH=$(cd "$VKH" && pwd -P)
OUT=$(cd "$OUT" && pwd -P)
S="$ROOT/src/metal-plugin"
case "${NAVI32_SMALL_BUFFER_POOL:-0}" in
    0) pool_flag="" ;;
    1) pool_flag="-DNVMTL_NAVI32_PRIVATE_POOL_DEFAULT=1" ;;
    *) echo "plugin.sh: NAVI32_SMALL_BUFFER_POOL must be 0 or 1" >&2; exit 2 ;;
esac
(cd "$S" && xcrun clang -arch x86_64 -mmacosx-version-min=26.0 -Werror=unguarded-availability-new -bundle -fobjc-arc -O2 \
  "-ffile-prefix-map=$ROOT=/vermilion" "-fdebug-prefix-map=$ROOT=/vermilion" \
  "-ffile-prefix-map=$HOME=/build" "-fdebug-prefix-map=$HOME=/build" \
  -Wno-protocol -Wno-incomplete-implementation ${PLUGIN_DEFS:-} $pool_flag -I "$VKH" -o "$OUT/NVMTLDriver" NVMTLDevice.m \
  -framework Foundation -framework Metal -framework IOSurface -framework IOKit -framework CoreFoundation)
sign "$OUT/NVMTLDriver"; homecheck "$OUT/NVMTLDriver"
echo "built $OUT/NVMTLDriver"
