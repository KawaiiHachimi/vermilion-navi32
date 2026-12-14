// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// phxhead.h: the pure pieces of PhxAMDFB's second head (M7 S3a). Kernel-free, so
// the same header builds in PhxAccel (phxfb.cpp, phxagdc.cpp) and in a host test.
//
// S3a = a phantom head: macOS gets a second framebuffer with its own surface in VRAM and its own 60 Hz VBL timer; the
// display engine is never touched for it (no DCN register read or write, no HUBP binding). Frames WindowServer
// composites for it are copied by the CPU into its surface (the accelerator's display pipe, as head 0's copy path).
#pragma once
#include <stddef.h>
#include <stdint.h>

namespace phxhead {

constexpr unsigned kMaxHeads = 2;

// ---- VRAM layout (byte offsets from the start of VRAM = the start of the BAR the GOP console sits in) ---------------
// Evidence (M7 S3a, VRAM placement): 0.. = the GOP console A (8.3 MB at 1080p, up to ~33 MB
// at 4K); 16 MiB = phxfb's flip buffer B (debug.phxfb_flip, off); 24-48 MiB = the three GPU-present slots
// (PhxNativeABI.h PHXN_SCAN_SLOT_VRAM); 48 MiB = the PSP ring + cmd + fence (bringup_navi31.sh RING_OFF, 36 KiB used,
// 1 MiB kept); 96 MiB = the TMR (to 115 MiB); 128 MiB fw_buf; 136 MiB VCN ring; 140 MiB IH ring; 144 MiB SMU tables;
// 160-164 MiB mesboot; 164-240 MiB page tables; 256-352 MiB = the large GPU-present slots for frames over 8 MiB
// (VermilionBoot b126, PhxScanLayout.h; past BAR0, GPU only). Head 0's B (flipBRange) may take all of 16-48 MiB: at
// 2560x1440 it sits at 16-30.1 MiB, over the small slots, which GPU present never uses at the same time. 64-96 MiB is
// used by nothing in the kext, mesboot (only its manual fbflip/fbcomp test verbs paint 64 MiB) or the shim. Head 1 takes
// 64-72 MiB for its surface and keeps 72-96 MiB for its three GPU-present slots of S4b (not used in S3a).
constexpr uint64_t kMiB = 1ull << 20;
constexpr uint64_t kFlipBLo = 16 * kMiB, kSlotsLo = 24 * kMiB, kSlotsHi = 48 * kMiB;
constexpr uint64_t kPspLo = 48 * kMiB, kPspHi = 49 * kMiB, kTmrOff = 96 * kMiB;
constexpr uint64_t kHead1SurfOff = 64 * kMiB, kHead1SurfCap = 8 * kMiB;
constexpr uint64_t kHead1SlotsOff = 72 * kMiB, kHead1SlotBytes = 8 * kMiB;   // S4b, reserved
constexpr uint32_t kPitchAlign = 256;   // bytes; DCN HUBP pitch is in pixels, 256 B keeps any later binding legal
constexpr uint64_t kRegionAlign = 64 * 1024;

enum : int {
    kOk = 0,
    kErrSize = -1,        // width/height out of range
    kErrTooBig = -2,      // the surface does not fit its 8 MiB region
    kErrBar = -3,         // the region is past the end of the BAR
    kErrOverlapA = -4,    // the region overlaps head 0's console surface
    kErrOverlapFixed = -5 // the region overlaps a fixed user (slots, PSP ring, TMR)
};

struct Layout { uint64_t off, bytes, region; uint32_t w, h, pitch; };

constexpr bool overlaps(uint64_t a0, uint64_t a1, uint64_t b0, uint64_t b1) { return a0 < b1 && b0 < a1; }

// Head 1's surface for a w x h 32 bpp mode. barLen = the console BAR's length; [aOff, aOff + aBytes) = head 0's A.
inline int planSurface(uint32_t w, uint32_t h, uint64_t barLen, uint64_t aOff, uint64_t aBytes, Layout *out) {
    if (!out) return kErrSize;
    if (w < 640 || w > 4096 || h < 480 || h > 2304) return kErrSize;
    const uint32_t pitch = (w * 4 + kPitchAlign - 1) / kPitchAlign * kPitchAlign;
    const uint64_t bytes = static_cast<uint64_t>(pitch) * h;
    const uint64_t region = (bytes + kRegionAlign - 1) / kRegionAlign * kRegionAlign;
    if (region > kHead1SurfCap) return kErrTooBig;
    const uint64_t off = kHead1SurfOff, end = off + region;
    if (end > barLen) return kErrBar;
    if (aBytes && overlaps(off, end, aOff, aOff + aBytes)) return kErrOverlapA;
    if (overlaps(off, end, kSlotsLo, kSlotsHi) || overlaps(off, end, kPspLo, kPspHi) || end > kTmrOff) return kErrOverlapFixed;
    *out = Layout{off, bytes, region, w, h, pitch};
    return kOk;
}

// The Metal plugin's WindowServer GPU present (NVMTLWSPresent.m nvmtl_ws_note_shown / _note_display) takes any BGRA or
// l10r surface of at least 1920 x 1080 a swap commit writes and flips HUBP0 to it. A head-1 mode of that size would put
// head 1's frames on head 0's monitor, so by default head 1 runs a smaller mode. Since S4b (10-30)
// the plugin's head gate (nvmtl_headmap_gate.c, ws-headmap = enforce, fed by debug.phxsurfmap) refuses head 1's surfaces,
// and tools/phxctl/m7_boot.sh lifts this rule per boot (debug.phxfb1_force=1 + 1920x1080) ONLY when that gate
// is on and the kernel table exists. Keep the rule: an old plugin, or the gate off, must never see a 1920x1080 head 1.
constexpr bool pluginSafe(uint32_t w, uint32_t h) { return !(w >= 1920 && h >= 1080); }
constexpr uint32_t kDefW = 1680, kDefH = 1050;   // a standard timing both monitors' EDIDs list, under 1920 x 1080
constexpr uint32_t kRefreshMilliHz = 60000;      // head 1's synthetic VBL
constexpr uint64_t framePeriodNs(uint32_t milliHz) { return milliHz ? 1000000000000ull / milliHz : 16666667ull; }

// ---- S3b: head n's display pipe, read only (OTG n, HUBP n) --------------------------------------------------------------
// Head n is scanned by pipe n (S2: the ladder lights OTG1/HUBP1 for head 1). Absolute BAR5 dwords: DCN 3.2 segment 2 base
// 0x34c0 + dcn_3_2_0_offset.h; OTG/ODM stride 0x80, HUBP/HUBPREQ stride 0xdc. Head 0's values are the ones phxfb.cpp
// always used (measureRefresh, usToVblank, the flip registers).
struct PipeRegs { uint32_t otgControl, hTotal, vTotal, vBlank, pos, frame, hubpCntl, addrLo, addrHi; };
constexpr PipeRegs pipeRegs(unsigned n) {
    return { 0x5001 + 0x80 * n, 0x4fea + 0x80 * n, 0x4fef + 0x80 * n, 0x4ff6 + 0x80 * n, 0x500a + 0x80 * n,
             0x500c + 0x80 * n, 0x3ab3 + 0xdc * n, 0x3aca + 0xdc * n, 0x3acb + 0xdc * n };
}
constexpr uint32_t kRegFbLocationBase = 0x3935;
// S4a: the double buffer's HUBPREQ n registers (phxfb.cpp flip*: head 0's were its fixed kReg* constants) and the VRAM
// window its back buffer B may take: head 0 16-48 MiB (below PhxBringup's PHX_VRAM_RING_MIN, as before), head 1 the
// 72-80 MiB slot reserved next to its surface (the S4b GPU-present slots keep 80-96 MiB).
struct FlipRegs { uint32_t addrLo, addrHi, pitch, flipCtl, inuseLo, inuseHi; };
constexpr FlipRegs flipRegs(unsigned n) {
    return { 0x3aca + 0xdc * n, 0x3acb + 0xdc * n, 0x3ac7 + 0xdc * n, 0x3adb + 0xdc * n, 0x3ae4 + 0xdc * n, 0x3ae5 + 0xdc * n };
}
struct Range { uint64_t lo, hi; };
constexpr Range flipBRange(unsigned n) { return n == 0 ? Range{ 16 * kMiB, 48 * kMiB } : Range{ kHead1SlotsOff, kHead1SlotsOff + kHead1SlotBytes }; }
// b192: head 0's frame at 4K (3840x2160x4 = 31.6 MiB) cannot take the 16-48 MiB window: B would start at 32 MiB (2 MiB aligned past A) and run
// into the PSP ring at 48 MiB. With no head 1 (nothing uses 64-96 MiB then, see the layout above) B may take 64 MiB up to the TMR instead.
constexpr Range flipBRangeBig() { return { 64 * kMiB, kTmrOff }; }
constexpr uint64_t kNoB = ~0ull;
// B's VRAM offset for head `head`, or kNoB when no window fits. aVram = A's offset, bootSize = A's boot-sized surface in bytes, barLen = the BAR's length.
constexpr uint64_t flipBOffset(unsigned head, uint64_t aVram, uint64_t bootSize, bool head1Present, uint64_t barLen) {
    uint64_t b = (aVram + bootSize + 0x1fffff) & ~0x1fffffull;
    const Range w = flipBRange(head);
    if (b < w.lo) b = w.lo;
    if (b + bootSize <= w.hi && b + bootSize <= barLen) return b;
    if (head == 0 && !head1Present) {
        const Range big = flipBRangeBig();
        uint64_t c = (aVram + bootSize + 0x1fffff) & ~0x1fffffull;
        if (c < big.lo) c = big.lo;
        if (c + bootSize <= big.hi && c + bootSize <= barLen) return c;
    }
    return kNoB;
}
   // DCN_VM_FB_LOCATION_BASE, 16 MiB units
// OTG_CONTROL: MASTER_EN (0) and CURRENT_MASTER_EN_STATE (16) = the timing generator runs
constexpr bool otgRunning(uint32_t ctl) { return (ctl & 1u) && (ctl & (1u << 16)); }
// microseconds from scan line v to the vblank start vbs of a vt-line frame of frameUs (200 when the registers make no sense)
constexpr uint64_t usToVblank(uint32_t v, uint32_t vbs, uint32_t vt, uint64_t frameUs) {
    return (!vt || v >= vt || vbs >= vt) ? 200 : (uint64_t)((vbs + vt - v) % vt) * frameUs / vt;
}
// The refresh from a frame count over ns, snapped to a standard rate within 2 %; 0 = out of range (phxfb.cpp
// measureRefresh's arithmetic, now shared by both heads).
inline uint32_t refreshMilliHz(uint32_t frames, uint64_t ns) {
    if (!ns || frames < 4) return 0;
    uint32_t mhz = (uint32_t)(((uint64_t)frames * 1000000000000ull) / ns);
    static const uint32_t kStd[] = { 48000, 50000, 60000, 75000, 90000, 100000, 120000, 144000, 165000, 240000 };
    for (uint32_t k : kStd) if (mhz > k * 49 / 50 && mhz < k * 51 / 50) { mhz = k; break; }
    return (mhz < 24000 || mhz > 360000) ? 0 : mhz;
}
// The phase lock of a head's VBL tick: the free-running deadline is candUs from now (one period after the last), the
// pipe's next vblank start is posUs from now. Take the pipe's when it is within a quarter frame of the candidate, so a
// tick never doubles (a tick fired just before vblank start sees posUs ~ 0 while candUs ~ one frame) nor skips.
constexpr uint64_t lockedNextUs(uint64_t candUs, uint64_t posUs, uint64_t frameUs) {
    return (posUs + frameUs / 4 >= candUs && posUs <= candUs + frameUs / 4) ? posUs : candUs;
}
// HUBP n scans this head's surface: unblanked (DCHUBP_CNTL HUBP_BLANK_EN bit 0 = 0) and its primary address is the
// surface's MC address (FB location base + VRAM offset).
constexpr bool scansSurface(uint32_t hubpCntl, uint32_t addrLo, uint32_t addrHi, uint32_t fbBase, uint64_t vramOff) {
    return !(hubpCntl & 1u) && ((((uint64_t)(addrHi & 0xffff)) << 32) | addrLo) == (((uint64_t)(fbBase & 0xffffff)) << 24) + vramOff;
}

// ---- AGDC kAGDCGPUCapability (0x980) ----------------------------------------------------------------------------------
// n framebuffers: portMask = OR of (2 << i), countA = maxFramebuffers = n (Cobalt64 native_agdc: mask, +0x20, +0x30 =
// nfb, measured with 2 and 3 displays on Tahoe). countB..D stay 1 as PhxAGDC answered for one framebuffer, so n = 1 is
// exactly the pre-M7 reply (mask 2, counts 1, max 1).
struct GpuCaps { uint64_t portMask; uint32_t countA, countB, countC, countD, maxFramebuffers; };
inline GpuCaps agdcCaps(unsigned n) {
    if (n < 1) n = 1;
    if (n > kMaxHeads) n = kMaxHeads;
    GpuCaps c{0, n, 1, 1, 1, n};
    for (unsigned i = 0; i < n; i++) c.portMask |= 2ull << i;
    return c;
}
// 0x921 / 0x711 carry an endpoint dword = the index into the 0x980 list (Cobalt64, measured); out of range = head 0.
constexpr unsigned agdcPosition(uint32_t ep, unsigned n) { return ep < n ? ep : 0u; }

// ---- head 1's mode list (mode switch; the R0 rules of IOFramebuffer's setDisplayMode) ----------------------------
// -------------------------------------------------------------------------------------------------------------------
// Behind debug.phxfb1_modes=1 (read at head-1 start; macOS caches the list, it must be complete from the first query):
// the pipe-1 plans PhxBringup has compiled (b92 debug.phxpipe2_switch 60 / 144, head 1 1920x1080), each offered only
// when the monitor's EDID has a DTD with its exact timing. ids are fixed per plan.
struct HeadMode { uint32_t id, w, h, milliHz, pclk10kHz, hTotal, vTotal; uint8_t std; };
// HeadMode::std, the kind of row. A "twin" repeats the timing of a fixed-rate row under its own id, because macOS tells
// the variants of one timing apart by mode id only.
//   0               a detailed timing (DTD / DisplayID) of the boot size
//   kStdOtherSize   another size, listed by the EDID's established / standard timings or a CTA video code
//                   (edidListsStd), not only by a detailed timing
//   kStdVrrTwin     Adaptive Sync: the one mode whose timing carries verticalBlankingExtension (System Settings'
//                   "Variable"); offered only while head 0 publishes the VRR timing range
//   kStdHdrTwin     HDR: its timing info reports HDR10. CoreDisplay's SupportsHDRMode looks for another mode id of the
//                   current timing with kIODynamicRangeHDR10; offered only with HDR on (debug.phxfb0_hdr)
//   kStdHdrVrrTwin  Variable with HDR on: an HDR twin and a variable-refresh twin at once; offered only with both
constexpr uint8_t kStdOtherSize = 1, kStdVrrTwin = 2, kStdHdrTwin = 3, kStdHdrVrrTwin = 4;
constexpr bool isVrrTwin(const HeadMode &m) { return m.std == kStdVrrTwin || m.std == kStdHdrVrrTwin; }
constexpr bool isHdrTwin(const HeadMode &m) { return m.std == kStdHdrTwin || m.std == kStdHdrVrrTwin; }
static const HeadMode kHead1Modes[] = {
    {1, 1920, 1080, 60000, 14850, 2200, 1125, 0},    // CEA 1080p60 (the 60 plan)
    {2, 1920, 1080, 144000, 32508, 2056, 1098, 0},   // the Acer KG241QS DTD 1 (the 144 plan)
    {3, 1920, 1080, 165000, 38096, 2080, 1110, 0},   // acc165: the Acer CTA DTD 1, HDMI 2.0 (the kext b108 165 plan; Linux runs it at 164.80 Hz)
};
constexpr unsigned kNHead1Modes = sizeof kHead1Modes / sizeof kHead1Modes[0];
// Head 0's (the AOC on DP, pipe 0; AOC at 144): the pipe-0 plans PhxBringup
// b101 has compiled (PhxPipe0.h phx_p0_plan_1080p60.inc / _1080p144.inc, switched by "phxPipe0SetMode"), offered behind the
// kext's debug.phxpipe0_modes=1 (property phx-pipe0-modes, read when head 0 starts) and only for the DTDs the EDID has.
static const HeadMode kHead0Modes[] = {
#if PHX_PIPE_DIG == 4
    // ---- Navi 32 (PHX_PIPE_DIG=4): the RX 7800 XT board's own monitor (P27QBA-RX) --------------------------------
    // The ids are the list order (60, 100, 120, 144, 165) on purpose: CoreDisplay and WindowServer map a chosen
    // mode back to the framebuffer by position in some paths, so a gap or a different order lands on the wrong
    // plan (measured 2026-11-24: a 144 Hz request reached PhxBringup as 120, and 100/120 both as 120).
    // kHead0Sync below carries this panel own blanking and sync for the same ids, in its own #if.
    {1, 2560, 1440,  60000, 24170, 2720, 1481, 0},  // 60 Hz  (plan 1440p60n32,  OTG0 0xa9f/0x5c8, 241.70 MHz)
    {2, 2560, 1440, 100000, 40284, 2720, 1481, 0},  // 100 Hz (plan 1440p100n32, OTG0 0xa9f/0x5c8, 402.84 MHz)
    {3, 2560, 1440, 120000, 49776, 2720, 1525, 0},  // 120 Hz (plan 1440p120n32, OTG0 0xa9f/0x5f4, 497.76 MHz)
    {4, 2560, 1440, 144000, 59729, 2720, 1525, 0},  // 144 Hz (plan 1440p144n32, OTG0 0xa9f/0x5f4, 597.29 MHz)
    {5, 2560, 1440, 165000, 65750, 2720, 1465, 0},  // 165 Hz (plan 1440p165n32, OTG0 0xa9f/0x5b8, 657.50 MHz)
};
#else
    {1, 1920, 1080, 60000, 14850, 2200, 1125, 1}, // CEA 1080p60 (the mode the GOP lights; the 60 plan, OTG0 0x897/0x464;
                                                  // b138: the LG's standard timing 1920x1080@60, PhxBringup b138's 1080060)
    {2, 1920, 1080, 144000, 32567, 2056, 1100, 0},   // the AOC 24G2W1G4 CTA DTD at 0xa7 (the 144 plan, OTG0 0x807/0x44b)
    // b128 (the XTX machine's LG ULTRAGEAR+, DP B): PhxBringup b128's 1440p plan family; offered only for a 2560x1440 surface
    // and only for the DTDs the EDID has (the LG's base DTD and its two CTA DTDs; capture 2026-11-20)
    {3, 2560, 1440, 59951, 24150, 2720, 1481, 0},    // base DTD (the GOP's mode; plan 1440p60, OTG0 0xa9f/0x5c8)
    {4, 2560, 1440, 119998, 49775, 2720, 1525, 0},   // CTA DTD 2 (plan 1440p120, 10 bpc; OTG0 0xa9f/0x5f4)
    {5, 2560, 1440, 143991, 59375, 2720, 1516, 0},   // CTA DTD 1 (plan 1440p144, 8 bpc; OTG0 0xa9f/0x5eb)
    // b134 (PhxBringup b134+): the LG's DisplayID Type I timing in EDID block 2 (1056.75 MHz, 2720x1619, 239.963 Hz):
    // PhxBringup's ODM 2:1 plan (DSC + FEC over HBR3, debug.phxp0odm; OTG0 0xa9f/0x652), works on the box 2026-11-20
    {6, 2560, 1440, 239963, 105675, 2720, 1619, 0},
    // b138 (PhxBringup b137+ replay set, keys height * 1000 + Hz): the LG's other EDID modes as Linux drove them (capture v3
    // 2026-11-20: OTG0 totals, DP_DTO0_PHASE x 2 = the pixel clock); listed by the EDID's established / standard timings
    // and CTA video codes. Offered only when PhxBringup publishes phx-p0-keys (it then resizes the desktop's scan-out).
    {7, 1920, 1080, 120000, 29700, 2200, 1125, 1},  // CTA VIC 63 (OTG0 0x897/0x464, 297 MHz)
    {8, 1280, 1024, 75025, 13500, 1688, 1066, 1},   // established 1280x1024@75 (DMT)
    {9, 1024, 768, 60004, 6500, 1344, 806, 1},      // established / standard 1024x768@60 (DMT)
    {10, 800, 600, 60317, 4000, 1056, 628, 1},      // established / standard 800x600@60 (DMT)
    {11, 640, 480, 60000, 2520, 800, 525, 1},       // 640x480@60.00 (25.2 MHz; Linux lists it next to the DMT one)
    {12, 640, 480, 59940, 2518, 800, 525, 1},       // established / standard 640x480@60 (DMT 25.175 MHz)
    // Adaptive Sync: the variable-refresh twin of id 6. macOS folds every mode with a verticalBlankingExtension into its
    // "Variable (N-240 Hz)" entry, so the fixed rates carry none. The pipe runs id 6's timing (same switch key).
    {13, 2560, 1440, 239963, 105675, 2720, 1619, kStdVrrTwin},
    // HDR: the HDR twins of 3..6 (same timings; their timing info reports HDR10, 10 bpc, BT.2020)
    {14, 2560, 1440, 59951, 24150, 2720, 1481, kStdHdrTwin},
    {15, 2560, 1440, 119998, 49775, 2720, 1525, kStdHdrTwin},
    {16, 2560, 1440, 143991, 59375, 2720, 1516, kStdHdrTwin},
    {17, 2560, 1440, 239963, 105675, 2720, 1619, kStdHdrTwin},
    // Variable with HDR: id 17's timing with the extension; the pipe runs PhxBringup's HDR 240 (key 1440240) and the VRR
    // range on top (PhxBringup's vrrOnLocked: 1440p, V_TOTAL 0x652 as id 6 / 13 / 17)
    {18, 2560, 1440, 239963, 105675, 2720, 1619, kStdHdrVrrTwin},
};
#endif
constexpr unsigned kNHead0Modes = sizeof kHead0Modes / sizeof kHead0Modes[0];
// navi32: an array sized by this constant holds the modes a head OFFERS, and the published table can carry more than
// either compiled table has rows (both sizes: 6 on this board against the DIG4 table's 5). It was the compiled maximum,
// so the sixth id was written past the end of fModeIds - into the member declared next to it, fModeId - and reading it
// back gave the current mode again: CoreDisplay saw a duplicate and offered five of the six. 16 is phxp0pub::kMaxModes
// with room to spare.
constexpr unsigned kNMaxModes = 32;
struct ModeTable { const HeadMode *m; unsigned n; };
inline ModeTable headModes(unsigned head) { return head == 0 ? ModeTable{kHead0Modes, kNHead0Modes} : ModeTable{kHead1Modes, kNHead1Modes}; }
// One 18-byte detailed timing descriptor = m (pixel clock within 0.2 %, active and total sizes exact).
inline bool dtdIs(const uint8_t *d, const HeadMode &m) {
    const uint32_t pc = d[0] | (uint32_t)d[1] << 8;
    if (!pc) return false;
    const uint32_t ha = d[2] | (uint32_t)(d[4] >> 4) << 8, hb = d[3] | (uint32_t)(d[4] & 15) << 8;
    const uint32_t va = d[5] | (uint32_t)(d[7] >> 4) << 8, vb = d[6] | (uint32_t)(d[7] & 15) << 8;
    const uint32_t lo = m.pclk10kHz - m.pclk10kHz / 500, hi = m.pclk10kHz + m.pclk10kHz / 500;
    return pc >= lo && pc <= hi && ha == m.w && va == m.h && ha + hb == m.hTotal && va + vb == m.vTotal;
}
// b134: one DisplayID 1.x Type I detailed timing (20 bytes) = m (pixel clock in 10 kHz units minus 1, sizes minus 1).
inline bool didT1Is(const uint8_t *d, const HeadMode &m) {
    const uint32_t pc = (d[0] | (uint32_t)d[1] << 8 | (uint32_t)d[2] << 16) + 1u;
    const uint32_t ha = (d[4] | (uint32_t)d[5] << 8) + 1u, hb = (d[6] | (uint32_t)d[7] << 8) + 1u;
    const uint32_t va = (d[12] | (uint32_t)d[13] << 8) + 1u, vb = (d[14] | (uint32_t)d[15] << 8) + 1u;
    const uint32_t lo = m.pclk10kHz - m.pclk10kHz / 500, hi = m.pclk10kHz + m.pclk10kHz / 500;
    return pc >= lo && pc <= hi && ha == m.w && va == m.h && ha + hb == m.hTotal && va + vb == m.vTotal;
}
// b138: the EDID lists m's size and rate (rounded Hz) outside the detailed timings: an established timing (bytes 35-36),
// a standard timing (bytes 38-53) or a CTA-861 short video descriptor (VIC 1 / 16 / 63). Only for rows marked std.
struct StdEntry { uint16_t w, h, hz; uint8_t byte, bit, vic; };
static const StdEntry kStdTable[] = {
    {640, 480, 60, 35, 0x20, 1}, {800, 600, 60, 35, 0x01, 0}, {1024, 768, 60, 36, 0x08, 0}, {1280, 1024, 75, 36, 0x01, 0},
    {1920, 1080, 60, 0, 0, 16}, {1920, 1080, 120, 0, 0, 63},
};
inline bool edidListsStd(const uint8_t *e, uint32_t len, const HeadMode &m) {
    if (!m.std || len < 128) return false;
    const uint32_t hz = (m.milliHz + 500) / 1000;
    for (const StdEntry &t : kStdTable) if (t.w == m.w && t.h == m.h && t.hz == hz && t.byte && (e[t.byte] & t.bit)) return true;
    for (unsigned o = 38; o < 54; o += 2) {   // standard timings: (w / 8 - 31), aspect << 6 | (Hz - 60)
        const uint8_t a = e[o], b = e[o + 1];
        if ((a == 1 && b == 1) || !a) continue;
        const uint32_t w = (a + 31u) * 8u, r = b >> 6;
        const uint32_t h = r == 0 ? w * 10 / 16 : r == 1 ? w * 3 / 4 : r == 2 ? w * 4 / 5 : w * 9 / 16;
        if (w == m.w && h == m.h && (b & 0x3fu) + 60u == hz) return true;
    }
    for (uint32_t b = 128; b + 128 <= len; b += 128) {   // CTA-861 data blocks: video (tag 2) short descriptors
        const uint8_t *x = e + b;
        if (x[0] != 0x02 || x[2] < 4 || x[2] > 127) continue;
        for (unsigned o = 4; o < x[2];) {
            const unsigned tag = x[o] >> 5, n = x[o] & 31;
            if (o + 1 + n > x[2]) break;
            if (tag == 2)
                for (unsigned i = 1; i <= n; i++)
                    for (const StdEntry &t : kStdTable) if (t.vic && t.vic == (x[o + i] & 0x7f) && t.w == m.w && t.h == m.h && t.hz == hz) return true;
            o += 1 + n;
        }
    }
    return false;
}
// Adaptive Sync: the EDID base block's display range limits descriptor (tag 0xFD), for the timing range head 0 publishes
// while debug.phxfb0_vrr is on. Byte 4 (EDID 1.4 rate offsets): bits 1:0 = 10 adds 255 to the max vertical rate, 11 to
// the max and the min; bits 3:2 the same for the horizontal rates. false = no descriptor (nothing published).
// The LG's byte 4 is 0x0c: 390-390 kHz horizontal, as its EDID says (inferred: a quirk of its descriptor).
struct EdidRange { uint32_t minVHz, maxVHz, minHKHz, maxHKHz, maxPclkMHz; };
inline bool edidRange(const uint8_t *e, uint32_t len, EdidRange *r) {
    if (!e || len < 128) return false;
    for (unsigned k = 0; k < 4; k++) {
        const uint8_t *d = e + 54 + 18 * k;
        if (d[0] || d[1] || d[2] || d[3] != 0xFD) continue;
        const uint8_t f = d[4];
        const bool vMax = (f & 3) >= 2, vMin = (f & 3) == 3, hMax = ((f >> 2) & 3) >= 2, hMin = ((f >> 2) & 3) == 3;
        r->minVHz = d[5] + (vMin ? 255u : 0u); r->maxVHz = d[6] + (vMax ? 255u : 0u);
        r->minHKHz = d[7] + (hMin ? 255u : 0u); r->maxHKHz = d[8] + (hMax ? 255u : 0u);
        r->maxPclkMHz = d[9] * 10u;
        return r->minVHz && r->maxVHz >= r->minVHz;
    }
    return false;
}

