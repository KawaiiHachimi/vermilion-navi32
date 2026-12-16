// SPDX-License-Identifier: MIT
// PhxFrl.h (b173): HDMI FRL link-only test for the Navi 32 HDMI port: tear down the TMDS link and train FRL 12G x4,
// following Linux (link_hdmi_frl.c hdmi_frl_perform_link_training, dcn30_hpo_frl_link_encoder.c) and the sequence
// captured from Linux on this board (DMUB words verbatim). NO video stream is set up: after a pass the TV shows nothing.
// Kernel-free: the kext and the host test supply Ops. Off by default (debug.phxfrl, root).
//   mode 1 = dry run: checks + reads only, nothing written, nothing torn down.
//   mode 2 = real run. Past step 3 the picture is gone; a reboot restores 4K60.
#pragma once
#include <stdint.h>
#include <string.h>
#include "PhxFrlStream.h"
#include "PhxFrlUp.h"

namespace phxfrl {

// b199: optional hook the kext sets (debug.phxfrl_audio=3): phase 0 runs just before the HDMI stream encoder is switched on, phase 1 after the last
// DENTIST write. Linux sets the audio up in between those two. Null = nothing runs.
inline void (*gAudioHook)(int phase) = nullptr;

constexpr uint32_t kRegLinkCtl = 0x995b, kRegClkCtl = 0x995c, kRegFrlCfg = 0x9965;   // HDMI_LINK_ENC_CONTROL / CLK_CTRL / FRL_ENC_CONFIG
constexpr uint8_t kScdcSinkVer = 0x01, kScdcSrcVer = 0x02, kScdcUpdate0 = 0x10, kScdcTmds = 0x20, kScdcCfg1 = 0x31,
                  kScdcFlags0 = 0x40, kScdcLtp = 0x41;
constexpr uint8_t kRate12G4 = 6, kFfe = 3, kCfg1Want = kRate12G4 | (kFfe << 4);   // 0x36 as Linux wrote

enum Rc : int { kPass = 0, kRefused = 1, kScdcFail = 2, kDmubFail = 3, kTimeout = 4, kLowerRate = 5, kFfeRequest = 6, kNoStart = 7, kDryOk = 8 };
enum Step : int { sNone, sPre, sSrcVer, sTmdsOff, sPhyOff, sPhyOn, sHpo, sFltReady, sEq, sRate, sTrain, sEnableOut, sStart, sDone, sStream };

struct Ops {
    void *c;
    int (*scdcRd)(void *c, uint8_t off, uint8_t *v);           // 0 = ok
    int (*scdcWr)(void *c, uint8_t off, uint8_t v);
    uint32_t (*regRd)(void *c, uint32_t r);
    void (*regWr)(void *c, uint32_t r, uint32_t v);            // the caller lets only the three HPO registers through
    int (*dmub)(void *c, const uint32_t *cmd);                 // 16 dwords; 0 = ok (caller checks the shape with shapeOk)
    void (*delayUs)(void *c, uint32_t us);
    uint64_t (*nowUs)(void *c);
    uint32_t (*dal)(void *c, uint32_t msg, uint32_t arg);       // b174: DAL -> PMFW mailbox, 1 = OK (null for modes 1/2)
};

struct Result {
    int rc = kRefused, step = sNone;
    const char *why = "";
    uint8_t sinkVer = 0, flags0 = 0, cfg1 = 0, upd = 0, ltp[2] = {0, 0}, rcSub = 0;
    unsigned iters = 0, flt = 0;
    uint32_t cfg9965 = 0;
    uint32_t elapsedMs = 0;
    int dalFail = 0;
    uint8_t err[3] = {0, 0, 0};
    uint32_t otg = 0, dig = 0;
    unsigned verified = 0, mmN = 0;
    uint32_t mmReg[14] = {}, mmWant[14] = {}, mmGot[14] = {};
};

// The exact DMUB commands (Linux capture, 4K120 SDR switch on this board). Rest of each 16-dword command is zero.
static const uint32_t kCmdPhyOff[3]   = {0x3c000180u, 0x00030003u, 0x00000000u};   // + dword3 0xf60c0001
static const uint32_t kCmdPhyOn[3]    = {0x3c000180u, 0x04040103u, 0x0001046au};   // + dword3 0x00000001
static const uint32_t kCmdEq[3]       = {0x3c000180u, 0x04000b03u, 0x00001a0au};   // + dword3 0xf60c0001
static const uint32_t kTail[3]        = {0xf60c0001u, 0x00000001u, 0xf60c0001u};
inline void build(uint32_t *out, const uint32_t *w3, uint32_t d3) {
    for (unsigned i = 0; i < 16; i++) out[i] = 0;
    for (unsigned i = 0; i < 3; i++) out[i] = w3[i];
    out[3] = d3;
}
// b213: the transmitter disable Linux sends when it leaves FRL (back-to-4K60 / 1080p capture): lane byte 0x04, not 0x03
static const uint32_t kCmdPhyOffTd[3] = {0x3c000180u, 0x00040003u, 0x00000000u};   // + dword3 0xf60c0001
// b214: the 4K60 TMDS restart of the same capture
static const uint32_t kCmdPixClk594[3] = {0x10000280u, 0x005aa320u, 0x00032017u};   // SET_PIXEL_CLOCK 594 MHz, dword3 0
static const uint32_t kCmdEncTmds[3]   = {0x0c000080u, 0x04030f03u, 0x0000e808u};   // encoder setup, dword3 0
static const uint32_t kCmdPhyOnTmds[3] = {0x3c000180u, 0x04030103u, 0x0000e808u};   // TMDS transmitter enable, + dword3 0xf6000001
inline bool shapeOk(const uint32_t *c) {
    uint32_t x[16];
    const struct { const uint32_t *w; uint32_t d; } k[7] = {{kCmdPhyOff, kTail[0]}, {kCmdPhyOn, kTail[1]}, {kCmdEq, kTail[2]}, {kCmdPhyOffTd, kTail[0]},
                                                          {kCmdPixClk594, 0u}, {kCmdEncTmds, 0u}, {kCmdPhyOnTmds, 0xf6000001u}};
    for (const auto &e : k) { build(x, e.w, e.d); if (!memcmp(x, c, sizeof x)) return true; }
    return false;
}
inline bool regWriteAllowed(uint32_t r) { return r == kRegLinkCtl || r == kRegClkCtl || r == kRegFrlCfg; }
// b174 (mode 3): plus the registers of the generated tables.
// b185: + HUBP0 surface config and CNVC0 pixel format (the scan-out format of the HDR twin: 0xa ARGB2101010, 8 ARGB8888)
inline bool regWriteAllowed3(uint32_t r) { return regWriteAllowed(r) || streamRegAllowed(r) || r == 0x03AA5u || r == 0x0418Fu; }
// DAL messages of the Linux switch that set the display clocks: SetHardMinByFreq (9) DISPCLK 1228 / DPPCLK 1228 / DCFCLK 400 MHz,
// SetMinDeepSleepDcfclk (13) 150 MHz.
inline bool dalAllowed(uint32_t msg, uint32_t arg) {
    return (msg == 9 && (arg == 0x804ccu || arg == 0x904ccu || arg == 0xb0190u || arg == 0xc061cu)) || (msg == 13 && arg == 0x96u);
}
// b213: registers the teardown writes (stream encoder clocks, generic packets, HPO FRL encoder)
inline bool regWriteAllowedTd(uint32_t r) {
    return regWriteAllowed3(r) || upRegAllowed(r) || r == 0x03AE9u || r == 0x03AEAu || r == 0x03B03u || r == 0x03B04u || r == 0x03B05u || r == 0x03B06u || r == 0x03B1Cu ||
           r == 0x098d6u || r == 0x098dfu || r == 0x098d3u || r == 0x00128u || r == 0x03519u ||
           (r >= 0x098e6u && r <= 0x098f0u) || r == 0x09966u;
}
template <unsigned N> inline void applyW(const Ops &o, const W (&t)[N]) {
    for (const W &w : t) { if (w.us) o.delayUs(o.c, w.us); o.regWr(o.c, w.reg, w.val); }
}

inline void upd(const Ops &o, uint32_t r, uint32_t mask, uint32_t val) { o.regWr(o.c, r, (o.regRd(o.c, r) & ~mask) | (val & mask)); }

// Linux set_training_pattern: lane patterns are (request - 1); a value >= 8 leaves the lane alone.
inline void setPatterns(const Ops &o, uint32_t p0, uint32_t p1, uint32_t p2, uint32_t p3) {
    upd(o, kRegFrlCfg, 2u, 2u);
    const uint32_t p[4] = {p0, p1, p2, p3};
    for (unsigned i = 0; i < 4; i++) if (p[i] < 8) upd(o, kRegFrlCfg, 0xFu << (16 + 4 * i), p[i] << (16 + 4 * i));
}

// The checks both modes make (reads only). Returns true when the TV is in TMDS mode and ready for FLT.
inline bool precheck(const Ops &o, Result &r) {
    r.step = sPre;
    if (o.scdcRd(o.c, kScdcSinkVer, &r.sinkVer) || o.scdcRd(o.c, kScdcFlags0, &r.flags0) || o.scdcRd(o.c, kScdcCfg1, &r.cfg1) ||
        o.scdcRd(o.c, kScdcUpdate0, &r.upd)) { r.rc = kScdcFail; r.why = "SCDC read failed"; return false; }
    if (r.sinkVer != 1) { r.rc = kRefused; r.why = "sink SCDC version is not 1"; return false; }
    if (!(r.flags0 & 0x40)) { r.rc = kRefused; r.why = "sink FLT_ready not set"; return false; }
    if (r.cfg1 & 0xF) { r.rc = kRefused; r.why = "sink already has an FRL rate set"; return false; }
    return true;
}

// b175: after the run, read back every register of the tables and compare with the last value written to it.
template <unsigned N> inline void lastOf(const W (&t)[N], uint32_t *regs, uint32_t *vals, unsigned &n) {
    for (const W &w : t) {
        unsigned i = 0;
        while (i < n && regs[i] != w.reg) i++;
        if (i == n) { if (n >= 160) continue; regs[n] = w.reg; n++; }
        vals[i] = w.val;
    }
}
inline void verify(const Ops &o, Result &r) {
    uint32_t regs[160], vals[160];
    unsigned n = 0;
    lastOf(kP1Dig, regs, vals, n); lastOf(kP2Clk, regs, vals, n); lastOf(kP3Enc, regs, vals, n); lastOf(kP1b, regs, vals, n);
    lastOf(kP4Dto, regs, vals, n); lastOf(kP5Strm, regs, vals, n); lastOf(kP6Otg, regs, vals, n); lastOf(kP8Dccg, regs, vals, n);
    lastOf(kP7Dent, regs, vals, n); lastOf(kP9Vis, regs, vals, n);
    r.verified = n;
    for (unsigned i = 0; i < n; i++) {
        const uint32_t got = o.regRd(o.c, regs[i]);
        if (got != vals[i]) { if (r.mmN < 14) { r.mmReg[r.mmN] = regs[i]; r.mmWant[r.mmN] = vals[i]; r.mmGot[r.mmN] = got; } r.mmN++; }
    }
}

inline void fail(const Ops &o, Result &r, int rc, const char *why) {
    r.rc = rc; r.why = why;
    o.scdcWr(o.c, kScdcCfg1, 0);                  // Linux: clear the link setting on a failed training
    upd(o, kRegFrlCfg, 2u, 0);                    // no training pattern
}

// mode 2. maxMs bounds the training loop (Linux: 220 ms, 320 ms at >= 16G).
// b181: HDR10 signalling captured from Linux (4K120 SDR -> HDR on, same board and TV): AVI infoframe with extended colourimetry
// BT.2020 (PB2 0xe8, PB3 EC=110; Q = full range as in b179, checksum byte adjusted) and the HDR static-metadata (DRM) infoframe,
// EOTF 2 = PQ, in generic packet slot 0x24; then the packet-enable words. The mastering values are Linux's, not macOS's.
static const W kPHdr[] = {
    {0x09935, 0x00000010, 0}, {0x09931, 0x00000000, 0},
    {0x09932, 0x000d0282, 0}, {0x09932, 0xe8e81ef6, 0}, {0x09932, 0x00000076, 0}, {0x09932, 0x000008cb, 0}, {0x09932, 0x00001131, 0},
    {0x09932, 0x00000000, 0}, {0x09932, 0x00000000, 0}, {0x09932, 0x00000000, 0}, {0x09932, 0x00000000, 0},
    {0x09934, 0x00000001, 0},
    {0x09935, 0x00000010, 0}, {0x09931, 0x00000024, 0},
    {0x09932, 0x001a0187, 0}, {0x09932, 0x4800022a, 0}, {0x09932, 0x3439088a, 0}, {0x09932, 0x969baa21, 0}, {0x09932, 0x1308fc19, 0},
    {0x09932, 0x0040423d, 0}, {0x09932, 0x00000000, 0}, {0x09932, 0x00000000, 0}, {0x09932, 0x00000000, 0},
    {0x09934, 0x00000010, 0},
    {0x098e6, 0x00030003, 0}, {0x098eb, 0x00000002, 0},
};
// b182: HDR10 (hdr = true) or plain SDR signalling (false) on a stream that already runs (the macOS 4K120 mode or mode 4): only the
// infoframe / packet-enable writes of kPHdr / kPSdr. Refused unless the sink is on FRL (SCDC Config_1 = 0x36). No reboot needed.
static const W kPSdr[] = {
    {0x09935, 0x00000010, 0}, {0x09931, 0x00000000, 0},
    {0x09932, 0x000d0282, 0}, {0x09932, 0x88281e16, 0}, {0x09932, 0x00000076, 0}, {0x09932, 0x000008cb, 0}, {0x09932, 0x00001131, 0},
    {0x09932, 0x00000000, 0}, {0x09932, 0x00000000, 0}, {0x09932, 0x00000000, 0}, {0x09932, 0x00000000, 0},
    {0x09934, 0x00000001, 0},
    {0x098e6, 0x00000003, 0}, {0x098eb, 0x00000000, 0},
};
// b186: HDMI VRR signalling. The VTEM (Video Timing Extended Metadata, an HDMI 2.1 extended-metadata packet) in generic packet 12 as
// Linux's dcn30 HPO FRL encoder does (hpo_enc3_update_hdmi_info_packets: index 12 = info_frame->vtem). Layout as the encoder's DSC
// EMP: hb0 0x7f, hb1 first | last, hb2 sequence 0, PB0 = New | VFR | Sync (0x86), PB2 organisation 1 (HDMI), PB4 data-set tag 1 (VTEM),
// PB6 length 4, MD0 = VRR_EN (bit 0), MD1 = base vfront, MD2 = base refresh rate bits 9:8 (+ RB bit 2), MD3 = bits 7:0.
// Register mapping from the captured Linux writes: packet n sits at dword offset 9 n of the packet RAM (AVI 0, DRM = index 4 at 0x24),
// 0x9934 = 1 << n (frame update), enable = HDMI_TB_ENC_GENERIC_PACKET_CONTROL1 (0x98e7) bits 16/17 for packet 12 (SEND, CONT),
// line = PACKET12_13_LINE (0x98ef) low field = 2. on = false sends the packet with VRR_EN = 0 (the sink leaves VRR), keeps it running.
inline void vtemSend(const Ops &o, bool on, uint32_t hz, uint32_t vfront) {
    const uint32_t md0 = on ? 1u : 0u;
    const uint32_t w[9] = {
        0x0000c07fu,                                              // hb0 0x7f, hb1 0xc0 (first, last), hb2 0
        0x00010086u,                                              // PB0 0x86, PB1 0, PB2 1, PB3 0
        0x00000001u | (4u << 16) | (md0 << 24),                   // PB4 1, PB5 0, PB6 4, PB7 = MD0
        (vfront & 0xffu) | (((hz >> 8) & 3u) << 8) | ((hz & 0xffu) << 16),   // MD1, MD2, MD3
        0, 0, 0, 0, 0,
    };
    o.regWr(o.c, 0x09935, 0x00000010);
    o.regWr(o.c, 0x09931, 12u * 9u);
    for (unsigned i = 0; i < 9; i++) o.regWr(o.c, 0x09932, w[i]);
    o.regWr(o.c, 0x09934, 1u << 12);
    o.regWr(o.c, 0x098ef, 2u);
    o.regWr(o.c, 0x098e7, o.regRd(o.c, 0x098e7) | 0x00030000u);
}
// b213: leave FRL as Linux does (capture "back60"/"down1080", same board and TV). The picture goes; the TV is left with FRL off and
// the transmitter disabled so the firmware (restart) or a later mode set can bring up a plain link. Order as captured.
inline void teardown(const Ops &o, Result &r) {
    uint32_t cmd[16];
    uint8_t v = 0;
    r.step = sStream;
    o.regWr(o.c, 0x098d6, 0x01000000u);           // stream encoder clock ramp adjuster
    o.regWr(o.c, 0x098df, 0x00000000u);           // HDMI_TB_ENC_CONTROL off
    o.regWr(o.c, 0x098d3, 0x00001110u);           // stream encoder clock control
    o.regWr(o.c, 0x00128, 0x00000006u);           // DTBCLK_P_CNTL
    o.regWr(o.c, 0x03519, 0x00000010u);           // HDMISTREAMCLK_CNTL
    r.step = sTmdsOff;
    o.scdcRd(o.c, kScdcCfg1, &v);
    r.cfg1 = v;
    if (o.scdcWr(o.c, kScdcCfg1, 0)) { r.rc = kScdcFail; r.why = "clear Config_1"; return; }   // FRL off at the sink
    o.scdcRd(o.c, kScdcUpdate0, &v);
    o.scdcRd(o.c, kScdcSinkVer, &v);
    o.scdcWr(o.c, kScdcSrcVer, 1);
    o.scdcWr(o.c, kScdcTmds, 0);
    for (uint32_t reg = 0x098e6; reg <= 0x098f0; reg++) o.regWr(o.c, reg, 0);   // generic packets off
    o.regWr(o.c, kRegFrlCfg, 0x00000003u);
    o.regWr(o.c, kRegLinkCtl, 0x00000000u);       // HPO FRL link encoder off
    o.regWr(o.c, kRegClkCtl, 0x00000002u);
    o.regWr(o.c, 0x09966, 0x001ec000u);
    r.step = sPhyOff;
    build(cmd, kCmdPhyOffTd, kTail[0]);
    if (o.dmub(o.c, cmd)) { r.rc = kDmubFail; r.why = "DMUB transmitter disable"; return; }
    r.rc = kPass; r.step = sDone; r.why = "FRL torn down (transmitter disabled, Config_1 = 0)";
}
// b214: snapshot of the 4K60 state the FRL start overwrites, and the way back. Registers: every one of the generated stream tables
// plus the HUBP0 timing registers b205 sets and the scan-out format.
static const uint32_t kUpExtra[] = {0x03AE9, 0x03AEA, 0x03B03, 0x03B04, 0x03B05, 0x03B06, 0x03B1C, 0x0418F, 0x03AA5};
inline unsigned snapshot(const Ops &o, uint32_t *rg, uint32_t *vl, unsigned cap) {
    unsigned n = 0;
    for (uint32_t x : kStreamRegs) if (n < cap) { rg[n] = x; vl[n] = o.regRd(o.c, x); n++; }
    for (uint32_t x : kUpExtra) if (n < cap) { rg[n] = x; vl[n] = o.regRd(o.c, x); n++; }
    return n;
}
template <unsigned N> inline void restorePhase(const Ops &o, const W (&t)[N], const uint32_t *rg, const uint32_t *vl, unsigned n, uint32_t *done, unsigned &nd) {
    for (const W &w : t) {
        bool seen = false;
        for (unsigned i = 0; i < nd; i++) if (done[i] == w.reg) { seen = true; break; }
        if (seen) continue;
        for (unsigned i = 0; i < n; i++) if (rg[i] == w.reg) {
            if (w.us) o.delayUs(o.c, w.us);
            o.regWr(o.c, w.reg, vl[i]);
            if (nd < 256) done[nd++] = w.reg;
            break;
        }
    }
}
inline void up(const Ops &o, Result &r, const uint32_t *rg, const uint32_t *vl, unsigned n, bool dry, unsigned skip = 0) {
    uint8_t c1 = 0;
    r.step = sPre;
    if (n == 0) { r.rc = kRefused; r.why = "no 4K60 snapshot (the FRL start of this boot did not run)"; return; }
    if (o.scdcRd(o.c, kScdcCfg1, &c1)) { r.rc = kScdcFail; r.why = "SCDC read"; return; }
    r.cfg1 = c1;
    if (dry) {
        r.verified = n; r.mmN = 0;
        for (unsigned i = 0; i < n; i++) {
            const uint32_t g = o.regRd(o.c, rg[i]);
            if (g != vl[i]) { if (r.mmN >= skip && r.mmN - skip < 14) { r.mmReg[r.mmN - skip] = rg[i]; r.mmWant[r.mmN - skip] = vl[i]; r.mmGot[r.mmN - skip] = g; } r.mmN++; }
        }
        r.rc = kDryOk; r.why = "dry run: snapshot vs now (verified = registers in the snapshot, mismatches = would change)";
        return;
    }
    teardown(o, r);                                    // Config_1 = 0, HPO off, DMUB transmitter disable
    if (r.rc != kPass) return;
    uint32_t cmd[16];
    r.step = sStream;
    for (unsigned i = 0; i < sizeof kUp / sizeof kUp[0]; i++) {
        const UpEv &e = kUp[i];
        r.iters = i;
        if (e.us) o.delayUs(o.c, e.us);
        if (e.kind == 0) { o.regWr(o.c, e.reg, e.val); continue; }
        if (e.kind == 20) { if (o.scdcWr(o.c, kScdcTmds, static_cast<uint8_t>(e.val))) { r.rc = kScdcFail; r.why = "write TMDS_Config 3"; return; } continue; }
        if (e.kind == 11) build(cmd, kCmdPixClk594, 0u);
        else if (e.kind == 12) build(cmd, kCmdEncTmds, 0u);
        else build(cmd, kCmdPhyOnTmds, 0xf6000001u);
        r.step = e.kind == 13 ? sPhyOn : sStream;
        if (o.dmub(o.c, cmd)) { r.rc = kDmubFail; r.why = e.kind == 11 ? "DMUB pixel clock 594 MHz" : e.kind == 12 ? "DMUB encoder setup" : "DMUB TMDS transmitter enable"; return; }
    }
    r.step = sStream;
    for (uint32_t x : kUpExtra) {
        if (x == 0x0418Fu || x == 0x03AA5u) continue;   // b220: leave the scan-out format alone
        for (unsigned i = 0; i < n; i++) if (rg[i] == x) { o.regWr(o.c, x, vl[i]); break; }
    }
    o.delayUs(o.c, 200000);
    o.scdcRd(o.c, 0x40, &r.flags0); o.scdcRd(o.c, 0x10, &r.upd); o.scdcRd(o.c, 0x20, &r.ltp[0]); o.scdcRd(o.c, 0x21, &r.ltp[1]);   // b215
    r.rc = kPass; r.step = sDone; r.why = "4K60 sequence replayed from the snapshot (TMDS transmitter enabled, scrambling on)";
}
inline void sinkStatus(const Ops &o, Result &r) {   // b217: reads only
    uint8_t v = 0;
    r.step = sPre;
    if (o.scdcRd(o.c, kScdcCfg1, &v)) { r.rc = kScdcFail; r.why = "SCDC read"; return; }
    r.cfg1 = v;
    o.scdcRd(o.c, 0x40, &r.flags0); o.scdcRd(o.c, 0x10, &r.upd); o.scdcRd(o.c, 0x20, &r.ltp[0]); o.scdcRd(o.c, 0x21, &r.ltp[1]);
    o.scdcRd(o.c, 0x41, &r.err[0]);
    r.rc = kPass; r.step = sDone; r.why = "sink status read (flags0 = 0x40, err[0] = 0x41, ltp = 0x20,0x21)";
}
inline void hdrOnly(const Ops &o, Result &r, bool hdr) {
    uint8_t c1 = 0;
    if (o.scdcRd(o.c, kScdcCfg1, &c1) || c1 != kCfg1Want) { r.rc = kRefused; r.why = "no FRL 12G x4 stream running (start 4K120 first)"; return; }
    if (hdr) applyW(o, kPHdr); else applyW(o, kPSdr);
    // b185: the HDR twin scans out ARGB2101010 (Linux writes 0xa at 4K120 in both states; the link already carries 12 bpc: HDMI_TB_ENC_PIXEL_FORMAT 0x201),
    // the plain entry ARGB8888 as macOS programs it. PhxAccel reads the format through phxScanFmt after the switch and copies accordingly.
    const uint32_t fmt = hdr ? 0x0au : 0x08u;
    o.regWr(o.c, 0x0418F, fmt);
    o.regWr(o.c, 0x03AA5, fmt);
    r.cfg1 = c1; r.rc = kPass; r.step = sStream;
    r.why = hdr ? "HDR10 infoframes sent" : "SDR infoframes sent";
}
inline void realRun(const Ops &o, Result &r, uint32_t maxMs = 220, bool stream = false, bool plane = false, bool hdr = false) {
    if (!precheck(o, r)) return;
    const uint64_t t0 = o.nowUs(o.c);
    uint32_t cmd[16];
    r.step = sSrcVer;
    if (o.scdcWr(o.c, kScdcSrcVer, 1)) { r.rc = kScdcFail; r.why = "write Source_Version"; return; }
    r.step = sTmdsOff;
    if (o.scdcWr(o.c, kScdcTmds, 0)) { r.rc = kScdcFail; r.why = "write TMDS_Config"; return; }
    // ---- point of no return: the picture goes here ----
    r.step = sPhyOff;
    if (stream) applyW(o, kP1Dig);                // DIG3: HDMI packets off, FIFO, back-end select (as Linux, before the PHY switch)
    build(cmd, kCmdPhyOff, kTail[0]);
    if (o.dmub(o.c, cmd)) { r.rc = kDmubFail; r.why = "DMUB transmitter disable"; return; }
    if (stream) applyW(o, kP2Clk);                // OTG down, pixel clock to the DTO, OTG timing, test pattern, OTG up
    if (stream) applyW(o, kP3Enc);                // HDMI stream encoder format, AVI infoframe
    r.step = sPhyOn;
    build(cmd, kCmdPhyOn, kTail[1]);
    if (o.dmub(o.c, cmd)) { r.rc = kDmubFail; r.why = "DMUB FRL transmitter enable"; return; }
    if (stream) applyW(o, kP1b);                  // b175: DIG3 bits whose first write did not hold in build 174
    r.step = sHpo;   // Linux hpo_frl_link_enc3_setup_link_encoder
    upd(o, kRegClkCtl, 1u, 1u);
    upd(o, kRegFrlCfg, 1u, 1u);                   // 4 lanes
    upd(o, kRegLinkCtl, 0x11u, 0x10u);            // enable 0, soft reset 1
    upd(o, kRegLinkCtl, 0x10u, 0u);
    upd(o, kRegLinkCtl, 1u, 1u);                  // enable
    r.step = sFltReady;   // as the Linux capture: version, FLT_ready, clear a pending update
    uint8_t v = 0;
    if (o.scdcRd(o.c, kScdcCfg1, &v) || o.scdcRd(o.c, kScdcSinkVer, &v)) { fail(o, r, kScdcFail, "SCDC read"); return; }
    if (o.scdcWr(o.c, kScdcSrcVer, 1)) { fail(o, r, kScdcFail, "write Source_Version"); return; }
    bool ready = false;
    for (unsigned i = 0; i < 100 && !ready; i++) {
        if (o.scdcRd(o.c, kScdcFlags0, &v)) { fail(o, r, kScdcFail, "read Status_Flags"); return; }
        ready = (v & 0x40) != 0;
        if (!ready) o.delayUs(o.c, 2000);
    }
    if (!ready) { fail(o, r, kTimeout, "FLT_ready dropped after the PHY switch"); return; }
    if (o.scdcRd(o.c, kScdcUpdate0, &v)) { fail(o, r, kScdcFail, "read Update_0"); return; }
    if (v & 0x20) o.scdcWr(o.c, kScdcUpdate0, 0x20);
    r.step = sEq;
    build(cmd, kCmdEq, kTail[2]);
    if (o.dmub(o.c, cmd)) { fail(o, r, kDmubFail, "DMUB TX equalisation setting"); return; }
    r.step = sRate;
    if (o.scdcRd(o.c, 0x35, &v) || o.scdcWr(o.c, kScdcCfg1, kCfg1Want)) { fail(o, r, kScdcFail, "write Config_1"); return; }
    // First request read (Linux reads Update_0 and the LTP request once before the loop, programs patterns, clears FLT_UPDATE)
    r.step = sTrain;
    uint8_t lt[2] = {0, 0}, ub = 0;
    o.scdcRd(o.c, kScdcUpdate0, &ub);
    if (o.scdcRd(o.c, kScdcLtp, &lt[0]) || o.scdcRd(o.c, kScdcLtp + 1, &lt[1])) { fail(o, r, kScdcFail, "read LTP requests"); return; }
    uint32_t p[4] = {uint32_t(lt[0] & 15), uint32_t(lt[0] >> 4), uint32_t(lt[1] & 15), uint32_t(lt[1] >> 4)};
    setPatterns(o, p[0] - 1, p[1] - 1, p[2] - 1, p[3] - 1);
    if (ub & 0x20) o.scdcWr(o.c, kScdcUpdate0, 0x20);
    const uint64_t tl = o.nowUs(o.c);
    uint64_t polls = 0;
    bool passed = false;
    for (;;) {
        const uint64_t el = o.nowUs(o.c) - tl;
        if (el >= uint64_t(maxMs) * 1000) break;
        if (el < polls * 2000) { o.delayUs(o.c, 100); continue; }
        polls++;
        r.iters++;
        if (o.scdcRd(o.c, kScdcUpdate0, &ub)) { fail(o, r, kScdcFail, "read Update_0 in the loop"); return; }
        r.upd = ub;
        if (!(ub & 0x20)) continue;
        r.flt++;
        if (o.scdcRd(o.c, kScdcLtp, &lt[0]) || o.scdcRd(o.c, kScdcLtp + 1, &lt[1])) { fail(o, r, kScdcFail, "read LTP requests"); return; }
        r.ltp[0] = lt[0]; r.ltp[1] = lt[1];
        const uint32_t q[4] = {uint32_t(lt[0] & 15), uint32_t(lt[0] >> 4), uint32_t(lt[1] & 15), uint32_t(lt[1] >> 4)};
        o.scdcWr(o.c, kScdcUpdate0, 0x20);
        bool any3 = false, any0F = false, any0E = false, all0 = true;
        for (unsigned i = 0; i < 4; i++) { any3 |= q[i] == 3; any0F |= q[i] == 0xF; any0E |= q[i] == 0xE; all0 &= q[i] == 0; }
        if (any3) continue;                          // Linux: LTP3 is waited out
        if (all0) { passed = true; break; }
        if (any0F) { fail(o, r, kLowerRate, "sink asks for a lower FRL rate"); return; }
        if (any0E) { fail(o, r, kFfeRequest, "sink asks for the next TX FFE level (not implemented in b173)"); return; }
        setPatterns(o, q[0] - 1, q[1] - 1, q[2] - 1, q[3] - 1);
    }
    if (!passed) { fail(o, r, kTimeout, "no FLT_UPDATE resolution within the time limit"); return; }
    r.step = sEnableOut;
    if (stream) applyW(o, kP4Dto);                // DTBCLK DTO, pixel rate source
    upd(o, kRegFrlCfg, 2u, 0);                       // Linux enable_output: training off, FRL packets on
    r.step = sStart;
    bool started = false;
    for (unsigned i = 0; i < 100 && !started; i++) {
        o.delayUs(o.c, 2000);
        if (o.scdcRd(o.c, kScdcUpdate0, &ub)) break;
        if (ub & 0x10) { o.scdcWr(o.c, kScdcUpdate0, 0x10); started = true; }
        else if (ub & 0x20) { o.scdcWr(o.c, kScdcUpdate0, 0x20); break; }
    }
    if (stream && started) {
        r.step = sStream;
        if (gAudioHook) gAudioHook(0);
        applyW(o, kP5Strm);                       // stream encoder on
        if (hdr) applyW(o, kPHdr);                // b181: BT.2020 AVI + HDR10 static-metadata infoframe
        applyW(o, kP6Otg);                        // DIG3 GC, DENTIST divider, ODM, test pattern, OPP
        static const uint32_t dm[6][2] = {{9, 0xc061c}, {9, 0x804cc}, {9, 0x904cc}, {9, 0xb0190}, {13, 0x96}, {9, 0x804cc}};
        for (const auto &m : dm) {
            if (!dalAllowed(m[0], m[1]) || !o.dal || o.dal(o.c, m[0], m[1]) != 1) { r.dalFail = 1; break; }
        }
        if (!r.dalFail) { applyW(o, kP8Dccg); applyW(o, kP7Dent); applyW(o, kP9Vis); }       // final DENTIST divider, after the clock requests as in the capture
        if (gAudioHook) gAudioHook(1);
        o.delayUs(o.c, 20000);
        verify(o, r);
        if (plane && !r.dalFail) { o.delayUs(o.c, 300000); o.regWr(o.c, 0x04d14, 0); o.delayUs(o.c, 50000); }   // b178: test pattern off, the macOS plane shows
    }
    o.scdcRd(o.c, kScdcFlags0, &r.flags0);
    o.scdcRd(o.c, kScdcCfg1, &r.cfg1);
    r.cfg9965 = o.regRd(o.c, kRegFrlCfg);
    for (unsigned i = 0; i < 3; i++) o.scdcRd(o.c, 0x50 + 2 * i, &r.err[i]);
    r.otg = o.regRd(o.c, 0x05001); r.dig = o.regRd(o.c, 0x05854);
    r.elapsedMs = uint32_t((o.nowUs(o.c) - t0) / 1000);
    r.step = sDone;
    if (!started) { r.rc = kNoStart; r.why = "trained, but the sink never set FRL_START"; return; }
    r.rc = kPass; r.why = "FRL link trained and started (no video stream)";
}

// mode 1: nothing written.
inline void dryRun(const Ops &o, Result &r) {
    if (!precheck(o, r)) return;
    r.cfg9965 = o.regRd(o.c, kRegFrlCfg);
    r.rc = kDryOk; r.why = "all checks passed; nothing was changed"; r.step = sDone;
}

}  // namespace phxfrl
