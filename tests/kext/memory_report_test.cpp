// SPDX-License-Identifier: MIT
#include "PhxNativeABI.h"
#include <cstdio>

int main() {
    using phxmem::backing;
    using phxmem::headroom;
    const uint64_t MiB = 1ull << 20;
    const bool checks[] = {
        sizeof(phxn_info) == 192, sizeof(phxn_memory_report) == 208,
        backing(false, true, true, false, false) == PHXN_LOCAL_VISIBLE,
        backing(false, true, false, false, true) == PHXN_LOCAL_HIGH,
        backing(false, false, false, false, false) == PHXN_SYSTEM_VISIBLE,
        backing(false, false, false, false, true) == PHXN_SYSTEM_HIGH,
        backing(false, false, false, true, false) == PHXN_SYSTEM_GTT,
        backing(true, false, false, true, false) == PHXN_HOST_IMPORT,
        headroom(false, 6144 * MiB, 0, 15000 * MiB) == 0,
        headroom(true, 6144 * MiB, 512 * MiB, 15000 * MiB) == 5632 * MiB,
        headroom(true, 6144 * MiB, 512 * MiB, 128 * MiB) == 128 * MiB,
        headroom(true, 672 * MiB, 10 * MiB, 0) == 0,
        headroom(true, 0, MiB, MiB) == 0,
        headroom(true, MiB, MiB, MiB) == 0
    };
    unsigned passed = 0;
    for (bool value : checks) passed += value;
    std::printf("memory report: %u/%zu\n", passed, sizeof checks / sizeof checks[0]);
    return passed == sizeof checks / sizeof checks[0] ? 0 : 1;
}
