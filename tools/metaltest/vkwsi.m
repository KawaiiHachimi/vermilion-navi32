// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Vermilion contributors
//
// vkwsi: does this RADV present to a real macOS window? No Vulkan loader is installed on the target, so this
// opens the ICD directly (dlopen + vkGetInstanceProcAddr, as tools/vkbench does), makes an NSWindow with a
// CAMetalLayer, creates a VK_EXT_metal_surface and swapchain, clears each frame to a colour that changes per
// frame and presents it. It prints the ICD's surface/surface-maintenance extensions so a missing macOS WSI shows up
// as a list rather than a crash.
//
// Build (any Mac, cross to x86_64):
//   xcrun clang -arch x86_64 -mmacosx-version-min=26.0 -fobjc-arc -O1 -o vkwsi tools/metaltest/vkwsi.m \
//     -I<vulkan headers include> -framework Cocoa -framework QuartzCore -framework IOSurface -framework ScreenCaptureKit
// Run (on the target):
//   ./vkwsi /path/to/WSI-ICD.dylib --size 1920x1080 --mode immediate --seconds 4
//   ./vkwsi /path/to/WSI-ICD.dylib --size 640x360 --resize 1278x718 --frames 24 --capture window.png
// Render extents are checked in pixels. AppKit may round odd extents on a 2x display.
#define VK_USE_PLATFORM_METAL_EXT 1
#import <Cocoa/Cocoa.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/CATransaction.h>
#include <vulkan/vulkan.h>
#include <dlfcn.h>
#include <time.h>

static PFN_vkGetInstanceProcAddr gipa;
#define G(inst, name) ((PFN_##name)gipa((inst), #name))
#define GD(dev, name) ((PFN_##name)gdp((dev), #name))
static PFN_vkGetDeviceProcAddr gdp;
#define CK(x) do { VkResult r_ = (x); if (r_ != VK_SUCCESS) { printf("FAIL %s -> %d\n", #x, r_); return 1; } } while (0)

static const struct {
    const char *name;
    VkFormat format;
} probeFormats[] = {
    {"bgra8", VK_FORMAT_B8G8R8A8_UNORM},
    {"bgra8-srgb", VK_FORMAT_B8G8R8A8_SRGB},
    {"rgba16f", VK_FORMAT_R16G16B16A16_SFLOAT},
    {"rgb10a2", VK_FORMAT_A2B10G10R10_UNORM_PACK32},
};

typedef struct {
    const char *icd, *capture;
    size_t formatIndex;
    uint32_t width, height, resizeWidth, resizeHeight, frames, seconds;
    VkPresentModeKHR mode;
    bool verify;
} Options;

static bool positive(const char *arg, uint32_t *out)
{
    char *end;
    unsigned long value = strtoul(arg, &end, 10);
    if (arg[0] < '0' || arg[0] > '9' || *end || value == 0 || value > UINT32_MAX) return false;
    *out = (uint32_t)value;
    return true;
}

static bool extent(const char *value, uint32_t *width, uint32_t *height)
{
    char *end;
    unsigned long w = strtoul(value, &end, 10);
    if (value[0] < '0' || value[0] > '9' || *end != 'x' || !w || w > UINT32_MAX ||
        !positive(end + 1, height)) return false;
    *width = (uint32_t)w;
    return true;
}

static bool parseOptions(int argc, char **argv, Options *o)
{
    *o = (Options){.icd = "/Library/GPUBundles/nvmtl/libvulkan_radeon.dylib", .frames = 240,
                   .mode = VK_PRESENT_MODE_FIFO_KHR};
    int i = 1;
    bool spanSet = false;
    if (i < argc && argv[i][0] != '-') o->icd = argv[i++];
    if (i < argc && argv[i][0] != '-') {
        if (!positive(argv[i++], &o->frames)) return false;
        spanSet = true;
        if (i < argc && argv[i][0] != '-') o->capture = argv[i++];
    }
    while (i < argc) {
        const char *arg = argv[i++];
        if (!strcmp(arg, "--verify")) { o->verify = true; continue; }
        if (i == argc) return false;
        const char *value = argv[i++];
        if (!strcmp(arg, "--size")) {
            if (!extent(value, &o->width, &o->height)) return false;
        } else if (!strcmp(arg, "--resize")) {
            if (!extent(value, &o->resizeWidth, &o->resizeHeight)) return false;
            o->verify = true;
        } else if (!strcmp(arg, "--format")) {
            size_t i = 0, count = sizeof(probeFormats) / sizeof(probeFormats[0]);
            while (i < count && strcmp(value, probeFormats[i].name)) ++i;
            if (i == count) return false;
            o->formatIndex = i;
        } else if (!strcmp(arg, "--mode")) {
            if (!strcmp(value, "immediate")) o->mode = VK_PRESENT_MODE_IMMEDIATE_KHR;
            else if (!strcmp(value, "fifo")) o->mode = VK_PRESENT_MODE_FIFO_KHR;
            else return false;
        } else if (!strcmp(arg, "--frames") || !strcmp(arg, "--seconds")) {
            if (spanSet || !positive(value, !strcmp(arg, "--frames") ? &o->frames : &o->seconds)) return false;
            spanSet = true;
        } else if (!strcmp(arg, "--capture")) {
            o->capture = value;
        } else return false;
    }
    return true;
}

