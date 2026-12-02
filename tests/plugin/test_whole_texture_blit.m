// SPDX-License-Identifier: MIT
// clang -fobjc-arc tests/plugin/test_whole_texture_blit.m -framework Metal -framework Foundation -framework IOKit -o test_blit
// Run with no argument for the system device, or pass a process-local NVMTLDriver executable.
#include "test_metal_device.h"

typedef struct {
    const char *name;
    MTLTextureType type;
    unsigned srcWidth, dstWidth, srcArray, dstArray, srcMips, dstMips;
    unsigned firstSrcMip, firstDstMip, firstSrcSlice, firstDstSlice, copiedMips, copiedSlices;
    bool views;
} CopyCase;

static id<MTLTexture> texture(id<MTLDevice> device, MTLTextureType type, unsigned width,
                              unsigned array, unsigned mips) {
    MTLTextureDescriptor *desc = [MTLTextureDescriptor new];
    desc.textureType = type;
    desc.pixelFormat = MTLPixelFormatRGBA8Unorm;
    desc.storageMode = MTLStorageModePrivate;
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
    desc.width = width;
    desc.height = type == MTLTextureTypeCube || type == MTLTextureTypeCubeArray ? width : width / 2;
    desc.depth = type == MTLTextureType3D ? width / 2 : 1;
    desc.arrayLength = array;
    desc.mipmapLevelCount = mips;
    return [device newTextureWithDescriptor:desc];
}

static MTLSize extent(id<MTLTexture> t, unsigned level) {
    return MTLSizeMake(MAX(1u, t.width >> level), MAX(1u, t.height >> level), MAX(1u, t.depth >> level));
}

static unsigned sliceCount(id<MTLTexture> t) {
    return (unsigned)t.arrayLength * (t.textureType == MTLTextureTypeCube || t.textureType == MTLTextureTypeCubeArray ? 6 : 1);
}

static uint8_t pattern(unsigned slice, unsigned level, unsigned z, unsigned y, unsigned xByte) {
    return (29 * slice + 17 * level + 11 * z + 7 * y + xByte + 1) & 127;
}