// Adaptive Sync's floor: the larger of the EDID's minimum and the owner's (0 = none), kept below the EDID's maximum and at
// 24 Hz or more; 0 = no usable range (Variable not offered).
inline uint32_t vrrFloor(uint32_t edidMinHz, uint32_t edidMaxHz, uint32_t wantHz) {
    uint32_t f = wantHz > edidMinHz ? wantHz : edidMinHz;
    if (f < 24) f = 24;
    return f < edidMaxHz ? f : 0u;
}

// The physical size of the image in mm, for IODisplayModeInformation imageWidth / imageHeight (thread 01, 2026-11-23).
// With both 0 macOS reported 2560 x 1440 at 72 dpi (903 x 508 mm, CGDisplayScreenSize, XTX machine) although IOKit's
// display dictionary read 590 x 330 from the same EDID. The first detailed timing descriptor's image size (bytes 12-14,
// mm), else the base block's maximum image size (bytes 21-22, cm). 0 when neither is given; a size whose aspect is far
// from the panel's (w / h outside 1 / 4 .. 4) is treated as not given (EDIDs that store an aspect ratio there).
inline bool edidImageMm(const uint8_t *e, uint32_t len, uint16_t *w, uint16_t *h) {
    *w = *h = 0;
    if (!e || len < 128) return false;
    auto ok = [](uint32_t a, uint32_t b) { return a && b && a <= 4 * b && b <= 4 * a; };
    for (unsigned k = 0; k < 4; k++) {
        const uint8_t *d = e + 54 + 18 * k;
        if (!d[0] && !d[1]) continue;   // a display descriptor, not a timing
        const uint32_t dw = d[12] | ((d[14] >> 4) << 8), dh = d[13] | ((d[14] & 0xfu) << 8);
        if (ok(dw, dh)) { *w = static_cast<uint16_t>(dw); *h = static_cast<uint16_t>(dh); return true; }
        break;                          // only the first (preferred) timing describes the panel
    }
    if (ok(e[21], e[22])) { *w = static_cast<uint16_t>(e[21] * 10u); *h = static_cast<uint16_t>(e[22] * 10u); return true; }
    return false;
}