static double nowSeconds(void)
{
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-9;
}

static const VkClearColorValue primaries[] = {
    {{1, 0, 0, 1}}, {{0, 1, 0, 1}}, {{0, 0, 1, 1}}, {{1, 1, 0, 1}},
};

// Interior values distinguish linear UNORM from an sRGB framebuffer conversion.
static const VkClearColorValue midtones[] = {
    {{.80f, .15f, .10f, 1}}, {{.12f, .70f, .22f, 1}},
    {{.10f, .25f, .76f, 1}}, {{.75f, .65f, .16f, 1}},
};

static bool checksMidtones(VkSurfaceFormatKHR format)
{
    return format.colorSpace == VK_COLOR_SPACE_SRGB_NONLINEAR_KHR &&
           (format.format == VK_FORMAT_B8G8R8A8_UNORM || format.format == VK_FORMAT_B8G8R8A8_SRGB);
}

// Use the window image supplied by the compositor, independent of the Vulkan swapchain allocation.
static NSBitmapImageRep *captureWindow(NSWindow *win, NSString *path)
{
    CGWindowID windowID = (CGWindowID)win.windowNumber;
    if (!windowID) return nil;
    __block NSError *failure = nil;
    __block NSBitmapImageRep *result = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [SCShareableContent getCurrentProcessShareableContentWithCompletionHandler:^(SCShareableContent *content, NSError *error) {
        SCWindow *ownWindow = nil;
        for (SCWindow *w in content.windows) if (w.windowID == windowID) { ownWindow = w; break; }
        if (!ownWindow) {
            failure = error ?: [NSError errorWithDomain:@"vkwsi" code:1 userInfo:@{
                NSLocalizedDescriptionKey: @"own window unavailable in current-process shareable content"}];
            dispatch_semaphore_signal(done);
            return;
        }
        SCContentFilter *filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:ownWindow];
        SCStreamConfiguration *cfg = [SCStreamConfiguration new];
        cfg.showsCursor = NO;
        cfg.pixelFormat = kCVPixelFormatType_32BGRA;
        cfg.colorSpaceName = kCGColorSpaceSRGB;
        cfg.ignoreShadowsSingleWindow = YES;
        cfg.width = lround(CGRectGetWidth(filter.contentRect) * filter.pointPixelScale);
        cfg.height = lround(CGRectGetHeight(filter.contentRect) * filter.pointPixelScale);
        [SCScreenshotManager captureImageWithFilter:filter configuration:cfg completionHandler:^(CGImageRef img, NSError *shotError) {
            failure = shotError;
            if (img) result = [[NSBitmapImageRep alloc] initWithCGImage:img];
            dispatch_semaphore_signal(done);
        }];
    }];
    double deadline = nowSeconds() + 5;
    while (dispatch_semaphore_wait(done, DISPATCH_TIME_NOW)) {
        if (nowSeconds() >= deadline) { fprintf(stderr, "FAIL ScreenCaptureKit timed out\n"); return nil; }
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    }
    if (!result) {
        fprintf(stderr, "FAIL ScreenCaptureKit: %s %ld %s\n", failure.domain.UTF8String ?: "unknown",
                (long)failure.code, failure.localizedDescription.UTF8String ?: "empty image");
        return nil;
    }
    if (path) {
        NSData *png = [result representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        if (![png writeToFile:path options:NSDataWritingAtomic error:&failure]) {
            fprintf(stderr, "FAIL saving window capture: %s\n", failure.localizedDescription.UTF8String);
            return nil;
        }
    }
    return result;
}

