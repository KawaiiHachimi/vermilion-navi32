// SPDX-License-Identifier: MIT
#include "test_metal_device.h"
#include <unistd.h>

// The application owns the mapping throughout the check. The callback records
// the arguments delivered by Metal for a normally completed transfer.
static BOOL check(id<MTLDevice> device, MTLResourceOptions options) {
    const NSUInteger length = 1024 * 1024;
    void *memory = NULL;
    if (posix_memalign(&memory, (size_t)getpagesize(), length)) return NO;
    memset(memory, 0x51, length);
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block void *returned = NULL;
    __block NSUInteger returnedLength = 0;
    __block unsigned calls = 0;
    BOOL copied = NO;
    @autoreleasepool {
        id<MTLBuffer> input = [device newBufferWithBytesNoCopy:memory length:length options:options
                deallocator:^(void *ptr, NSUInteger n) {
                    returned = ptr; returnedLength = n; ++calls;
                    dispatch_semaphore_signal(done);
                }];
        id<MTLBuffer> out = [device newBufferWithLength:16 options:MTLResourceStorageModeShared];
        id<MTLCommandQueue> queue = [device newCommandQueue];
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        if (input && out && cb) {
            if (input.storageMode == MTLStorageModeManaged) [input didModifyRange:NSMakeRange(0, length)];
            id<MTLBlitCommandEncoder> enc = [cb blitCommandEncoder];
            [enc copyFromBuffer:input sourceOffset:0 toBuffer:out destinationOffset:0 size:16];
            [enc endEncoding]; [cb commit]; [cb waitUntilCompleted];
            copied = cb.status == MTLCommandBufferStatusCompleted && !memcmp(memory, out.contents, 16);
        }
    }
    BOOL called = !dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
    BOOL ok = copied && called && calls == 1 && returned == memory && returnedLength == length;
    printf("no-copy %s: copied=%d callback=%u original address=%d length=%lu\n",
           options == MTLResourceStorageModeShared ? "shared" : "managed", copied, calls,
           returned == memory, (unsigned long)returnedLength);
    if (called) free(memory);
    return ok;
}
int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc > 2) return 2;
        id<MTLDevice> dev = openDevice(argc == 2 ? argv[1] : NULL);
        if (!dev) return 1;
        BOOL shared = check(dev, MTLResourceStorageModeShared);
        BOOL managed = dev.hasUnifiedMemory || check(dev, MTLResourceStorageModeManaged);
        return shared && managed ? 0 : 1;
    }
}