// Adaptive Sync's floor in macOS's copy of the EDID. CoreDisplay names System Settings' "Variable (N-M Hz)" after the
// EDID's own minimum, not IOFBTimingRange's (seen on the XTX machine: range published 60-240, the menu said 48-240), and
// the LG has 48 twice: the base block's range limits descriptor (0xFD, byte 5) and AMD's FreeSync VSDB in the CTA block
// (OUI 00-00-1A; version, caps, then min and max rate, as Linux's amdgpu reads it). Raises both to floorHz where they
// are lower and fixes the block's checksum. blk = one 128-byte block, idx = its number (0 = base). Returns the fields
// changed (0 = block untouched). The descriptor's +255 offset form is left alone.
// macOS identifies a display by its EDID, so a new floor is a new display to it: its colour profile and per-display
// settings start over (.agents/findings/2026-11-22-display-polish-log.md).
inline unsigned edidFloorPatch(uint8_t *blk, unsigned idx, uint32_t floorHz) {
    if (!blk || !floorHz || floorHz > 255) return 0;
    unsigned n = 0;
    if (idx == 0) {
        for (unsigned k = 0; k < 4; k++) {
            uint8_t *d = blk + 54 + 18 * k;
            if (d[0] || d[1] || d[2] || d[3] != 0xFD || (d[4] & 3) == 3) continue;
            if (d[5] < floorHz && floorHz <= d[6]) { d[5] = static_cast<uint8_t>(floorHz); n++; }
        }
    } else if (blk[0] == 0x02) {   // CTA-861: data blocks from byte 4 up to the DTD offset
        const unsigned end = blk[2] >= 4 && blk[2] <= 127 ? blk[2] : 4;
        for (unsigned i = 4; i < end;) {
            const unsigned tag = blk[i] >> 5, len = blk[i] & 31u;
            if (i + 1 + len > end) break;
            uint8_t *q = blk + i + 1;
            if (tag == 3 && len >= 7 && q[0] == 0x1A && q[1] == 0x00 && q[2] == 0x00 && q[5] < floorHz && floorHz <= q[6]) {
                q[5] = static_cast<uint8_t>(floorHz); n++;
            }
            i += 1 + len;
        }
    }
    if (n) {
        unsigned sum = 0;
        for (unsigned i = 0; i < 127; i++) sum += blk[i];
        blk[127] = static_cast<uint8_t>((256u - (sum & 0xffu)) & 0xffu);
    }
    return n;
}

