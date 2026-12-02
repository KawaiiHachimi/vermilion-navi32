// SPDX-License-Identifier: MIT
// Optional form of N48N QueryInfo. Input is one scalar, PHXN_QUERY_MEMORY_V1.
// The zero-input 192-byte phxn_info continues to describe logical placement.
#pragma once
#include <stdint.h>

#define PHXN_QUERY_MEMORY_V1 0x504d0001u
enum phxn_bo_backing {
    PHXN_LOCAL_VISIBLE, PHXN_LOCAL_HIGH, PHXN_SYSTEM_VISIBLE, PHXN_SYSTEM_HIGH,
    PHXN_SYSTEM_GTT, PHXN_HOST_IMPORT, PHXN_BACKING_COUNT
};

struct phxn_memory_pool {
    uint64_t capacity, free_bytes, largest_extent;
};

struct phxn_memory_report {
    uint32_t version, local_eligible;
    uint64_t device_vram, bar0_assigned, bar0_mapped;
    struct phxn_memory_pool visible, high;
    // Underlying BO bytes by actual backing. Includes BOs awaiting a fence.
    uint64_t session[PHXN_BACKING_COUNT], global[PHXN_BACKING_COUNT];
    // Subsets of session[], never additional consumption.
    uint64_t deferred, scanout_alias;
    // Remaining admissible local bytes at this instant. Individual extents,
    // alignment, transfer completion and concurrent allocations matter too.
    uint64_t visible_headroom, high_headroom;
};

#ifdef __cplusplus
static_assert(sizeof(phxn_memory_report) == 208, "fixed QueryInfo memory report v1");

namespace phxmem {
inline phxn_bo_backing backing(bool imported, bool local, bool visible, bool gtt, bool high) {
    if (imported) return PHXN_HOST_IMPORT;
    if (local) return visible ? PHXN_LOCAL_VISIBLE : PHXN_LOCAL_HIGH;
    if (gtt) return PHXN_SYSTEM_GTT;
    return high ? PHXN_SYSTEM_HIGH : PHXN_SYSTEM_VISIBLE;
}

inline uint64_t headroom(bool eligible, uint64_t quota, uint64_t logicalUsed, uint64_t poolFree) {
    if (!eligible || quota <= logicalUsed) return 0;
    const uint64_t room = quota - logicalUsed;
    return room < poolFree ? room : poolFree;
}
}
#endif