// The first four states rotate every colour. Higher bits distinguish stale
// images from earlier swapchain trips even when their low two phase bits match.
static const VkClearColorValue *tileColor(unsigned tile, unsigned phase, VkSurfaceFormatKHR format)
{
    unsigned rotation = phase & 3;
    unsigned digit = tile ? (phase >> (2 * tile)) & 3 : 0;
    const VkClearColorValue *colors = checksMidtones(format) ? midtones : primaries;
    return &colors[(tile + rotation + digit) % 4];
}

static bool verifyPattern(NSBitmapImageRep *image, unsigned phase, VkSurfaceFormatKHR format)
{
    // Sample well inside every tile. Screen captures can have a colour profile and a title bar.
    NSInteger w = image.pixelsWide, h = image.pixelsHigh;
    if (w < 8 || h < 8 || image.bitsPerSample != 8 || image.samplesPerPixel != (image.hasAlpha ? 4 : 3))
        return false;
    const unsigned firstColor = image.hasAlpha && (image.bitmapFormat & NSBitmapFormatAlphaFirst) ? 1 : 0;
    for (unsigned tile = 0; tile < 4; ++tile) {
        for (unsigned dy = 0; dy < 3; ++dy) for (unsigned dx = 0; dx < 3; ++dx) {
            NSInteger x = w * (3 + dx + 8 * (tile % 2)) / 16;
            NSInteger y = h * (3 + dy + 8 * (tile / 2)) / 16;
            // The screenshot was requested in sRGB. colorAtX can report Generic RGB
            // for a calibrated bitmap and apply a second conversion to its bytes.
            NSUInteger rgb[4] = {0};
            [image getPixel:rgb atX:x y:y];
            const float *want = tileColor(tile, phase, format)->float32;
            for (unsigned ch = 0; ch < 3; ++ch) {
                double value = want[ch];
                if (checksMidtones(format) && format.format == VK_FORMAT_B8G8R8A8_SRGB)
                    value = value <= 0.0031308 ? 12.92 * value : 1.055 * pow(value, 1.0 / 2.4) - 0.055;
                if (fabs(rgb[firstColor + ch] / 255.0 - value) > (checksMidtones(format) ? 0.04 : 0.30)) return false;
            }
        }
    }
    return true;
}

static bool checkWindow(NSWindow *win, unsigned phase, VkSurfaceFormatKHR format, NSString *path)
{
    // Presentation can return before the compositor picks the new drawable. Repeated
    // captures over a bounded interval distinguish normal delivery latency from a stale frame.
    for (int i = 0; i < 5; ++i) {
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.10]];
        NSBitmapImageRep *image = captureWindow(win, path);
        if (!image) return false;
        if (verifyPattern(image, phase, format)) return true;
    }
    fprintf(stderr, "FAIL compositor pixels for pattern %u%s%s\n", phase, path ? " in " : "", path.fileSystemRepresentation ?: "");
    return false;
}

typedef struct {
    VkImage image;
    VkSemaphore presentReady;
    VkImageView view;
    VkFramebuffer fb;
    bool seenInBurst;
} SwapImage;

// Render the verification pattern using colour-attachment operations. The timed path
// continues to use the existing transfer clear so captures do not bias comparisons.
static int createPatternTargets(VkDevice dev, VkFormat format, VkExtent2D size, VkRenderPass *pass,
                                SwapImage *images, uint32_t count)
{
    VkAttachmentDescription att = {.format = format, .samples = VK_SAMPLE_COUNT_1_BIT,
        .loadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE, .storeOp = VK_ATTACHMENT_STORE_OP_STORE,
        .stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE, .stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE,
        .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED, .finalLayout = VK_IMAGE_LAYOUT_PRESENT_SRC_KHR};
    VkAttachmentReference ref = {0, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL};
    VkSubpassDescription sub = {.pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS,
                                .colorAttachmentCount = 1, .pColorAttachments = &ref};
    VkRenderPassCreateInfo rp = {VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO, .attachmentCount = 1,
                                .pAttachments = &att, .subpassCount = 1, .pSubpasses = &sub};
    CK(GD(dev, vkCreateRenderPass)(dev, &rp, NULL, pass));
    for (uint32_t i = 0; i < count; ++i) {
        VkImageViewCreateInfo vi = {VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO, .image = images[i].image,
            .viewType = VK_IMAGE_VIEW_TYPE_2D, .format = format,
            .subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1}};
        CK(GD(dev, vkCreateImageView)(dev, &vi, NULL, &images[i].view));
        VkFramebufferCreateInfo fi = {VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO, .renderPass = *pass,
            .attachmentCount = 1, .pAttachments = &images[i].view, .width = size.width, .height = size.height, .layers = 1};
        CK(GD(dev, vkCreateFramebuffer)(dev, &fi, NULL, &images[i].fb));
    }
    return 0;
}

