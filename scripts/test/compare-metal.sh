#!/bin/sh
# SPDX-License-Identifier: MIT
# Run on the RX 7800 XT host. Both drivers use the same metalbench and the same kext.
set -eu
if [ "$#" -ne 2 ]; then
    echo "usage: $0 BASE.bundle CANDIDATE.bundle" >&2
    exit 2
fi
root=$(cd "$(dirname "$0")/../.." && pwd)
bench=${METALBENCH:-$root/build/metalbench}
seconds=${METALBENCH_SECONDS:-6}
case "$seconds" in ''|*[!0-9]*) echo "METALBENCH_SECONDS must be a positive integer" >&2; exit 2;; esac
[ "$seconds" -gt 0 ] || exit 2
[ -x "$bench" ] || { echo "build metalbench with scripts/build/metalbench.sh" >&2; exit 2; }
resolve_plugin() {
    (cd "$1/Contents/MacOS" && test -x NVMTLDriver && printf '%s/NVMTLDriver\n' "$(pwd -P)")
}
base=$(resolve_plugin "$1")
candidate=$(resolve_plugin "$2")
shasum -a 256 "$bench" "$base" "$candidate"
sw_vers
sysctl debug.phxbo_vram debug.phxbo_vram_selftest debug.phxbo_vram_proc
for mode in submit drawbatch render compute bandwidth; do
    case "$mode" in
        submit) set -- submit "$seconds";;
        drawbatch) set -- drawbatch;;
        render|compute) set -- "$mode" "$seconds" 64 1280 720;;
        bandwidth) set -- bandwidth "$seconds" 64;;
    esac
    for label in A B B A; do
        binary=$base
        [ "$label" = A ] || binary=$candidate
        printf '\n%s %s\n' "$label" "$mode"
        "$bench" --plugin "$binary" "$@"
    done
done
sysctl debug.nvaccel_iop_fail debug.nvaccel_surface_gpu_timeouts debug.phxfb_flip_timeouts
