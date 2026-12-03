// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
/* The range allocator of the plugin's buffer pools (nvmtl_vk.c, pool_buffer_create_in): many small MTLBuffers share one
   VkDeviceMemory block, so they share one kext BO handle and one GPU VA map. First fit in the freed ranges, else a bump
   from the block's high-water mark; a block whose last range comes back starts over. Pure (no Vulkan, no locks: the
   caller holds g_pool_lock), so a host test can run it (tests/plugin/test_pool_range.c).
   The kext gives each process 4095 BO handles (PHXN_MAX_BOS 4096, handle 0 unused) and 4096 VA maps: one BO per small
   device-local buffer (Managed buffers' VRAM copies, 4 to 798 B) ran Maps out of handles with 6 GB of VRAM free
   (finding 2026-11-25-maps-allocation-limit.md). */
#ifndef NVMTL_POOL_RANGE_H
#define NVMTL_POOL_RANGE_H
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>

typedef struct { size_t off, len; } pool_range;
typedef struct {
    size_t used;               /* high-water mark: [0, used) has been handed out at least once */
    pool_range *fr;            /* freed ranges below used */
    uint32_t nfr, cfr;
} nvmtl_range_set;

/* A range of len bytes in a block of cap bytes: 1 and *off, or 0 when it does not fit. */
static inline int nvmtl_range_take(nvmtl_range_set *s, size_t cap, size_t len, size_t *off)
{
    if (!len || len > cap) return 0;
    for (uint32_t i = 0; i < s->nfr; ++i) {
        pool_range *r = &s->fr[i];
        if (r->len < len) continue;
        *off = r->off;
        r->off += len;
        r->len -= len;
        if (!r->len) {
            --s->nfr;
            memmove(r, r + 1, (s->nfr - i) * sizeof(*r));
        }
        return 1;
    }
    if (s->used > cap - len) return 0;
    *off = s->used;
    s->used += len;
    return 1;
}

/* Keep holes sorted and fully coalesced, including a newly freed bridge or tail. */
static inline void nvmtl_range_give(nvmtl_range_set *s, size_t off, size_t len, uint32_t nlive)
{
    if (!nlive) { s->used = 0; s->nfr = 0; return; }
    uint32_t i = 0;
    while (i < s->nfr && s->fr[i].off < off) ++i;
    if (off + len == s->used) {
        s->used = off;
        if (i && s->fr[i-1].off + s->fr[i-1].len == off) {
            s->used = s->fr[i-1].off;
            --s->nfr;
        }
        return;
    }
    if (i && s->fr[i-1].off + s->fr[i-1].len == off) {
        s->fr[i-1].len += len;
        if (i < s->nfr && off + len == s->fr[i].off) {
            s->fr[i-1].len += s->fr[i].len;
            --s->nfr;
            memmove(s->fr + i, s->fr + i + 1, (s->nfr - i) * sizeof(*s->fr));
        }
        return;
    }
    if (i < s->nfr && off + len == s->fr[i].off) {
        s->fr[i].off = off;
        s->fr[i].len += len;
        return;
    }
    if (s->nfr == s->cfr) {
        uint32_t cap = s->cfr ? s->cfr * 2 : 64;
        pool_range *ranges = realloc(s->fr, cap * sizeof(*ranges));
        if (!ranges) return;  /* harmless hole until the block empties */
        s->fr = ranges;
        s->cfr = cap;
    }
    memmove(s->fr + i + 1, s->fr + i, (s->nfr - i) * sizeof(*s->fr));
    s->fr[i] = (pool_range){off, len};
    ++s->nfr;
}

/* The Private pool (Vermilion): device-local buffers up to NVMTL_PPOOL_MAX (Private buffers and the VRAM copy of a
   Managed one: nvmtl_vk_buffer_create with host_visible 0) share blocks of NVMTL_PPOOL_BLOCK, as Shared buffers share
   the system-RAM pool. Larger ones keep their own memory (and res3's stable address from 1 MiB). */
