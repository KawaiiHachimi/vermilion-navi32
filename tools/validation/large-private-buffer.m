// SPDX-License-Identifier: MIT
// On a b169+ RX 7800 XT, build and run ONE size per process:
// xcrun clang -arch x86_64 -mmacosx-version-min=26.0 -O2 -fobjc-arc large-private-buffer.m -framework Metal -framework Foundation -framework IOKit -o metaltest
// ./metaltest 64    # other sizes: 384, 640, 1024 (MiB). No sysctl is modified.
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <Metal/Metal.h>
#include <libproc.h>
#include <sys/sysctl.h>
#include <unistd.h>

static int bootBuild(void)
{
    io_iterator_t matches = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("PhxBringup"), &matches) != KERN_SUCCESS)
        return -1;
    io_service_t first = IOIteratorNext(matches), second = IOIteratorNext(matches);
    int build = -1;
    if (first && !second) {
        CFTypeRef value = IORegistryEntryCreateCFProperty(first, CFSTR("phx-build"), kCFAllocatorDefault, 0);
        if (value && CFGetTypeID(value) == CFNumberGetTypeID()) CFNumberGetValue(value, kCFNumberIntType, &build);
        if (value) CFRelease(value);
    }
    if (first) IOObjectRelease(first);
    if (second) IOObjectRelease(second);
    IOObjectRelease(matches);
    return build;
}

typedef struct {
    unsigned long long usedMiB, largestMiB, fallbacks;
} Pool;

static BOOL poolSnapshot(const char *when, Pool *out)
{
    char text[4096] = {0}, name[32] = {0};
    size_t n = sizeof(text);
    if (sysctlbyname("debug.phxbo_vram_stat", text, &n, NULL, 0) || !n ||
        n > sizeof(text) || text[n - 1] || proc_name(getpid(), name, sizeof(name)) <= 0) return NO;
    printf("%s: debug.phxbo_vram_stat\n%s\n", when, text);
    NSString *stat = [NSString stringWithUTF8String:text];
    NSString *first = [[stat componentsSeparatedByString:@"\n"] firstObject];
    NSString *prefix = @"mode=1 procs=", *suffix = @" selftest=1 broken=0";
    if (![first hasPrefix:prefix] || ![first hasSuffix:suffix]) return NO;
    NSRange range = NSMakeRange(prefix.length, first.length - prefix.length - suffix.length);
    if (![[[first substringWithRange:range] componentsSeparatedByString:@","] containsObject:@(name)]) return NO;
    const char *pool = strstr(text, "\npool ["), *fallback = strstr(text, "fallbacks to system memory ");
    return pool && fallback &&
        sscanf(pool, "\npool [%*u, %*u) MiB: used %llu MiB (peak %*u), free %*u MiB, largest %llu MiB",
               &out->usedMiB, &out->largestMiB) == 2 &&
        sscanf(fallback, "fallbacks to system memory %llu", &out->fallbacks) == 1;
}

int main(int argc, const char **argv)
{
    @autoreleasepool {
        unsigned mib = 0;
        if (argc == 2) {
            const unsigned sizes[] = {64, 384, 640, 1024};
            for (unsigned i = 0; i < sizeof sizes / sizeof sizes[0]; ++i)
                if ([[@(sizes[i]) stringValue] isEqualToString:@(argv[1])]) mib = sizes[i];
        }
        if (!mib) { fprintf(stderr, "usage: metaltest 64|384|640|1024  (MiB)\n"); return 64; }
        setvbuf(stdout, NULL, _IOLBF, 0);
        int build = bootBuild();
        if (build < 169) { fprintf(stderr, "Refused: need exactly one PhxBringup with phx-build >= 169 (found %d)\n", build); return 2; }
        printf("PhxBringup b%d, testing %u MiB\n", build, mib);
        Pool initial;
        if (!poolSnapshot("qualification", &initial)) { fprintf(stderr, "Refused: VRAM pool/process not qualified\n"); return 2; }

        id<MTLDevice> device = nil;
        for (id<MTLDevice> candidate in MTLCopyAllDevices())
            if ([candidate.name containsString:@"Radeon RX 7800 XT"]) { device = candidate; break; }
        NSUInteger length = (NSUInteger)mib << 20;
        if (!device || device.maxBufferLength < length) { fprintf(stderr, "Missing RX 7800 XT or insufficient Metal buffer limit\n"); return 2; }
        const NSUInteger chunk = 306446336, window = 64;
        NSUInteger offsets[8], count = 0;
        offsets[count++] = 0;
        for (NSUInteger at = chunk; at < length; at += chunk) {
            offsets[count++] = at - window;
            offsets[count++] = at;
        }
        offsets[count++] = length - window;
        id<MTLCommandQueue> queue = [device newCommandQueue];
        id<MTLBuffer> readback = [device newBufferWithLength:count * window options:MTLResourceStorageModeShared];
        if (!queue || !readback.contents) { fprintf(stderr, "Small readback allocation failed\n"); return 3; }
        Pool before, held;
        if (!poolSnapshot("before private allocation", &before) || before.largestMiB < mib || bootBuild() < 169) {
            fprintf(stderr, "Refused: placement gate or largest free extent insufficient\n"); return 2;
        }
        id<MTLBuffer> __attribute__((objc_precise_lifetime)) private =
            [device newBufferWithLength:length options:MTLResourceStorageModePrivate];
        if (!private || private.storageMode != MTLStorageModePrivate || private.length < length) {
            poolSnapshot("allocation failure", &held);
            fprintf(stderr, "Private allocation failed\n"); return 3;
        }
        if (!poolSnapshot("private buffer held", &held) || held.fallbacks != before.fallbacks ||
            held.usedMiB < before.usedMiB || held.usedMiB - before.usedMiB < mib) {
            fprintf(stderr, "Pool counters do not confirm %u MiB of local placement; skipping fill\n", mib); return 3;
        }
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        if (!blit) return 4;
        [blit fillBuffer:private range:NSMakeRange(0, length) value:0xa5];
        for (NSUInteger i = 0; i < count; ++i)
            [blit fillBuffer:private range:NSMakeRange(offsets[i] + 4, 4) value:(uint8_t)(0x30 + i)];
        for (NSUInteger i = 0; i < count; ++i)
            [blit copyFromBuffer:private sourceOffset:offsets[i] toBuffer:readback destinationOffset:i * window size:window];
        [blit endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        if (cb.status != MTLCommandBufferStatusCompleted) {
            fprintf(stderr, "GPU command failed: %s\n", cb.error.description.UTF8String ?: "no error description"); return 4;
        }
        const uint8_t *got = readback.contents;
        for (NSUInteger i = 0; i < count; ++i) {
            for (NSUInteger j = 0; j < window; ++j) {
                uint8_t expected = j >= 4 && j < 8 ? (uint8_t)(0x30 + i) : 0xa5;
                if (got[i * window + j] != expected) {
                    fprintf(stderr, "Pattern mismatch at private-buffer offset %zu\n", (size_t)(offsets[i] + j)); return 5;
                }
            }
            printf("verified offsets [%zu, %zu)\n", (size_t)offsets[i], (size_t)(offsets[i] + window));
        }
        printf("PASS %u MiB, %zu windows, high-pool use +%llu MiB, zero new fallbacks\n",
               mib, (size_t)count, held.usedMiB - before.usedMiB);
        return 0;
    }
}
