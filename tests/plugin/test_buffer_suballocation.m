// SPDX-License-Identifier: MIT
// Verify a buffer-backed texture, its neighbours and buffer lifetimes with ordinary Metal commands.
#import "test_metal_device.h"

static BOOL execute(id<MTLCommandBuffer> cb)
{
    if (!cb) return NO;
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status == MTLCommandBufferStatusCompleted) return YES;
    NSLog(@"Metal command: %@", cb.error);
    return NO;
}

static BOOL bytesMatch(id<MTLBuffer> result, const uint8_t *expected, NSUInteger length, const char *where)
{
    if (!result.contents) return NO;
    const uint8_t *actual = result.contents;
    for (NSUInteger i = 0; i < length; ++i) {
        if (actual[i] != expected[i]) {
            fprintf(stderr, "%s byte %lu: got %02x, expected %02x\n", where, i, actual[i], expected[i]);
            return NO;
        }
    }
    return YES;
}

static BOOL testLinearTexture(id<MTLDevice> device)
{
    const MTLPixelFormat format = MTLPixelFormatRGBA8Unorm;
    NSUInteger align = [device minimumLinearTextureAlignmentForPixelFormat:format];
    if (!align) return NO;
    NSUInteger pitch = ((256 + align - 1) / align) * align;
    NSUInteger offset = ((4096 + align - 1) / align) * align;
    NSUInteger width = pitch / 4 - 3, height = 7, length = offset + pitch * height + 8192;
    id<MTLCommandQueue> q = [device newCommandQueue];
    id<MTLBuffer> before = [device newBufferWithLength:513 options:MTLResourceStorageModePrivate];
    id<MTLBuffer> owner = [device newBufferWithLength:length options:MTLResourceStorageModePrivate];
    id<MTLBuffer> after = [device newBufferWithLength:769 options:MTLResourceStorageModePrivate];
    id<MTLBuffer> guards = [device newBufferWithLength:516 + 769 options:MTLResourceStorageModeShared];
    id<MTLBuffer> initial = [device newBufferWithLength:length options:MTLResourceStorageModeShared];
    id<MTLBuffer> update = [device newBufferWithLength:pitch * height options:MTLResourceStorageModeShared];
    id<MTLBuffer> pixels = [device newBufferWithLength:pitch * height options:MTLResourceStorageModeShared];
    id<MTLBuffer> result = [device newBufferWithLength:length + 513 + 769 options:MTLResourceStorageModeShared];
    if (!q || !owner || !before || !after || !guards.contents || !initial.contents || !update.contents || !pixels.contents || !result.contents) return NO;

    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
    desc.storageMode = MTLStorageModePrivate;
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
    id<MTLTexture> texture = [owner newTextureWithDescriptor:desc offset:offset bytesPerRow:pitch];
    id<MTLTexture> view = [texture newTextureViewWithPixelFormat:format];
    if (!view || texture.buffer != owner || texture.bufferOffset != offset || texture.bufferBytesPerRow != pitch) {
        fprintf(stderr, "private linear view creation or attributes: offset=%lu pitch=%lu\n", offset, pitch);
        return NO;
    }

    uint8_t *original = initial.contents, *changed = update.contents;
    for (NSUInteger i = 0; i < length; ++i) original[i] = (uint8_t)(i * 13 + 7);
    for (NSUInteger i = 0; i < update.length; ++i) changed[i] = (uint8_t)(i * 19 + 31);
    memset(guards.contents, 0x53, before.length);
    memset((uint8_t *)guards.contents + 516, 0x67, after.length);
    memset(pixels.contents, 0xa9, pixels.length);

    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromBuffer:guards sourceOffset:0 toBuffer:before destinationOffset:0 size:before.length];
    [blit copyFromBuffer:guards sourceOffset:516 toBuffer:after destinationOffset:0 size:after.length];
    [blit copyFromBuffer:initial sourceOffset:0 toBuffer:owner destinationOffset:0 size:length];
    [blit endEncoding];
    if (!execute(cb)) return NO;
    cb = [q commandBuffer];
    blit = [cb blitCommandEncoder];
    [blit copyFromTexture:view sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
               sourceSize:MTLSizeMake(width,height,1) toBuffer:pixels destinationOffset:0
   destinationBytesPerRow:pitch destinationBytesPerImage:pitch * height];
    [blit endEncoding];
    if (!execute(cb)) return NO;
    for (NSUInteger row = 0; row < height; ++row) {
        if (memcmp((uint8_t *)pixels.contents + row * pitch, original + offset + row * pitch, width * 4)) {
            fprintf(stderr, "linear texture read differed at row %lu\n", row);
            return NO;
        }
    }

    MTLOrigin dest = MTLOriginMake(2, 1, 0);
    MTLSize rect = MTLSizeMake(width - 4, height - 2, 1);
    cb = [q commandBuffer]; blit = [cb blitCommandEncoder];
    [blit copyFromBuffer:update sourceOffset:0 sourceBytesPerRow:pitch sourceBytesPerImage:pitch * rect.height
              sourceSize:rect toTexture:view destinationSlice:0 destinationLevel:0 destinationOrigin:dest];
    [blit endEncoding];
    if (!execute(cb)) return NO;
    cb = [q commandBuffer]; blit = [cb blitCommandEncoder];
    [blit copyFromBuffer:owner sourceOffset:0 toBuffer:result destinationOffset:0 size:length];
    [blit copyFromBuffer:before sourceOffset:0 toBuffer:result destinationOffset:length size:before.length];
    [blit copyFromBuffer:after sourceOffset:0 toBuffer:result destinationOffset:length+before.length size:after.length];
    [blit endEncoding];
    if (!execute(cb)) return NO;
    NSMutableData *expected = [NSMutableData dataWithLength:result.length];
    uint8_t *bytes = expected.mutableBytes;
    memcpy(bytes, original, length);
    memset(bytes + length, 0x53, before.length);
    memset(bytes + length + before.length, 0x67, after.length);
    for (NSUInteger row = 0; row < rect.height; ++row)
        memcpy(bytes + offset + (dest.y + row) * pitch + dest.x * 4, changed + row * pitch, rect.width * 4);
    return bytesMatch(result, bytes, result.length, "private buffer/texture alias");
}

