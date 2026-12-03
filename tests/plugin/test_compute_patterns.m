// SPDX-License-Identifier: MIT
// Run with [plugin-executable] [rounds]. The timed section is CPU encoding only.
#include "test_metal_device.h"
#include <time.h>

@protocol ProbeRecordedSets
- (NSUInteger)nvmtlRecordedDescriptorSetCount;
@end

enum { side = 16, pitch = 256, passes = 384 };
static BOOL checkSubset(id<MTLDevice> dev, id<MTLCommandQueue> queue, id<MTLLibrary> lib) {
    id<MTLComputePipelineState> full = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"full"] error:NULL];
    id<MTLComputePipelineState> subset = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"subset"] error:NULL];
    id<MTLBuffer> out[2];
    uint32_t expected[2][passes+65] = {0};
    for (unsigned i = 0; i < 2; ++i) {
        out[i] = [dev newBufferWithLength:sizeof expected[i] options:MTLResourceStorageModeShared];
        if (!out[i]) return NO;
        memset(out[i].contents, 0, sizeof expected[i]);
    }
    if (!full || !subset) return NO;
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    const MTLSize one = MTLSizeMake(1,1,1);
    for (uint32_t j = 0; j < passes; ++j) {
        unsigned bank = (j / 13) % 2, base = (j / 37) % 2 * 64;
        uint32_t constants[] = {j+1, j*11+73};
        [e setComputePipelineState:subset];
        [e setBuffer:out[bank] offset:4*base atIndex:0];
        [e setBytes:constants length:sizeof constants atIndex:1];
        [e dispatchThreadgroups:one threadsPerThreadgroup:one];
        expected[bank][base] = 71;
        [e memoryBarrierWithScope:MTLBarrierScopeBuffers];
        [e setComputePipelineState:full];
        [e dispatchThreadgroups:one threadsPerThreadgroup:one];
        expected[bank][base+j+1] = constants[1];
        [e memoryBarrierWithScope:MTLBarrierScopeBuffers];
    }
    [e endEncoding]; [cb commit]; [cb waitUntilCompleted];
    return cb.status == MTLCommandBufferStatusCompleted &&
           !memcmp(out[0].contents, expected[0], sizeof expected[0]) &&
           !memcmp(out[1].contents, expected[1], sizeof expected[1]);
}
int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc > 3) return 2;
        int rounds = argc == 3 ? atoi(argv[2]) : 1;
        if (rounds < 1 || rounds > 50) return 2;
        id<MTLDevice> dev = openDevice(argc > 1 ? argv[1] : NULL);
        if (!dev) return 1;
        NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
            "kernel void step(texture2d<uint,access::read> a [[texture(0)]],"
            "texture2d<uint,access::write> b [[texture(1)]], constant uint &k [[buffer(0)]],"
            "uint2 p [[thread_position_in_grid]]) { b.write(uint4(a.read(p).x+k), p); }"
            "kernel void subset(device uint *out [[buffer(0)]]) {out[0]=71;}"
            "kernel void full(device uint *out [[buffer(0)]],constant uint2 &c [[buffer(1)]]) {out[c.x]=c.y;}";
        NSError *error = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&error];
        id<MTLComputePipelineState> ps = lib ? [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"step"] error:&error] : nil;
        if (!ps) { NSLog(@"pipeline: %@",error); return 1; }
        id<MTLCommandQueue> q = [dev newCommandQueue];
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:side height:side mipmapped:NO];
        td.storageMode = MTLStorageModePrivate; td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        id<MTLTexture> image[2] = {[dev newTextureWithDescriptor:td], [dev newTextureWithDescriptor:td]};
        id<MTLBuffer> seed = [dev newBufferWithLength:pitch*side options:MTLResourceStorageModeShared];
        id<MTLBuffer> output = [dev newBufferWithLength:2*pitch*side options:MTLResourceStorageModeShared];
        if (!q || !image[0] || !image[1] || !seed || !output) return 1;
        for (int r=0; r<rounds; r++) @autoreleasepool {
            for (unsigned y=0; y<side; y++) for (unsigned x=0; x<side; x++)
                ((uint32_t *)seed.contents)[y*pitch/4+x] = 1000*r+y*side+x;
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
            [bl copyFromBuffer:seed sourceOffset:0 sourceBytesPerRow:pitch sourceBytesPerImage:pitch*side sourceSize:MTLSizeMake(side,side,1)
                     toTexture:image[0] destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
            [bl endEncoding];
            uint32_t sum[2] = {0,0};
            uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder]; [e setComputePipelineState:ps];
            for (unsigned j=0; j<passes; j++) {
                uint32_t k = 1+(j%7);
                [e setTexture:image[j%2] atIndex:0]; [e setTexture:image[1-j%2] atIndex:1];
                [e setBytes:&k length:sizeof k atIndex:0];
                [e dispatchThreadgroups:MTLSizeMake(2,2,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
                [e memoryBarrierWithScope:MTLBarrierScopeTextures];
                sum[1-j%2] = sum[j%2]+k;
            }
            [e endEncoding];
            double ms = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW)-start)/1e6;
            NSUInteger sets = NSNotFound;
            if ([cb respondsToSelector:@selector(nvmtlRecordedDescriptorSetCount)])
                sets = [(id<ProbeRecordedSets>)cb nvmtlRecordedDescriptorSetCount];
            if (getenv("VERMILION_CHECK_COMPUTE_REUSE") && (sets == NSNotFound || sets == 0 || sets > 8)) {
                fprintf(stderr,"unexpected descriptor set count for the rollover workload: %lu\n",(unsigned long)sets);
                return 1;
            }
            bl = [cb blitCommandEncoder];
            for (unsigned i=0; i<2; i++)
                [bl copyFromTexture:image[i] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
                         sourceSize:MTLSizeMake(side,side,1) toBuffer:output destinationOffset:i*pitch*side
                         destinationBytesPerRow:pitch destinationBytesPerImage:pitch*side];
            [bl endEncoding]; [cb commit]; [cb waitUntilCompleted];
            if (cb.status != MTLCommandBufferStatusCompleted) { NSLog(@"command: %@",cb.error); return 1; }
            for (unsigned i=0; i<2; i++) for (unsigned y=0; y<side; y++) for (unsigned x=0; x<side; x++) {
                uint32_t want = 1000*r+y*side+x+sum[i];
                uint32_t got = ((uint32_t *)output.contents)[(i*side+y)*pitch/4+x];
                if (want != got) { fprintf(stderr,"round %d image %u pixel %u,%u: %u != %u\n",r,i,x,y,got,want); return 1; }
            }
            if (sets != NSNotFound) printf("stage descriptor sets: %lu\n", (unsigned long)sets);
            printf("round %d: %d dispatches, 512 checked, encode %.3f ms\n",r+1,passes,ms);
        }
        if (!checkSubset(dev, q, lib)) { fprintf(stderr,"mixed binding/subset transition failed\n"); return 1; }
        puts("mixed pipeline masks, direct offsets and saved inline values verified"); return 0;
    }
}