// 10-bit HDR: an 8-bit XRGB pixel on the ARGB2101010 scan-out (each channel's 8 bits on top of its 10, the low two a copy
// of the top two so white stays 0x3ff; alpha 3). For the CPU copy (nvrm-accel.cpp).
// The Metal plugin has the same function as nvmtl_bgra_to_2101010 (src/metal-plugin/nvmtl_scanout.c). Two copies on
// purpose: the plugin is a C translation unit built without any kext header (it mirrors the kernel ABI the same way),
// and this header is C++. Not a licence boundary (both sides are PolyForm Noncommercial). Change both together;
// tests/kext/head0_1440_test.cpp pins this one's values.
constexpr uint32_t bgraTo2101010(uint32_t v) {
    return 0xC0000000u | (((v >> 16) & 0xffu) << 22) | (((v >> 22) & 0x3u) << 20) | (((v >> 8) & 0xffu) << 12) |
           (((v >> 14) & 0x3u) << 10) | ((v & 0xffu) << 2) | ((v >> 6) & 0x3u);
}

// The EDID (base block + CTA-861 extensions + b134 DisplayID 1.x extension blocks' Type I timings) has m.
inline bool edidHasMode(const uint8_t *e, uint32_t len, const HeadMode &m, bool allowStd = false) {
    static const uint8_t kHdr[8] = {0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00};
    if (!e || len < 128) return false;
    for (unsigned i = 0; i < 8; i++) if (e[i] != kHdr[i]) return false;
    for (unsigned o = 54; o <= 108; o += 18) if (dtdIs(e + o, m)) return true;
    if (allowStd && edidListsStd(e, len, m)) return true;   // b138: only for the anySize offer
    for (uint32_t b = 128; b + 128 <= len; b += 128) {
        const uint8_t *x = e + b;
        if (x[0] == 0x70) {   // b134: DisplayID extension: section header x[1..4], data blocks from x[5] (tag, rev, length)
            const unsigned end = 5u + x[2] < 127u ? 5u + x[2] : 127u;
            for (unsigned o = 5; o + 3 <= end;) {
                const unsigned tag = x[o], n = x[o + 2];
                if (o + 3 + n > end) break;
                if (tag == 0x03) for (unsigned t = o + 3; t + 20 <= o + 3 + n; t += 20) if (didT1Is(x + t, m)) return true;
                o += 3 + n;
            }
            continue;
        }
        if (x[0] != 0x02 || x[2] < 4 || x[2] > 127) continue;   // CTA-861 block, DTDs from offset x[2]
        for (unsigned o = x[2]; o + 18 <= 127; o += 18) { if (!x[o] && !x[o + 1]) break; if (dtdIs(x + o, m)) return true; }
    }
    return false;
}
// The ids head `head` offers for a w x h surface, in table order (out holds kNMaxModes). b138: anySize (head 0 with
// PhxBringup's phx-p0-keys, a 2560x1440 surface) also offers the rows of other sizes the EDID lists (the desktop resizes).
// vrr (head 0 publishes the VRR timing range) also offers the variable-refresh twins, hdr the HDR twins; the HDR + VRR
// twin needs both.
inline unsigned modeList(unsigned head, const uint8_t *edid, uint32_t len, uint32_t w, uint32_t h, uint32_t *out, bool anySize = false,
                         bool vrr = false, bool hdr = false) {
    const ModeTable t = headModes(head);
    unsigned n = 0;
    for (unsigned i = 0; i < t.n; i++) {
        const bool any = anySize && head == 0 && w == 2560 && h == 1440;
        const bool size = t.m[i].w == w && t.m[i].h == h;
        if (isVrrTwin(t.m[i]) && !(vrr && head == 0)) continue;
        if (isHdrTwin(t.m[i]) && !(hdr && head == 0)) continue;
        if ((size || (any && t.m[i].std == kStdOtherSize)) && edidHasMode(edid, len, t.m[i], any)) out[n++] = t.m[i].id;
    }
    return n;
}
// b138: what phxPipe0SetMode's target_hz carries for m: its rounded Hz when m has the boot surface's size (as before; the
// 1440p rates are keyed by Hz in PhxBringup too), else PhxBringup b137's key height * 1000 + whole Hz (1080060, 480059).
// b145: an HDR twin asks for PhxBringup b145's HDR replay mode, height * 1000 + rounded Hz (1440060, 1440120, 1440144,
// 1440240).
constexpr uint32_t switchKey(const HeadMode &m, uint32_t bootW, uint32_t bootH) {
    return isHdrTwin(m) ? m.h * 1000 + (m.milliHz + 500) / 1000
         : m.w == bootW && m.h == bootH ? (m.milliHz + 500) / 1000 : m.h * 1000 + m.milliHz / 1000;
}
// b138: the bytes per row of m's scan-out: the boot surface's own for its size, else Linux's pitch (the width rounded up to
// 256 pixels, capture v3: 1920 -> 2048, 800 -> 1024, 640 -> 768), which PhxBringup b138's plans write into HUBP0.
// navi32 (C route): the scan-out is the firmware's console aperture, which cannot be reallocated, so a smaller mode is a
// WINDOW inside it. The stride stays the boot surface's - and the plans keep HUBPREQ0_DCSURF_SURFACE_PITCH at the boot
// value too - so the plane fetches exactly the rows the accelerator writes. Returning Linux's tight pitch for a smaller
// mode made the plane fetch a stride nothing wrote, and the 1440p -> 1080p switch failed on 'HUBP0 underflow'.
constexpr uint32_t modeRowBytes(const HeadMode &m, uint32_t bootW, uint32_t bootH, uint32_t bootRowBytes) {
    if (m.w == bootW && m.h == bootH) return bootRowBytes;
    return ((m.w + 255u) & ~255u) * 4u;
}
inline const HeadMode *headMode(unsigned head, uint32_t id) {
    const ModeTable t = headModes(head);
    for (unsigned i = 0; i < t.n; i++) if (t.m[i].id == id) return &t.m[i];
    return nullptr;
}
// b138: the listed mode with these totals and (when two share them: 1080p 60 / 120, 640x480 60 / 59.94) the nearest rate.
inline uint32_t modeForTotalsHz(unsigned head, uint32_t hTotal, uint32_t vTotal, uint32_t milliHz, const uint32_t *ids, unsigned n) {
    uint32_t best = 0, bestD = 0xffffffffu;
    for (unsigned i = 0; i < n; i++) {
        const HeadMode *m = headMode(head, ids[i]);
        if (!m || m->hTotal != hTotal || m->vTotal != vTotal) continue;
        const uint32_t d = m->milliHz > milliHz ? m->milliHz - milliHz : milliHz - m->milliHz;
        if (d < bestD) { bestD = d; best = m->id; }
    }
    return best;
}
// The listed mode whose timing has these totals (OTG H/V_TOTAL + 1), 0 = none. Exact, unlike a 200 ms frame count, which
// is +-1 frame = +-3.5 % at 144 Hz (boot 10-30 21:19: 28 frames -> 139.218 Hz, no mode, the list was dropped).
inline uint32_t modeForTotals(unsigned head, uint32_t hTotal, uint32_t vTotal, const uint32_t *ids, unsigned n) {
    for (unsigned i = 0; i < n; i++) {
        const HeadMode *m = headMode(head, ids[i]);
        if (m && m->hTotal == hTotal && m->vTotal == vTotal) return m->id;
    }
    return 0;
}
// The listed mode a measured refresh is (within 3 %), 0 = none.
inline uint32_t modeFor(unsigned head, uint32_t milliHz, const uint32_t *ids, unsigned n) {
    for (unsigned i = 0; i < n; i++) {
        const HeadMode *m = headMode(head, ids[i]);
        if (m && milliHz >= m->milliHz - m->milliHz * 3 / 100 && milliHz <= m->milliHz + m->milliHz * 3 / 100) return m->id;
    }
    return 0;
}
// A mode's frame period from its pixel clock and totals (the VBL tick of a head whose totals identified the mode: a 200 ms
// frame count at 144 Hz is +-3.5 %; 2056 x 1100 / 325.67 MHz = 6944452 ns, 2200 x 1125 / 148.5 MHz = 16666666 ns).
constexpr uint64_t modeFrameNs(const HeadMode &m) {
    return m.pclk10kHz ? (uint64_t)m.hTotal * m.vTotal * 100000ull / m.pclk10kHz : 16666667ull;
}
// ---- head 0's detailed timings (F1) ----------------------------------------
// What getTimingInfoForDisplayMode reports for head 0's listed modes, so IOFramebuffer saves a startup-timing
// (extSetStartupDisplayMode keeps one only for a kIODetailedTimingValid mode) and CoreDisplay's connect-change handler
// re-applies that mode instead of the default. Each one is the AOC EDID DTD of its plan exactly as IOGraphicsLib's
// EDIDDescToDetailedTiming decodes it (clock in Hz, sync offset = front porch, no borders, polarity from the DTD flags):
// IOFBInstallMode hides a driver mode (kDisplayModeNeverShowFlag) that has an EDID DTD's clock and blanking but another sync.
// The sync of each mode, by id (clock, active and totals are kHead0Modes'):
struct HeadSync { uint32_t id, hSyncOffset, hSyncWidth, vSyncOffset, vSyncWidth; bool hSyncPos, vSyncPos; };
#if PHX_PIPE_DIG == 4
// navi32 (P27QBA-RX): ids 1..5 = 60/100/120/144/165 Hz, read from the plans own OTG registers (2026-11-24). All
// five share hTotal 2720 / hActive 2560 with H_SYNC_A width 32 and H_BLANK_START 2672, i.e. hFrontPorch 112; the
// vertical front porch is V_BLANK_END - V_SYNC_A width: 33 (60/100, vBlank 41), 77 (120/144, vBlank 85) and 17
// (165, vBlank 25), each leaving a 3-line back porch. V_SYNC_A_CNTL bit 0 is set (negative V sync) on 60/100/120/144
// and clear on 165.
static const HeadSync kHead0Sync[] = {
    {1, 112, 32, 33, 5, true, false},
    {2, 112, 32, 33, 5, true, false},
    {3, 112, 32, 77, 5, true, false},
    {4, 112, 32, 77, 5, true, false},
    {5, 112, 32, 17, 5, true, true},
};
#else
static const HeadSync kHead0Sync[] = {
    {1, 88, 44, 4, 5, true, true},   // base DTD @0x36, flags 0x1e; the 60 plan's OTG0 H_SYNC_A 0x2c, V_SYNC_A 5
    {2, 24, 32, 3, 5, true, true},   // CTA DTD @0xa7, flags 0x1e; the 144 plans' OTG0 H_SYNC_A 0x20, V_SYNC_A 5
    {3, 48, 32, 3, 5, true, false},  // b128 LG DTDs: front porch 48 / 3, sync 32 / 5, flags 0x1a (H+, V-; OTG0 V_SYNC_A_CNTL 1)
    {4, 48, 32, 3, 5, true, false},
    {5, 48, 32, 3, 5, true, false},
    {6, 48, 32, 3, 5, true, false},  // b134 DisplayID Type I: H offset 48 (+), sync 32, V offset 3 (-), sync 5
    // b138: as Linux drove them (capture v3 OTG0 H/V_BLANK_START, H/V_SYNC_A and their polarity bits)
    {7, 88, 44, 4, 5, true, true},
    {8, 16, 144, 1, 3, true, true},
    {9, 24, 136, 3, 6, false, false},
    {10, 40, 128, 1, 4, true, true},
    {11, 16, 96, 10, 2, false, false},
    {12, 16, 96, 10, 2, false, false},
    {13, 48, 32, 3, 5, true, false},  // the variable twin: id 6's
    {14, 48, 32, 3, 5, true, false},  // the HDR twins: 3..6's
    {15, 48, 32, 3, 5, true, false},
    {16, 48, 32, 3, 5, true, false},
    {17, 48, 32, 3, 5, true, false},
    {18, 48, 32, 3, 5, true, false},  // Variable with HDR: id 6's
    // navi32 (P27QBA-RX): the DIG4 rows 19..23, read from the plans' own OTG registers (2026-11-24). All five share
    // hTotal 2720 / hActive 2560 with H_SYNC_A width 32 and H_BLANK_START 2672, i.e. hFrontPorch 112; the vertical
    // side is vFrontPorch = V_BLANK_END - V_SYNC_A width, which gives 33 (60/100, vBlank 41), 77 (120/144, vBlank 85)
    // and 17 (165, vBlank 25), and every one leaves a 3-line back porch. V_SYNC_A_CNTL bit 0 is set (negative V sync)
    // on 60/100/120/144 and clear on 165.
    {19, 112, 32, 33, 5, true, false},
    {20, 112, 32, 33, 5, true, false},
    {21, 112, 32, 77, 5, true, false},
    {22, 112, 32, 77, 5, true, false},
    {23, 112, 32, 17, 5, true, true},
};
#endif
// b128: the refresh rate PhxBringup's phxPipe0SetMode takes (60 / 120 / 144) for a listed mode: milliHz rounded, so the
// LG's 59.951 Hz asks for 60 (milliHz / 1000 gave 59, which phxPipe0SetMode refuses); the AOC's 60000 / 144000 unchanged.
constexpr uint32_t switchHz(const HeadMode &m) { return (m.milliHz + 500) / 1000; }
struct DetailedTiming {
    uint64_t pixelHz;
    uint32_t hActive, hBlank, hSyncOffset, hSyncWidth, vActive, vBlank, vSyncOffset, vSyncWidth;
    bool hSyncPos, vSyncPos;
};
// Adaptive Sync: the lines a frame of `t` may stretch by to reach minVHz (IODetailedTimingInformationV2::
// verticalBlankingExtension; Apple's AMD driver: max V_TOTAL = vActive + vBlank + extension). 0 when the mode's own rate
// is at or below minVHz, or the timing is empty.
inline uint32_t vrrExtension(const DetailedTiming &t, uint32_t minVHz) {
    const uint64_t ht = t.hActive + t.hBlank, vt = t.vActive + t.vBlank;
    if (!ht || !vt || !minVHz || !t.pixelHz) return 0;
    const uint64_t vMax = t.pixelHz / (ht * minVHz);
    return vMax > vt ? static_cast<uint32_t>(vMax - vt) : 0u;
}
// Head 0's mode id -> its detailed timing; false for head 1 (no detailed timing, as before) and for unknown ids.
inline bool detailedTiming(unsigned head, uint32_t id, DetailedTiming *out) {
    const HeadMode *m = head == 0 ? headMode(0, id) : nullptr;
    if (!m || !out) return false;
    for (const HeadSync &s : kHead0Sync) {
        if (s.id != id) continue;
        *out = {(uint64_t)m->pclk10kHz * 10000ull, m->w, m->hTotal - m->w, s.hSyncOffset, s.hSyncWidth,
                m->h, m->vTotal - m->h, s.vSyncOffset, s.vSyncWidth, s.hSyncPos, s.vSyncPos};
        return true;
    }
    return false;
}
// head 1's names (m7modes1 .. m7gamma1, host-tested)
inline unsigned head1ModeList(const uint8_t *edid, uint32_t len, uint32_t w, uint32_t h, uint32_t out[kNHead1Modes]) { return modeList(1, edid, len, w, h, out); }
inline const HeadMode *head1Mode(uint32_t id) { return headMode(1, id); }
inline uint32_t head1ModeForTotals(uint32_t hTotal, uint32_t vTotal, const uint32_t *ids, unsigned n) { return modeForTotals(1, hTotal, vTotal, ids, n); }
inline uint32_t head1ModeFor(uint32_t milliHz, const uint32_t *ids, unsigned n) { return modeFor(1, milliHz, ids, n); }
// PhxBringup's switch result (PhxNativeABI.h phx_pipe2_setmode.result = phxp2::SwRes) -> what setDisplayMode does (R0 D9-D12):
// Success only when the target is lit; refused = NotReady (nothing touched); fell back = IOError with the old id;
// dark = IOError + head 1 offline (connect-change interrupt), else WindowServer keeps drawing to a dead head.
enum SwAction : int { kActDone = 0, kActRefused = 1, kActFellBack = 2, kActDark = 3 };
constexpr int swAction(int swRes) {
    return swRes == 0 || swRes == 1 ? kActDone : swRes == 2 ? kActRefused : swRes == 3 ? kActFellBack : kActDark;
}
// Head 0 (b101 phx_pipe0_setmode.result = phxp0::Res: 0 done, 1 same, 2 refused, 3 fell back, 4 dark; -1 not run) uses the
// same numbers and the same mapping; head 0 stays online on dark (it is the console and the head the accelerator paces on;
// the GOP relights 1080p60 at the next boot), so setDisplayMode only returns the error.
constexpr int p0Action(int res) { return res < 0 ? kActRefused : swAction(res); }

