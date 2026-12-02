// SPDX-License-Identifier: MIT
// clang -O2 -fobjc-arc tests/plugin/test_residency_lifetime.m -framework Metal -framework Foundation -framework IOKit -o /tmp/test_residency_lifetime
#include "test_metal_device.h"

static BOOL membership(id<MTLDevice> device)
{
    id<MTLResidencySet> set = [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:NULL];
    id<MTLBuffer> buffer = [device newBufferWithLength:128 options:MTLResourceStorageModePrivate];
    if (!set || !buffer) return NO;
    id<MTLAllocation> allocations[] = {buffer,buffer};
    [set addAllocations:allocations count:2];
    if (set.allocationCount != 1 || set.allAllocations.count != 1 || set.allocatedSize) return NO;
    [set commit];
    if (![set containsAllocation:buffer] || !set.allocatedSize) return NO;
    [set removeAllocations:allocations count:2];
    if ([set containsAllocation:buffer] || set.allAllocations.count || set.allocationCount != 1) return NO;
    [set commit];
    return !set.allocationCount && !set.allocatedSize;
}

static BOOL addressRead(id<MTLDevice> device, id<MTLComputePipelineState> pipeline, BOOL useQueue)
{
    enum { count = 64 };
    id<MTLCommandQueue> queue = [device newCommandQueue];
    id<MTLCommandBuffer> cmd = [queue commandBuffer];
    id<MTLBuffer> output = [device newBufferWithLength:count * sizeof(uint32_t) options:MTLResourceStorageModeShared];
    if (!cmd || !output.contents) return NO;
    __weak id<MTLResidencySet> weakSet;
    __weak id<MTLBuffer> weakInput;
    @autoreleasepool {
        id<MTLResidencySet> set = [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:NULL];
        id<MTLBuffer> input = [device newBufferWithLength:output.length options:MTLResourceStorageModeShared];
        if (!input.contents || !set) return NO;
        for (unsigned i = 0; i < count; i++) ((uint32_t *)input.contents)[i] = 0x47890000u + i;
        uint64_t address = input.gpuAddress;
        id<MTLBuffer> args = [device newBufferWithBytes:&address length:sizeof(address) options:MTLResourceStorageModeShared];
        if (!address || !args) return NO;
        [set addAllocation:input];
        [set commit];
        weakSet = set;
        weakInput = input;
        id<MTLResidencySet> duplicates[] = {set,set};
        if (useQueue) [queue addResidencySets:duplicates count:2];
        else [cmd useResidencySets:duplicates count:2];
        id<MTLComputeCommandEncoder> encoder = [cmd computeCommandEncoder];
        [encoder setComputePipelineState:pipeline];
        [encoder setBuffer:args offset:0 atIndex:0];
        [encoder setBuffer:output offset:0 atIndex:1];
        [encoder dispatchThreads:MTLSizeMake(count,1,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];
        [encoder endEncoding];
    }
    // Check lifetime before submitting an indirect reference.
    if (!weakSet || !weakInput) return NO;
    [cmd commit]; [cmd waitUntilCompleted];
    if (cmd.status != MTLCommandBufferStatusCompleted) return NO;
    if (useQueue) {
        if (!weakSet) return NO;
        @autoreleasepool { [queue removeResidencySet:weakSet]; }
    }
    const uint32_t *words = output.contents;
    for (unsigned i = 0; i < count; i++) if (words[i] != 0x47890000u + i) return NO;
    return YES;
}

int main(int argc, const char **argv)
{
    @autoreleasepool {
        if (argc > 2) return 2;
        id<MTLDevice> device = openDevice(argc == 2 ? argv[1] : NULL);
        if (!device) return 1;
        NSError *error = nil;
        NSString *source = @"#include <metal_stdlib>\nusing namespace metal;\n"
            "struct Params { device const uint *data; };\n"
            "kernel void fetch(constant Params &p [[buffer(0)]], device uint *out [[buffer(1)]], uint i [[thread_position_in_grid]]) { out[i] = p.data[i]; }";
        id<MTLLibrary> lib = [device newLibraryWithSource:source options:nil error:&error];
        id<MTLComputePipelineState> pipeline = lib ? [device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"fetch"] error:&error] : nil;
        if (!pipeline) { NSLog(@"compute pipeline: %@", error); return 1; }
        const BOOL members = membership(device);
        const BOOL direct = addressRead(device, pipeline, NO);
        const BOOL queue = addressRead(device, pipeline, YES);
        printf("membership and commit: %s\ncommand-buffer residency: %s\nqueue residency: %s\n",
            members ? "pass" : "fail", direct ? "pass" : "fail", queue ? "pass" : "fail");
        return !(members && direct && queue);
    }
}
