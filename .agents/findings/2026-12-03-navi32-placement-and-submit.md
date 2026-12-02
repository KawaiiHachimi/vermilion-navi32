# RX 7800 XT placement and submit costs, December 2–3, 2026

## What changed on the machine

The RX 7800 XT (16 GiB, 1 GiB BAR aperture) ran macOS 26.7.3 (25G342) and VermilionBoot b167. Its existing `phxboot-bovram` file already included the Geekbench worker. Early Navi 32 bring-up qualified and armed the VRAM pool after queue adoption. Later the daemon requested the same self-test again. The test refuses an active pool because it needs an unused range. b167 recorded that refusal as its last test result. Thus mode was 1 but self-test was −1, and the allocator's actual eligibility check returned false. The late daemon also exited before applying the configured client names. Five boot log entries showed this pattern.

The corrected daemon reuses a successful test from the current boot, tests an unqualified pool only when idle, and verifies the configured names and mode by reading them back. The file format and list validation are unchanged. The original script was backed up before installing the change. The daemon mock passed 276 scenarios, including the two new active-pool cases. The display-power tests passed 159. The machine returned to an accelerated desktop after a macOS restart, with self-test 1 and the owner's original process list active.

## Geekbench Metal

Geekbench 7.1.0, Metal platform 0/device 0. All six runs completed all 11 workloads. Publication to Geekbench Browser was authorized. The boot kext, accelerator, RADV and translator stayed the same. The two plugin versions were the installed November 27 release (A) and the December 3 candidate (B).

