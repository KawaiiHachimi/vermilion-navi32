#!/bin/sh
# SPDX-License-Identifier: MIT
# Build the same Vulkan compute, submission and bandwidth workloads on Linux and macOS.
. "$(dirname "$0")/lib.sh"

src="$ROOT/tools/vkbench/vkbench.c"
bin="$OUT/vkbench"
set -- -O2 -Wall "-ffile-prefix-map=$ROOT=/vermilion" "-fdebug-prefix-map=$ROOT=/vermilion" \
       "-ffile-prefix-map=$HOME=/build" "-fdebug-prefix-map=$HOME=/build"
case "$(uname -s)" in
    Darwin)
        headers=${VULKAN_HEADERS:-$ROOT/deps/Vulkan-Headers/include}
        xcrun clang -arch x86_64 -mmacosx-version-min=26.0 "$@" -I"$headers" -o "$bin" "$src"
        codesign -fs - "$bin" 2>/dev/null
        ;;
    Linux)
        if [ -n "${VULKAN_HEADERS:-}" ]; then set -- "$@" -I"$VULKAN_HEADERS"; fi
        "${CC:-cc}" "$@" -o "$bin" "$src" -ldl -lm
        ;;
    *)
        echo "vkbench.sh supports Linux and macOS" >&2
        exit 2
        ;;
esac
homecheck "$bin"
echo "built $bin"
