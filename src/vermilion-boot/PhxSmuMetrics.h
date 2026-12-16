// SPDX-License-Identifier: MIT
// Navi 32 SMU v13.0.0 metrics table (SmuMetrics_t) decoder. Layout matches tools/phxctl/smumetrics.py, which reads it on
// the Mac. Pure functions, no kernel calls, so it is host-testable. The table is fetched elsewhere (SMU msg 0x12, table 5 ->
// VRAM 0x9000000, 392 bytes). Sensor names for RyzenStatus are NOT final: see kSensorNames, to be replaced by the real list.
#pragma once
#include <stdint.h>
#include <stddef.h>
#include <string.h>

namespace phxsmu {

static const size_t kTableBytes = 392;   // 98 dwords read by smumetrics.py

struct Metrics {
    uint32_t gfxTargetMHz, socMHz, uclkMHz, fclkMHz;   // CurrClock[0..3]
    uint16_t gfxAvgMHz;      // offset 56
    uint16_t gfxActivity;    // offset 104, percent
    uint16_t socketW;        // offset 116
    uint16_t boardW;         // offset 118
    uint16_t tempEdgeC, tempHotspotC, tempMemC;   // offset 120 + 0, 1, 4 (u16 each)
    uint8_t  fanPercent;     // offset 150
};

static inline uint16_t rd16(const uint8_t* b, size_t o) { return (uint16_t)(b[o] | (b[o + 1] << 8)); }
static inline uint32_t rd32(const uint8_t* b, size_t o) {
    return (uint32_t)b[o] | ((uint32_t)b[o + 1] << 8) | ((uint32_t)b[o + 2] << 16) | ((uint32_t)b[o + 3] << 24);
}

// false if the buffer is short or looks empty (all zero: SMU did not fill it) or temperatures are absurd (stale/garbage).
static inline bool parse(const uint8_t* b, size_t n, Metrics& m) {
    if (!b || n < kTableBytes) return false;
    bool any = false;
    for (size_t i = 0; i < kTableBytes; i++) if (b[i]) { any = true; break; }
    if (!any) return false;
    m.gfxTargetMHz = rd32(b, 0); m.socMHz = rd32(b, 4); m.uclkMHz = rd32(b, 8); m.fclkMHz = rd32(b, 12);
    m.gfxAvgMHz = rd16(b, 56); m.gfxActivity = rd16(b, 104);
    m.socketW = rd16(b, 116); m.boardW = rd16(b, 118);
    m.tempEdgeC = rd16(b, 120); m.tempHotspotC = rd16(b, 122); m.tempMemC = rd16(b, 128);
    m.fanPercent = b[150];
    if (m.tempHotspotC > 150 || m.tempEdgeC > 150 || m.tempMemC > 150 || m.gfxActivity > 100) return false;
    return true;
}

// Placeholder names, one per published sensor; replaced once the real RyzenStatus list is known.
struct Entry { const char* name; const char* unit; };
static const Entry kSensorNames[] = {
    {"GPU Edge Temperature", "C"}, {"GPU Hotspot Temperature", "C"}, {"GPU Memory Temperature", "C"},
    {"GPU Socket Power", "W"}, {"GPU Board Power", "W"}, {"GPU Core Clock", "MHz"}, {"GPU Activity", "%"}, {"GPU Fan", "%"},
};
static const size_t kSensorCount = sizeof(kSensorNames) / sizeof(kSensorNames[0]);

// Value for sensor index i (same order as kSensorNames).
static inline uint32_t value(const Metrics& m, size_t i) {
    switch (i) {
        case 0: return m.tempEdgeC;     case 1: return m.tempHotspotC; case 2: return m.tempMemC;
        case 3: return m.socketW;       case 4: return m.boardW;       case 5: return m.gfxAvgMHz;
        case 6: return m.gfxActivity;   case 7: return m.fanPercent;   default: return 0;
    }
}

} // namespace phxsmu
