# RX 7800 XT graphics and build verification, December 2, 2026

Machine: 16 GiB RX 7800 XT, PCI `1002:747e`, x86_64 macOS 26.7.3 (25G342). The desktop ran build 167 and the November 27 Metal plugin. Candidate tests loaded a signed release bundle in a separate process using the same accelerator. Core Image also caused macOS to map its installed plugin; the probe checks the candidate device class and reads actual destination pixels. No EFI, AuxKC or desktop driver was replaced.

## Metal changes

| Path | Original result | Candidate result |
|---|---|---|
| CPU transfer of a 64×64×64 R8 volume | Each upload and readback waited for 64 GPU submissions. A one-plane read with the convenience selector returned the wrong Z plane. | Each direction waited once. The nonzero-Z read matches Apple M5 Pro. A pitched 257×193×177 volume also passes, including the final partial batch, unchanged CPU padding and subregions of mip 1. |
| Whole-texture blit | 32/132 destination subresources matched; the old method copied only level zero of the first slice. | 132/132 match on the RX 7800 XT and Apple reference, including both directions of a size mismatch, cube arrays, views and 3D textures. |
| Core Image drawables | The red/blue orientation probe failed for a real CAMetalLayer drawable; the plugin also lost drawable metadata on views and wrappers. | The offscreen texture and drawable each match their own Apple reference. The ordinary texture retains its original orientation. |
| Residency sets | Queue and command-buffer methods did not retain the set. The lifetime check stopped before submitting an expired GPU address. | Committed membership, queue/command attachment and explicit residency requests keep allocations alive and pinned through the GPU work. Direct and queue-attached cases returned all 64 expected words. Removing a member during an event wait kept its pin until completion. |

The volume A/B used four fresh processes in A/B/B/A order with the same padded layout, 12 timed repetitions per process after two warm-ups, and a byte comparison on each round trip. The per-process wait counter measured submissions. Across the 24 warm samples per version, median upload latency was 2.356 ms before and 0.164 ms after; readback was 3.049 ms before and 0.116 ms after. These timings measure synchronous CPU texture transfers. The candidate caps multi-plane staging at 8 MiB or a single larger plane and can shrink a batch if staging allocation fails.

The combined release passed three consecutive rounds of all eight plugin suites: volume transfers, whole-texture blits, Core Image metadata and orientation, residency lifetimes, multisample refusal, legal transfers/resolve, stencil export and buffer initialization. At the end of testing, display transaction failures, surface GPU timeouts and page-flip timeouts were zero. The [hardware test runner](../../scripts/test/metal.sh) also runs the format-compatibility host checks.

## Reference review and experiments

| Source | Decision for Navi 32 |
|---|---|
| [Garnet b66fab7](https://github.com/InSnh-Gd/Garnet/commit/b66fab768b6547cfc6fb56df5a088f45b88facdf) | RDNA 4 driver; its authors list the 16 GiB RX 9060 XT as hardware-verified. Its host-image-copy and indirect-command paths warranted separate capability checks below. |
| [januory NVIDIA fork cbc9778](https://github.com/januory/nvidia-macos-driver/commit/cbc97783736e5e40747dd8597d64c8fd552c9cfb) | Adapted the whole-texture blit fix and added matching starting mip levels for differently sized source and destination textures. |
| [nullarc 2d6597f](https://github.com/luuumi-dev/nullarc/commit/2d6597fe58bab7e6f39926acc4af1890bbc040d3) | Adapted drawable metadata handling and checked its effect with an asymmetric Core Image render. |
| [Vermilion 9f138ed](https://github.com/leolivm/vermilion/commit/9f138ed265c7c6e2bee3f239e72534fa3d1e7482) | The November 30 change corrects the shader validator prerequisites. Updated this fork's install and translator guides after checking its wrapper call path. |
| [XTX private buffer pool](https://github.com/ownback/vermilion-xtx/pull/29) | Experimental branch `navi32-small-buffer-pool-dec02`, commit `5a10417`. For 384 Managed and 384 Private buffers the allocation median fell from 16.02 to 0.47 ms. The residency tests uncovered a separate real lifetime defect which was fixed on the port branch. General pool retirement, including indirectly referenced allocations and in-flight work, still needs qualification before default rollout. |
| [RedNavi dev 6f76830](https://github.com/Helemen7/RedNavi/commit/6f76830fbf81) | One-job graphics submission and recovery are references for queue behavior, not a commit to copy into the current Vermilion ABI. Its separate multimonitor branch adds Linux trace collection. |
| [RX4Darwin next 7b78962](https://github.com/RX4Darwin/AMDRadeonRDNA4.kext/commit/7b78962f399a) | AppleVPA JPEG decode on RDNA 4 is a useful model for media integration. Adopting it on Navi 32 needs a qualified JPEG engine and user-client contract. |
| [metal2vulkan d8735b7](https://github.com/steelbrain/metal2vulkan/commit/d8735b75f08b) | Recent address-carry and managed texture-over-buffer work targets a different translator architecture; preserve the existing AIR regressions when evaluating it. |

### What Garnet's fast paths can use on this card

The installed RADV reported Vulkan 1.4.363 with `VK_EXT_host_image_copy`, `VK_KHR_unified_image_layouts` and `VK_EXT_device_generated_commands` features enabled. Dynamic pipeline binding for generated commands reported stage mask `0x20` (compute). That distinction matters when evaluating [Garnet's ICB work](https://github.com/InSnh-Gd/Garnet/commit/af52113). Three upstream CPU contract suites passed locally, including its RADV v0.2.1 checks.

The PCI BAR aperture reported by the live driver is 1 GiB. RADV exposes a 256 MiB host-visible, device-local heap. [Garnet's host-image-copy change](https://github.com/InSnh-Gd/Garnet/commit/7490a74e7b4a502e70277a9c0010fda6ff6f1fc1) requires its Full-BAR mode. A separate temporary-image experiment on the 7800 XT used optimal RGBA8 images and checked the opposite side of each transfer on the GPU. All 880 byte comparisons across four processes passed. With the queue idle, 4 KiB host writes/reads took roughly 2/3 µs, and 64 KiB took 10–12/22–26 µs. The synchronous staging controls took 33–47 µs at 4 KiB and 35–44 µs at 64 KiB. The production plugin continues to use staging. A future small-transfer path needs synchronization with earlier GPU users, compatible memory types for each image, and budget tests under contention.

## Source layout, build and deployment

The boot kext's 48 captured display plans now live in [plans](../../src/vermilion-boot/plans). The generators, includes and host suites use that location. With the build number held at 167 during the move, the x86_64 executable compared byte for byte with the old layout. Build 168 identifies the reorganized sources. The new [paired build](../../scripts/build/kexts.py) keeps the component entry points; with the same input versions it reproduced the original Boot and Accel bundles for both boards. The accelerator linked against all 978 imports using symbol lists from the target's kernel collections. OpenCore preflight passed for Boot; three private imports absent from the ordinary KPI export lists remain informational for this OpenCore-injected component. Build 168 has not been booted on the target.

The [Navi 32 install guide](../../docs/NAVI32-INSTALL.md) covers isolated staging, installation and rollback. On the target, the installer upgraded a copy of the provisioned bundle in a temporary directory, recognized an identical retry, passed a hardware blit test from the updated path and restored the original binary and signature. The staged release reuses the November 27 translator, decoder libraries and AIR runtime. Building the kexts or staging the Metal plugin does not install either.
