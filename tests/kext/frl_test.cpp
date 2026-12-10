// frl_test.cpp: phxfrl against a model of the sink (SCDC) + HPO registers + DMUB.
#include <cstdio>
#include <cstring>
#include "PhxFrl.h"
using namespace phxfrl;
struct M {
    uint8_t scdc[256] = {}; uint32_t reg[0x10000] = {}; uint64_t now = 0; int dmubN = 0; bool dmubBad = false;
    int mode = 0; // 0 pass, 1 lower rate, 2 never updates, 3 ffe, 4 no start
    int nwrites = 0, dalN = 0; bool dalBad = false; int stage = 0; unsigned writes10 = 0; unsigned badReg = 0; bool writeBadScdc = false;
};
static int rd(void *c, uint8_t o, uint8_t *v) { M &m = *(M *)c; m.now += 400; *v = m.scdc[o]; return 0; }
static int wr(void *c, uint8_t o, uint8_t v) {
    M &m = *(M *)c; m.now += 450;
    if (o == 0x10) { m.scdc[0x10] &= ~v; m.writes10++; if (m.stage == 1 && (v & 0x20)) { m.stage = 2; } return 0; }
    if (o != 0x02 && o != 0x20 && o != 0x31) m.writeBadScdc = true;
    m.scdc[o] = v;
    if (o == 0x31 && v == 0x36 && m.mode != 2) { m.scdc[0x10] |= 0x20; m.scdc[0x41] = 0x54; m.scdc[0x42] = 0x76; m.stage = 1; }
    return 0;
}
static uint32_t rr(void *c, uint32_t r) { return ((M *)c)->reg[r]; }
static bool g3 = false;
static void rw(void *c, uint32_t r, uint32_t v) { M &m = *(M *)c; if (!(g3 ? regWriteAllowed3(r) : regWriteAllowed(r))) m.badReg++; m.reg[r] = v; m.nwrites++; }
static uint32_t dalf(void *c, uint32_t msg, uint32_t arg) { M &m = *(M *)c; m.dalN++; if (!dalAllowed(msg, arg)) m.dalBad = true; return 1; }
static int dm(void *c, const uint32_t *cmd) { M &m = *(M *)c; if (!shapeOk(cmd)) m.dmubBad = true; m.dmubN++; return 0; }
static void dl(void *c, uint32_t us) { ((M *)c)->now += us; 
    M &m = *(M *)c;
    // the sink reacts to patterns: after the first FLT update cycle it asks for the next, then 0
    if (m.stage == 2 && (m.reg[kRegFrlCfg] & 0xFFFF0000)) { m.stage = 3; m.scdc[0x10] |= 0x20; m.scdc[0x41] = m.mode == 1 ? 0xF4 : m.mode == 3 ? 0xE4 : 0x00; m.scdc[0x42] = m.mode == 1 ? 0x00 : 0x00; if (m.mode == 0 || m.mode == 4) { m.scdc[0x41] = 0; } }
    if (m.stage == 3 && m.mode != 4 && !(m.scdc[0x10] & 0x20) && (m.reg[kRegFrlCfg] & 2) == 0) m.scdc[0x10] |= 0x10;
}
static uint64_t nw(void *c) { M &m = *(M *)c; m.now += 50; return m.now; }
static int fails = 0;
#define CHECK(x) do { if (!(x)) { printf("FAIL %s:%d %s\n", __FILE__, __LINE__, #x); fails++; } } while (0)
static void init(M &m) { m.scdc[1] = 1; m.scdc[0x40] = 0x4f; m.scdc[0x31] = 0; }
int main() {
    { M m; init(m); Ops o{&m, rd, wr, rr, rw, dm, dl, nw}; Result r; dryRun(o, r);
      CHECK(r.rc == kDryOk); CHECK(m.dmubN == 0); CHECK(m.writes10 == 0); CHECK(!m.writeBadScdc); }
    { M m; init(m); m.scdc[0x40] = 0x0f; Ops o{&m, rd, wr, rr, rw, dm, dl, nw}; Result r; realRun(o, r);
      CHECK(r.rc == kRefused); CHECK(m.dmubN == 0); CHECK(m.scdc[0x20] == 0); }
    { M m; init(m); m.scdc[0x31] = 6; Ops o{&m, rd, wr, rr, rw, dm, dl, nw}; Result r; realRun(o, r); CHECK(r.rc == kRefused); CHECK(m.dmubN == 0); }
    { M m; init(m); m.scdc[1] = 0; Ops o{&m, rd, wr, rr, rw, dm, dl, nw}; Result r; realRun(o, r); CHECK(r.rc == kRefused); }
    { M m; init(m); Ops o{&m, rd, wr, rr, rw, dm, dl, nw}; Result r; realRun(o, r);
      printf("pass: rc=%d step=%d why=%s iters=%u flt=%u cfg=0x%08x dmub=%d\n", r.rc, r.step, r.why, r.iters, r.flt, r.cfg9965, m.dmubN);
      CHECK(r.rc == kPass); CHECK(m.dmubN == 3); CHECK(!m.dmubBad); CHECK(m.badReg == 0); CHECK(!m.writeBadScdc);
      CHECK(m.scdc[0x31] == 0x36); CHECK((m.reg[kRegFrlCfg] & 2) == 0); CHECK((m.reg[kRegLinkCtl] & 1) == 1); CHECK((m.reg[kRegClkCtl] & 1) == 1); }
    { M m; init(m); m.mode = 1; Ops o{&m, rd, wr, rr, rw, dm, dl, nw}; Result r; realRun(o, r);
      CHECK(r.rc == kLowerRate); CHECK(m.scdc[0x31] == 0); CHECK((m.reg[kRegFrlCfg] & 2) == 0); }
    { M m; init(m); m.mode = 2; Ops o{&m, rd, wr, rr, rw, dm, dl, nw}; Result r; realRun(o, r, 50);
      CHECK(r.rc == kTimeout); CHECK(m.scdc[0x31] == 0); }
    { M m; init(m); m.mode = 3; Ops o{&m, rd, wr, rr, rw, dm, dl, nw}; Result r; realRun(o, r); CHECK(r.rc == kFfeRequest); CHECK(m.scdc[0x31] == 0); }
    { M m; init(m); m.mode = 4; Ops o{&m, rd, wr, rr, rw, dm, dl, nw}; Result r; realRun(o, r); CHECK(r.rc == kNoStart); }
    { M m; init(m); g3 = true; Ops o{&m, rd, wr, rr, rw, dm, dl, nw, dalf}; Result r; realRun(o, r, 220, true); g3 = false;
      printf("stream: rc=%d step=%d why=%s writes=%d dal=%d\n", r.rc, r.step, r.why, m.nwrites, m.dalN);
      CHECK(r.rc == kPass); CHECK(m.badReg == 0); CHECK(m.dalN == 6); CHECK(!m.dalBad); CHECK(r.dalFail == 0);
      CHECK(m.reg[0x05871] == 0x00030000); CHECK(m.reg[0x00124] == 0x0e190e0e); CHECK(m.reg[0x098d3] == 0x00001001); CHECK(m.reg[0x00141] == 0x46cf7100); }
    { M m; init(m); g3 = true; Ops o{&m, rd, wr, rr, rw, dm, dl, nw, dalf}; Result r; realRun(o, r, 220, true, true); g3 = false;
      CHECK(r.rc == kPass); CHECK(m.badReg == 0); CHECK(m.reg[0x04d14] == 0); }
    { M m; init(m); g3 = true; Ops o{&m, rd, wr, rr, rw, dm, dl, nw, dalf}; Result r; realRun(o, r, 220, true, true, true); g3 = false;
      CHECK(r.rc == kPass); CHECK(m.badReg == 0); CHECK(m.reg[0x098e6] == 0x00030003); CHECK(m.reg[0x098eb] == 2); }
    { M m; init(m); m.scdc[0x31] = 0x36; g3 = true; Ops o{&m, rd, wr, rr, rw, dm, dl, nw, dalf}; Result r; hdrOnly(o, r, true); g3 = false;
      CHECK(r.rc == kPass); CHECK(m.badReg == 0); CHECK(m.reg[0x098eb] == 2); CHECK(m.reg[0x03AA5] == 0xa); CHECK(m.reg[0x0418F] == 0xa); }
    { M m; init(m); m.scdc[0x31] = 0x36; g3 = true; Ops o{&m, rd, wr, rr, rw, dm, dl, nw, dalf}; Result r; hdrOnly(o, r, false); g3 = false;
      CHECK(r.rc == kPass); CHECK(m.badReg == 0); CHECK(m.reg[0x098eb] == 0); CHECK(m.reg[0x03AA5] == 8); CHECK(m.reg[0x0418F] == 8); }
    { M m; init(m); g3 = true; Ops o{&m, rd, wr, rr, rw, dm, dl, nw, dalf}; Result r; hdrOnly(o, r, true); g3 = false; CHECK(r.rc == kRefused); CHECK(m.nwrites == 0); }
    { uint32_t c[16]; build(c, kCmdEq, kTail[2]); CHECK(shapeOk(c)); c[5] = 1; CHECK(!shapeOk(c)); build(c, kCmdPhyOn, kTail[1]); c[2]++; CHECK(!shapeOk(c)); }
    printf(fails ? "FAILED %d\n" : "all passed\n", fails);
    return fails != 0;
}
