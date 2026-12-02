// SPDX-License-Identifier: MIT
// scripts/test/metal.sh discovers this test. With no argument it uses the native Metal device.
#include "test_metal_device.h"

enum { Jobs = 4, Stripes = 8, StripeWidth = 4, Height = 4, Pitch = 256, SlotStride = 256, Binding = 3 };

static uint8_t value(unsigned job, unsigned palette, unsigned slot, BOOL fragment)
{
    return (uint8_t)((fragment ? 137 : 17) + job * 19 + palette * 8 + slot);
}

static id<MTLBuffer> paletteBuffer(id<MTLDevice> device, unsigned job, unsigned palette, BOOL fragment)
{
    id<MTLBuffer> buffer = [device newBufferWithLength:4 * SlotStride options:MTLResourceStorageModeShared];
    if (!buffer.contents) return nil;
    for (unsigned slot = 0; slot < 4; slot++) {
        uint32_t *entry = (uint32_t *)((uint8_t *)buffer.contents + slot * SlotStride);
        *entry = value(job, palette, slot, fragment);
    }
    return buffer;
}

static id<MTLRenderPipelineState> pipeline(id<MTLDevice> device, id<MTLLibrary> lib, BOOL bound)
{
    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = [lib newFunctionWithName:bound ? @"boundVertex" : @"freeVertex"];
    desc.fragmentFunction = [lib newFunctionWithName:bound ? @"boundFragment" : @"freeFragment"];
    desc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    NSError *error = nil;
    id<MTLRenderPipelineState> state = [device newRenderPipelineStateWithDescriptor:desc error:&error];
    if (!state) NSLog(@"pipeline: %@", error);
    return state;
}

static void stripe(id<MTLRenderCommandEncoder> encoder, NSUInteger x)
{
    [encoder setScissorRect:(MTLScissorRect){x * StripeWidth, 0, StripeWidth, Height}];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
}

static BOOL encode(id<MTLDevice> device, id<MTLCommandBuffer> command, id<MTLBuffer> output,
                   id<MTLRenderPipelineState> freeState, id<MTLRenderPipelineState> boundState, unsigned job)
{
    id<MTLBuffer> v0 = paletteBuffer(device, job, 0, NO), v1 = paletteBuffer(device, job, 1, NO);
    id<MTLBuffer> f0 = paletteBuffer(device, job, 0, YES), f1 = paletteBuffer(device, job, 1, YES);
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
        width:Stripes * StripeWidth height:Height mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget;
    id<MTLTexture> target = [device newTextureWithDescriptor:td];
    if (!v0 || !v1 || !f0 || !f1 || !output.contents || !target) return NO;

    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(1, 0, 1, 0);
    id<MTLRenderCommandEncoder> render = [command renderCommandEncoderWithDescriptor:pass];
    if (!render) return NO;

    [render setRenderPipelineState:freeState];
    stripe(render, 0);                         // No CPU-side binding table yet.
    [render setRenderPipelineState:boundState];
    [render setVertexBuffer:v0 offset:SlotStride atIndex:Binding];
    [render setFragmentBuffer:f0 offset:2 * SlotStride atIndex:Binding];
    stripe(render, 1);
    [render setRenderPipelineState:freeState];
    stripe(render, 2);
    [render setRenderPipelineState:boundState];
    stripe(render, 3);                         // Reuse both unchanged bindings.

    [render setRenderPipelineState:freeState];
    [render setVertexBufferOffset:3 * SlotStride atIndex:Binding];
    [render setFragmentBuffer:f1 offset:2 * SlotStride atIndex:Binding];
    stripe(render, 4);                         // Bindings change while both stages ignore them.
    [render setRenderPipelineState:boundState];
    stripe(render, 5);
    [render setFragmentBufferOffset:3 * SlotStride atIndex:Binding];
    stripe(render, 6);                         // Vertex binding remains untouched.
    [render setRenderPipelineState:freeState];
    [render setVertexBuffer:v1 offset:SlotStride atIndex:Binding];
    [render setFragmentBufferOffset:SlotStride atIndex:Binding];
    [render setRenderPipelineState:boundState];
    stripe(render, 7);
    [render endEncoding];

    id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
    if (!blit) return NO;
    [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(Stripes * StripeWidth, Height, 1) toBuffer:output destinationOffset:0
   destinationBytesPerRow:Pitch destinationBytesPerImage:Pitch * Height];
    [blit endEncoding];
    return YES;
}

