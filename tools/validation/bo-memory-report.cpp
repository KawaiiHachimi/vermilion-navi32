// SPDX-License-Identifier: MIT
// Build with: xcrun clang++ -arch x86_64 -std=c++17 -O2 bo-memory-report.cpp -framework IOKit -framework CoreFoundation -o bo-memory-report
// Run with no arguments for a passive read. --check uses four 128 KiB BOs in
// its own connection and checks a second connection's isolation and retirement.
#include "../../src/vermilion-boot/PhxNativeABI.h"
#include <IOKit/IOKitLib.h>
#include <cstdio>
#include <cstring>
#include <initializer_list>
#include <cstdlib>
#include <sys/mman.h>
#include <poll.h>
#include <unistd.h>

struct Session {
    io_connect_t connection = IO_OBJECT_NULL;
    ~Session() { if (connection) IOServiceClose(connection); }
    bool open() {
        io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("PhxBringup"));
        if (!service) return false;
        kern_return_t status = IOServiceOpen(service, mach_task_self(), PHXN_UC_TYPE, &connection);
        IOObjectRelease(service);
        if (status != KERN_SUCCESS) return false;
        const uint64_t input[] = {PHXN_ABI_VERSION, 0};
        uint64_t output[4]; uint32_t count = 4;
        return IOConnectCallScalarMethod(connection, PHXN_SEL_HELLO, input, 2, output, &count) == KERN_SUCCESS &&
               count == 4 && output[0] == PHXN_ABI_VERSION;
    }
    bool legacy(phxn_info &info) const {
        size_t bytes = sizeof(info);
        return IOConnectCallStructMethod(connection, PHXN_SEL_QUERYINFO, nullptr, 0, &info, &bytes) == KERN_SUCCESS &&
               bytes == sizeof(info);
    }
    kern_return_t memory(phxn_memory_report &report) const {
        const uint64_t request = PHXN_QUERY_MEMORY_V1; size_t bytes = sizeof(report);
        kern_return_t status = IOConnectCallMethod(connection, PHXN_SEL_QUERYINFO, &request, 1,
                                                    nullptr, 0, nullptr, nullptr, &report, &bytes);
        if (status == KERN_SUCCESS && (bytes != sizeof(report) || report.version != 1)) return kIOReturnError;
        return status;
    }
};

using U64 = unsigned long long;
static void show(const phxn_memory_report &r) {
    std::printf("Physical VRAM %llu; BAR0 assigned %llu, mapped %llu; local eligibility %u\n",
                U64(r.device_vram), U64(r.bar0_assigned), U64(r.bar0_mapped), r.local_eligible);
    std::printf("Pool          capacity            free       largest extent       session headroom (bytes)\n");
    auto printPool = [](const char *name, const phxn_memory_pool &p, uint64_t headroom) {
        std::printf("%-8s %16llu %16llu %20llu %22llu\n", name, U64(p.capacity), U64(p.free_bytes),
                    U64(p.largest_extent), U64(headroom));
    };
    printPool("visible", r.visible, r.visible_headroom);
    printPool("high", r.high, r.high_headroom);
    const char *const name[] = {"visible VRAM", "high VRAM", "system-backed logical visible VRAM",
                                "system-backed logical high VRAM", "system GTT", "imported host"};
    std::printf("BO backing                               session         all sessions (bytes)\n");
    for (unsigned i = 0; i < PHXN_BACKING_COUNT; ++i)
        std::printf("%-34s %14llu %20llu\n", name[i], U64(r.session[i]), U64(r.global[i]));
    std::printf("Session subsets: deferred %llu; scanout alias %llu bytes\n", U64(r.deferred), U64(r.scanout_alias));
}