| Run | VRAM placement for Geekbench | Plugin | GPU score | CLI wall time |
|---|---|---|---:|---:|
| Before daemon correction | Ineffective, self-test −1 | A | [24,985](https://browser.geekbench.com/v7/gpu/461983) | 232.71 s |
| After restart with corrected daemon | Qualified, worker included | A | [82,291](https://browser.geekbench.com/v7/gpu/462032) | 175.22 s |
| Same boot, placement control | Worker temporarily omitted, self-test still 1 | A | [25,105](https://browser.geekbench.com/v7/gpu/462046) | 233.63 s |
| Worker restored | Qualified | B | [82,686](https://browser.geekbench.com/v7/gpu/462066) | 173.24 s |
| Repeat | Qualified | B | [67,018](https://browser.geekbench.com/v7/gpu/462071) | 188.32 s |
| Original plugin restored | Qualified | A | [68,381](https://browser.geekbench.com/v7/gpu/462080) | 189.43 s |

With the same boot and plugin, changing only Geekbench's placement eligibility changed the score from 82,291 to 25,105. Placement improves this workload substantially. The spread within the qualified runs exceeds the difference between plugin builds. This test does not support an overall Geekbench score improvement for B. CLI wall time includes setup and result upload.

## Offline experiments

A sampled 16×16 waited draw spent about 6 µs of its original 73 µs median round trip on the GPU. CPU samples included descriptor allocation, updates and address-table construction. Before the first resource bind the plugin generated a complete dummy descriptor snapshot, including an address page even when the shader declared no resources. Applying the existing shader binding mask to this case avoids that work; the unreflected case keeps the conservative full mask. Reducing the initial descriptor allocation batch on its own gave little benefit after the boot fix and was discarded.

In the final offline A/B/B/A, A was the December 2 staged bundle and B was the December 3 staged release. Both used the same `metalbench` process and qualified placement. Each number below is the median within one four-second run.

| Workload | A runs | B runs |
|---|---|---|
| Waited 16×16 submit, wall latency | 122, 133 µs | 80, 73 µs |
| Same submit, wall p99 | 153, 160 µs | 101, 100 µs |
| Render 1280×720, 64 iterations, GPU time | 84, 85 µs | 84, 85 µs |
| Compute 1280×720, 64 iterations, GPU time | 86, 86 µs | 86, 86 µs |
| Two 64 MiB private buffers, GPU-time bandwidth | 212.3, 212.3 GB/s | 212.3, 212.3 GB/s |

All workloads reported zero command-buffer errors. Eight release API regressions passed, and a separate check alternated resource-free draws with per-draw constants over 1, 4, 16 and 64 draws, verifying every output pixel. The digest-formatting change also retained the original shader cache filenames. In 16 alternating fresh processes, 20,000 warm Metal function-specialization calls took a median 220.77 → 202.14 ms for one worker, and 70.25 → 65.04 ms with four workers (the latter ranges overlapped). All GPU outputs matched. The [qualification plan](../../docs/NAVI32-PERFORMANCE.md) gives the repeatable entry point.

## Stability findings and next gate

After the first qualified run the VRAM clear-failure, system-memory fallback and quarantined-range counters each increased by one. They reached four after the final control; the pool stayed qualified (`broken=0`) and reported zero no-space failures. Outstanding pool usage grew across the runs. The surface GPU wait timeout counter reached ten, increasing under both B and restored A. Display transaction failures and page-flip timeouts remained zero. The observed slowdown in later runs has not been attributed to a single cause.

The saved snapshots immediately before and after the first qualified A run give a narrower timing measurement. Run `python3 tools/validation/vram_clear_delta.py after-boot-vram.txt after-gb-vram.txt` on those files. The counter rose from 1,662 to 3,267 successful clears, approximately 4,093 MiB. From the truncated cumulative means of 2,662 and 1,423 µs, the corresponding increase in summed successful clear time was **0.223–0.228 s** during the 175.22 s run, assuming quiescent reads. This includes time waiting for the clear lock. Failed calls, fallback memory traffic and subsequent workloads have separate costs. High-pool occupancy rose 103 to 638 MiB while `allocs − frees` fell 210 to 202. The pool still had 13,470 MiB contiguous free. The 535 MiB occupancy difference includes all live allocations and cannot identify a quarantined allocation's size or owner.

The one-second workload watcher joined B1 partway through Face Tracking. Across the nine subsequent complete intervals, B2 took approximately 10 s more than B1. Super Resolution accounted for about 4 s, Photo Filter and Feature Matching about 2 s each. The timing is spread across several workloads. b167's failed-clear counter does not record the Metal client, allocation size, failure stage or failed wait duration. For future ordinary runs, save `sysctl kern.bootsessionuuid kern.boottime debug.phxbo_vram_stat` at both boundaries. The parser compares boot session IDs without printing them. Older captures use the wall-clock boot time as a weaker check, since it can shift during the same boot.

Review found a deterministic encoding limit consistent with the large-allocation symptom. A 256 KiB clear IB slot holds 65,536 dwords, enough for 9,362 seven-dword packets or 306,474,432 bytes of fill. b167 tries up to 1 GiB per slot. Failure to encode a large fill takes the fallback path and the caller conservatively quarantines the range. The counters do not identify which specific allocation failed. The separate experimental branch `navi32-vram-clear-b169` limits each chunk to 306,446,336 bytes (64 KiB aligned), checks the selected queue's fence and prevents slot reuse after a timeout. GFX/MEC queues cannot be reseeded during that wait. Its packet builder passed 683 host checks including multi-slot sequences; the x86_64 boot bundle built and passed OpenCore preflight against the target KC. It has not booted on this card. A physical test needs a verified active EFI and recovery path. Repeat the qualified benchmark with counters around each run before considering a release. The temporary Metal installation was rolled back to the original signed bundle.

After the pressure tests, a second restart freed the four quarantined ranges and independently repeated the boot check. The target returned via SSH to the accelerated desktop, the daemon reapplied the owner's list, and a fresh Metal process verified 4,096/4,096 compute outputs. At this checkpoint the VRAM clear failures, fallbacks, quarantined ranges, display transaction failures, surface wait timeouts and page-flip timeouts were all zero. The installed Metal executable hash matched the original. The new daemon remains in place; no EFI or AuxKC file was changed.