static void recordPattern(VkDevice dev, VkCommandBuffer cb, VkRenderPass pass, VkFramebuffer fb,
                          VkExtent2D size, unsigned phase, VkSurfaceFormatKHR format)
{
    VkRenderPassBeginInfo bi = {VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO, .renderPass = pass, .framebuffer = fb,
                               .renderArea = {{0, 0}, size}};
    GD(dev, vkCmdBeginRenderPass)(cb, &bi, VK_SUBPASS_CONTENTS_INLINE);
    uint32_t halfW = size.width / 2, halfH = size.height / 2;
    for (unsigned tile = 0; tile < 4; ++tile) {
        bool right = tile & 1, bottom = tile & 2;
        VkClearRect rect = {{{right ? (int32_t)halfW : 0, bottom ? (int32_t)halfH : 0},
            {right ? size.width - halfW : halfW, bottom ? size.height - halfH : halfH}}, 0, 1};
        VkClearAttachment clear = {.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT, .colorAttachment = 0,
            .clearValue.color = *tileColor(tile, phase, format)};
        GD(dev, vkCmdClearAttachments)(cb, 1, &clear, 1, &rect);
    }
    GD(dev, vkCmdEndRenderPass)(cb);
}

typedef struct {
    VkInstance inst;
    VkPhysicalDevice pd;
    VkSurfaceKHR surf;
    VkDevice dev;
    VkQueue queue;
    uint32_t queueFamily;
} WsiContext;

