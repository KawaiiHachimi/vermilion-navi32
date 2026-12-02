// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Vermilion contributors
//
// metalbench: a repeatable Metal load for measuring the GPU (clocks, power, temperature, frame times) while
// tools/phxctl/smumetrics.py samples the SMU. Everything is drawn off screen, so WindowServer's present path is
// not part of the number.
//
//   metalbench render  [seconds=20] [iterations=64] [width=2560] [height=1440]
//       one full-screen triangle per frame; the fragment shader runs a Mandelbrot loop of <iterations> per pixel
//       (fill rate and ALU; no textures, no vertex load)
//   metalbench compute [seconds=20] [iterations=64] [width=2560] [height=1440]
//       the same loop as a compute kernel writing a texture
//   metalbench submit  [seconds=10] [iterations=0] [width=16] [height=16]
//       one draw per command buffer, each waited for: the cost of a submit and a fence wait through the plugin, RADV
//       and the kext. iterations 0 = a flat 16x16 draw (CPU bound); more runs the Mandelbrot loop, so the wait has
//       a GPU job of a chosen length to wait for (the fence-wait path past its spin)
//   metalbench drawbatch
//       split the same 256 cells among 1, 16, 64 or 256 resource-free draws; measure CPU encoding and completion
//       separately. A separate, untimed command buffer reads back every frame for byte-for-byte verification.
//   metalbench bandwidth [seconds=10] [MiB=256]
//       copy one private buffer into another, 16 bytes per thread (the same kernel as tools/vkbench's): GB/s read +
//       written by GPU time, which says where the buffers live (VRAM ~960 GB/s on Navi 31; system memory over
//       PCIe 4.0 x16 at most ~32 GB/s)
//
// render, compute and bandwidth keep at most 3 command buffers in flight. Output: frames, frames/s, the wall time per
// frame (average, median, 99th percentile, longest) and, where the driver reports them, the GPU time per frame.
// Exit codes: 0 ok, 1 no Metal device, 2 shader compile failed, 3 pipeline failed, 4 GPU error, 5 pixel mismatch.
// Build: scripts/build/metalbench.sh.
// Prefix any mode with --plugin <bundle executable> to select a process-local driver.
#import "../../tests/plugin/test_metal_device.h"
#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
#include <mach/mach_time.h>
#include <stdlib.h>

static NSString *const kSrc =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct P { uint iters; uint frame; float w; float h; uint n; };\n"
     "static float4 mandel(float2 uv, uint iters, uint frame) {\n"
     "  float2 c = float2(-0.743643887 + (uv.x - 0.5) * 0.004, 0.131825904 + (uv.y - 0.5) * 0.00225);\n"
     "  c += float2(frame & 63u) * 1e-7;\n"
     "  float2 z = float2(0.0); float acc = 0.0;\n"
     "  for (uint i = 0; i < iters; i++) {\n"
     "    z = float2(z.x * z.x - z.y * z.y, 2.0 * z.x * z.y) + c;\n"
     "    acc += 1.0 / (1.0 + dot(z, z));\n"   // no early exit: every pixel costs the same
     "    z = clamp(z, float2(-4.0), float2(4.0));\n"
     "  }\n"
     "  float t = acc / float(iters);\n"
     "  return float4(t, fract(t * 7.0), fract(t * 31.0), 1.0);\n"
     "}\n"
     "struct V { float4 pos [[position]]; float2 uv; };\n"
     "vertex V vs(uint vid [[vertex_id]]) {\n"
     "  float2 p = float2((vid << 1) & 2, vid & 2);\n"
     "  V o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); o.uv = p; return o;\n"
     "}\n"
     "fragment float4 fs(V in [[stage_in]], constant P &p [[buffer(0)]]) { return mandel(in.uv, p.iters, p.frame); }\n"
     "fragment float4 fs_flat(V in [[stage_in]]) { return float4(in.uv, 0.0, 1.0); }\n"
     "kernel void ck(texture2d<float, access::write> out [[texture(0)]], constant P &p [[buffer(0)]],\n"
     "               uint2 gid [[thread_position_in_grid]]) {\n"
     "  if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;\n"
     "  out.write(mandel(float2(gid) / float2(p.w, p.h), p.iters, p.frame), gid);\n"
     "}\n"
     "kernel void bw(device const float4 *a [[buffer(1)]], device float4 *b [[buffer(2)]], constant P &p [[buffer(0)]],\n"
     "               uint i [[thread_position_in_grid]]) {\n"
     "  if (i < p.n) b[i] = a[i] * 1.0001 + float4(float(p.frame & 1u));\n"
     "}\n";

typedef struct { uint32_t iters, frame; float w, h; uint32_t n; } Params;

