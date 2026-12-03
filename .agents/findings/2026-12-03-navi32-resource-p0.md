# RX 7800 XT P0 resource qualification

The first milestone in the [resource plan](../../docs/NAVI32-RESOURCE-ROADMAP.md) ran on a 16 GiB RX 7800 XT, macOS 26.7.3, with a 1 GiB BAR0. Baseline source was 4d6ae619, implementation started on c425b2a, and Garnet's comparison stayed pinned to 2ae2efa8. Newer upstream work is reviewed separately in the [December 3 update](2026-12-03-upstream-review.md).

## Boot, backing and pressure

The external OpenCore loader, enabled entry and b169 executable matched the known boot medium. Only the VermilionBoot executable was replaced. After remount, its SHA-256 was `05075ef87a4835389623fd22c486791e692344c4f4356d28e5cca0e01b3f22bc`, also reproduced from the integrated source. Build 170 booted, passed the 120 s accelerated-desktop watchdog, rearmed the boot flag, and reported VRAM self-test 1. The b169 rollback bundle is on the ESP at `EFI/Navi32-Recovery/b169-before-b170/VermilionBoot.kext` and on Data at `~/vermilion-rollback/navi32-b169-before-b170/VermilionBoot.kext`. Its executable SHA-256 is `bdaef9267ab26da3313359e6721f0d9f358ba7934b0b6543276bff4968aa0ca5`. A fresh 1 GiB private allocation passed eight boundary readbacks and the observed local-pool increase was 1 GiB.

The legacy 192-byte QueryInfo stayed compatible. The physical BO report observed 672 MiB of visible and 15,248 MiB of high-pool capacity. The 6 GiB high limit is a per-session admission quota. In the qualified session two 128 KiB VRAM requests landed in visible and high VRAM respectively. In an unqualified session they consumed 256 KiB of system backing reported to legacy clients as VRAM. Both sessions accounted for GTT/imports and returned to their initial usage after release. The [report definitions](../../docs/NAVI32-BO-MEMORY.md) distinguish session sums, global pool space and largest free extent.

The installed older ICD reported zero heapUsage even while holding 16 MiB on each Vulkan heap. The corrected ICD reported a 16 MiB increase per heap and returned to each initial value on release. Both WSI and headless builds passed with and without physical-budget reporting in qualified and ordinary clients. With `RADV_NAVI32_PHYSICAL_BUDGET=1`, another process holding 16 MiB of visible VRAM lowered the visible budget from 658,640,896 to 641,863,680 bytes. Its release restored the initial budget, while the observing session's usage stayed constant. The new physical budget clamps remaining room; it does not raise allocation quotas or change a BO's legacy domain.

## Automatic Metal heaps

On the old driver a fragmented 512 KiB heap reported 256 KiB available with only a 64 KiB contiguous hole and accepted a 128 KiB request. Under contention it accepted ten 64 KiB charges for eight slots. An oversized depth texture also succeeded through the dedicated fallback. The corrected driver reserved an aligned range for both placed and dedicated resources, rejected those requests without changing usage, and recovered its full capacity on release. Normal buffer and texture allocation, four-sample MSAA, four-layer depth, and nonzero placement offsets were tested separately. Automatic resource offsets report zero. M5 Pro with Metal validation supplied the API reference. A diagnostic build also passed with physical heap backing explicitly disabled.

## Small-buffer experiment

Use `NAVI32_SMALL_BUFFER_POOL=1 sh scripts/build/plugin.sh --stage-bundle TEMPLATE.bundle NEW.bundle` for the opt-in release. The ordinary release leaves it off. A release constructor clears diagnostic environment knobs, so passing a runtime option to an otherwise unmodified release had initially compared two disabled runs. The reported measurements use two signed binaries, explicit route counters and the same process name, headless ICD and placement settings. Each candidate checks the card and the physical-pool eligibility before opening new slabs. Physical backing is verified by kernel observations; logical slab reservations alone cannot prove it.

Three rounds per process, in off/on/on/off/on/off order, yielded nine measured batches per variant. Each batch created 384 Managed 96-byte buffers with initial writes and 384 Private 128-byte buffers.

| Median per batch | Pool off | Qualified pool on |
|---|---:|---:|
| Allocation including Managed writes | 44.575 ms | 0.364 ms |
| Through verified GPU readback | 47.596 ms | 2.432 ms |

All 768 eligible allocations used a single 4 MiB slab, with 3 MiB occupied after alignment and no fallback. In separate runs after trimming empty slabs, the kernel high pool grew by 46–48 MiB and 736–768 allocations for the original policy, versus exactly 4 MiB and one allocation for the pooled policy. The enabled release declined pooling in an ineligible process. Trimming retained no empty slab after all work retired.

Both signed variants passed the production Metal suite, including independent adjacent content, nonzero-offset texture aliases, two queues and four outstanding command buffers. Eight rounds cycling 128 buffers across the size threshold verified 12,288 sampled bytes per process. With two 384 MiB copy buffers held, two additional processes each passed the same churn and trim checks; all pending leases reached zero. The background workload completed 3,525 frames in 18.01 s with zero GPU errors and high-pool use returned from 844 to the original 76 MiB. No new clear failures, fallbacks, quarantines, display transaction failures or display timeouts were observed during that qualification. An independent odd-byte Metal blit-fill limitation was identified while developing the guard-buffer test; the checked guard setup uses a known-content copy. Arbitrary-length blit fill remains a follow-up.

The render/compute GPU medians were 85/86 µs for both policies; 64 MiB bandwidth was 213.7 GB/s in all four control runs. The pool's roughly 122× allocation improvement applies to this batch, not to GPU throughput. Generic Metal and the physical-budget override were evaluated in isolated processes. The b170 boot driver was the only system component installed for this milestone.

## Linux comparison

The matched macOS Vulkan runner selected PCI 1002:747e. Across three runs the waited 16×16 compute submission median was 30 µs wall; 720p compute took 80 µs GPU at 64 iterations and 2.369–2.370 ms at 2,000. Read-plus-write bandwidth medians were 215.2 GB/s (64 MiB) and 213.6 GB/s (256 MiB). The same-card Linux run and a matched graphics workload remain outstanding. The [baseline instructions](../../docs/NAVI32-PERFORMANCE.md) build and select the same test on Linux; the 85–90% goals are unmeasured.
