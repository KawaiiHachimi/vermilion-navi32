// SPDX-License-Identifier: MIT
// Built against the actual patched Mesa source by scripts/test/wsi-staging.py.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include <sys/mman.h>

#include "wsi_common_metal_layer.m"

static int
check_reader(id<MTLDevice> device, id<MTLSharedEvent> gate)
{
    const uint32_t width = 64, height = 64, pitch = width * 4;
    const size_t bytes = (size_t)pitch * height;
    CAMetalLayer *layer = [CAMetalLayer layer];
    layer.device = device;
    layer.framebufferOnly = NO;
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    layer.drawableSize = CGSizeMake(width, height);

    struct wsi_metal_layer_blit_context *context = wsi_create_metal_layer_blit_context(layer);
    if (!context)
        return 1;
    int failed = 1;
    void *mapping = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    struct wsi_metal_blit_image *image = NULL;
    CAMetalDrawable *drawable = NULL;
    if (mapping != MAP_FAILED) {
        memset(mapping, 0x37, bytes);
        image = wsi_metal_create_blit_image(context, mapping, bytes, bytes);
        drawable = wsi_metal_layer_acquire_drawable(layer);
    }

    if (image && drawable) {
        // An earlier command on the same queue keeps the blit from reading its
        // source yet. The caller keeps that mapping and its pixels intact.
        id<MTLCommandBuffer> blocker = [context->commandQueue commandBuffer];
        if (blocker) {
            [blocker encodeWaitForEvent:gate value:1];
            [blocker commit];
            VkResult present = wsi_metal_layer_blit_and_present(context, &drawable, image,
                                       width, height, pitch, NULL, NULL, 0);
            VkResult busy = wsi_metal_wait_blit_image(image, 0);
            gate.signaledValue = 1;
            VkResult ready = wsi_metal_wait_blit_image(image, 5ull * NSEC_PER_SEC);
            failed = present != VK_SUCCESS || drawable != NULL || busy != VK_TIMEOUT ||
                     ready != VK_SUCCESS || wsi_metal_wait_blit_image(image, 0) != VK_SUCCESS;
            printf("%s: present %d, reader poll while held %d, after release %d\n",
                   device.name.UTF8String, present, busy, ready);
        }
    }

    if (drawable)
        wsi_metal_release_drawable(drawable);
    wsi_metal_destroy_blit_image(image);
    wsi_destroy_metal_layer_blit_context(context);
    if (mapping != MAP_FAILED)
        munmap(mapping, bytes);
    return failed;
}

int main(void)
{
    @autoreleasepool {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        id<MTLSharedEvent> gate = [device newSharedEvent];
        if (!gate) {
            fprintf(stderr, "a Metal device with shared events is required\n");
            [device release];
            return 1;
        }
        int result = check_reader(device, gate);
        [gate release];
        [device release];
        return result;
    }
}
