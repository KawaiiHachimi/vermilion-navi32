// SPDX-License-Identifier: MIT
// A driver-internal lifetime check for the optional res2 texture pager. The
// application holds every resource while inspecting recording/completion.
#include "test_metal_device.h"
#include <stdatomic.h>
static uint64_t epoch(id<MTLCommandBuffer> cb, ptrdiff_t offset) {
    const uint8_t *p = (__bridge const void *)cb;
    return __atomic_load_n((const uint64_t *)(p + offset), __ATOMIC_ACQUIRE);
}
int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc > 2) return 2;
        id<MTLDevice> dev = openDevice(argc == 2 ? argv[1] : NULL);
        if (!dev) return 1;
        if (argc != 2 || !getenv("NVMTL_RES2") || strcmp(getenv("NVMTL_RES2"),"1")) {
            puts("recording epoch check requires a diagnostic build with NVMTL_RES2=1"); return 0;
        }
        id<MTLCommandQueue> q1 = [dev newCommandQueue], q2 = [dev newCommandQueue];
        id<MTLCommandBuffer> first = [q1 commandBuffer], second = [q2 commandBuffer];
        Ivar iv = class_getInstanceVariable(object_getClass(first), "_rep");
        if (!first || !second || !iv || strcmp(ivar_getTypeEncoding(iv),@encode(uint64_t))) return 1;
        ptrdiff_t off = ivar_getOffset(iv);
        if (epoch(first,off) || epoch(second,off)) return 1;
        id<MTLBuffer> b = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
        id<MTLBlitCommandEncoder> e = [first blitCommandEncoder]; [e fillBuffer:b range:NSMakeRange(0,32) value:0x42]; [e endEncoding];
        uint64_t held = epoch(first,off);
        if (!held) return 1;
        e=[first blitCommandEncoder]; [e endEncoding];
        if (epoch(first,off) != held) return 1;
        e=[second blitCommandEncoder]; [e fillBuffer:b range:NSMakeRange(32,32) value:0x64]; [e endEncoding];
        if (!epoch(second,off)) return 1;
        [second commit]; [second waitUntilCompleted];
        if (second.status != MTLCommandBufferStatusCompleted || epoch(second,off) || epoch(first,off)!=held) return 1;
        [first commit]; [first waitUntilCompleted];
        if (first.status != MTLCommandBufferStatusCompleted || epoch(first,off)) return 1;
        const uint8_t *bytes=b.contents;
        for (unsigned i=0; i<64; i++) if (bytes[i] != (i<32?0x42:0x64)) return 1;
        puts("idle unpinned; active recorders pinned once; reverse commit and release pass"); return 0;
    }
}