static bool check(const Session &s, const phxn_memory_report &before) {
    if (before.local_eligible && (before.high_headroom < (128u << 10) || before.visible_headroom < (128u << 10)))
        return false;
    Session other;
    phxn_memory_report peer{}, held{}, peerAfter{}, released{};
    if (!other.open() || other.memory(peer) != KERN_SUCCESS) return false;
    constexpr uint64_t size = 128u << 10;
    void *pages = mmap(nullptr, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (pages == MAP_FAILED) return false;
    const uint64_t domain[] = {PHX_AMDGPU_GEM_DOMAIN_VRAM, PHX_AMDGPU_GEM_DOMAIN_VRAM, PHX_AMDGPU_GEM_DOMAIN_GTT};
    const uint64_t flags[] = {PHX_AMDGPU_GEM_CREATE_NO_CPU_ACCESS, PHX_AMDGPU_GEM_CREATE_CPU_ACCESS_REQUIRED, 0};
    uint64_t handles[4] = {};
    bool ok = true;
    for (unsigned i = 0; i < 4 && ok; ++i) {
        uint64_t out[4]; uint32_t n = 4;
        kern_return_t status;
        if (i < 3) {
            const phxn_gem_create_in req = {size, 4096, domain[i], flags[i]};
            status = IOConnectCallMethod(s.connection, PHXN_SEL_BOCREATE, nullptr, 0, &req, sizeof(req), out, &n, nullptr, nullptr);
        } else {
            const uint64_t in[] = {reinterpret_cast<uintptr_t>(pages), size, 0, 0};
            status = IOConnectCallScalarMethod(s.connection, PHXN_SEL_BOIMPORTHOST, in, 4, out, &n);
        }
        ok = status == KERN_SUCCESS && n == 4;
        if (ok) {
            handles[i] = out[0];
            ok = handles[i] != 0 && out[1] == size && (i == 3 || out[2] == domain[i]);
        }
    }
    if (ok) ok = s.memory(held) == KERN_SUCCESS && other.memory(peerAfter) == KERN_SUCCESS;
    if (ok) {
        uint64_t wanted[PHXN_BACKING_COUNT];
        memcpy(wanted, before.session, sizeof(wanted));
        // Under the legacy fallback a fresh client's two VRAM requests both fit the visible quota.
        wanted[before.local_eligible ? PHXN_LOCAL_HIGH : PHXN_SYSTEM_VISIBLE] += size;
        wanted[before.local_eligible ? PHXN_LOCAL_VISIBLE : PHXN_SYSTEM_VISIBLE] += size;
        wanted[PHXN_SYSTEM_GTT] += size;
        wanted[PHXN_HOST_IMPORT] += size;
        ok = !memcmp(wanted, held.session, sizeof(wanted)) &&
             !memcmp(peer.session, peerAfter.session, sizeof(peer.session));
        // Other clients may allocate/release at any time. Both global samples
        // still have to cover the BOs held continuously by our test session.
        for (unsigned i = 0; i < PHXN_BACKING_COUNT; ++i)
            ok = ok && held.global[i] >= held.session[i] && peerAfter.global[i] >= held.session[i];
        for (const phxn_memory_pool *pool : {&held.visible, &held.high})
            ok = ok && pool->largest_extent <= pool->free_bytes && pool->free_bytes <= pool->capacity;
        ok = ok && held.bar0_mapped <= held.bar0_assigned &&
             held.visible.capacity <= held.device_vram && held.high.capacity <= held.device_vram - held.visible.capacity &&
             held.visible_headroom <= held.visible.free_bytes && held.high_headroom <= held.high.free_bytes &&
             (held.local_eligible || (!held.visible_headroom && !held.high_headroom));
        show(held);
    }
    for (uint64_t h : handles)
        if (h && IOConnectCallScalarMethod(s.connection, PHXN_SEL_BOFREE, &h, 1, nullptr, nullptr) != KERN_SUCCESS)
            ok = false;
    munmap(pages, size);
    return ok && s.memory(released) == KERN_SUCCESS && !memcmp(released.session, before.session, sizeof(before.session));
}

// Hold a small visible extent while a different client queries its Vulkan
// budget. Close stdin (or send a byte) to release. The timeout bounds a test
// whose controller exits unexpectedly. There is no CPU map or application
// command submission; the driver performs its usual allocation clear.
static bool holdVisible(const Session &s, const phxn_memory_report &before) {
    constexpr uint64_t size = 16ull << 20;
    if (!before.local_eligible || before.visible_headroom < size || before.visible.largest_extent < size) return false;
    const phxn_gem_create_in req = {size, 4096, PHX_AMDGPU_GEM_DOMAIN_VRAM, PHX_AMDGPU_GEM_CREATE_CPU_ACCESS_REQUIRED};
    uint64_t out[4]; uint32_t n = 4;
    if (IOConnectCallMethod(s.connection, PHXN_SEL_BOCREATE, nullptr, 0, &req, sizeof(req), out, &n, nullptr, nullptr) ||
        n != 4) return false;
    phxn_memory_report held{}, after{};
    bool ok = s.memory(held) == KERN_SUCCESS && held.session[PHXN_LOCAL_VISIBLE] == before.session[PHXN_LOCAL_VISIBLE] + size;
    if (ok) {
        std::puts("READY: peer holds 16777216 physical visible VRAM bytes");
        std::fflush(stdout);
        struct pollfd gate = {STDIN_FILENO, POLLIN, 0};
        ok = poll(&gate, 1, 30000) > 0;
    }
    ok = IOConnectCallScalarMethod(s.connection, PHXN_SEL_BOFREE, out, 1, nullptr, nullptr) == KERN_SUCCESS && ok;
    return s.memory(after) == KERN_SUCCESS && ok && !memcmp(after.session, before.session, sizeof(before.session));
}

int main(int argc, char **argv) {
    const bool hold = argc == 2 && !strcmp(argv[1], "--hold-visible");
    if (argc > 2 || (argc == 2 && !hold && strcmp(argv[1], "--check"))) {
        std::fprintf(stderr, "usage: %s [--check|--hold-visible]\n", argv[0]); return 2;
    }
    Session s; phxn_info info{}; phxn_memory_report report{};
    if (!s.open() || !s.legacy(info)) { std::fprintf(stderr, "N48N connection or legacy query unavailable\n"); return 1; }
    std::printf("N48N b%u legacy session limits: visible %llu; high %llu; GTT %llu; max GTT BO %llu bytes\n",
                info.kext_build, U64(info.vram_vis_total), U64(info.vram_hi_total), U64(info.gtt_cap), U64(info.gtt_max_bo));
    const kern_return_t status = s.memory(report);
    if (status != KERN_SUCCESS) {
        if (info.kext_build < 170 && (status == kIOReturnBadArgument || status == kIOReturnUnsupported)) {
            std::puts("Physical BO backing report unavailable on this build.");
            return argc == 2 ? 3 : 0;
        }
        std::fprintf(stderr, "physical memory query failed (0x%x)\n", status); return 1;
    }
    show(report);
    if (argc != 2) return 0;
    if (hold) return holdVisible(s, report) ? 0 : 1;
    bool pass = check(s, report);
    std::printf("Session placement / peer isolation / release: %s\n", pass ? "PASS" : "FAIL");
    return pass ? 0 : 1;
}
