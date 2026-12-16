// scdc_frl_test.cpp: phxddc::scdcReadFrl against a model of the DC_I2C engine (SCDC sink on DDC1).
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <vector>
#include "PhxDdc.h"

struct Sink {
    uint8_t reg[256] = {};
    std::vector<uint8_t> in, buf;
    std::vector<uint8_t> offsets;
    uint32_t txn0 = 0, idx = 0, st = 0, control = 0;
    bool reading = false, present = true;
    unsigned dataWrites = 0;   // transfers that carry data past the offset pointer
};
static uint32_t rd(void *c, uint32_t r) {
    Sink &s = *static_cast<Sink *>(c);
    if (r == phxddc::kI2cSwStatus) return s.st;
    if (r == phxddc::kI2cData && s.reading) { const uint32_t v = s.idx < s.buf.size() ? s.buf[s.idx] : 0; s.idx++; return v << 8; }
    return 0;
}
static void wr(void *c, uint32_t r, uint32_t v) {
    Sink &s = *static_cast<Sink *>(c);
    if (r == phxddc::kI2cTxn0) s.txn0 = v;
    if (r == phxddc::kI2cData) {
        if (v & 1u) { s.reading = true; s.idx = (v >> 16) & 0x3FF; return; }
        if (v & 0x80000000u) { s.in.clear(); s.reading = false; }
        s.in.push_back(static_cast<uint8_t>(v >> 8));
    }
    if (r == phxddc::kI2cControl && (v & 1u)) {
        if (!s.present) { s.st = 4u | (1u << 8); return; }
        // in = a8, offset, a9 (a one-byte write then a one-byte read)
        if (((s.txn0 >> 16) & 0xFF) != 1 || s.in.size() != 3 || s.in[0] != 0xA8 || s.in[2] != 0xA9) { s.dataWrites++; s.st = 4u | (1u << 8); return; }
        s.offsets.push_back(s.in[1]);
        s.buf = s.in; s.buf.push_back(s.reg[s.in[1]]);
        s.st = 4u;
        s.st |= 0u;
    }
    if (r == phxddc::kI2cControl && (v & 0x8u)) s.st = 0;
}
static void dly(void *, uint32_t) {}
static int fails = 0, total = 0;
static void ck(bool ok, const char *w) { total++; if (!ok) { fails++; printf("FAIL %s\n", w); } }

int main() {
    Sink s;
    const uint8_t at[] = {0x01, 0x10, 0x20, 0x21, 0x30, 0x31, 0x35, 0x40, 0x41, 0x42};
    const uint8_t val[] = {0x01, 0x21, 0x03, 0x01, 0x00, 0x36, 0x00, 0x5F, 0x65, 0x87};
    for (unsigned i = 0; i < 10; i++) s.reg[at[i]] = val[i];
    // keep the status of a finished transfer visible until the next reset
    const phxddc::Io io{&s, rd, [](void *c, uint32_t r, uint32_t v) {
        Sink &k = *static_cast<Sink *>(c);
        const uint32_t before = k.st;
        wr(c, r, v);
        if (r == phxddc::kI2cControl && (v & 0x8u) && !(v & 1u)) k.st = 0;
        (void)before;
    }, dly};
    phxddc::ScdcFrl f{};
    phxddc::Diag d{};
    const int rc = phxddc::scdcReadFrl(io, 0, &f, &d);
    ck(rc == phxddc::kOk, "read ok");
    const uint8_t got[] = {f.sinkVersion, f.update0, f.tmdsConfig, f.scrambler, f.config0, f.config1, f.testConfig, f.flags0, f.flags1, f.flags2};
    ck(!memcmp(got, val, sizeof val), "every field from its own offset");
    ck(s.offsets.size() == 10 && !memcmp(s.offsets.data(), at, 10), "ten reads, in order");
    ck(s.dataWrites == 0, "nothing but offset-pointer writes");
    ck(phxddc::scdcFrlRate(f) == 6 && phxddc::scdcFfeLevels(f) == 3, "Config_1 0x36 = rate 6, FFE 3");
    ck(phxddc::scdcFltReady(f), "FLT_ready is flags0 bit 6");
    Sink n; n.present = false;
    const phxddc::Io io2{&n, rd, wr, dly};
    phxddc::ScdcFrl g{};
    phxddc::Diag e{};
    // a NACK on the first register stops the read there
    const int rc2 = phxddc::scdcReadFrl(io2, 0, &g, &e);
    ck(rc2 != phxddc::kOk && e.step == 0x01, "no sink: fails at 0x01");
    printf("scdc_frl_test: %d/%d\n", total - fails, total);
    return fails ? 1 : 0;
}
