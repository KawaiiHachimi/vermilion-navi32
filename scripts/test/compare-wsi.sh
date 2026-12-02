#!/bin/sh
# SPDX-License-Identifier: MIT
# Compare the app-facing Vulkan ICDs using the same GPU, Metal plugin and window.
set -eu
if [ "$#" -lt 2 ] || [ "$#" -gt 3 ]; then
    echo "usage: $0 BASE-WSI.dylib CANDIDATE-WSI.dylib [WIDTHxHEIGHT]" >&2
    exit 2
fi
root=$(cd "$(dirname "$0")/../.." && pwd)
probe=${VKWSI:-$root/build/vkwsi}
seconds=${VKWSI_SECONDS:-4}
case "$seconds" in ''|*[!0-9]*|0) echo "VKWSI_SECONDS must be a positive integer" >&2; exit 2 ;; esac
base=$1
candidate=$2
size=${3:-1920x1080}
test -x "$probe" && test -f "$base" && test -f "$candidate" || {
    echo "missing probe or ICD; build the probe with scripts/build/vkwsi.sh" >&2; exit 2;
}
shasum -a 256 "$probe" "$base" "$candidate"
log=$(mktemp)
trap 'rm -f "$log"' EXIT
run() {
    label=$1; shift
    driver=$candidate
    direct=0
    case "$label" in
        baseline) driver=$base ;;
        pages) direct=1 ;;
    esac
    echo "=== $label"
    MESA_NAVI32_WSI_DIRECT=$direct MESA_NAVI32_WSI_TRACE=1 "$probe" "$driver" "$@" >"$log" 2>&1 || {
        cat "$log"; return 1;
    }
    cat "$log"
    if [ "$label" = pages ] && ! grep -Eq 'Navi32 WSI: direct-pages=[1-9][0-9]*' "$log"; then
        echo "the requested drawable-page path was not used; check format, GPU and candidate build" >&2
        return 1
    fi
}
for variant in baseline cached pages; do
    run "$variant" --size 640x360 --resize 1278x718 --mode fifo --frames 12 --verify
done
for variant in baseline cached pages pages cached baseline; do
    run "$variant" --size "$size" --mode immediate --seconds "$seconds"
done