static bool verify(id<MTLDevice> device, id<MTLCommandQueue> queue, const CopyCase c) {
    id<MTLTexture> src = texture(device, c.type, c.srcWidth, c.srcArray, c.srcMips);
    id<MTLTexture> dst = texture(device, c.type, c.dstWidth, c.dstArray, c.dstMips);
    if (!src || !dst) { fprintf(stderr, "%s: texture creation failed\n", c.name); return false; }
    const NSUInteger pitch = 256;
    const size_t slab = pitch * MAX(src.height, dst.height) * MAX(src.depth, dst.depth);
    const size_t bytes = slab * MAX(sliceCount(src) * c.srcMips, sliceCount(dst) * c.dstMips);
    id<MTLBuffer> input = [device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    id<MTLBuffer> clear = [device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    id<MTLBuffer> output = [device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    if (!input.contents || !clear.contents || !output.contents) return false;
    memset(clear.contents, 0xde, bytes);
    memset(output.contents, 0xa5, bytes);
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    if (!blit) return false;
    const MTLOrigin zero = MTLOriginMake(0,0,0);
    for (id<MTLTexture> t in @[src, dst]) {
        for (unsigned s = 0; s < sliceCount(t); s++) for (unsigned l = 0; l < t.mipmapLevelCount; l++) {
            MTLSize size = extent(t, l);
            size_t base = (s * t.mipmapLevelCount + l) * slab;
            if (t == src) {
                uint8_t *data = (uint8_t *)input.contents + base;
                for (unsigned z = 0; z < size.depth; z++) for (unsigned y = 0; y < size.height; y++)
                    for (unsigned x = 0; x < size.width * 4; x++)
                        data[(z * size.height + y) * pitch + x] = pattern(s, l, z, y, x);
            }
            [blit copyFromBuffer:t == src ? input : clear sourceOffset:base sourceBytesPerRow:pitch
             sourceBytesPerImage:pitch * size.height sourceSize:size toTexture:t destinationSlice:s
                destinationLevel:l destinationOrigin:zero];
        }
    }
    id<MTLTexture> from = src, to = dst;
    if (c.views) {
        from = [src newTextureViewWithPixelFormat:src.pixelFormat textureType:c.type
                                           levels:NSMakeRange(c.firstSrcMip, c.copiedMips)
                                           slices:NSMakeRange(c.firstSrcSlice, c.copiedSlices)];
        to = [dst newTextureViewWithPixelFormat:dst.pixelFormat textureType:c.type
                                         levels:NSMakeRange(c.firstDstMip, c.copiedMips)
                                         slices:NSMakeRange(c.firstDstSlice, c.copiedSlices)];
    }
    if (!from || !to) { fprintf(stderr, "%s: texture view creation failed\n", c.name); return false; }
    [blit copyFromTexture:from toTexture:to];
    for (unsigned s = 0; s < sliceCount(dst); s++) for (unsigned l = 0; l < c.dstMips; l++) {
        MTLSize size = extent(dst, l);
        [blit copyFromTexture:dst sourceSlice:s sourceLevel:l sourceOrigin:zero sourceSize:size
                     toBuffer:output destinationOffset:(s * c.dstMips + l) * slab destinationBytesPerRow:pitch
     destinationBytesPerImage:pitch * size.height];
    }
    [blit endEncoding]; [cb commit]; [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) { NSLog(@"%s: %@", c.name, cb.error); return false; }
    unsigned good = 0;
    for (unsigned s = 0; s < sliceCount(dst); s++) for (unsigned l = 0; l < c.dstMips; l++) {
        MTLSize size = extent(dst, l);
        uint8_t *data = (uint8_t *)output.contents + (s * c.dstMips + l) * slab;
        bool copied = s >= c.firstDstSlice && s - c.firstDstSlice < c.copiedSlices &&
                      l >= c.firstDstMip && l - c.firstDstMip < c.copiedMips;
        bool equal = true;
        for (unsigned z = 0; z < size.depth; z++) for (unsigned y = 0; y < size.height; y++)
            for (unsigned x = 0; x < pitch; x++) {
                uint8_t expected = 0xa5;
                if (x < size.width * 4) expected = copied ? pattern(s - c.firstDstSlice + c.firstSrcSlice,
                                           l - c.firstDstMip + c.firstSrcMip, z, y, x) : 0xde;
                if (data[(z * size.height + y) * pitch + x] != expected) equal = false;
            }
        good += equal;
    }
    unsigned total = sliceCount(dst) * c.dstMips;
    printf("%s: %u/%u slice-levels\n", c.name, good, total);
    return good == total;
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc > 2) return 2;
        id<MTLDevice> device = openDevice(argv[1]);
        id<MTLCommandQueue> queue = [device newCommandQueue];
        if (!queue) return 1;
        printf("device: %s\n", device.name.UTF8String);
        const CopyCase cases[] = {
            {"2D", MTLTextureType2D, 8,8, 1,1, 1,1, 0,0, 0,0, 1,1, false},
            {"arrays", MTLTextureType2DArray, 8,8, 3,4, 4,4, 0,0, 0,0, 4,3, false},
            {"cube", MTLTextureTypeCube, 8,8, 1,1, 4,4, 0,0, 0,0, 4,6, false},
            {"cube array", MTLTextureTypeCubeArray, 8,8, 2,2, 4,4, 0,0, 0,0, 4,12, false},
            {"3D", MTLTextureType3D, 8,8, 1,1, 4,4, 0,0, 0,0, 4,1, false},
            {"larger source", MTLTextureType2DArray, 16,8, 3,2, 4,4, 1,0, 0,0, 3,2, false},
            {"larger destination", MTLTextureType2DArray, 8,16, 2,3, 3,5, 0,1, 0,0, 3,2, false},
            {"array views", MTLTextureType2DArray, 8,8, 4,4, 4,4, 1,1, 1,2, 2,2, true},
        };
        unsigned failed = 0;
        for (unsigned k = 0; k < sizeof cases / sizeof cases[0]; k++) @autoreleasepool {
            if (!verify(device, queue, cases[k])) failed++;
        }
        return failed != 0;
    }
}