#define NVMTL_PPOOL_MAX   (256u << 10)
#define NVMTL_PPOOL_BLOCK (4u << 20)
enum { NVMTL_POOL_SYS = 0, NVMTL_POOL_BAR1 = 1, NVMTL_POOL_PRIVATE = 2 };
static inline int nvmtl_pool_private_fits(size_t size, int host_visible) { return !host_visible && size && size <= NVMTL_PPOOL_MAX; }

/* b169 reports policy and the largest high-pool extent in a single read.
 * Unknown formats, process names and missing counters leave allocation to the
 * original dedicated path. No physical placement is inferred from the PCI ID. */
static inline int nvmtl_pool_placement_qualified(const char *report, const char *process, size_t bytes)
{
    if (!report || !process || !*process || !bytes) return 0;
    char names[128];
    int mode = 0, selftest = 0, broken = 1, end = 0;
    if (sscanf(report, "mode=%d procs=%127s selftest=%d broken=%d%n", &mode, names, &selftest, &broken, &end) != 4 ||
        mode != 1 || selftest != 1 || broken != 0 || strncmp(report + end, "\npool [", 7) != 0) return 0;
    int listed = 0;
    size_t length = strlen(process);
    for (const char *name = names; *name;) {
        size_t n = strcspn(name, ",");
        if (n == length && !memcmp(name, process, n)) { listed = 1; break; }
        name += n;
        if (*name) ++name;
    }
    const char *pool = report + end + 1;
    const char *largest = strstr(pool, ", largest ");
    if (!listed || !largest || (size_t)(largest - pool) >= strcspn(pool, "\n")) return 0;
    unsigned long long mib = 0;
    int consumed = 0;
    largest += sizeof(", largest ") - 1;
    if (*largest < '0' || *largest > '9' || sscanf(largest, "%llu MiB%n", &mib, &consumed) != 1 || !consumed) return 0;
    return mib >= ((uint64_t)bytes - 1) / (1u << 20) + 1;
}

/* A released Private range waits here until the GPU completed every submission made before its release (seq = the last
   submission then): the guarantee the kext gave a dedicated BO, whose free it defers until the client's work retired. */
typedef struct { void *blk; size_t off, len; uint64_t seq; void *buffer; } nvmtl_held_range;
typedef struct { nvmtl_held_range *q; uint32_t head, n, cap; } nvmtl_range_fifo;

/* Reserve before exposing the buffer so destruction needs no allocation. */
static inline int nvmtl_fifo_reserve(nvmtl_range_fifo *f, uint32_t need)
{
    if (need <= f->cap) return 0;
    uint32_t cap = f->cap ? f->cap : 64;
    while (cap < need && cap <= UINT32_MAX / 2) cap *= 2;
    if (cap < need) return -1;
    nvmtl_held_range *q = realloc(f->q, (size_t)cap * sizeof(*q));
    if (!q) return -1;
    f->q = q;
    f->cap = cap;
    return 0;
}

/* Called with one slot reserved for every live private lease, including this one. */
static inline void nvmtl_fifo_append_reserved(nvmtl_range_fifo *f, nvmtl_held_range r)
{
    if (f->n == f->cap && f->head) {
        f->n -= f->head;
        memmove(f->q, f->q + f->head, f->n * sizeof(*f->q));
        f->head = 0;
    }
    f->q[f->n++] = r;
}
/* The oldest held range once the GPU completed submission `done`: 1 and *out, else 0. */
static inline int nvmtl_fifo_pop_ready(nvmtl_range_fifo *f, uint64_t done, nvmtl_held_range *out)
{
    if (f->head == f->n || f->q[f->head].seq > done) return 0;
    *out = f->q[f->head++];
    if (f->head == f->n) f->head = f->n = 0;
    return 1;
}
static inline uint32_t nvmtl_fifo_len(const nvmtl_range_fifo *f) { return f->n - f->head; }
// A completed release may go directly back to the allocator only when it
// cannot pass an older pending release. The caller holds the pool lock.
static inline int nvmtl_fifo_must_defer(const nvmtl_range_fifo *f, uint64_t submitted, uint64_t completed)
{
    return f->head != f->n || submitted > completed;
}
#endif
