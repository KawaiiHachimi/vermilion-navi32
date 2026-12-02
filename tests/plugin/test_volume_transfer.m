// SPDX-License-Identifier: MIT
// Run with the installed Metal device or a process-local NVMTLDriver executable.
// The two pitches deliberately leave different amounts of padding in each plane.
#import "test_metal_device.h"

static int check(id<MTLDevice> device, NSUInteger width, NSUInteger height, NSUInteger depth) {
    MTLTextureDescriptor *desc = [MTLTextureDescriptor new];
    desc.textureType = MTLTextureType3D;
    desc.pixelFormat = MTLPixelFormatR8Unorm;
    desc.width = width;
    desc.height = height;
    desc.depth = depth;
    desc.mipmapLevelCount = 2;
    desc.storageMode = device.hasUnifiedMemory ? MTLStorageModeShared : MTLStorageModeManaged;
    id<MTLTexture> texture = [device newTextureWithDescriptor:desc];
    if (!texture) return 1;

    NSUInteger row = width + 4, plane = row * (height + 2), length = plane * depth;
    NSMutableData *input = [NSMutableData dataWithLength:length];
    NSMutableData *expected = [NSMutableData dataWithLength:length];
    NSMutableData *output = [NSMutableData dataWithLength:length];
    uint8_t *src = input.mutableBytes, *want = expected.mutableBytes, *got = output.mutableBytes;
    memset(src, 0x5a, length);
    memset(want, 0xad, length);
    memset(got, 0xad, length);
    for (NSUInteger z = 0; z < depth; ++z)
        for (NSUInteger y = 0; y < height; ++y)
            for (NSUInteger x = 0; x < width; ++x) {
                NSUInteger offset = z * plane + y * row + x;
                src[offset] = want[offset] = (uint8_t)(x + 7 * y + 23 * z);
            }

    MTLRegion full = MTLRegionMake3D(0, 0, 0, width, height, depth);
    uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    [texture replaceRegion:full mipmapLevel:0 slice:0 withBytes:src bytesPerRow:row bytesPerImage:plane];
    uint64_t written = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    [texture getBytes:got bytesPerRow:row bytesPerImage:plane fromRegion:full mipmapLevel:0 slice:0];
    uint64_t read = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (memcmp(want, got, length)) { fprintf(stderr, "pitched volume mismatch\n"); return 1; }
    printf("%lux%lux%lu upload %.3f ms, read %.3f ms\n", (unsigned long)width, (unsigned long)height,
           (unsigned long)depth, (written - start) / 1e6, (read - written) / 1e6);

    // Read a nonzero Z plane via the selector without bytesPerImage.
    memset(got, 0xad, plane);
    MTLRegion one = MTLRegionMake3D(0, 0, depth - 1, width, height, 1);
    [texture getBytes:got bytesPerRow:row fromRegion:one mipmapLevel:0];
    if (memcmp(want + (depth - 1) * plane, got, plane)) {
        fprintf(stderr, "single-plane convenience read selected the wrong Z plane\n"); return 1;
    }

    // Write and read an offset box in mip 1. Independent one-plane reads
    // verify each Z offset; untouched CPU padding must survive the read.
    MTLRegion part = MTLRegionMake3D(2, 1, 1, 8, 4, 3);
    [texture replaceRegion:part mipmapLevel:1 slice:0 withBytes:src bytesPerRow:row bytesPerImage:plane];
    for (NSUInteger i = 0; i < part.size.depth; ++i) {
        MTLRegion slice = MTLRegionMake3D(2, 1, 1 + i, 8, 4, 1);
        memset(got, 0xad, plane);
        [texture getBytes:got bytesPerRow:row fromRegion:slice mipmapLevel:1];
        for (NSUInteger y = 0; y < 4; ++y)
            if (memcmp(got + y * row, src + i * plane + y * row, 8) || got[y * row + 8] != 0xad) return 1;
    }
    return 0;
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc > 2) return 2;
        id<MTLDevice> device = openDevice(argc == 2 ? argv[1] : NULL);
        if (!device) return 1;
        // 257*193*177 spans more than 8 MiB and exercises a short final batch.
        return check(device, 64, 64, 64) || check(device, 257, 193, 177);
    }
}
