// flip_b_test.cpp: where phxfb's back buffer B may sit (phxhead::flipBOffset, b192).
#include <cstdio>
#include "phxhead.h"
using namespace phxhead;
static int fails = 0;
#define CHECK(x) do { if (!(x)) { printf("FAIL %s:%d %s\n", __FILE__, __LINE__, #x); fails++; } } while (0)
int main() {
    const uint64_t bar = 256 * kMiB;
    const uint64_t f1080 = 1920ull * 1080 * 4, f1440 = 2560ull * 1440 * 4, f4k = 3840ull * 2160 * 4;
    // unchanged below 4K: B at 16 MiB, the old window
    CHECK(flipBOffset(0, 0, f1080, false, bar) == 16 * kMiB);
    CHECK(flipBOffset(0, 0, f1440, false, bar) == 16 * kMiB);
    CHECK(flipBOffset(0, 0, f1440, true, bar) == 16 * kMiB);
    // 4K: the old window cannot hold it (B would be at 32 MiB and end at 63.6 MiB, past the PSP ring at 48 MiB) ...
    CHECK(((f4k + 0x1fffff) & ~0x1fffffull) == 32 * kMiB);
    // ... so with no head 1 it moves to 64 MiB and ends before the TMR at 96 MiB; with head 1 there is none
    CHECK(flipBOffset(0, 0, f4k, false, bar) == 64 * kMiB);
    CHECK(64 * kMiB + f4k <= kTmrOff);
    CHECK(flipBOffset(0, 0, f4k, true, bar) == kNoB);
    // a BAR that ends before B does: none
    CHECK(flipBOffset(0, 0, f4k, false, 80 * kMiB) == kNoB);
    CHECK(flipBOffset(0, 0, f4k, false, 64 * kMiB + f4k) == 64 * kMiB);
    // head 1 never takes the big window
    CHECK(flipBOffset(1, 64 * kMiB, 9 * kMiB, false, bar) == kNoB);
    CHECK(flipBOffset(1, 64 * kMiB, 4 * kMiB, false, bar) == kHead1SlotsOff);
    // a frame past 32 MiB in the big window does not fit either
    CHECK(flipBOffset(0, 0, 33 * kMiB, false, bar) == kNoB);
    // the big window avoids every fixed user of head 0's layout
    CHECK(flipBRangeBig().lo >= kPspHi && flipBRangeBig().lo >= kSlotsHi && flipBRangeBig().hi <= kTmrOff);
    printf(fails ? "flip_b_test: %d FAILED\n" : "flip_b_test: all checks passed\n", fails);
    return fails ? 1 : 0;
}
