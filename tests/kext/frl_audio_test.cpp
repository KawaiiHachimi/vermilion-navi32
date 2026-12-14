// frl_audio_test.cpp: PhxFrlAudio.h against the 4K120 HDMI capture (Linux 7.3, LG TV SSCR2, audio playing).
// The expected endpoint writes below are the capture's, value for value; the EDID is built to carry the same descriptors.
#include <cstdio>
#include <cstring>
#include "PhxFrlAudio.h"
using namespace phxfrl;
using namespace phxfrl::audio;
static int fails = 0;
#define CHECK(x) do { if (!(x)) { printf("FAIL %s:%d %s\n", __FILE__, __LINE__, #x); fails++; } } while (0)

static void buildEdid(uint8_t *e, bool withSads) {
    memset(e, 0, 256);
    static const uint8_t hdr[8] = {0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00};
    memcpy(e, hdr, 8);
    e[8] = 0x1e; e[9] = 0x6d; e[10] = 0xc5; e[11] = 0x83;
    uint8_t *d = e + 54 + 18 * 3;
    d[3] = 0xfc; memset(d + 5, ' ', 13); memcpy(d + 5, "LG TV SSCR2", 11); d[5 + 11] = '\n';
    e[126] = 1;
    uint8_t *c = e + 128;
    c[0] = 0x02; c[1] = withSads ? 3 : 2;
    uint8_t *p = c + 4;
    *p++ = 0x20 | 12;   // audio data block, 4 SADs
    static const uint8_t sads[12] = {0x09, 0x57, 0x07, 0x15, 0x07, 0x50, 0x57, 0x07, 0x01, 0x67, 0x04, 0x07};
    memcpy(p, sads, 12); p += 12;
    *p++ = 0x80 | 3; *p++ = 5; *p++ = 0; *p++ = 0;   // speaker allocation: 5
    c[2] = static_cast<uint8_t>(p - c);
}
struct Rec { uint32_t reg[256]; uint32_t val[256]; unsigned n = 0; unsigned bad = 0; };
static uint32_t rr(void *, uint32_t) { return 0; }
static void rw(void *c, uint32_t r, uint32_t v) { Rec &m = *static_cast<Rec *>(c); if (!regAllowed(r)) m.bad++; if (m.n < 256) { m.reg[m.n] = r; m.val[m.n] = v; m.n++; } }

