# RX 7800 XT performance qualification

Use the same physical RX 7800 XT and the same workload to measure a driver change. Compare the installed plugin with a separately staged candidate first. Change boot configuration and plugin versions in separate experiments.

The [resource roadmap](NAVI32-RESOURCE-ROADMAP.md) sets the P0–P6 gates. The [b170 P0 hardware record](../.agents/findings/2026-12-03-navi32-resource-p0.md) gives the initial same-card measurements.

## Cycle 1 — qualify the baseline

1. Record macOS and benchmark versions, loaded boot build, plugin executable SHA-256 and the available Metal device. Record `debug.phxbo_vram`, `debug.phxbo_vram_selftest`, `debug.phxbo_vram_proc` and `debug.phxbo_vram_stat`. Mode 1 alone does not qualify allocations. The self-test must read 1, the client process must be in the configured list, and the pool must report no broken clears.
2. Run the [Metal regression suite](../scripts/test/metal.sh) and record display transaction failures, GPU wait timeouts and page-flip timeouts before and after measurement. Check that a reboot returns to a working accelerated desktop before starting a timed run.
3. Run Geekbench 7.1.0 Metal on device 0 when identified as the RX 7800 XT. Record the score and result URL for each complete run. The free edition uploads machine information; use the offline harness when publication is unwanted. Keep result claim keys private.
4. Attribute changes in workload cost with waited submit latency, offscreen render and compute throughput, and private-buffer bandwidth. With the driver repo and CLT on the test host, build the benchmark once and run both executables with the same process name:

```sh
sh scripts/build/metalbench.sh
sh scripts/test/compare-metal.sh /Library/GPUBundles/NVMTLDriver.bundle /path/to/staged/NVMTLDriver.bundle
```

The runner includes a pixel-checked draw batch with 1, 16, 64 and 256 draws per frame. It measures each workload in A/B/B/A order and reports wall and GPU distributions. Use an idle desktop. Keep display mode, other GPU clients, power settings and placement fixed. If p99 or a control workload moves between repeats, extend the run before attributing the difference.

## Cycle 2 — address measured costs

| Priority | Experiment | Promotion criterion |
|---|---|---|
| 1 | Bring-up must preserve the VRAM self-test passed earlier in the same boot and honor the owner's existing client list. | Reboot with the source-matched daemon, confirm the new boot time, actual self-test and active process list. Re-run the same installed driver and benchmark, check pool counters and desktop health. |
| 2 | Reduce CPU work per submit. Start with descriptor allocations and snapshot writes on draws without bound resources, identified by process sampling. | Compare against the same staged source baseline. Include a multi-draw control, pipeline changes, pixel checks and compute output. Report median and tail latency separately. |
| 3 | Reduce repeated shader specialization work. | Check byte-identical cache keys and outputs over multiple function constants; measure single- and multi-worker runs. Report shader setup latency separately from GPU scores. |
| 4 | Qualify texture copies by row width, pitch and total bytes. | Compare narrow rows, padded layouts, compressed blocks and 1080p surfaces. Keep candidates with inconsistent controls experimental. |
| 5 | Investigate device-local heaps, small-buffer pooling and host-image copies. | Verify retention, indirect references, buffer-texture alias extents/alignment and memory budgets under concurrent activity. Check the largest BAR-accessible allocation and the staging fallback on this board. |

For large allocations on b169 or newer, compile [large-private-buffer.m](../tools/validation/large-private-buffer.m) as described in its header and run 64, 384, 640 and 1024 MiB in separate processes. Record the high-pool increase while the allocation is held, usage after exit and the three failure counters. The [hardware record](../.agents/findings/2026-12-03-navi32-b169-and-draw-batches.md) gives the measured reference.

## Cycle 3 — release decision

Run the full API regressions against the exact signed release bundle. For application-level A/B, verify the selected plugin hash for each run, keep the previous complete bundle, and restore it after a temporary benchmark. Use matched before/after controls to separate reboot, memory placement and shader changes. Reserve EFI or AuxKC replacement for a measured kernel change that needs a boot. Keep a known boot path and a rollback copy of every changed file. Capture unresolved regressions and the next experiment in the dated findings.

## Same-board Linux/macOS Vulkan reference

Run the same source revision of `vkbench` on the physical RX 7800 XT under each OS. The runner selects vendor/device `1002:747e`, refuses missing or ambiguous matches, and requires the executable to confirm its selected PCI ID before submitting work. On macOS keep its executable name `vkbench` in the existing VRAM placement list. On Linux use the system Mesa RADV loader configuration. The `info` subcommand prints the selected GPU and driver; it does not create a GPU queue.

```sh
# Build on either OS. On macOS set VULKAN_HEADERS to the Vulkan include directory.
# Linux uses the system headers and cc by default, or VULKAN_HEADERS and CC.
sh scripts/build/vkbench.sh

# Run separately on each OS, retaining the stdout logs.
VKBENCH_SECONDS=4 VKBENCH_ROUNDS=3 sh scripts/test/baseline-vulkan.sh ./build/vkbench
```

Record clocks, power settings, display mode, kernel/driver versions and other GPU activity with each capture. Compare the median GPU times for the same 720p Mandelbrot dispatches (64 and 2,000 iterations), GPU bandwidth for the same 64/256 MiB stream buffers and median/p99 end-to-end latency for the same 16×16 waited compute dispatch. Vulkan success codes in this timing probe cover command completion. Keep independent pixel and numerical correctness tests alongside the timings. Offscreen graphics throughput and physical display pacing require separate matched workloads. Use same-card Linux observations before reporting any native-performance percentage.