static double now_s(void) {
  static mach_timebase_info_data_t tb;
  if (!tb.denom) mach_timebase_info(&tb);
  return (double)mach_absolute_time() * tb.numer / tb.denom / 1e9;
}
static int cmpd(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return (x > y) - (x < y); }
static void report(const char *what, double *v, long n, BOOL microseconds) {
  if (n <= 0) { printf("%s: no samples\n", what); return; }
  double sum = 0;
  for (long i = 0; i < n; i++) sum += v[i];
  qsort(v, n, sizeof(double), cmpd);
  double scale = microseconds ? 1e6 : 1e3;
  printf("%s %s: avg %.3f median %.3f p99 %.3f max %.3f (n %ld)\n", what, microseconds ? "us" : "ms",
         sum / n * scale, v[n / 2] * scale, v[(long)(n * 0.99)] * scale, v[n - 1] * scale, n);
}

// Each cell covers exactly one pixel. Six vertices per cell, produced solely from vertex_id.
static NSString *const kBatchSrc =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct Out { float4 pos [[position]]; float4 color [[flat]]; };\n"
     "vertex Out batch_vs(uint id [[vertex_id]]) {\n"
     "  uint corner = id % 6, cell = (id / 6) % 256, frame = id / 1536;\n"
     "  uint x = cell & 15, y = cell >> 4;\n"
     "  float2 p = float2(x + uint(corner == 1 || corner == 2 || corner == 4),\n"
     "                    y + uint(corner == 2 || corner == 4 || corner == 5));\n"
     "  Out o; o.pos = float4(p * float2(0.125, -0.125) + float2(-1, 1), 0, 1);\n"
     "  o.color = float4(x * 17, y * 17, (cell ^ frame) & 255, 255) / 255.0;\n"
     "  return o; }\n"
     "fragment float4 batch_fs(Out in [[stage_in]]) { return in.color; }\n";

static int drawBatch(id<MTLDevice> device)
{
    enum { side = 16, vertices = side * side * 6, pitch = 256, warmup = 8, samples = 65 };
    const unsigned counts[] = {1, 16, 64, 256};
    double draws[4][samples], encoding[4][samples], completion[4][samples], total[4][samples];
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:kBatchSrc options:nil error:&error];
    if (!library) { fprintf(stderr, "batch shader: %s\n", error.description.UTF8String); return 2; }
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [library newFunctionWithName:@"batch_vs"];
    pd.fragmentFunction = [library newFunctionWithName:@"batch_fs"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    id<MTLRenderPipelineState> pipeline = [device newRenderPipelineStateWithDescriptor:pd error:&error];
    if (!pipeline) { fprintf(stderr, "batch pipeline: %s\n", error.description.UTF8String); return 3; }

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pd.colorAttachments[0].pixelFormat
            width:side height:side mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget;
    id<MTLTexture> image = [device newTextureWithDescriptor:td];
    id<MTLBuffer> readback = [device newBufferWithLength:pitch * side options:MTLResourceStorageModeShared];
    id<MTLCommandQueue> queue = [device newCommandQueue];
    if (!image || !readback.contents || !queue) { fprintf(stderr, "batch resource creation failed\n"); return 3; }
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = image;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(1, 0, 1, 0);
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;

    printf("device: %s; drawbatch, %u vertices and %u pixels per frame; %u warmup + %u measured per count\n",
           device.name.UTF8String, vertices, side * side, warmup, samples);
    unsigned serial = 0;
    for (unsigned round = 0; round < warmup + samples; ++round) {
        for (unsigned step = 0; step < 4; ++step) @autoreleasepool {
            unsigned k = (round + step) % 4, count = counts[k], perDraw = vertices / count;
            unsigned frame = serial++ % 256;
            double start = now_s();
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
            if (!enc) { fprintf(stderr, "batch render encoder creation failed\n"); return 4; }
            [enc setRenderPipelineState:pipeline];
            double beginDraw = now_s();
            for (unsigned i = 0; i < count; ++i)
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:frame * vertices + i * perDraw vertexCount:perDraw];
            double endDraw = now_s();
            [enc endEncoding];
            double encoded = now_s();
            [cb commit];
            [cb waitUntilCompleted];
            double done = now_s();
            if (cb.status != MTLCommandBufferStatusCompleted) {
                fprintf(stderr, "batch draw failed: %s\n", cb.error.description.UTF8String); return 4;
            }

            // Validate every pixel after measuring. This copy has its own command buffer and fence.
            memset(readback.contents, 0xcd, pitch * side);
            id<MTLCommandBuffer> copy = [queue commandBuffer];
            id<MTLBlitCommandEncoder> blit = [copy blitCommandEncoder];
            if (!blit) { fprintf(stderr, "batch readback encoder creation failed\n"); return 4; }
            [blit copyFromTexture:image sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                    sourceSize:MTLSizeMake(side, side, 1) toBuffer:readback destinationOffset:0
                    destinationBytesPerRow:pitch destinationBytesPerImage:pitch * side];
            [blit endEncoding];
            [copy commit];
            [copy waitUntilCompleted];
            if (copy.status != MTLCommandBufferStatusCompleted) {
                fprintf(stderr, "batch readback failed: %s\n", copy.error.description.UTF8String); return 4;
            }
            const uint8_t *pixels = readback.contents;
            for (unsigned y = 0; y < side; ++y) for (unsigned x = 0; x < side; ++x) {
                const uint8_t expected[] = {17 * x, 17 * y, (y * side + x) ^ frame, 255};
                const uint8_t *pixel = pixels + y * pitch + 4 * x;
                if (memcmp(pixel, expected, 4)) {
                    fprintf(stderr, "drawbatch round %u count %u at (%u,%u): expected %u,%u,%u,%u; got %u,%u,%u,%u\n",
                            round, count, x, y, expected[0], expected[1], expected[2], expected[3],
                            pixel[0], pixel[1], pixel[2], pixel[3]);
                    return 5;
                }
            }
            if (round >= warmup) {
                unsigned i = round - warmup;
                draws[k][i] = endDraw - beginDraw;
                encoding[k][i] = encoded - start;
                completion[k][i] = done - encoded;
                total[k][i] = done - start;
            }
        }
    }
    for (unsigned k = 0; k < 4; ++k) {
        printf("draws per frame: %u\n", counts[k]);
        report("draw calls", draws[k], samples, YES);
        report("CPU encode including draws", encoding[k], samples, YES);
        report("commit through completion", completion[k], samples, YES);
        report("encode through completion", total[k], samples, YES);
    }
    printf("verified %u frames (%u pixels each)\n", 4 * (warmup + samples), side * side);
    return 0;
}

