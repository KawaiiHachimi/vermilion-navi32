// SPDX-License-Identifier: MIT
// For one row, Metal accepts zero as the stride. A compressed row spans a row of blocks.
#import "test_metal_device.h"

static int checkRow(id<MTLDevice> device, MTLTextureType type, MTLPixelFormat format, NSUInteger level, BOOL convenience)
{
    MTLTextureDescriptor *desc = [MTLTextureDescriptor new];
    desc.textureType = type;
    desc.pixelFormat = format;
    desc.mipmapLevelCount = level + 1;
    desc.width = 16;
    desc.height = type == MTLTextureType1D || type == MTLTextureType1DArray ? 1 : 16;
    desc.depth = type == MTLTextureType3D ? 4 : 1;
    desc.arrayLength = type == MTLTextureType1DArray || type == MTLTextureType2DArray ? 3 : 1;
    desc.storageMode = device.hasUnifiedMemory ? MTLStorageModeShared : MTLStorageModeManaged;
    desc.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> tex = [device newTextureWithDescriptor:desc];
    if (!tex) return 1;
    NSUInteger slice = !convenience && (desc.arrayLength > 1 || type == MTLTextureTypeCube) ? 1 : 0;
    BOOL bc = format == MTLPixelFormatBC1_RGBA;
    NSUInteger y = desc.height == 1 ? 0 : (bc ? 4 : 3);
    MTLRegion region = MTLRegionMake3D(bc ? 4 : 3, y, type == MTLTextureType3D ? 1 : 0, 8, bc ? 4 : 1, 1);
    NSUInteger bytes = bc ? 16 : 32;
    // A 16x16 BC1 texture's mip level 3 is 2x2, stored in a single 8-byte block.
    if (level == 3) {
        region = MTLRegionMake2D(0, 0, 2, 2);
        bytes = 8;
    }
    uint8_t first[32], second[32], result[40];
    for (unsigned i = 0; i < sizeof(first); ++i) {
        first[i] = 11 * i + 19;
        second[i] = first[i] ^ 0xff;
    }
    memset(result, 0xad, sizeof(result));
    // Cross the zero-stride path with the explicit-stride path in both directions.
    [tex replaceRegion:region mipmapLevel:level slice:slice withBytes:first bytesPerRow:bytes bytesPerImage:0];
    if (convenience)
        [tex getBytes:result bytesPerRow:0 fromRegion:region mipmapLevel:level];
    else
        [tex getBytes:result bytesPerRow:0 bytesPerImage:0 fromRegion:region mipmapLevel:level slice:slice];
    if (memcmp(result, first, bytes) || result[bytes] != 0xad) return 1;
    if (convenience)
        [tex replaceRegion:region mipmapLevel:level withBytes:second bytesPerRow:0];
    else
        [tex replaceRegion:region mipmapLevel:level slice:slice withBytes:second bytesPerRow:0 bytesPerImage:0];
    [tex getBytes:result bytesPerRow:bytes bytesPerImage:0 fromRegion:region mipmapLevel:level slice:slice];
    return memcmp(result, second, bytes) != 0 || result[bytes] != 0xad;
}

int main(int argc, const char **argv)
{
    @autoreleasepool {
        if (argc > 2) return 2;
        id<MTLDevice> device = openDevice(argv[1]);
        if (!device) return 1;
        const MTLTextureType types[] = {MTLTextureType1D, MTLTextureType1DArray, MTLTextureType2D,
                                        MTLTextureType2DArray, MTLTextureTypeCube, MTLTextureType3D};
        unsigned tests = 0, failures = 0;
        for (unsigned i = 0; i < sizeof(types) / sizeof(types[0]); i++) {
            for (unsigned convenience = 0; convenience < 2; convenience++) {
                failures += checkRow(device, types[i], MTLPixelFormatRGBA8Unorm, 0, convenience);
                ++tests;
                if (types[i] == MTLTextureType2D) {
                    failures += checkRow(device, types[i], MTLPixelFormatRGB10A2Unorm, 0, convenience);
                    ++tests;
                    if (device.supportsBCTextureCompression) {
                        failures += checkRow(device, types[i], MTLPixelFormatBC1_RGBA, 0, convenience);
                        failures += checkRow(device, types[i], MTLPixelFormatBC1_RGBA, 3, convenience);
                        tests += 2;
                    }
                }
            }
        }
        printf("%u single-row Metal transfer cases, %u failures\n", tests, failures);
        return failures ? 1 : 0;
    }
}