static BOOL verify(id<MTLBuffer> output, unsigned job)
{
    // Each bound draw's RG channels identify its vertex and fragment buffer, offset and command buffer.
    const uint8_t blue[] = {0, 0, 255, 255};
    const uint8_t vPalette[Stripes] = {0,0,0,0,0,0,0,1}, vSlot[Stripes] = {0,1,0,1,0,3,3,1};
    const uint8_t fPalette[Stripes] = {0,0,0,0,0,1,1,1}, fSlot[Stripes] = {0,2,0,2,0,2,3,1};
    const uint8_t *pixels = output.contents;
    for (unsigned y = 0; y < Height; y++) {
        for (unsigned x = 0; x < Stripes * StripeWidth; x++) {
            unsigned n = x / StripeWidth;
            const uint8_t bound[] = {value(job, vPalette[n], vSlot[n], NO),
                                     value(job, fPalette[n], fSlot[n], YES), 0, 255};
            const uint8_t *expected = vSlot[n] ? bound : blue;
            const uint8_t *actual = pixels + y * Pitch + 4 * x;
            if (memcmp(actual, expected, 4)) {
                fprintf(stderr, "job %u pixel (%u,%u): RGBA %u,%u,%u,%u expected %u,%u,%u,%u\n", job, x, y,
                        actual[0], actual[1], actual[2], actual[3], expected[0], expected[1], expected[2], expected[3]);
                return NO;
            }
        }
    }
    return YES;
}

int main(int argc, const char **argv)
{
    @autoreleasepool {
        if (argc > 2) return 2;
        id<MTLDevice> device = openDevice(argc == 2 ? argv[1] : NULL);
        NSString *source = @"#include <metal_stdlib>\nusing namespace metal;\n"
            "float4 pos(uint v){return float4(v==1?3.f:-1.f, v==2?3.f:-1.f, 0.f, 1.f);}\n"
            "vertex float4 freeVertex(uint i [[vertex_id]]){return pos(i);}\n"
            "fragment float4 freeFragment(){return float4(0,0,1,1);}\n"
            "struct V{float4 p [[position]]; float r;};\n"
            "vertex V boundVertex(uint i [[vertex_id]],constant uint &red [[buffer(3)]])"
            "{return {pos(i),float(red)/255.f};}\n"
            "fragment float4 boundFragment(V v [[stage_in]],constant uint &green [[buffer(3)]])"
            "{return float4(v.r,float(green)/255.f,0,1);}\n";
        NSError *error = nil;
        id<MTLLibrary> lib = [device newLibraryWithSource:source options:nil error:&error];
        if (!lib) { NSLog(@"library: %@", error); return 1; }
        id<MTLRenderPipelineState> freeState = pipeline(device, lib, NO), boundState = pipeline(device, lib, YES);
        id<MTLCommandQueue> queues[] = {[device newCommandQueue], [device newCommandQueue]};
        id<MTLSharedEvent> gate = [device newSharedEvent];
        if (!freeState || !boundState || !queues[0] || !queues[1] || !gate) return 1;
        id<MTLCommandBuffer> commands[Jobs];
        id<MTLBuffer> outputs[Jobs];
        dispatch_group_t pending = dispatch_group_create();
        for (unsigned job = 0; job < Jobs; job++) {
            commands[job] = [queues[job % 2] commandBuffer];
            outputs[job] = [device newBufferWithLength:Pitch * Height options:MTLResourceStorageModeShared];
            [commands[job] encodeWaitForEvent:gate value:1];
            if (!encode(device, commands[job], outputs[job], freeState, boundState, job)) return 1;
            dispatch_group_enter(pending);
            [commands[job] addCompletedHandler:^(id<MTLCommandBuffer> finished) { (void)finished; dispatch_group_leave(pending); }];
        }
        for (unsigned job = 0; job < Jobs; job++) [commands[job] commit];
        BOOL premature = NO;
        for (unsigned job = 0; job < Jobs; job++) premature |= commands[job].status >= MTLCommandBufferStatusCompleted;
        gate.signaledValue = 1;
        if (dispatch_group_wait(pending, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC)) || premature) {
            fprintf(stderr, "completion gate failed (premature=%d)\n", premature);
            return 1;
        }
        for (unsigned job = 0; job < Jobs; job++) {
            if (commands[job].status != MTLCommandBufferStatusCompleted) { NSLog(@"job %u: %@", job, commands[job].error); return 1; }
            if (!verify(outputs[job], job)) return 1;
        }
        printf("%s: two queues, four outstanding command buffers, %u/%u pixels correct\n",
               device.name.UTF8String, Jobs * Stripes * StripeWidth * Height, Jobs * Stripes * StripeWidth * Height);
        return 0;
    }
}
