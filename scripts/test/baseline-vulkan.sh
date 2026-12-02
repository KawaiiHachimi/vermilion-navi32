#!/bin/sh
# SPDX-License-Identifier: MIT
# Capture comparable RX 7800 XT Vulkan runs on Linux and macOS. Run from an idle desktop.
set -eu
if [ "$#" -gt 1 ]; then echo "usage: $0 [path/to/vkbench]" >&2; exit 2; fi
root=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
bench=${1:-$root/build/vkbench}
seconds=${VKBENCH_SECONDS:-4}
rounds=${VKBENCH_ROUNDS:-3}
for n in "$seconds" "$rounds"; do
    case "$n" in ''|*[!0-9]*) echo "seconds and rounds must be positive integers" >&2; exit 2;; esac
    [ "$n" -gt 0 ] || { echo "seconds and rounds must be positive" >&2; exit 2; }
done
[ -x "$bench" ] || { echo "missing vkbench: $bench" >&2; exit 2; }
export VKBENCH_PCI_ID=${VKBENCH_PCI_ID-1002:747e}
info=$("$bench" info)
printf '%s\n' "$info"
selected=$(printf '%s\n' "$info" | awk '/^PCI GPU: / {print $3}')
requested=$(printf '%s' "$VKBENCH_PCI_ID" | tr '[:upper:]' '[:lower:]')
[ "$selected" = "$requested" ] || { echo "vkbench did not confirm PCI $VKBENCH_PCI_ID" >&2; exit 1; }
uname -srm
printf 'UTC %s; seconds=%s rounds=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$seconds" "$rounds"
if command -v sha256sum >/dev/null 2>&1; then sha256sum "$bench"; else shasum -a 256 "$bench"; fi

# A copied or renamed macOS client can have different physical placement.
placement() {
    if [ "$(uname -s)" = Darwin ] && sysctl -n debug.phxbo_vram_stat >/dev/null 2>&1; then
        sysctl debug.phxbo_vram_selftest debug.phxbo_vram_proc debug.phxbo_vram_stat
        case ",$(sysctl -n debug.phxbo_vram_proc)," in
            *,"${bench##*/}",*) ;;
            *) echo "This process is outside the macOS VRAM placement list: ${bench##*/}" >&2; return 1;;
        esac
        sysctl -n debug.phxbo_vram_stat | grep -Eq '^mode=1 .*selftest=1 broken=0$' || {
            echo "The macOS VRAM pool has not qualified in this boot" >&2; return 1;
        }
    fi
}
placement
i=1
while [ "$i" -le "$rounds" ]; do
    echo "round $i"
    "$bench" submit "$seconds" 1 16 16
    "$bench" compute "$seconds" 64 1280 720
    "$bench" compute "$seconds" 2000 1280 720
    "$bench" bandwidth "$seconds" 64
    "$bench" bandwidth "$seconds" 256
    i=$((i + 1))
done
placement