static BOOL testRetirement(id<MTLDevice> device)
{
    enum { Jobs = 4, Length = 516, CheckBytes = 504, Churn = 128 };
    id<MTLCommandQueue> queues[] = {[device newCommandQueue], [device newCommandQueue]};
    id<MTLSharedEvent> gate = [device newSharedEvent];
    id<MTLCommandBuffer> commands[Jobs];
    id<MTLBuffer> results[Jobs];
    __weak id<MTLBuffer> held[Jobs];
    if (!queues[0] || !queues[1] || !gate) return NO;
    for (unsigned job = 0; job < Jobs; ++job) @autoreleasepool {
        id<MTLBuffer> private = [device newBufferWithLength:Length options:MTLResourceStorageModePrivate];
        results[job] = [device newBufferWithLength:Length options:MTLResourceStorageModeShared];
        if (!private || !results[job].contents) return NO;
        memset(results[job].contents, 0xbd, Length);
        id<MTLCommandBuffer> init = [queues[0] commandBuffer];
        id<MTLBlitCommandEncoder> encoder = [init blitCommandEncoder];
        [encoder fillBuffer:private range:NSMakeRange(0,Length) value:0x41 + job];
        [encoder endEncoding];
        if (!execute(init)) return NO;
        commands[job] = [queues[job % 2] commandBuffer];
        if (!commands[job]) return NO;
        [commands[job] encodeWaitForEvent:gate value:1];
        encoder = [commands[job] blitCommandEncoder];
        [encoder copyFromBuffer:private sourceOffset:8 toBuffer:results[job] destinationOffset:4 size:CheckBytes];
        [encoder endEncoding];
        held[job] = private;
    }
    // Never submit an indirect or stale pointer. Ordinary retained command buffers own these sources.
    for (unsigned job = 0; job < Jobs; ++job) if (!held[job]) return NO;
    for (unsigned job = 0; job < Jobs; ++job) [commands[job] commit];
    BOOL valid = YES;
    NSMutableArray *pressure = [NSMutableArray arrayWithCapacity:Churn];
    for (unsigned i = 0; i < Churn; ++i) {
        id<MTLBuffer> b = [device newBufferWithLength:Length options:MTLResourceStorageModePrivate];
        if (!b) { valid = NO; break; }
        [pressure addObject:b];
    }
    for (unsigned job = 0; job < Jobs; ++job)
        if (!held[job] || commands[job].status >= MTLCommandBufferStatusCompleted) valid = NO;
    gate.signaledValue = 1;
    uint8_t expected[Length];
    for (unsigned job = 0; job < Jobs; ++job) {
        [commands[job] waitUntilCompleted];
        memset(expected, 0xbd, sizeof expected);
        memset(expected + 4, 0x41 + job, CheckBytes);
        if (commands[job].status != MTLCommandBufferStatusCompleted ||
            !bytesMatch(results[job], expected, Length, "retained command buffer")) valid = NO;
    }
    return valid && pressure.count == Churn;
}

int main(int argc, const char **argv)
{
    @autoreleasepool {
        if (argc > 2) return 2;
        id<MTLDevice> dev = openDevice(argc == 2 ? argv[1] : NULL);
        if (!dev) return 1;
        BOOL view = testLinearTexture(dev);
        printf("%s private linear texture, nonzero offset, bidirectional alias and guard buffers: %s\n",
               dev.name.UTF8String, view ? "pass" : "FAIL");
        BOOL retirement = testRetirement(dev);
        printf("two queues, four in-flight private-buffer copies, live allocation churn: %s\n", retirement ? "pass" : "FAIL");
        return view && retirement ? 0 : 1;
    }
}
