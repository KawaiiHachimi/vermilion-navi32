# RX 7800 XT windowed Vulkan presentation, December 3, 2026

## Scope and delivery

Tested on the 16 GiB RX 7800 XT (`1002:747e`), b169, macOS 26.7.3 (25G342). All application runs selected a private x86_64 RADV WSI ICD. The installed system Metal plugin, its headless ICD, the system WSI ICD and the EFI were kept at the pre-test versions. The qualified app-facing ICD executable SHA-256 is `d34b7dbef77d156c2f57437600bdbcda0eb86120a89a8e2a9d11320998f0bbdc`. The [build and per-app loader instructions](../../docs/BUILD.md#build-and-test-windowed-vulkan-on-navi-32) apply the numbered Mesa series to `f5cb8ee0`. Reapplying the series from that base reproduced the tested source tree.

## What changed

The default path retains a Metal staging buffer for each swapchain image, uses the layer's device, and waits for the asynchronous Metal blit to finish reading before the image can be reused or destroyed. A Vulkan fence covers the preceding image-to-buffer copy. These operations have separate completion points. A host regression on M5 Pro held the Metal read behind a shared event; a zero-time poll returned busy until the event was released.

The [Navi 48 rc6c work](https://github.com/ekremx25/9070XT-9060XT-Hackintosh-macOS/releases/tag/v0.1.0-rc6c) motivated a second path. Its large-surface VRAM sharing requires support from both producer and compositor that b169 does not implement. With `MESA_NAVI32_WSI_DIRECT=1`, Navi32 instead copies the application image once into the **system-memory pages** of its own acquired drawable. Completion of the Vulkan copy precedes publication of those pages to Core Animation. Only matching RX 7800 XT PCI identities, BGRA8 UNORM/sRGB, compatible row layout, alignment and a legal host-memory import qualify. Other formats and incompatible surfaces take the cached staging path. The option affects windowed Vulkan applications selecting this ICD.

The first page-copy prototype matched imports by rotating Vulkan index. In a pair of 4K runs, Core Animation returned just two IOSurfaces for 359 frames. The prototype dropped and imported a mapping on every frame. The measured CPU costs for releasing and importing were each about 1.3 ms per frame. Preferring a ready slot with the same retained surface reduced this to two imports and 357 hits in both runs, with 0.206–0.208 ms of process CPU per frame versus 2.732–2.799 ms in that instrumented prototype.

## Wall-clock and CPU measurements

A used the rebuilt pre-change WSI. B and C used the same final signed ICD, with B using its default staging path and C enabling drawable pages. Each mode ran three times for four seconds at each size, in the order B/A/C/A/C/B/C/B/A, on the same boot and with a qualified `vkwsi` process. The workload clears a BGRA8 window, submits, waits for the rendering fence and presents in IMMEDIATE mode. Screenshot checks ran outside the timing interval. The table reports medians of the three run averages. Process CPU includes all threads of the test process. Present time is wall time inside `vkQueuePresentKHR`.

| Pixels | Path | Process CPU, ms/frame | Present call, ms/frame | Presents/s |
|---|---|---:|---:|---:|
| 1920×1080 | A, original | 1.032 | 0.831 | 120.0 |
| 1920×1080 | B, cached staging | 0.317 | 0.429 | 120.0 |
| 1920×1080 | C, drawable pages | 0.166 | 0.399 | 120.0 |
| 3840×2160 | A, original | 3.247 | 2.899 | 119.4 |
| 3840×2160 | B, cached staging | 0.367 | 1.394 | 119.6 |
| 3840×2160 | C, drawable pages | 0.183 | 1.354 | 119.7 |

The default reduced process CPU by 69% at 1080p and 89% at 4K. The optional page path reduced it by 84% and 94% respectively. Output pacing stayed near 120 presents/s in these runs. One original 4K sample was slower at 106.1 presents/s. Early exploratory samples of the predecessor varied on the original ICD as well. Drawable availability, queue waits and compositor scheduling contribute to elapsed time. The probe measures application submissions, not physical panel refresh or game FPS. The older probe used process CPU time as its FPS denominator and cannot supply comparable wall-clock numbers.

## Correctness and application checks

- Captured the application's own window with ScreenCaptureKit. Each burst used a changing four-quadrant pattern, with 36 interior RGB samples checked against the expected last frame. BGRA8 UNORM and sRGB tests use midtones so an incorrect transfer curve is observable. The probe also reports GPU-visible swapchain dimensions, format, slots used, and mode.
- Recreated a swapchain on the same surface from 640×360 to 1278×718 using `oldSwapchain`. Both modes passed with BGRA8, BGRA8 sRGB, RGBA16Float and RGB10A2. The latter two correctly reported fallback throughout. Their checks cover colors in an SDR window. A separate BGRA8 sRGB 3840×2160 window passed with both paths.
- A private build of Khronos [Vulkan-Tools vkcube](https://github.com/KhronosGroup/Vulkan-Tools/commit/a3993147) used a private Khronos loader and the shipped relative-path ICD manifest. With an AppKit host around the upstream drawing code, the textured cube with depth testing and two frames in flight completed 120/120 in each of FIFO and IMMEDIATE, with both paths. The first and last window captures showed the rendered foreground and its rotation. The opt-in runs used drawable pages; the default runs used staging. The ordinary upstream app bundle also completed the 100-frame smoke on the predecessor build. Cube used its normal process name; the timing table is from `vkwsi`.
- Simultaneous screenshot requests from two centered test windows timed out in ScreenCaptureKit on one exploratory run. Separate window positions and staggered screenshot intervals allowed both clients to validate their independent pixels while their render intervals overlapped.
- On the final release, two Vulkan producers ran together with a 38-second compute workload. The page path presented 3,344 timed frames over 28 seconds; cached staging presented 1,559 over 13 seconds. Both completed their two window pixel checks. Compute completed 110,588 frames with zero GPU errors. The high VRAM pool started and ended at 31 MiB. The pool stayed qualified, with zero clear failures, system-memory fallbacks and quarantined ranges. Display transaction failures and flip timeouts stayed at zero. Five surface GPU wait timeouts had already accrued before this work; the counter stayed at five.