int main() {
    uint8_t e[256];
    Sink s;
    buildEdid(e, true);
    CHECK(parseEdid(e, 256, s) == 0);
    CHECK(s.mfg == 0x6d1e && s.product == 0x83c5 && !strcmp(s.name, "LG TV SSCR2") && s.ctaRev == 3 && s.nsad == 4 && s.haveSpk && s.spk == 5 && !s.latPresent);
    { uint8_t bad[256] = {}; Sink t; CHECK(parseEdid(bad, 256, t) == 1); CHECK(parseEdid(e, 100, t) == 1); }

    Plan p;
    buildPre(s, p);
    // the endpoint part of the capture, from the second 0x54 = 1 on (AZ index / data pairs; STREAM_FORMATS sits between 0x35 and 0x38)
    static const struct { uint32_t idx, val; } want[] = {
        {0x54, 0x00000001}, {0x25, 0x00010005}, {0x27, 0}, {0x28, 0x57075701}, {0x29, 0x00500705}, {0x2a, 0}, {0x2b, 0}, {0x2c, 0}, {0x2d, 0}, {0x2e, 0}, {0x2f, 0},
        {0x31, 0x00010707}, {0x32, 0}, {0x33, 0x00070407}, {0x35, 0}, {0xFFFF, 0x5},
        {0x38, 1}, {0x37, 0}, {0x37, 0}, {0x3a, 0x83c56d1e}, {0x3b, 0x0c}, {0x3c, 0x5558859e}, {0x3d, 0x0d989449},
        {0x3e, 0x5420474c}, {0x3f, 0x53532056}, {0x40, 0x00325243}, {0x41, 0}, {0x42, 0}, {0x54, 0x10},
    };
    unsigned i = 0;
    while (i < p.n && !(p.w[i].reg == kAzIndex && p.w[i].val == 0x54 && p.w[i + 1].val == 1 && i > 10)) i++;   // the configure's first 0x54 = 1
    CHECK(i < p.n);
    unsigned k = 0;
    for (; k < sizeof want / sizeof want[0] && i < p.n; k++) {
        if (want[k].idx == 0xFFFF) { CHECK(p.w[i].reg == kStreamFormats && p.w[i].val == want[k].val); i += 1; continue; }
        CHECK(p.w[i].reg == kAzIndex && p.w[i].val == want[k].idx);
        CHECK(p.w[i + 1].reg == kAzData && p.w[i + 1].val == want[k].val);
        if (p.w[i].val != want[k].idx || p.w[i + 1].val != want[k].val) printf("  at idx 0x%x: got 0x%x / 0x%08x\n", want[k].idx, p.w[i].val, p.w[i + 1].val);
        i += 2;
    }
    CHECK(k == sizeof want / sizeof want[0]);
    CHECK(i == p.n);   // nothing after the endpoint's 0x54 = 0x10

    // the HPO part: first writes in the capture's order
    static const struct { uint32_t reg, val; } head[] = {
        {kAfmt3Pkt, 0x04000800}, {kDig3AfmtCntl, 0x100},
        {kAzIndex, 0x54}, {kAzData, 0x80000001}, {kAzIndex, 0x54}, {kAzData, 1}, {kAzIndex, 0x54}, {kAzData, 0},
        {kDtbclkModulo, 0x5d333120}, {kDtbclkPhase, 0x016e3600}, {kAudioDtoSrc, 0x40},
        {kAfmt5Pkt, 0x04000800}, {kAfmt5Pkt2, 0}, {k60958_0, 0x00100000}, {k60958_1, 0x00200000}, {k60958_2, 0x00876543}, {kAcrCtl, 0x00011000},
        {kAcr32_0, 0x7a120000}, {kAcr32_1, 0xc00}, {kAcr44_0, 0x7270e000}, {kAcr44_1, 0xf81}, {kAcr48_0, 0x7de29000}, {kAcr48_1, 0x1290},
        {kAfmt5Src, 3}, {kAfmt5Pkt2, 0xb00}, {kAfmt5MemPwr, 0},
    };
    for (unsigned j = 0; j < sizeof head / sizeof head[0]; j++) CHECK(p.w[j].reg == head[j].reg && p.w[j].val == head[j].val);
    for (unsigned j = 0; j < p.n; j++) CHECK(regAllowed(p.w[j].reg));

    // the final writes: endpoint on, then the packets
    Plan q;
    buildPost(q);
    CHECK(q.n == 4 + 3);
    CHECK(q.w[1].val == 0x80000001 && q.w[3].val == 0x80000000);
    CHECK(q.w[4].reg == kAfmt5Pkt && q.w[4].val == 0x04000801 && q.w[5].reg == kGcCtl && q.w[5].val == 4 && q.w[6].reg == kDig3HdmiGc && q.w[6].val == 4);
    for (unsigned j = 0; j < q.n; j++) CHECK(regAllowed(q.w[j].reg));

    // audioOn writes pre then post through the hook, nothing outside the allowed set, packets last
    { Rec m; Ops o{&m, nullptr, nullptr, rr, rw, nullptr, nullptr, nullptr, nullptr}; audioOn(o, s);
      CHECK(m.n == p.n + q.n); CHECK(m.bad == 0); CHECK(m.reg[m.n - 3] == kAfmt5Pkt || m.reg[m.n - 3] == kGcCtl); CHECK(m.reg[m.n - 1] == kDig3HdmiGc);
      bool onLast = false; for (unsigned j = 0; j < m.n; j++) if (m.reg[j] == kAfmt5Pkt && m.val[j] == 0x04000801) onLast = (j > p.n - 1);
      CHECK(onLast); }

    // an EDID without a CTA revision >= 3 (or without SADs): no format registers set, no AC3 write
    { uint8_t e2[256]; buildEdid(e2, false); Sink t; CHECK(parseEdid(e2, 256, t) == 0); CHECK(t.ctaRev == 2);
      Plan r; buildPre(t, r); bool ac3 = false, lpcm = false;
      for (unsigned j = 0; j < r.n; j++) { if (r.w[j].reg == kStreamFormats) ac3 = true; if (r.w[j].reg == kAzIndex && r.w[j].val == 0x28 && r.w[j + 1].val != 0) lpcm = true; }
      CHECK(!ac3); CHECK(!lpcm); }

    // no speaker block: the default allocation 5
    { Sink t = s; t.haveSpk = false; t.spk = 0; Plan r; buildPre(t, r); bool ok = false;
      for (unsigned j = 0; j + 1 < r.n; j++) if (r.w[j].reg == kAzIndex && r.w[j].val == 0x25) ok = r.w[j + 1].val == 0x00010005;
      CHECK(ok); }

    // b196 Audio InfoFrame (opt-in): header 0x000a0184, checksum zero-sums the bytes, only allowed registers, last write is the send bit
    { Plan a; buildAif(a); CHECK(a.n == 12); CHECK(a.w[0].reg == kPktSel && a.w[1].reg == kPktOff && a.w[1].val == 9);
      CHECK(a.w[2].val == 0x000a0184); const uint32_t d1 = a.w[3].val;
      CHECK(((0x84 + 1 + 10 + (d1 & 0xff) + (d1 >> 8 & 0xff)) & 0xff) == 0); CHECK(a.w[11].reg == kPktSend && a.w[11].val == 2);
      for (unsigned j = 0; j < a.n; j++) CHECK(regAllowed(a.w[j].reg));
      Rec m; Ops o{&m, nullptr, nullptr, rr, rw, nullptr, nullptr, nullptr, nullptr}; audioOn(o, s, true);
      CHECK(m.bad == 0); CHECK(m.n == p.n + q.n + a.n); CHECK(m.reg[m.n - 1] == kPktSend);
      Rec m2; Ops o2{&m2, nullptr, nullptr, rr, rw, nullptr, nullptr, nullptr, nullptr}; audioOn(o2, s); CHECK(m2.n == p.n + q.n); }

    printf(fails ? "frl_audio_test: %d FAILED\n" : "frl_audio_test: all checks passed\n", fails);
    return fails ? 1 : 0;
}
