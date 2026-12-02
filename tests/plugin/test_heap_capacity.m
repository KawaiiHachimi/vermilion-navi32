// SPDX-License-Identifier: MIT
// Automatic heap accounting must describe space that can hold a single resource.
#import "test_metal_device.h"

enum { Slots = 8, Block = 64 * 1024 };
static const MTLResourceOptions Private = MTLResourceStorageModePrivate;

static id<MTLHeap> makeHeap(id<MTLDevice> dev, MTLSizeAndAlign sizing)
{
    MTLHeapDescriptor *desc = [MTLHeapDescriptor new];
    desc.type = MTLHeapTypeAutomatic;
    desc.storageMode = MTLStorageModePrivate;
    desc.size = Slots * sizing.size;
    return [dev newHeapWithDescriptor:desc];
}

static BOOL fragmented(id<MTLDevice> dev, MTLSizeAndAlign sizing)
{
    id<MTLHeap> heap = makeHeap(dev, sizing);
    NSMutableArray<id<MTLBuffer>> *live = [NSMutableArray arrayWithCapacity:Slots];
    if (!heap) return NO;
    NSUInteger initial = [heap maxAvailableSizeWithAlignment:sizing.align];
    for (unsigned i = 0; i < Slots; i++) {
        id<MTLBuffer> b = [heap newBufferWithLength:Block options:Private];
        if (!b || b.heap != heap || b.heapOffset != 0) return NO;
        [live addObject:b];
    }
    // Work has not been submitted. Holes are safe to reuse immediately.
    // Sort by virtual address so a heap choosing high addresses first has the same pattern.
    NSArray<id<MTLBuffer>> *ordered = [live sortedArrayUsingComparator:^NSComparisonResult(id<MTLBuffer> a, id<MTLBuffer> b) {
        if (a.gpuAddress < b.gpuAddress) return NSOrderedAscending;
        if (a.gpuAddress > b.gpuAddress) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    id<MTLCommandBuffer> init = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [init blitCommandEncoder];
    if (!queue || !blit) return NO;
    for (unsigned i = 0; i < Slots; ++i)
        [blit fillBuffer:ordered[i] range:NSMakeRange(0, Block) value:0x50 + i];
    [blit endEncoding]; [init commit]; [init waitUntilCompleted];
    if (init.status != MTLCommandBufferStatusCompleted) return NO;
    for (unsigned i = 0; i < Slots; i += 2) [ordered[i] makeAliasable];
    NSUInteger max = [heap maxAvailableSizeWithAlignment:sizing.align], used = heap.usedSize;
    id<MTLBuffer> oversized = [heap newBufferWithLength:2 * Block options:Private];
    BOOL ok = max >= sizing.size && max < 2 * sizing.size && !oversized && heap.usedSize == used;
    printf("automatic heap: initial %lu, used %lu, largest %lu after alternate releases; two-block request %s\n",
           initial, used, max, oversized ? "accepted" : "declined");
    if (oversized) [oversized makeAliasable];
    id<MTLBuffer> replacement = [heap newBufferWithLength:Block options:Private];
    id<MTLBuffer> read = [dev newBufferWithLength:Slots * 32 options:MTLResourceStorageModeShared];
    if (!replacement || !read.contents) return NO;
    id<MTLCommandBuffer> verify = [queue commandBuffer];
    blit = [verify blitCommandEncoder];
    [blit fillBuffer:replacement range:NSMakeRange(0, Block) value:0xe7];
    for (unsigned i = 1; i < Slots; i += 2) {
        [blit copyFromBuffer:ordered[i] sourceOffset:0 toBuffer:read destinationOffset:i * 32 size:16];
        [blit copyFromBuffer:ordered[i] sourceOffset:Block - 16 toBuffer:read destinationOffset:i * 32 + 16 size:16];
    }
    [blit copyFromBuffer:replacement sourceOffset:0 toBuffer:read destinationOffset:0 size:32];
    [blit endEncoding]; [verify commit]; [verify waitUntilCompleted];
    if (verify.status != MTLCommandBufferStatusCompleted) return NO;
    const uint8_t *bytes = read.contents;
    for (unsigned k = 0; k < 32; ++k) {
        if (bytes[k] != 0xe7) ok = NO;
        for (unsigned i = 1; i < Slots; i += 2)
            if (bytes[i * 32 + k] != 0x50 + i) ok = NO;
    }
    [replacement makeAliasable];
    for (unsigned i = 1; i < Slots; i += 2) [ordered[i] makeAliasable];
    NSUInteger restored = [heap maxAvailableSizeWithAlignment:sizing.align];
    id<MTLBuffer> combined = [heap newBufferWithLength:2 * Block options:Private];
    if (!combined || restored != initial) ok = NO;
    return ok;
}

static BOOL concurrent(id<MTLDevice> dev, MTLSizeAndAlign sizing)
{
    id<MTLHeap> heap = makeHeap(dev, sizing);
    if (!heap) return NO;
    NSUInteger available = [heap maxAvailableSizeWithAlignment:sizing.align];
    for (unsigned round = 0; round < 4; ++round) @autoreleasepool {
        NSMutableArray<id<MTLBuffer>> *results = [NSMutableArray arrayWithCapacity:Slots];
        dispatch_apply(4 * Slots, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t i) {
            (void)i;
            @autoreleasepool {
                id<MTLBuffer> b = [heap newBufferWithLength:Block options:Private];
                if (b) @synchronized (results) { [results addObject:b]; }
            }
        });
        NSUInteger used = heap.usedSize;
        if (results.count != Slots || used > heap.size || [heap maxAvailableSizeWithAlignment:sizing.align] >= sizing.size) {
            fprintf(stderr, "heap contention round %u: %lu live, used %lu, available %lu\n",
                    round, results.count, used, [heap maxAvailableSizeWithAlignment:sizing.align]);
            return NO;
        }
        if ([heap newBufferWithLength:Block options:Private] || heap.usedSize != used) return NO;
        for (id<MTLBuffer> b in results) [b makeAliasable];
        if ([heap maxAvailableSizeWithAlignment:sizing.align] != available) return NO;
    }
    return YES;
}

static BOOL textureBudget(id<MTLDevice> dev, MTLSizeAndAlign sizing)
{
    id<MTLHeap> heap = makeHeap(dev, sizing);
    if (!heap) return NO;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:512 height:512 mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = MTLTextureUsageRenderTarget;
    MTLSizeAndAlign large = [dev heapTextureSizeAndAlignWithDescriptor:d];
    if (large.size <= heap.size) return NO;
    NSUInteger initial = heap.usedSize;
    id<MTLTexture> oversized = [heap newTextureWithDescriptor:d];
    printf("oversized depth texture: charge %lu, heap %lu; %s\n", large.size, heap.size, oversized ? "accepted" : "declined");
    if (oversized || heap.usedSize != initial) return NO;

    d.width = d.height = 32;
    MTLSizeAndAlign small = [dev heapTextureSizeAndAlignWithDescriptor:d];
    id<MTLTexture> supported = [heap newTextureWithDescriptor:d];
    if (!small.size || !supported || supported.heap != heap || heap.usedSize <= initial || heap.usedSize > heap.size) return NO;
    [supported makeAliasable];
    return heap.usedSize == initial && [heap maxAvailableSizeWithAlignment:sizing.align] >= sizing.size * Slots;
}

// Query both descriptors on the same device. Multiplying a one-sample size
// by four would miss per-layout padding and metadata.
static BOOL textureShapeBudget(id<MTLDevice> device, BOOL multisample)
{
    MTLTextureDescriptor *single = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:
        (multisample ? MTLPixelFormatRGBA8Unorm : MTLPixelFormatDepth32Float) width:256 height:256 mipmapped:NO];
    single.storageMode = MTLStorageModePrivate;
    single.usage = MTLTextureUsageRenderTarget;
    MTLTextureDescriptor *expanded = [single copy];
    if (multisample) {
        if (![device supportsTextureSampleCount:4]) {
            puts("4x MSAA texture sizing: unsupported sample count; skipped");
            return YES;
        }
        expanded.textureType = MTLTextureType2DMultisample;
        expanded.sampleCount = 4;
    } else {
        expanded.textureType = MTLTextureType2DArray;
        expanded.arrayLength = 4;
    }
    MTLSizeAndAlign base = [device heapTextureSizeAndAlignWithDescriptor:single];
    MTLSizeAndAlign full = [device heapTextureSizeAndAlignWithDescriptor:expanded];
    printf("%s: one image %lu bytes, expanded %lu bytes\n", multisample ? "4x MSAA" : "4-layer depth",
           base.size, full.size);
    if (!base.align || !full.align || !base.size || full.size <= base.size) return NO;

    MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
    hd.type = MTLHeapTypeAutomatic;
    hd.storageMode = MTLStorageModePrivate;
    hd.size = base.size;
    id<MTLHeap> small = [device newHeapWithDescriptor:hd];
    if (!small || [small maxAvailableSizeWithAlignment:full.align] >= full.size) return NO;
    NSUInteger used = small.usedSize, available = [small maxAvailableSizeWithAlignment:base.align];
    if ([small newTextureWithDescriptor:expanded] || small.usedSize != used ||
        [small maxAvailableSizeWithAlignment:base.align] != available) return NO;

    // Keep a prior resource live so the second automatic resource can be
    // placed at a real nonzero address inside the heap. Metal exposes zero
    // heapOffset for both resources on an automatic heap.
    hd.size = base.size + full.size + MAX(base.align, full.align);
    id<MTLHeap> large = [device newHeapWithDescriptor:hd];
    id<MTLTexture> first = [large newTextureWithDescriptor:single];
    id<MTLTexture> second = [large newTextureWithDescriptor:expanded];
    if (!first || !second || first.heap != large || second.heap != large ||
        first.heapOffset || second.heapOffset || second.textureType != expanded.textureType ||
        second.sampleCount != expanded.sampleCount || second.arrayLength != expanded.arrayLength ||
        large.usedSize < base.size + full.size || large.usedSize > large.size) return NO;
    [second makeAliasable];
    [first makeAliasable];
    return large.usedSize == 0 && [large maxAvailableSizeWithAlignment:full.align] >= full.size;
}

int main(int argc, const char **argv)
{
    @autoreleasepool {
        if (argc > 2) return 2;
        id<MTLDevice> dev = openDevice(argc == 2 ? argv[1] : NULL);
        if (!dev) return 1;
        MTLSizeAndAlign sizing = [dev heapBufferSizeAndAlignWithLength:Block options:Private];
        if (!sizing.align || !sizing.size || sizing.size % sizing.align) return 1;
        BOOL f = fragmented(dev, sizing), c = concurrent(dev, sizing), t = textureBudget(dev, sizing);
        BOOL msaa = textureShapeBudget(dev, YES), depth = textureShapeBudget(dev, NO);
        printf("%s automatic heap fragmentation=%s, concurrent capacity=%s, texture budget=%s, MSAA=%s, depth array=%s\n",
               dev.name.UTF8String, f ? "pass" : "FAIL", c ? "pass" : "FAIL", t ? "pass" : "FAIL",
               msaa ? "pass" : "FAIL", depth ? "pass" : "FAIL");
        return f && c && t && msaa && depth ? 0 : 1;
    }
}