int main(int argc, char **argv) {
  @autoreleasepool {
    const char *plugin = NULL;
    if (argc > 1 && !strcmp(argv[1], "--plugin")) {
      if (argc < 4) { fprintf(stderr, "usage: metalbench --plugin <executable> <mode> [arguments]\n"); return 64; }
      plugin = argv[2];
      argc -= 2;
      argv += 2;
    }
    const char *mode = argc > 1 ? argv[1] : "render";
    BOOL isCompute = !strcmp(mode, "compute"), isSubmit = !strcmp(mode, "submit"), isBw = !strcmp(mode, "bandwidth");
    BOOL isBatch = !strcmp(mode, "drawbatch");
    if ((isBatch && argc != 2) || (!isBatch && !isCompute && !isSubmit && !isBw && strcmp(mode, "render"))) {
      fprintf(stderr, "usage: metalbench render|compute [seconds] [iterations] [width] [height] | submit [seconds] [iterations] [width] [height] | bandwidth [seconds] [MiB] | drawbatch\n");
      return 64;
    }
    double secs = argc > 2 ? atof(argv[2]) : (isSubmit || isBw ? 10 : 20);
    uint32_t iters = !isBw && argc > 3 ? (uint32_t)atoi(argv[3]) : isSubmit ? 0 : 64;
    uint64_t bwBytes = (uint64_t)(isBw && argc > 3 ? atoi(argv[3]) : 256) << 20;
    uint32_t nvec = (uint32_t)(bwBytes / 16);
    int W = argc > 4 ? atoi(argv[4]) : 2560, H = argc > 5 ? atoi(argv[5]) : 1440;
    if (isSubmit) { W = argc > 4 ? W : 16; H = argc > 5 ? H : 16; }

    id<MTLDevice> dev = nil;
    if (plugin) {
      dev = openDevice(plugin);
    } else {
      for (id<MTLDevice> d in MTLCopyAllDevices())
        if ([d.name containsString:@"Radeon"] || [d.name containsString:@"7900"]) dev = d;
      if (!dev) dev = MTLCreateSystemDefaultDevice();
    }
    if (!dev) { fprintf(stderr, "NO METAL DEVICE\n"); return 1; }
    if (isBatch) return drawBatch(dev);
    if (isBw)
      printf("device: %s; mode bandwidth, 2 x %llu MiB buffers, %.0f s\n", dev.name.UTF8String,
             (unsigned long long)(bwBytes >> 20), secs);
    else
      printf("device: %s; mode %s, %dx%d, %u iterations, %.0f s\n", dev.name.UTF8String, mode, W, H, iters, secs);

    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:kSrc options:nil error:&err];
    if (!lib) { fprintf(stderr, "LIBRARY COMPILE FAILED: %s\n", err.description.UTF8String); return 2; }

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                  width:W height:H mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
    id<MTLTexture> target[3];
    for (int i = 0; i < 3; i++) target[i] = [dev newTextureWithDescriptor:td];

    id<MTLRenderPipelineState> rps = nil;
    id<MTLComputePipelineState> cps = nil;
    id<MTLBuffer> bufA = nil, bufB = nil;
    if (isBw) {
      bufA = [dev newBufferWithLength:bwBytes options:MTLResourceStorageModePrivate];
      bufB = [dev newBufferWithLength:bwBytes options:MTLResourceStorageModePrivate];
      if (!bufA || !bufB) { fprintf(stderr, "PIPELINE FAILED: no %llu MiB buffers\n", (unsigned long long)(bwBytes >> 20)); return 3; }
    }
    if (isCompute || isBw) {
      cps = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:isBw ? @"bw" : @"ck"] error:&err];
    } else {
      MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
      pd.vertexFunction = [lib newFunctionWithName:@"vs"];
      pd.fragmentFunction = [lib newFunctionWithName:isSubmit && !iters ? @"fs_flat" : @"fs"];
      pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
      rps = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
    }
    if (!rps && !cps) { fprintf(stderr, "PIPELINE FAILED: %s\n", err.description.UTF8String); return 3; }

    id<MTLCommandQueue> q = [dev newCommandQueue];
    dispatch_semaphore_t inflight = dispatch_semaphore_create(isSubmit ? 1 : 3);
    long cap = 4000000, n = 0;
    double *wall = malloc(cap * sizeof(double)), *gpu = malloc(cap * sizeof(double));
    __block long ngpu = 0, nerr = 0, done = 0;
    __block double lastDone = 0;
    NSLock *lock = [NSLock new];

    double t0 = now_s(), tprev = t0;
    while (now_s() - t0 < secs && n < cap) {
      @autoreleasepool {
        dispatch_semaphore_wait(inflight, DISPATCH_TIME_FOREVER);
        Params p = {iters, (uint32_t)n, (float)W, (float)H, nvec};
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLTexture> tex = target[n % 3];
        if (isBw) {
          id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
          [e setComputePipelineState:cps];
          [e setBuffer:bufA offset:0 atIndex:1];
          [e setBuffer:bufB offset:0 atIndex:2];
          [e setBytes:&p length:sizeof p atIndex:0];
          [e dispatchThreadgroups:MTLSizeMake((nvec + 255) / 256, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
          [e endEncoding];
        } else if (isCompute) {
          id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
          [e setComputePipelineState:cps];
          [e setTexture:tex atIndex:0];
          [e setBytes:&p length:sizeof p atIndex:0];
          [e dispatchThreadgroups:MTLSizeMake((W + 15) / 16, (H + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
          [e endEncoding];
        } else {
          MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
          rp.colorAttachments[0].texture = tex;
          rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
          rp.colorAttachments[0].storeAction = MTLStoreActionStore;
          id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
          [e setRenderPipelineState:rps];
          if (!isSubmit || iters) [e setFragmentBytes:&p length:sizeof p atIndex:0];
          [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
          [e endEncoding];
        }
        [cb addCompletedHandler:^(id<MTLCommandBuffer> b) {
          [lock lock];
          if (b.error) nerr++;
          double g = b.GPUEndTime - b.GPUStartTime;
          if (g > 0 && ngpu < cap) gpu[ngpu++] = g;
          done++;
          lastDone = now_s();
          [lock unlock];
          dispatch_semaphore_signal(inflight);
        }];
        [cb commit];
        if (isSubmit) [cb waitUntilCompleted];
        double t = now_s();
        wall[n++] = t - tprev;
        tprev = t;
      }
    }
    int slots = isSubmit ? 1 : 3;   // drain, then hand the slots back: libdispatch traps on a semaphore freed below its start value
    for (int i = 0; i < slots; i++) dispatch_semaphore_wait(inflight, DISPATCH_TIME_FOREVER);
    for (int i = 0; i < slots; i++) dispatch_semaphore_signal(inflight);
    double total = lastDone - t0;
    printf("frames %ld in %.2f s = %.1f frames/s; GPU errors %ld\n", done, total, done / total, nerr);
    report("wall per frame", wall, n, NO);
    report("GPU per frame ", gpu, ngpu, NO);
    if (isBw && ngpu) {   // report() sorted gpu[]
      printf("bandwidth GB/s (read + write, by GPU time): median %.1f best %.1f\n",
             2.0 * bwBytes / gpu[ngpu / 2] / 1e9, 2.0 * bwBytes / gpu[0] / 1e9);
    }
    return nerr ? 4 : 0;
  }
}
