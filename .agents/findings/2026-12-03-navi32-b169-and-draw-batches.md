# RX 7800 XT large allocations, texture row pitch and draw batches

## Installed boot driver

The 16 GiB RX 7800 XT on macOS 26.7.3 (25G342) booted b169 from external OpenCore. Both EFI loaders and the enabled b167 kext matched the board distribution before the change. The owner identified the boot medium and confirmed physical recovery. Only the executable in VermilionBoot.kext changed. The previous bundle is saved on the external EFI under `EFI/Navi32-Recovery/b167-before-b169/VermilionBoot.kext` and on the Data volume at `~/vermilion-rollback/navi32-b167-before-b169/VermilionBoot.kext`. Both backup binaries and property lists were verified. The b167 executable SHA-256 is `4470dbd80bcb5ed537fddb364f35150193528523084bd5b14addbf899c1d23af`.

Readback after remount and a clean rebuild from the integrated source both produced b169 SHA-256 `bdaef9267ab26da3313359e6721f0d9f358ba7934b0b6543276bff4968aa0ca5`. IORegistry reported build 169. The daemon observed a cold GPU, the accelerated desktop passed its 120-second watch and the boot flag was rearmed. VRAM self-test was 1. After the offline workloads, a second restart again passed the full desktop watch and rearmed the boot flag. A fresh process repeated the 1 GiB check on that boot, including eight readback windows and a measured 1,024 MiB rise in high-pool usage. The installed system Metal executable remained the November 27 build throughout these tests.

## Large private Metal buffers

b169 sizes each CP DMA fill to the packet capacity of its IB slot, waits for the selected queue's fence, and serializes queue readoption with active clears. A fresh process used an ordinary private Metal buffer for each size. It filled the whole buffer with a pattern and checked 64-byte windows at each end and around every 306,446,336-byte chunk boundary. Small markers inside each window distinguish misaddressed copies. Pool occupancy was sampled while each allocation was held and after process exit. The packet-builder host suite passed 683/683 checks.

| Requested | High-pool increase while held | Verified windows | High-pool use after exit |
|---:|---:|---:|---:|
| 64 MiB | 64 MiB | 2 | 85 MiB |
| 384 MiB | 384 MiB | 4 | 85 MiB |
| 640 MiB | 640 MiB | 6 | 85 MiB |
| 1,024 MiB | 1,024 MiB | 8 | 85 MiB |

A further 640 MiB allocation passed all six boundary checks during an eight-second copy benchmark holding two 384 MiB buffers. The copy workload completed 2,094 frames with zero GPU errors. High-pool usage returned to 85 MiB after both processes exited.

The high pool started at 85 MiB. All four runs had zero clear failures, placement fallbacks and quarantined ranges. Display transaction failures, surface GPU wait timeouts and page-flip timeouts stayed at zero through the offline suites. These measurements establish allocation and retirement across multiple slots. The exact size and caller of a failure in the earlier b167 Geekbench snapshots remain unknown. See the [old counters and score controls](2026-12-03-navi32-placement-and-submit.md).

## Geekbench on the second boot

Geekbench 7.1.0 completed all 11 Metal workloads with the installed November 27 plugin and the qualified worker in the local-VRAM list. The CLI exited successfully, returned 85,249 and supplied the public [Geekbench result](https://browser.geekbench.com/v7/gpu/462455). The result page returned HTTP 403 to our automated reader. The monitor observed completion after approximately 175 seconds with four-second polling.

Across the run, 1,606 successful clears covered approximately 4,640 MiB. The cumulative integer-microsecond averages bound successful clear time at 0.232–0.235 seconds. Clear failures, system-memory fallbacks, quarantined ranges, display transaction failures, surface waits timing out and page-flip timeouts all stayed at zero. High-pool use was 87 MiB before and 84 MiB after the run. The earlier clean b167 run with the same system plugin scored 82,291 and added one failed clear, one fallback and one quarantined range. This single b169 score is insufficient to estimate a repeatable Geekbench speedup.

## CPU texture transfers

The installed plugin silently dropped one-row reads and writes when the caller passed a zero row pitch. The original 14 cases failed on the RX 7800 XT, passed on Apple M5 Pro with Metal validation, and passed on the first RX candidate in three separate processes. The release passed 18/18 including RGB10A2 and a two-texel-wide BC1 mip. Tests cross-check explicit and zero pitches through both Metal API selectors on 1D, 2D, arrays, cube and one 3D depth plane. The transfer infers the packed pitch for one row of texels or blocks and one depth plane. [Apple texture transfer API](https://developer.apple.com/documentation/metal/mtltexture/replace%28region%3Amipmaplevel%3Aslice%3Awithbytes%3Abytesperrow%3Abytesperimage%3A%29)

## Draw submission

A and B used the same b169 boot, translator and Metal benchmark. Both included the texture correction. B shared one immutable descriptor set when shader reflection proves a stage reads no resources from its regular stage set. Populated stage sets and dynamic offsets are preserved for subsequent draws. Vulkan permits undefined descriptors in bindings the shaders do not statically use. [Vulkan descriptor allocation](https://docs.vulkan.org/refpages/latest/refpages/source/vkAllocateDescriptorSets.html)

Each of four A/B/B/A processes rendered 1,536 vertices and 256 pixels per frame, split among 1, 16, 64 or 256 draws. There were eight warm-ups and 65 measurements per draw count. A separately fenced copy checked every pixel after the timed interval. Each process verified 292 frames.

| Draws per frame | A CPU encode, µs, two run medians | B CPU encode, µs, two run medians |
|---:|---:|---:|
| 1 | 17.2, 17.2 | 17.7, 17.5 |
| 16 | 39.2, 39.2 | 30.1, 29.9 |
| 64 | 112.4, 112.7 | 70.0, 69.2 |
| 256 | 404.5, 406.0 | 229.3, 226.0 |

With 256 draws, the end-to-end medians were 578–584 µs for A and 311–315 µs for B. A four-second A/B/B/A using the exact signed release measured a small waited-submit median of 73/75 µs for A and 72/70 µs for B. The render and compute GPU medians were respectively 86 µs and 87 µs for both builds. Private-buffer bandwidth was 212.3 GB/s in all four runs. These are workload-specific changes to CPU submission cost.

The full Metal regression suite passed on the exact signed release. Two queues held four committed command buffers behind a shared event while alternating empty and populated shader stages with dynamic offsets. All 512 pixels matched. The row-pitch, whole-texture and 3D copies, MSAA, drawable, stencil and residency tests also passed. Core Image loaded the installed class as well as the candidate during the drawable test. The harness checks the selected device class image and the rendered pixels. The system bundle was not exchanged for these measurements.

## Upstream follow-up

The local Garnet reference advanced 53 commits to `2ae2efa`. Its distinction between individual fence completion and a contiguous retirement watermark is relevant to future multi-queue work. Its IOSurface consumer tests check writeback under changing ownership. The RDNA4 full-BAR implementation and Navi 32's 1 GiB aperture require different placement decisions. RX4Darwin's JPEG timing separates submission, hardware execution, writeback and end-to-end cost, a useful method for a future HEVC test on this board. [Garnet queue changes](https://github.com/InSnh-Gd/Garnet/commit/71b70e6badba28d30c5152a4876071a9328daae7) · [Garnet surface changes](https://github.com/InSnh-Gd/Garnet/commit/3bc69f4d02965c0aeb9ad61db84821dd59c0bf0f) · [RX4Darwin timings](https://github.com/RX4Darwin/AMDRadeonRDNA4.kext/commit/008f9bed0f2c869d108eb898b7add225a44ebed1)
