// SPDX-License-Identifier: MIT
// xcrun clang -arch x86_64 -O2 -fobjc-arc tests/plugin/test_private_pool_gpu.m -framework Foundation -framework Metal -framework IOKit -o /tmp/test_private_pool_gpu
// Optional argv[1] selects a process-local plugin. VERMILION_EXPECT_PRIVATE_POOL=0 or 1 checks the measured allocation route.
#include "test_metal_device.h"
#include <string.h>
#include "../../src/metal-plugin/nvmtl_vk.h"
static int fails;
static void arm(const char *w, int ok) { printf("%s  %s\n", ok ? "ok  " : "FAIL", w); if (!ok) fails++; }
enum { NMAN = 384, NPRIV = 384, MLEN = 96, PLEN = 128, NCHECK = 64 };

static NSMutableArray *make_managed(id<MTLDevice> dev, uint32_t seed, int *made)
{
    NSMutableArray *a = [NSMutableArray arrayWithCapacity:NMAN]; *made = 0;
    for (uint32_t i = 0; i < NMAN; i++) {
        id<MTLBuffer> b = [dev newBufferWithLength:MLEN options:MTLResourceStorageModeManaged];
        if (!b) break;
        uint32_t *w = b.contents; for (uint32_t k = 0; k < MLEN / 4; k++) w[k] = (seed << 24) ^ (i << 8) ^ k;
        [b didModifyRange:NSMakeRange(0, MLEN)];
        [a addObject:b]; (*made)++;
    }
    return a;
}
static NSMutableArray *make_private(id<MTLDevice> dev, int *made)
{
    NSMutableArray *a = [NSMutableArray arrayWithCapacity:NPRIV]; *made = 0;
    for (uint32_t i = 0; i < NPRIV; i++) {
        id<MTLBuffer> b = [dev newBufferWithLength:PLEN options:MTLResourceStorageModePrivate];
        if (!b) break;
        [a addObject:b]; (*made)++;
    }
    return a;
}
/* Managed[i] -> Private[j] -> readback, for NCHECK pairs spread over the arrays; and NCHECK untouched Private buffers
   straight to the readback (they must read as zeros). */
static int round_trip(id<MTLDevice> dev, id<MTLCommandQueue> q, NSArray *man, NSArray *priv, uint32_t seed, int *zeros_ok)
{
    id<MTLBuffer> rb = [dev newBufferWithLength:2 * NCHECK * PLEN options:MTLResourceStorageModeShared];
    memset(rb.contents, 0xA5, rb.length);
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
    for (uint32_t c = 0; c < NCHECK; c++) {
        const uint32_t i = c * (NMAN / NCHECK) + 1, j = c * (NPRIV / NCHECK);
        [be copyFromBuffer:man[i] sourceOffset:0 toBuffer:priv[j] destinationOffset:0 size:MLEN];
        [be copyFromBuffer:priv[j] sourceOffset:0 toBuffer:rb destinationOffset:c * PLEN size:MLEN];
        [be copyFromBuffer:priv[j + 1] sourceOffset:0 toBuffer:rb destinationOffset:(NCHECK + c) * PLEN size:PLEN];
    }
    [be endEncoding]; [cb commit]; [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) { printf("      command buffer status %ld error %s\n", (long)cb.status, cb.error.description.UTF8String); return 0; }
    int ok = 1; *zeros_ok = 1;
    const uint8_t *r = rb.contents;
    for (uint32_t c = 0; c < NCHECK; c++) {
        const uint32_t i = c * (NMAN / NCHECK) + 1; const uint32_t *w = (const uint32_t *)(r + c * PLEN);
        for (uint32_t k = 0; k < MLEN / 4; k++) if (w[k] != ((seed << 24) ^ (i << 8) ^ k)) ok = 0;
        for (uint32_t k = 0; k < PLEN; k++) if (r[(NCHECK + c) * PLEN + k]) *zeros_ok = 0;
    }
    return ok;
}