// ---- the heads' EDID fallback -----------------------------------------------------------------------------------------
// When the live read fails, a head serves the EDID of the monitor its source names: DDC1 = the Acer (HDMI, kPhxEDID in
// phxfb.cpp), any DP AUX = the AOC 24G2W1G4 (the Linux 10-23 AUX2 capture below,
// with its serial number fields cleared in this release: ID serial bytes 12-15 = 0, the 0xFF serial descriptor empty, checksum
// byte 127 recomputed; md5 8dbf52e4d6780688085d19e70e42cefd). It is a generic example of that model, not anyone's monitor.
enum : int { kFallbackAcer = 0, kFallbackAoc = 1 };
constexpr int fallbackFor(uint32_t src) { return (src & 0xF0) == 0x20 ? kFallbackAoc : kFallbackAcer; }
// phxfb.cpp loadEdid's choice for head `head` (srcValid = phxddc::validSource(src), src = the source the read reported,
// which PhxBringup writes back even when the read fails). Both heads follow their source: head 0 used to keep kPhxEDID
// whatever its source, so the AOC on pipe 0 (DP AUX) got the Acer's EDID when its live read failed. With no
// valid source (no provider, -phxedidstatic, head 1 on a kext older than b81) each head keeps its former default.
constexpr int fallbackForHead(unsigned head, bool srcValid, uint32_t src) {
    return srcValid ? fallbackFor(src) : (head != 0 ? kFallbackAoc : kFallbackAcer);
}
static const uint8_t kAocEdid[256] = {
    0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00, 0x05, 0xe3, 0x02, 0x24,
    0x00, 0x00, 0x00, 0x00, 0x1b, 0x21, 0x01, 0x04, 0xa5, 0x35, 0x1e, 0x78,
    0x3b, 0x0a, 0x85, 0xaa, 0x4f, 0x46, 0xab, 0x27, 0x0d, 0x50, 0x54, 0xbf,
    0xef, 0x00, 0xd1, 0xc0, 0x81, 0x80, 0x31, 0x68, 0x31, 0x7c, 0x45, 0x68,
    0x45, 0x7c, 0x61, 0x68, 0x61, 0x7c, 0x02, 0x3a, 0x80, 0x18, 0x71, 0x38,
    0x2d, 0x40, 0x58, 0x2c, 0x45, 0x00, 0x0f, 0x28, 0x21, 0x00, 0x00, 0x1e,
    0x00, 0x00, 0x00, 0xff, 0x00, 0x0a, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20,
    0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x00, 0x00, 0x00, 0xfc, 0x00, 0x32,
    0x34, 0x47, 0x32, 0x57, 0x31, 0x47, 0x34, 0x0a, 0x20, 0x20, 0x20, 0x20,
    0x00, 0x00, 0x00, 0xfd, 0x00, 0x30, 0x90, 0xa0, 0xa0, 0x21, 0x01, 0x0a,
    0x20, 0x20, 0x20, 0x20, 0x20, 0x20, 0x01, 0x1d, 0x02, 0x03, 0x27, 0xf1,
    0x4c, 0x01, 0x03, 0x05, 0x14, 0x04, 0x13, 0x1f, 0x12, 0x02, 0x11, 0x90,
    0x3f, 0x23, 0x09, 0x07, 0x07, 0x83, 0x01, 0x00, 0x00, 0x6d, 0x1a, 0x00,
    0x00, 0x02, 0x01, 0x30, 0x90, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x37,
    0x7f, 0x80, 0x88, 0x70, 0x38, 0x14, 0x40, 0x18, 0x20, 0x35, 0x00, 0x0f,
    0x28, 0x21, 0x00, 0x00, 0x1e, 0x86, 0x6f, 0x80, 0xa0, 0x70, 0x38, 0x40,
    0x40, 0x30, 0x20, 0x35, 0x00, 0x0f, 0x28, 0x21, 0x00, 0x00, 0x1e, 0xfe,
    0x5b, 0x80, 0xa0, 0x70, 0x38, 0x35, 0x40, 0x30, 0x20, 0x35, 0x00, 0x0f,
    0x28, 0x21, 0x00, 0x00, 0x1e, 0x2a, 0x44, 0x80, 0xa0, 0x70, 0x38, 0x27,
    0x40, 0x30, 0x20, 0x35, 0x00, 0x0f, 0x28, 0x21, 0x00, 0x00, 0x1a, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x4e,
};

}  // namespace phxhead
