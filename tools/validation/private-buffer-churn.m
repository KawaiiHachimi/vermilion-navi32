// SPDX-License-Identifier: MIT
// clang -O2 -fobjc-arc -I src/metal-plugin tools/validation/private-buffer-churn.m -framework Foundation -framework Metal -framework IOKit -o metalbench
// ./metalbench /absolute/path/to/NVMTLDriver on|off     # no arguments: Apple reference without plugin counters
#import "../../tests/plugin/test_metal_device.h"
#include "nvmtl_vk.h"

enum { Count = 128, Rounds = 8, Limit = 256 * 1024 };
static const NSUInteger lengths[] = {4, 4092, 4096, 4100, 128 * 1024, Limit - 4, Limit, Limit + 4};

static NSUInteger lengthAt(unsigned i) { return lengths[i % (sizeof lengths / sizeof lengths[0])]; }

static uint8_t valueAt(unsigned i, unsigned round, BOOL replacement)
{
    return (uint8_t)(0x15 + i * 13 + round * 7 + (replacement ? 0x55 : 0));
}

typedef int (*StatsFn)(nvk_private_pool_stats *, size_t);
typedef uint64_t (*TrimFn)(void);

static BOOL completed(id<MTLCommandBuffer> cb)
{
    if (!cb) return NO;
    [cb commit]; [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) NSLog(@"churn command: %@", cb.error);
    return cb.status == MTLCommandBufferStatusCompleted;
}

static BOOL runPass(id<MTLDevice> dev, id<MTLCommandQueue> q, StatsFn stats, int enabled,
                    nvk_private_pool_stats start, unsigned round, nvk_private_pool_stats *full)
{
    NSMutableArray *buffers = [NSMutableArray arrayWithCapacity:Count];
    id<MTLBuffer> read = [dev newBufferWithLength:Count * 12 options:MTLResourceStorageModeShared];
    if (!read.contents) return NO;
    unsigned eligible = 0;
    for (unsigned gen = 0; gen < 2; ++gen) @autoreleasepool {
        if (gen) {
            for (unsigned i = 0; i < Count; i += 2) buffers[i] = NSNull.null;
        }
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        if (!blit) return NO;
        for (unsigned i = 0; i < Count; i += gen ? 2 : 1) {
            NSUInteger len = lengthAt(i);
            id<MTLBuffer> b = [dev newBufferWithLength:len options:MTLResourceStorageModePrivate];
            if (!b || b.length != len) return NO;
            if (gen) buffers[i] = b;
            else [buffers addObject:b];
            eligible += len <= Limit;
            [blit fillBuffer:b range:NSMakeRange(0, len) value:valueAt(i, round, gen != 0)];
        }
        [blit endEncoding];
        if (!completed(cb)) return NO;
    }
    if (stats) {
        if (stats(full, sizeof(*full))) return NO;
        if (full->enabled != (unsigned)enabled || full->eligible - start.eligible != (enabled ? eligible : 0) ||
            full->fallback != start.fallback || full->placement_refusals != start.placement_refusals) return NO;
        if (enabled && (full->blocks <= 2 || full->reserved_bytes <= 8 * 1024 * 1024 ||
            full->leases - start.leases != Count * 7 / 8 || full->used_bytes <= start.used_bytes)) return NO;
        if (!enabled && (full->blocks != start.blocks || full->leases != start.leases || full->pending ||
            full->reserved_bytes != start.reserved_bytes || full->used_bytes != start.used_bytes)) return NO;
    }
    @autoreleasepool {
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        if (!blit) return NO;
        for (unsigned i = 0; i < Count; ++i) {
            id<MTLBuffer> b = buffers[i];
            NSUInteger offsets[] = {0, (b.length / 2) & ~(NSUInteger)3, b.length - 4};
            for (unsigned k = 0; k < 3; ++k)
                [blit copyFromBuffer:b sourceOffset:offsets[k] toBuffer:read destinationOffset:i * 12 + k * 4 size:4];
        }
        [blit endEncoding];
        if (!completed(cb)) return NO;
    }
    const uint8_t *bytes = read.contents;
    for (unsigned i = 0; i < Count; ++i) {
        uint8_t want = valueAt(i, round, !(i % 2));
        for (unsigned k = 0; k < 12; ++k) {
            if (bytes[i * 12 + k] != want) {
                fprintf(stderr, "round %u buffer %u sample byte %u expected %u got %u\n", round, i, k, want, bytes[i * 12 + k]);
                return NO;
            }
        }
    }
    return YES;
}

int main(int argc, const char **argv)
{
    @autoreleasepool {
        if (argc != 1 && (argc != 3 || (strcmp(argv[2], "on") && strcmp(argv[2], "off")))) {
            fprintf(stderr, "usage: metalbench [/absolute/path/to/NVMTLDriver on|off]\n"); return 2;
        }
        id<MTLDevice> dev = openDevice(argc == 3 ? argv[1] : NULL);
        id<MTLCommandQueue> q = [dev newCommandQueue];
        if (!q) return 1;
        int enabled = argc == 3 && !strcmp(argv[2], "on");
        StatsFn stats = NULL;
        TrimFn trim = NULL;
        if (argc == 3) {
            void *plugin = dlopen(argv[1], RTLD_LAZY | RTLD_NOLOAD);
            stats = plugin ? (StatsFn)dlsym(plugin, "nvmtl_vk_private_pool_report") : NULL;
            trim = plugin ? (TrimFn)dlsym(plugin, "nvmtl_vk_trim_private_pool") : NULL;
            if (!stats || !trim) { fprintf(stderr, "plugin does not export the sized pool report and trim API\n"); return 1; }
        }
        for (unsigned r = 0; r < Rounds; ++r) {
            nvk_private_pool_stats start = {0}, full = {0}, end = {0};
            if (stats && stats(&start, sizeof(start))) { fprintf(stderr, "incompatible pool report ABI\n"); return 1; }
            BOOL ok;
            @autoreleasepool { ok = runPass(dev, q, stats, enabled, start, r, &full); }
            if (stats) {
                if (stats(&end, sizeof(end))) return 1;
                printf("round %u: blocks %llu/%llu/%llu, peak leases %llu, end pending %llu, end used %llu\n",
                       r + 1, start.blocks, full.blocks, end.blocks, full.leases, end.pending, end.used_bytes);
                if (end.blocks > MAX(start.blocks, 2u) || end.leases != start.leases || end.used_bytes != start.used_bytes ||
                    end.pending != start.pending || end.fallback != start.fallback) ok = NO;
            }
            if (!ok) { fprintf(stderr, "sample or pool invariant failed at round %u\n", r+1); return 1; }
        }
        if (stats) {
            nvk_private_pool_stats before = {0}, after = {0};
            if (stats(&before, sizeof(before)) || before.leases || before.pending) return 1;
            uint64_t bytes = trim();
            if (stats(&after, sizeof(after))) return 1;
            printf("requested=%llu enabled=%llu placement_refusals=%llu; explicit trim %llu bytes, remaining %llu bytes\n",
                   before.requested, before.enabled, before.placement_refusals, bytes, after.reserved_bytes);
            if (bytes != before.reserved_bytes || after.reserved_bytes || after.blocks || after.used_bytes ||
                after.trimmed_bytes - before.trimmed_bytes != bytes) return 1;
        }
        printf("%s: %u rounds, %u buffers/round, %u endpoint/middle bytes verified\n",
               dev.name.UTF8String, Rounds, Count, Rounds * Count * 12);
        return 0;
    }
}