// The client may release explicitly referenced buffers after encoding into a retained command buffer.
static int retained_before_commit(id<MTLDevice> device, id<MTLCommandQueue> q)
{
    NSError *error = nil;
    NSString *source = @"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct Input { device uint *p; };\n"
        "kernel void fetch(constant Input &input [[buffer(0)]], device uint *out [[buffer(1)]], uint i [[thread_position_in_grid]]) { out[i] = input.p[i]; }";
    id<MTLLibrary> lib = [device newLibraryWithSource:source options:nil error:&error];
    id<MTLComputePipelineState> pso = lib ? [device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"fetch"] error:&error] : nil;
    if (!pso) { NSLog(@"GPU-address probe: %@", error); return 0; }
    enum { WORDS = 31 };
    const NSUInteger len = WORDS * sizeof(uint32_t);
    id<MTLBuffer> output = [device newBufferWithLength:len options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> pending = [q commandBuffer];
    if (!output.contents || !pending) return 0;
    @autoreleasepool {
        uint32_t input[WORDS];
        for (unsigned i=0;i<WORDS;i++) input[i] = 0x87650000 + i;
        id<MTLBuffer> src = [device newBufferWithBytes:input length:len options:MTLResourceStorageModeShared];
        id<MTLBuffer> private = [device newBufferWithLength:len options:MTLResourceStorageModePrivate];
        uint64_t addr = private.gpuAddress;
        id<MTLBuffer> args = [device newBufferWithBytes:&addr length:sizeof(addr) options:MTLResourceStorageModeShared];
        if (!src || !addr || !args) return 0;
        id<MTLCommandBuffer> initialize = [q commandBuffer];
        id<MTLBlitCommandEncoder> blit = [initialize blitCommandEncoder];
        [blit copyFromBuffer:src sourceOffset:0 toBuffer:private destinationOffset:0 size:len];
        [blit endEncoding]; [initialize commit]; [initialize waitUntilCompleted];
        if (initialize.status != MTLCommandBufferStatusCompleted) return 0;
        id<MTLComputeCommandEncoder> compute = [pending computeCommandEncoder];
        [compute setComputePipelineState:pso];
        [compute useResource:private usage:MTLResourceUsageRead];
        [compute setBuffer:args offset:0 atIndex:0];
        [compute setBuffer:output offset:0 atIndex:1];
        [compute dispatchThreads:MTLSizeMake(WORDS,1,1) threadsPerThreadgroup:MTLSizeMake(WORDS,1,1)];
        [compute endEncoding];
    }
    // Other allocations and another queue may run before the first command buffer is committed.
    NSMutableArray *later = [NSMutableArray new];
    id<MTLCommandQueue> other = [device newCommandQueue];
    id<MTLCommandBuffer> churn = [other commandBuffer];
    id<MTLBlitCommandEncoder> blit = [churn blitCommandEncoder];
    for (unsigned i=0;i<64;i++) {
        id<MTLBuffer> item = [device newBufferWithLength:len options:MTLResourceStorageModePrivate];
        if (!item) return 0;
        [later addObject:item];
        [blit fillBuffer:item range:NSMakeRange(0,len) value:0x7e];
    }
    [blit endEncoding]; [churn commit]; [churn waitUntilCompleted];
    [pending commit]; [pending waitUntilCompleted];
    if (pending.status != MTLCommandBufferStatusCompleted || churn.status != MTLCommandBufferStatusCompleted) return 0;
    const uint32_t *words = output.contents;
    for (unsigned i=0;i<WORDS;i++) if (words[i] != 0x87650000 + i) return 0;
    return 1;
}

