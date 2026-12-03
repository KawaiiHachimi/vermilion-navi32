// SPDX-License-Identifier: MIT
// A CPU upload to a Shared buffer-backed texture must be visible through
// its original buffer, including before any subsequent Metal submission.
#include "test_metal_device.h"
#include <unistd.h>

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc > 2) return 2;
        id<MTLDevice> dev = openDevice(argc == 2 ? argv[1] : NULL);
        if (!dev) return 1;
        enum { width=48, height=8, row=width*4 };
        NSUInteger alignment = [dev minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatRGBA8Unorm];
        if (!alignment) return 1;
        NSUInteger pitch = (row+alignment-1)/alignment*alignment;
        NSUInteger offset = MAX((NSUInteger)getpagesize(), alignment);
        NSUInteger length = offset + pitch*height + 64;
        id<MTLBuffer> b = [dev newBufferWithLength:length options:MTLResourceStorageModeShared];
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
            width:width height:height mipmapped:NO];
        td.storageMode=MTLStorageModeShared; td.usage=MTLTextureUsageShaderRead;
        if (!b.contents) return 1;
        memset(b.contents, 0x62, length);
        id<MTLTexture> t = [b newTextureWithDescriptor:td offset:offset bytesPerRow:pitch];
        if (!t) return 1;
        uint8_t input[row*height];
        for (unsigned frame=0; frame<4; ++frame) {
            for (unsigned i=0; i<sizeof input; ++i) input[i]=(uint8_t)(i*17+frame*37);
            [t replaceRegion:MTLRegionMake2D(0,0,width,height) mipmapLevel:0 withBytes:input bytesPerRow:row];
            const uint8_t *back=b.contents;
            for (NSUInteger i=0;i<length;i++) {
                uint8_t want=0x62;
                if (i>=offset && i-offset<pitch*height && (i-offset)%pitch<row)
                    want=input[(i-offset)/pitch*row+(i-offset)%pitch];
                if (back[i]!=want) { fprintf(stderr,"shared upload mismatch at byte %lu frame %u\n",(unsigned long)i,frame); return 1; }
            }
        }
        puts("four shared texture uploads visible through the owner; row padding and guards correct");
        return 0;
    }
}