static int exerciseSwapchain(const WsiContext *env, NSWindow *win, Options opt,
                             VkSwapchainKHR old, VkSwapchainKHR *created)
{
    VkDevice dev = env->dev;
    VkSurfaceCapabilitiesKHR caps;
    CK(G(env->inst, vkGetPhysicalDeviceSurfaceCapabilitiesKHR)(env->pd, env->surf, &caps));
    printf("surface: %ux%u, %u..%u images, currentTransform %u\n", caps.currentExtent.width, caps.currentExtent.height,
           caps.minImageCount, caps.maxImageCount, caps.currentTransform);

    if (opt.width && (caps.currentExtent.width != opt.width || caps.currentExtent.height != opt.height)) {
        fprintf(stderr, "FAIL requested pixel extent %ux%u, got %ux%u\n", opt.width, opt.height,
                caps.currentExtent.width, caps.currentExtent.height);
        return 1;
    }
    if (opt.verify && (caps.currentExtent.width < 32 || caps.currentExtent.height < 64)) {
        fprintf(stderr, "FAIL --verify needs a window of at least 32x64 pixels\n");
        return 1;
    }
    uint32_t nModes = 0;
    PFN_vkGetPhysicalDeviceSurfacePresentModesKHR modesFn = G(env->inst, vkGetPhysicalDeviceSurfacePresentModesKHR);
    CK(modesFn(env->pd, env->surf, &nModes, NULL));
    VkPresentModeKHR *modes = calloc(nModes, sizeof(*modes));
    if (!modes || !nModes) return 1;
    CK(modesFn(env->pd, env->surf, &nModes, modes));
    bool supported = false;
    for (uint32_t i = 0; i < nModes; ++i) supported |= modes[i] == opt.mode;
    free(modes);
    if (!supported) { fprintf(stderr, "FAIL requested present mode is not supported\n"); return 1; }

    // Use exactly the requested format. Prefer the advertised SDR colour space so
    // that a format comparison doesn't also change the compositor colour transform.
    PFN_vkGetPhysicalDeviceSurfaceFormatsKHR formatsFn = G(env->inst, vkGetPhysicalDeviceSurfaceFormatsKHR);
    uint32_t formatCount = 0;
    CK(formatsFn(env->pd, env->surf, &formatCount, NULL));
    VkSurfaceFormatKHR *formats = calloc(formatCount, sizeof(*formats));
    if (!formatCount || !formats) return 1;
    CK(formatsFn(env->pd, env->surf, &formatCount, formats));
    VkSurfaceFormatKHR selected = {.format = VK_FORMAT_UNDEFINED};
    VkFormat requested = probeFormats[opt.formatIndex].format;
    for (uint32_t i = 0; i < formatCount; ++i) {
        if (formats[i].format != requested) continue;
        if (selected.format == VK_FORMAT_UNDEFINED || formats[i].colorSpace == VK_COLOR_SPACE_SRGB_NONLINEAR_KHR)
            selected = formats[i];
    }
    if (selected.format == VK_FORMAT_UNDEFINED) {
        fprintf(stderr, "UNSUPPORTED swapchain format %s; offered format:colour-space pairs:",
                probeFormats[opt.formatIndex].name);
        for (uint32_t i = 0; i < formatCount; ++i) fprintf(stderr, " %d:%d", formats[i].format, formats[i].colorSpace);
        fprintf(stderr, "\n");
        free(formats);
        return 3;
    }
    free(formats);

    VkSwapchainCreateInfoKHR swci = {VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR};
    swci.surface = env->surf;
    swci.oldSwapchain = old;
    swci.minImageCount = caps.minImageCount + 1;
    if (caps.maxImageCount && swci.minImageCount > caps.maxImageCount) swci.minImageCount = caps.maxImageCount;
    swci.imageFormat = selected.format;
    swci.imageColorSpace = selected.colorSpace;
    swci.imageExtent = caps.currentExtent;
    swci.imageArrayLayers = 1;
    swci.imageUsage = VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT;
    swci.imageSharingMode = VK_SHARING_MODE_EXCLUSIVE;
    swci.preTransform = caps.currentTransform;
    swci.compositeAlpha = VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR;
    swci.presentMode = opt.mode;
    swci.clipped = VK_TRUE;
    VkSwapchainKHR sc = VK_NULL_HANDLE;
    CK(GD(dev, vkCreateSwapchainKHR)(dev, &swci, NULL, &sc));
    *created = sc;

    uint32_t ni = 0;
    CK(GD(dev, vkGetSwapchainImagesKHR)(dev, sc, &ni, NULL));
    SwapImage *images = calloc(ni, sizeof(*images));
    VkImage *img = calloc(ni, sizeof(*img));
    if (!ni || !images || !img) return 1;
    CK(GD(dev, vkGetSwapchainImagesKHR)(dev, sc, &ni, img));
    VkSemaphoreCreateInfo smci = {VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO};
    for (uint32_t i = 0; i < ni; ++i) {
        images[i].image = img[i];
        CK(GD(dev, vkCreateSemaphore)(dev, &smci, NULL, &images[i].presentReady));
    }
    free(img);
    printf("swapchain: %u images, %ux%u, %s (colour space %d), %s, window %ld\n", ni,
           swci.imageExtent.width, swci.imageExtent.height, probeFormats[opt.formatIndex].name, selected.colorSpace,
           opt.mode == VK_PRESENT_MODE_FIFO_KHR ? "FIFO" : "IMMEDIATE", (long)win.windowNumber);

    VkRenderPass pass = VK_NULL_HANDLE;
    if (opt.verify && createPatternTargets(dev, swci.imageFormat, swci.imageExtent, &pass, images, ni)) return 1;
    VkCommandPoolCreateInfo pci = {VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
        .flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT, .queueFamilyIndex = env->queueFamily};
    VkCommandPool pool;
    CK(GD(dev, vkCreateCommandPool)(dev, &pci, NULL, &pool));
    VkCommandBufferAllocateInfo cai = {VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = pool, .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY, .commandBufferCount = 1};
    VkCommandBuffer cb;
    CK(GD(dev, vkAllocateCommandBuffers)(dev, &cai, &cb));
    VkSemaphore acquired;
    CK(GD(dev, vkCreateSemaphore)(dev, &smci, NULL, &acquired));
    VkFenceCreateInfo fci = {VK_STRUCTURE_TYPE_FENCE_CREATE_INFO};
    VkFence fence;
    CK(GD(dev, vkCreateFence)(dev, &fci, NULL, &fence));

    NSString *capture = opt.capture ? [NSString stringWithUTF8String:opt.capture] : nil;
    const double t0 = nowSeconds();
    const clock_t cpuStart = clock();
    clock_t cpuEnd = cpuStart;
    double acquireTime = 0, submitTime = 0, presentTime = 0, elapsed = 0;
    uint64_t presented = 0;
    const uint32_t burstLength = ni + 3;  // exercise more than a whole swapchain before each capture
    uint32_t burstFrame = 0, seenImages = 0, verified = 0;
    unsigned phaseBase = old ? 97 : 0;
    bool finished = false;
    while (!finished || (opt.verify && verified < 2)) {
        @autoreleasepool {
            double begin = nowSeconds();
            uint32_t idx = 0;
            VkResult ar = GD(dev, vkAcquireNextImageKHR)(dev, sc, UINT64_MAX, acquired, VK_NULL_HANDLE, &idx);
            if (ar != VK_SUCCESS && ar != VK_SUBOPTIMAL_KHR) { printf("FAIL acquire -> %d at frame %llu\n", ar, (unsigned long long)presented); break; }
            if (idx >= ni) { fprintf(stderr, "FAIL acquire returned out-of-range index %u\n", idx); break; }
            double acquiredAt = nowSeconds();
            VkCommandBufferBeginInfo bi = {VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT};
            CK(GD(dev, vkBeginCommandBuffer)(cb, &bi));
            if (finished) {
                recordPattern(dev, cb, pass, images[idx].fb, swci.imageExtent, phaseBase + burstFrame, selected);
                if (!images[idx].seenInBurst) {
                    images[idx].seenInBurst = true;
                    ++seenImages;
                }
            } else {
                VkImageMemoryBarrier b = {VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER};
                b.oldLayout = VK_IMAGE_LAYOUT_UNDEFINED;
                b.newLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
                b.srcQueueFamilyIndex = b.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
                b.image = images[idx].image;
                b.subresourceRange = (VkImageSubresourceRange){VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
                b.dstAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
                GD(dev, vkCmdPipelineBarrier)(cb, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, NULL, 0, NULL, 1, &b);
                const bool last = !opt.seconds && presented + 1 == opt.frames;
                VkClearColorValue col = {{ last ? 0.125f : (float)(presented % 60) / 60.0f, 0.5f, 0.875f, 1.0f }};
                GD(dev, vkCmdClearColorImage)(cb, images[idx].image, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, &col, 1, &b.subresourceRange);
                b.oldLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
                b.newLayout = VK_IMAGE_LAYOUT_PRESENT_SRC_KHR;
                b.srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
                b.dstAccessMask = 0;
                GD(dev, vkCmdPipelineBarrier)(cb, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, 0, 0, NULL, 0, NULL, 1, &b);
            }
            CK(GD(dev, vkEndCommandBuffer)(cb));
            VkPipelineStageFlags wait = finished ? VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT : VK_PIPELINE_STAGE_TRANSFER_BIT;
            VkSemaphore done = images[idx].presentReady;
            VkSubmitInfo si = {VK_STRUCTURE_TYPE_SUBMIT_INFO, .waitSemaphoreCount = 1, .pWaitSemaphores = &acquired,
                               .pWaitDstStageMask = &wait, .commandBufferCount = 1, .pCommandBuffers = &cb,
                               .signalSemaphoreCount = 1, .pSignalSemaphores = &done};
            CK(GD(dev, vkQueueSubmit)(env->queue, 1, &si, fence));
            CK(GD(dev, vkWaitForFences)(dev, 1, &fence, VK_TRUE, UINT64_MAX));
            CK(GD(dev, vkResetFences)(dev, 1, &fence));
            double renderedAt = nowSeconds();
            VkPresentInfoKHR pi = {VK_STRUCTURE_TYPE_PRESENT_INFO_KHR, .waitSemaphoreCount = 1, .pWaitSemaphores = &done,
                                   .swapchainCount = 1, .pSwapchains = &sc, .pImageIndices = &idx};
            VkResult pr = GD(dev, vkQueuePresentKHR)(env->queue, &pi);
            if (pr != VK_SUCCESS && pr != VK_SUBOPTIMAL_KHR) {
                printf("FAIL present -> %d at frame %llu\n", pr, (unsigned long long)presented);
                break;
            }
            if (!finished) {
                double presentedAt = nowSeconds();
                acquireTime += acquiredAt - begin;
                submitTime += renderedAt - acquiredAt;
                presentTime += presentedAt - renderedAt;
                ++presented;
                elapsed = presentedAt - t0;
                finished = opt.seconds ? elapsed >= opt.seconds : presented >= opt.frames;
                if (finished) cpuEnd = clock();
            } else {
                unsigned phase = phaseBase + burstFrame++;
                if (burstFrame % burstLength == 0) {
                    if (!checkWindow(win, phase, selected, capture)) return 1;
                    printf("compositor pattern %u after %u burst frames: 36/36 RGB samples correct (%u/%u images used)\n",
                           phase, burstFrame, seenImages, ni);
                    ++verified;
                }
            }
        }
    }
    if (finished && !opt.verify && capture) {
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.15]];
        if (!captureWindow(win, capture)) { fprintf(stderr, "FAIL capture\n"); return 1; }
    }
    if (opt.capture) printf("capture: %s\n", capture.fileSystemRepresentation);
    printf("presented %llu timed frames in %.4f s (%.1f fps)\n",
           (unsigned long long)presented, elapsed, elapsed > 0 ? presented / elapsed : 0);
    if (presented) printf("mean ms/frame: acquire %.3f, encode/submit/fence %.3f, present %.3f\n",
                          1000 * acquireTime / presented, 1000 * submitTime / presented, 1000 * presentTime / presented);
    if (finished && cpuStart != (clock_t)-1 && cpuEnd != (clock_t)-1)
        printf("process CPU: %.3f ms/frame\n", 1000.0 * (cpuEnd - cpuStart) / CLOCKS_PER_SEC / presented);
    CK(GD(dev, vkDeviceWaitIdle)(dev));
    GD(dev, vkDestroyFence)(dev, fence, NULL);
    GD(dev, vkDestroySemaphore)(dev, acquired, NULL);
    GD(dev, vkDestroyCommandPool)(dev, pool, NULL);
    for (uint32_t i = 0; i < ni; ++i) {
        if (images[i].fb) GD(dev, vkDestroyFramebuffer)(dev, images[i].fb, NULL);
        if (images[i].view) GD(dev, vkDestroyImageView)(dev, images[i].view, NULL);
        GD(dev, vkDestroySemaphore)(dev, images[i].presentReady, NULL);
    }
    free(images);
    if (pass) GD(dev, vkDestroyRenderPass)(dev, pass, NULL);
    if (!finished || (opt.verify && verified != 2)) { puts("WSI INCOMPLETE"); return 1; }
    return 0;
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        Options opt;
        const char *usage = "usage: vkwsi [ICD [frames [capture.png]]] [--size WxH] [--mode fifo|immediate] [--format bgra8|bgra8-srgb|rgba16f|rgb10a2] "
                            "[--frames N | --seconds N] [--verify] [--resize WxH] [--capture window.png]";
        if (argc == 2 && !strcmp(argv[1], "--help")) { puts(usage); return 0; }
        if (!parseOptions(argc, argv, &opt)) { fprintf(stderr, "%s\n", usage); return 2; }
        const char *drv = opt.icd;

        void *lib = dlopen(drv, RTLD_NOW | RTLD_LOCAL);
        if (!lib) { printf("FAIL dlopen %s: %s\n", drv, dlerror()); return 1; }
        gipa = (PFN_vkGetInstanceProcAddr)dlsym(lib, "vkGetInstanceProcAddr");
        if (!gipa) gipa = (PFN_vkGetInstanceProcAddr)dlsym(lib, "vk_icdGetInstanceProcAddr");
        if (!gipa) { printf("FAIL no vkGetInstanceProcAddr in %s\n", drv); return 1; }
        printf("icd: %s\n", drv);

        // Instance with the Metal surface extension when the ICD has it.
        PFN_vkEnumerateInstanceExtensionProperties eiep = G(NULL, vkEnumerateInstanceExtensionProperties);
        uint32_t nex = 0;
        if (eiep) eiep(NULL, &nex, NULL);
        VkExtensionProperties ex[128];
        if (nex > 128) nex = 128;
        uint32_t metalSurf = 0;
        if (eiep && nex) {
            eiep(NULL, &nex, ex);
            printf("instance extensions (%u):", nex);
            for (uint32_t i = 0; i < nex; i++) {
                if (!strcmp(ex[i].extensionName, VK_EXT_METAL_SURFACE_EXTENSION_NAME)) metalSurf = 1;
                printf(" %s", ex[i].extensionName);
            }
            printf("\n");
        }
        if (!metalSurf) { printf("FAIL the ICD does not offer %s: no macOS window surface\n", VK_EXT_METAL_SURFACE_EXTENSION_NAME); return 1; }

        const char *iext[] = {VK_KHR_SURFACE_EXTENSION_NAME, VK_EXT_METAL_SURFACE_EXTENSION_NAME};
        VkApplicationInfo app = {VK_STRUCTURE_TYPE_APPLICATION_INFO, .pApplicationName = "vkwsi", .apiVersion = VK_API_VERSION_1_3};
        VkInstanceCreateInfo ici = {VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app,
                                    .enabledExtensionCount = 2, .ppEnabledExtensionNames = iext};
        VkInstance inst = VK_NULL_HANDLE;
        CK(G(NULL, vkCreateInstance)(&ici, NULL, &inst));
        gdp = G(inst, vkGetDeviceProcAddr);

        // Window + layer, as any macOS app would make one.
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        CGFloat scale = NSScreen.mainScreen.backingScaleFactor ?: 1;
        CGFloat width = opt.width ? opt.width / scale : 640, height = opt.height ? opt.height / scale : 360;
        NSWindow *win = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, width, height)
                                                    styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
        win.title = @"vkwsi";
        CAMetalLayer *layer = [CAMetalLayer layer];
        win.contentView.wantsLayer = YES;
        win.contentView.layer = layer;
        layer.contentsScale = win.backingScaleFactor;
        [win center];
        [win orderFrontRegardless];
        [NSApp finishLaunching];

        uint32_t n = 1;
        VkPhysicalDevice pd;
        VkResult er = G(inst, vkEnumeratePhysicalDevices)(inst, &n, &pd);
        if ((er != VK_SUCCESS && er != VK_INCOMPLETE) || !n) { printf("FAIL no physical device (%d)\n", er); return 1; }
        VkPhysicalDeviceProperties pp;
        G(inst, vkGetPhysicalDeviceProperties)(pd, &pp);
        printf("device: %s\n", pp.deviceName);

        VkMetalSurfaceCreateInfoEXT sci = {VK_STRUCTURE_TYPE_METAL_SURFACE_CREATE_INFO_EXT, .pLayer = layer};
        VkSurfaceKHR surf = VK_NULL_HANDLE;
        CK(G(inst, vkCreateMetalSurfaceEXT)(inst, &sci, NULL, &surf));

        uint32_t nq = 0;
        G(inst, vkGetPhysicalDeviceQueueFamilyProperties)(pd, &nq, NULL);
        VkQueueFamilyProperties qp[16];
        if (nq > 16) nq = 16;
        G(inst, vkGetPhysicalDeviceQueueFamilyProperties)(pd, &nq, qp);
        uint32_t qf = UINT32_MAX;
        for (uint32_t i = 0; i < nq && qf == UINT32_MAX; i++) {
            VkBool32 ok = VK_FALSE;
            G(inst, vkGetPhysicalDeviceSurfaceSupportKHR)(pd, i, surf, &ok);
            if (ok && (qp[i].queueFlags & VK_QUEUE_GRAPHICS_BIT)) qf = i;
        }
        if (qf == UINT32_MAX) { printf("FAIL no graphics queue that can present to the layer\n"); return 1; }
        printf("present queue family: %u\n", qf);

        const float prio = 1;
        VkDeviceQueueCreateInfo qci = {VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueFamilyIndex = qf, .queueCount = 1, .pQueuePriorities = &prio};
        const char *dext[] = {VK_KHR_SWAPCHAIN_EXTENSION_NAME};
        VkDeviceCreateInfo dci = {VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .queueCreateInfoCount = 1, .pQueueCreateInfos = &qci,
                                  .enabledExtensionCount = 1, .ppEnabledExtensionNames = dext};
        VkDevice dev = VK_NULL_HANDLE;
        CK(G(inst, vkCreateDevice)(pd, &dci, NULL, &dev));
        VkQueue q;
        G(inst, vkGetDeviceQueue)(dev, qf, 0, &q);

        WsiContext env = {inst, pd, surf, dev, q, qf};
        VkSwapchainKHR first = VK_NULL_HANDLE, replacement = VK_NULL_HANDLE;
        int result = exerciseSwapchain(&env, win, opt, VK_NULL_HANDLE, &first);
        if (!result && opt.resizeWidth) {
            opt.width = opt.resizeWidth;
            opt.height = opt.resizeHeight;
            CGFloat newScale = win.backingScaleFactor;
            [win setContentSize:NSMakeSize(opt.width / newScale, opt.height / newScale)];
            [win.contentView layoutSubtreeIfNeeded];
            [CATransaction flush];
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.10]];
            printf("recreate with oldSwapchain on the same window at %ux%u pixels\n", opt.width, opt.height);
            result = exerciseSwapchain(&env, win, opt, first, &replacement);
        }
        if (result) return result;
        if (replacement) GD(dev, vkDestroySwapchainKHR)(dev, replacement, NULL);
        GD(dev, vkDestroySwapchainKHR)(dev, first, NULL);
        GD(dev, vkDestroyDevice)(dev, NULL);
        G(inst, vkDestroySurfaceKHR)(inst, surf, NULL);
        G(inst, vkDestroyInstance)(inst, NULL);
        puts("WSI OK");
        return 0;
    }
}