int main(int argc, const char **argv)
{
    @autoreleasepool {
        if (argc > 2) return 2;
        const char *setting = getenv("VERMILION_EXPECT_PRIVATE_POOL");
        if (setting && strcmp(setting, "1") && strcmp(setting, "0")) return 2;
        const int expected = setting ? !strcmp(setting, "1") : -1;
        id<MTLDevice> dev = openDevice(argc == 2 ? argv[1] : NULL);
        id<MTLCommandQueue> q = [dev newCommandQueue];
        if (!q) return 1;
        int (*stats)(nvk_private_pool_stats *, size_t) = argc == 2 ?
            dlsym(dlopen(argv[1], RTLD_LAZY | RTLD_NOLOAD), "nvmtl_vk_private_pool_report") : NULL;
        uint64_t (*trim)(void) = argc == 2 ? dlsym(dlopen(argv[1], RTLD_LAZY | RTLD_NOLOAD), "nvmtl_vk_trim_private_pool") : NULL;
        if (expected >= 0 && !stats) { fprintf(stderr, "no pool counters on requested plugin\n"); return 1; }
        arm("GPU-address reference remains valid until a retained command completes", retained_before_commit(dev, q));
        for (unsigned round = 1; round <= 3; round++) @autoreleasepool {
            int nm, np, zeros = 0;
            nvk_private_pool_stats before = {0}, after = {0};
            if (stats && stats(&before, sizeof before)) return 1;
            uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            NSMutableArray *man = make_managed(dev, round, &nm);
            uint64_t managed = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            NSMutableArray *priv = make_private(dev, &np);
            uint64_t allocated = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            printf("allocation components: Managed incl upload marks %.3f ms; Private %.3f ms\n", (managed - start)/1e6, (allocated - managed)/1e6);
            if (stats) {
                if (stats(&after, sizeof after)) return 1;
                uint64_t eligible = after.eligible - before.eligible, fallback = after.fallback - before.fallback;
                printf("pool: %04llx:%04llx requested=%llu enabled=%llu eligible=%llu fallback=%llu placement_refusals=%llu blocks=%llu leases=%llu pending=%llu reserved=%llu used=%llu\n",
                       after.vendor, after.device, after.requested, after.enabled, eligible, fallback, after.placement_refusals, after.blocks, after.leases,
                       after.pending, after.reserved_bytes, after.used_bytes);
                arm("pool counters agree with driver selection",
                    after.enabled ? eligible >= NPRIV && !fallback : !eligible && !fallback);
                if (expected >= 0) arm("explicitly expected allocation route", after.enabled == (uint64_t)expected);
            }
            if (nm != NMAN || np != NPRIV) { fprintf(stderr, "allocation failed: %d/%d Managed, %d/%d Private\n", nm, NMAN, np, NPRIV); return 1; }
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:256 height:256 mipmapped:NO];
            td.storageMode = MTLStorageModePrivate;
            arm("allocates a 256x256 Private texture with the buffers live", [dev newTextureWithDescriptor:td] != nil);
            arm("Managed -> Private -> Shared preserves independent ranges", round_trip(dev, q, man, priv, round, &zeros));
            arm("unused Private ranges are zeroed", zeros);
            printf("round %u: allocation %.3f ms, including verified GPU readback %.3f ms\n", round, (allocated - start)/1e6, (clock_gettime_nsec_np(CLOCK_UPTIME_RAW)-start)/1e6);
        }
        if (stats && trim) {
            nvk_private_pool_stats before = {0}, after = {0};
            if (stats(&before, sizeof before)) return 1;
            uint64_t released = trim();
            if (stats(&after, sizeof after)) return 1;
            arm("pressure trim returns only empty Private slabs",
                before.reserved_bytes >= released && before.reserved_bytes - released == after.reserved_bytes &&
                before.leases == after.leases && before.pending == after.pending && before.used_bytes == after.used_bytes &&
                (!before.enabled || before.leases || !after.reserved_bytes));
            printf("trim: released=%llu retained=%llu pending=%llu\n", released, after.reserved_bytes, after.pending);
        }
    }
    return fails != 0;
}
