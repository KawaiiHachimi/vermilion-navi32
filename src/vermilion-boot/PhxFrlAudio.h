// SPDX-License-Identifier: MIT
// PhxFrlAudio.h (b191): HDMI audio on the 4K120 FRL stream (HPO audio block AFMT5 + HDMI_TB_ENC ACR packets + the Azalia endpoint 3).
// The order and every fixed value are Linux 7.3's, from the 4K120 SDR / HDR switch capture on this board (hdmi-capture-20261205-175725,
// HDMI audio playing; registers named with dcn_3_2_0_offset.h). The values that come from the TV are computed from its EDID:
//   speaker allocation, the short audio descriptors (one register per format 1-14, 9 and 13 skipped; the capture shows the third
//   byte kept for every format here, unlike the DP path), lipsync, manufacturer / product ID, monitor name (the capture's endpoint 3
//   writes reproduce exactly from the LG's descriptors: see tests/kext/frl_audio_test.cpp).
// Nothing here talks to hardware: build*() fill a plan, audioOn() writes it through the phxfrl::Ops the FRL code already uses. The kext does not
// call audioOn() yet (no debug switch wired): host-tested only.
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include "PhxFrl.h"
namespace phxfrl {
namespace audio {

enum : uint32_t {
    kAzIndex = 0x3858, kAzData = 0x3859, kStreamFormats = 0x38cc,       // AZF0ENDPOINT3_*, AZALIA_F0_CODEC_FUNCTION_PARAMETER_STREAM_FORMATS
    kAudioDtoSrc = 0x016b, kDtbclkPhase = 0x3521, kDtbclkModulo = 0x3522,                     // DCCG_AUDIO_DTBCLK_DTO_*
    kAfmt3Pkt = 0x5842, kDig3AfmtCntl = 0x5870, kDig3HdmiGc = 0x585e,   // AFMT3_AFMT_AUDIO_PACKET_CONTROL, DIG3_AFMT_CNTL, DIG3_HDMI_GC
    kAfmt5Pkt2 = 0x991d, k60958_0 = 0x9920, k60958_1 = 0x9921, k60958_2 = 0x9927, kAfmt5Pkt = 0x992a, kAfmt5InfoCtl = 0x992b, kAfmt5Src = 0x992d, kAfmt5MemPwr = 0x992f,
    kPktOff = 0x9931, kPktData = 0x9932, kPktSend = 0x9934, kPktSel = 0x9935,
    kAcrCtl = 0x98e2, kGcCtl = 0x98e5, kAcr32_0 = 0x98f2, kAcr32_1 = 0x98f3, kAcr44_0 = 0x98f4, kAcr44_1 = 0x98f5, kAcr48_0 = 0x98f6, kAcr48_1 = 0x98f7,
    kEpHotPlug = 0x54,
};
static const uint32_t kEpClockGatingDisable = 0x00000001u, kEpAudioEnabled = 0x80000000u;

struct Sad { uint8_t format, channels, rates, byte2; };   // channels = count 1-8, rates = byte 1 & 0x7f
struct Sink {
    uint16_t mfg, product;      // EDID bytes 8-9 and 10-11, little-endian as Linux reads them
    char name[20];              // monitor name descriptor (0xFC), NUL-terminated, at most 13 characters
    int ctaRev;                 // revision of the first CTA extension, 0 if none
    int nsad;
    Sad sad[32];
    bool haveSpk;
    uint8_t spk;                // speaker allocation byte 0
    bool latPresent;
    uint8_t vlat, alat;         // raw HDMI VSDB latency bytes
};

// 0 = ok, 1 = not an EDID.
inline int parseEdid(const uint8_t *e, size_t n, Sink &s) {
    static const uint8_t hdr[8] = {0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00};
    memset(&s, 0, sizeof s);
    if (n < 128 || memcmp(e, hdr, 8)) return 1;
    s.mfg = static_cast<uint16_t>(e[8] | e[9] << 8);
    s.product = static_cast<uint16_t>(e[10] | e[11] << 8);
    for (int d = 0; d < 4; d++) {
        const uint8_t *p = e + 54 + 18 * d;
        if (p[0] || p[1] || p[3] != 0xfc) continue;
        int k = 0;
        while (k < 13 && p[5 + k] != '\n') { s.name[k] = static_cast<char>(p[5 + k]); k++; }
        s.name[k] = 0;
        break;
    }
    size_t blocks = static_cast<size_t>(e[126]) + 1;
    if (blocks * 128 > n) blocks = n / 128;
    for (size_t b = 1; b < blocks; b++) {
        const uint8_t *c = e + 128 * b;
        if (c[0] != 0x02) continue;
        if (!s.ctaRev) s.ctaRev = c[1];
        uint8_t dtd = c[2];
        if (dtd < 4 || dtd > 127) dtd = 127;
        for (size_t i = 4; i < dtd;) {
            const uint8_t tag = c[i] >> 5, len = c[i] & 0x1f;
            if (i + 1 + len > dtd) break;
            const uint8_t *db = c + i + 1;
            if (tag == 1) {
                for (int k = 0; k + 2 < len && s.nsad < 32; k += 3) {
                    Sad &a = s.sad[s.nsad++];
                    a.format = (db[k] >> 3) & 0xf; a.channels = static_cast<uint8_t>((db[k] & 7) + 1);
                    a.rates = db[k + 1] & 0x7f; a.byte2 = db[k + 2];
                }
            } else if (tag == 4 && len >= 1 && !s.haveSpk) { s.haveSpk = true; s.spk = db[0]; }
            else if (tag == 3 && len >= 5 && db[0] == 0x03 && db[1] == 0x0c && db[2] == 0x00) {
                if (len >= 10 && (db[7] & 0x80)) { s.latPresent = true; s.vlat = db[8]; s.alat = db[9]; }
            }
            i += 1u + len;
        }
    }
    return 0;
}

static const unsigned kMax = 128;
struct Plan { W w[kMax]; unsigned n; };
inline void put(Plan &p, uint32_t reg, uint32_t val) { if (p.n < kMax) { p.w[p.n].reg = reg; p.w[p.n].val = val; p.w[p.n].us = 0; p.n++; } }
inline void az(Plan &p, uint32_t idx, uint32_t val) { put(p, kAzIndex, idx); put(p, kAzData, val); }

// Before the audio goes on: Linux's order (stale audio off, clock, HPO block, the endpoint's ELD).
inline void buildPre(const Sink &s, Plan &p) {
    p.n = 0;
    put(p, kAfmt3Pkt, 0x04000800);
    put(p, kDig3AfmtCntl, 0x100);
    az(p, kEpHotPlug, kEpAudioEnabled | kEpClockGatingDisable);   // the capture first takes the endpoint down: 0x80000001, 1, 0
    az(p, kEpHotPlug, kEpClockGatingDisable);
    az(p, kEpHotPlug, 0);
    put(p, kDtbclkModulo, 0x5d333120);
    put(p, kDtbclkPhase, 0x016e3600);
    put(p, kAudioDtoSrc, 0x40);   // DCCG_AUDIO_DTO_SEL = 4 (audio DTBCLK DTO): without it the HPO encoder gets no audio clock
    put(p, kAfmt5Pkt, 0x04000800);
    put(p, kAfmt5Pkt2, 0);
    put(p, k60958_0, 0x00100000);
    put(p, k60958_1, 0x00200000);
    put(p, k60958_2, 0x00876543);
    put(p, kAcrCtl, 0x00011000);
    put(p, kAcr32_0, 0x7a120000); put(p, kAcr32_1, 0x00000c00);
    put(p, kAcr44_0, 0x7270e000); put(p, kAcr44_1, 0x00000f81);
    put(p, kAcr48_0, 0x7de29000); put(p, kAcr48_1, 0x00001290);
    put(p, kAfmt5Src, 3);
    put(p, kAfmt5Pkt2, 0x00000b00);
    put(p, kAfmt5MemPwr, 0);
    // the ELD (dce_aud_az_configure)
    az(p, kEpHotPlug, kEpClockGatingDisable);
    const uint8_t spk = s.haveSpk ? s.spk : 5;
    az(p, 0x25, static_cast<uint32_t>(spk & 0x7f) | 0x00010000);   // speaker allocation, HDMI connection (the DP path has 0x20000)
    az(p, 0x27, static_cast<uint32_t>(spk >> 7));
    bool ac3 = false;
    for (int f = 1; f <= 14; f++) {
        if (f == 9 || f == 13) continue;
        uint32_t v = 0;
        int best = -1;
        if (s.ctaRev >= 3)
            for (int i = 0; i < s.nsad; i++)
                if (s.sad[i].format == f && (best < 0 || s.sad[i].channels > s.sad[best].channels)) best = i;
        if (best >= 0) {
            const Sad &a = s.sad[best];
            if (f == 1) v |= static_cast<uint32_t>(a.rates) << 24;
            if (f == 2) ac3 = true;
            v |= static_cast<uint32_t>(a.channels - 1) | static_cast<uint32_t>(a.rates) << 8 | static_cast<uint32_t>(a.byte2) << 16;
        }
        az(p, 0x28 + static_cast<uint32_t>(f - 1), v);
    }
    if (ac3) put(p, kStreamFormats, 0x05);
    az(p, 0x38, 1);
    const uint32_t vl = s.latPresent ? s.vlat : 0, al = s.latPresent ? s.alat : 0;
    az(p, 0x37, vl);
    az(p, 0x37, vl | al << 8);
    az(p, 0x3a, static_cast<uint32_t>(s.mfg) | static_cast<uint32_t>(s.product) << 16);
    uint32_t len = 0;
    while (s.name[len++] != 0 && len < 18) {}
    az(p, 0x3b, len);
    az(p, 0x3c, 0x5558859e);
    az(p, 0x3d, 0x0d989449);
    char nm[20] = {0};
    memcpy(nm, s.name, sizeof nm);
    for (int r = 0; r < 5; r++) {
        uint32_t v = 0;
        for (int k = 0; k < 4 && 4 * r + k < 18; k++) v |= static_cast<uint32_t>(static_cast<uint8_t>(nm[4 * r + k])) << (8 * k);
        az(p, 0x3e + static_cast<uint32_t>(r), v);
    }
    az(p, kEpHotPlug, 0x10);
}
// After the link is up: the endpoint on, then the packets (the capture's last audio writes).
inline void buildPost(Plan &p) {
    p.n = 0;
    az(p, kEpHotPlug, kEpAudioEnabled | kEpClockGatingDisable);
    az(p, kEpHotPlug, kEpAudioEnabled);
    put(p, kAfmt5InfoCtl, 0x80);   // b197: audio InfoFrame update (the Linux capture writes it before the packet enables)
    put(p, kAfmt5Pkt, 0x04000801);
    put(p, kGcCtl, 4);
    put(p, kDig3HdmiGc, 4);
}

// b196: the HDMI Audio InfoFrame (CTA-861: type 0x84, version 1, length 10, 2 channels LPCM, "refer to stream header" for the rest).
// The Linux capture has NO audio InfoFrame write at all (generic RAM holds only the AVI at offset 0 and the DRM packet at 0x24; AFMT_AUDIO_INFO
// is untouched), so this is a guess for a sink that insists on one. Slot n sits at RAM offset 9n and 0x9934 bit n sends it; slot 1 is free.
// UNVERIFIED on hardware: opt-in via debug.phxfrl_audio=2.
inline void buildAif(Plan &p) {
    p.n = 0;
    const uint32_t hdr = 0x84u | 1u << 8 | 10u << 16;
    const uint32_t pb1 = 0x01;
    const uint32_t pb0 = (0x100u - ((0x84u + 1u + 10u + pb1) & 0xffu)) & 0xffu;
    put(p, kPktSel, 0x10);
    put(p, kPktOff, 9);
    put(p, kPktData, hdr);
    put(p, kPktData, pb0 | pb1 << 8);
    for (int i = 0; i < 7; i++) put(p, kPktData, 0);
    put(p, kPktSend, 2);
}

// The registers the plan may write (the FRL regWrite hook must let exactly these through).
inline bool regAllowed(uint32_t r) {
    switch (r) {
    case kAzIndex: case kAzData: case kStreamFormats: case kAudioDtoSrc: case kDtbclkPhase: case kDtbclkModulo: case kAfmt3Pkt: case kDig3AfmtCntl: case kDig3HdmiGc:
    case kAfmt5InfoCtl: case kAfmt5Pkt2: case k60958_0: case k60958_1: case k60958_2: case kAfmt5Pkt: case kAfmt5Src: case kAfmt5MemPwr:
    case kPktOff: case kPktData: case kPktSend: case kPktSel:
    case kAcrCtl: case kGcCtl: case kAcr32_0: case kAcr32_1: case kAcr44_0: case kAcr44_1: case kAcr48_0: case kAcr48_1:
        return true;
    default: return false;
    }
}

// Writes the plan on a running FRL stream. Needs the same Ops as the other stream steps (regWr must pass regAllowed()).
inline void audioOn(const Ops &o, const Sink &s, bool aif = false) {
    Plan p;
    buildPre(s, p);
    for (unsigned i = 0; i < p.n; i++) o.regWr(o.c, p.w[i].reg, p.w[i].val);
    buildPost(p);
    for (unsigned i = 0; i < p.n; i++) o.regWr(o.c, p.w[i].reg, p.w[i].val);
    if (aif) {
        buildAif(p);
        for (unsigned i = 0; i < p.n; i++) o.regWr(o.c, p.w[i].reg, p.w[i].val);
    }
}

}  // namespace audio
}  // namespace phxfrl
