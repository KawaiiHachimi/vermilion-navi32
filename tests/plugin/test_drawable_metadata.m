// SPDX-License-Identifier: MIT
// clang -fobjc-arc tests/plugin/test_drawable_metadata.m -framework Foundation -framework Metal -framework IOKit -framework IOSurface -framework QuartzCore -framework CoreImage -framework CoreGraphics -o /tmp/test_drawable_metadata
// An optional candidate NVMTLDriver needs libnvmtl_translate.dylib and air-runtime/ beside it.
#include "test_metal_device.h"
#import <CoreImage/CoreImage.h>
#import <IOSurface/IOSurface.h>
#import <QuartzCore/CAMetalLayer.h>

@protocol DrawableFlag
- (BOOL)isDrawable;
- (void)setIsDrawable:(BOOL)value;
@end

static int check(id<MTLTexture> texture, BOOL expected, const char *label)
{
    if ([texture respondsToSelector:@selector(isDrawable)] &&
        [(id<DrawableFlag>)texture isDrawable] == expected) return 0;
    fprintf(stderr, "%s did not report isDrawable=%d\n", label, expected);
    return 1;
}

// Read the top and bottom rows of the same asymmetrical image from each destination.
static int checkOrientation(id<MTLDevice> device, id<MTLTexture> offscreen, id<MTLTexture> drawable)
{
    CIImage *red = [[CIImage imageWithColor:[CIColor colorWithRed:1 green:0 blue:0]]
                    imageByCroppingToRect:CGRectMake(0, 0, 64, 32)];
    CIImage *blue = [[CIImage imageWithColor:[CIColor colorWithRed:0 green:0 blue:1]]
                     imageByCroppingToRect:CGRectMake(0, 32, 64, 32)];
    CIImage *image = [red imageByCompositingOverImage:blue];
    CIContext *ci = [CIContext contextWithMTLDevice:device options:nil];
    id<MTLCommandQueue> queue = [device newCommandQueue];
    const NSUInteger rowBytes = 64 * 4;
    id<MTLBuffer> readback = [device newBufferWithLength:64 * rowBytes options:MTLResourceStorageModeShared];
    if (!ci || !queue || !readback.contents || !offscreen || !drawable) return 1;
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    int failures = 0;
    for (id<MTLTexture> target in @[offscreen, drawable]) {
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        [ci render:image toMTLTexture:target commandBuffer:cb bounds:image.extent colorSpace:space];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                sourceSize:MTLSizeMake(64, 64, 1) toBuffer:readback destinationOffset:0
                destinationBytesPerRow:rowBytes destinationBytesPerImage:64 * rowBytes];
        [blit endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        const uint8_t *first = readback.contents, *last = first + 63 * rowBytes;
        const uint8_t redPixel[] = {0, 0, 255, 255}, bluePixel[] = {255, 0, 0, 255};
        const BOOL flipped = (target == drawable);
        if (cb.status != MTLCommandBufferStatusCompleted ||
            memcmp(first, flipped ? bluePixel : redPixel, 4) || memcmp(last, flipped ? redPixel : bluePixel, 4)) {
            fprintf(stderr, "Core Image orientation mismatch on %s\n", flipped ? "CAMetalLayer drawable" : "offscreen texture");
            failures++;
        }
    }
    CGColorSpaceRelease(space);
    return failures;
}

int main(int argc, const char **argv)
{
    @autoreleasepool {
        if (argc > 2) return 2;
        id<MTLDevice> device = openDevice(argv[1]);
        if (!device) return 1;
        const MTLPixelFormat format = MTLPixelFormatBGRA8Unorm;
        MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                width:64 height:64 mipmapped:NO];
        desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        if (![desc respondsToSelector:@selector(setIsDrawable:)]) return 2;
        id<MTLTexture> ordinary = [device newTextureWithDescriptor:desc];
        int failures = check(ordinary, NO, "offscreen");

        CAMetalLayer *layer = [CAMetalLayer layer];
        layer.device = device;
        layer.pixelFormat = format;
        layer.framebufferOnly = NO;
        layer.drawableSize = CGSizeMake(64, 64);
        id<CAMetalDrawable> drawable = [layer nextDrawable];
        failures += check(drawable.texture, YES, "CAMetalLayer drawable");
        failures += check([drawable.texture newTextureViewWithPixelFormat:format], YES, "drawable view");

        IOSurfaceRef surface = IOSurfaceCreate((__bridge CFDictionaryRef)@{
            (id)kIOSurfaceWidth:@64, (id)kIOSurfaceHeight:@64,
            (id)kIOSurfaceBytesPerElement:@4, (id)kIOSurfacePixelFormat:@(0x42475241)});
        if (!surface) return 1;
        // Keep opposing labels live on the same surface and inspect them after the second wrap.
        id<MTLTexture> offscreen = [device newTextureWithDescriptor:desc iosurface:surface plane:0];
        [(id<DrawableFlag>)desc setIsDrawable:YES];
        id<MTLTexture> onscreen = [device newTextureWithDescriptor:desc iosurface:surface plane:0];
        CFRelease(surface);
        failures += check(offscreen, NO, "first IOSurface wrapper");
        failures += check(onscreen, YES, "second IOSurface wrapper");
        id<MTLTexture> view = [onscreen newTextureViewWithPixelFormat:format];
        failures += check([view newTextureViewWithPixelFormat:format], YES, "nested IOSurface view");
        failures += checkOrientation(device, ordinary, drawable.texture);
        printf("drawable metadata: %d failures\n", failures);
        return failures ? 1 : 0;
    }
}
