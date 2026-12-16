#include "PhxSmuMetrics.h"
#include <cstdio>
#include <cstring>
static int bad = 0;
#define CHECK(c) do { if (!(c)) { printf("FAIL %s:%d %s\n", __FILE__, __LINE__, #c); bad++; } } while (0)
static void p16(uint8_t* b, size_t o, uint16_t v) { b[o] = v & 255; b[o + 1] = v >> 8; }
int main() {
    uint8_t t[phxsmu::kTableBytes]; memset(t, 0, sizeof t);
    t[0] = 0xb0; t[1] = 0x04;                 // 1200 MHz target
    p16(t, 56, 689); p16(t, 104, 37); p16(t, 116, 24); p16(t, 118, 41);
    p16(t, 120, 29); p16(t, 122, 36); p16(t, 128, 41); t[150] = 0;   // values from the Mac screenshot
    phxsmu::Metrics m; CHECK(phxsmu::parse(t, sizeof t, m));
    CHECK(m.gfxTargetMHz == 1200 && m.gfxAvgMHz == 689 && m.gfxActivity == 37);
    CHECK(m.socketW == 24 && m.boardW == 41 && m.tempEdgeC == 29 && m.tempHotspotC == 36 && m.tempMemC == 41 && m.fanPercent == 0);
    CHECK(phxsmu::value(m, 1) == 36 && phxsmu::value(m, 5) == 689 && phxsmu::value(m, 7) == 0);
    CHECK(!phxsmu::parse(t, 100, m));                       // short
    uint8_t z[phxsmu::kTableBytes]; memset(z, 0, sizeof z); CHECK(!phxsmu::parse(z, sizeof z, m));  // empty
    p16(t, 122, 900); CHECK(!phxsmu::parse(t, sizeof t, m)); // garbage temp
    printf(bad ? "FAILED\n" : "OK\n"); return bad;
}
