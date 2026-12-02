# Building Vermilion

All builds are x86_64 and run on macOS with the Command Line Tools (`xcrun clang`). The scripts in
[`../scripts/build`](../scripts/build) take every outside path from the environment and write to `build/`
(`VERMILION_OUT` to change it); none of them knows a user name, host or home directory. Every compile line carries
`-ffile-prefix-map` / `-fdebug-prefix-map` for the checkout and `$HOME`, and each script fails if a binary still names
either (`homecheck` in `scripts/build/lib.sh`).

Dependencies may sit in `deps/`, which git ignores: `deps/MacKernelSDK` (pass it as `MKSDK`), `deps/Vulkan-Headers` and `deps/ffmpeg-lib/prefix`.

| Script | Builds | Needs |
|---|---|---|
| `kexts.py` | `VermilionBoot.kext` and `VermilionAccel.kext` with matching board flags | `MKSDK` and the boot firmware input below |
| `kext.sh` | `VermilionBoot.kext` only | `MKSDK` and the boot firmware input below |
| `accel.sh` | `VermilionAccel.kext` only (ad-hoc signed) | `MKSDK`. Export lists from `linkgate_exports.sh` enable the optional accelerator link check. |
| `plugin.sh` | `NVMTLDriver` (Metal plugin, ad-hoc signed), or a complete staged bundle with `--stage-bundle` | `VULKAN_HEADERS` (Vulkan-Headers include dir) |
| `translator.sh` | `libnvmtl_translate.dylib` (shader translator, x86_64, ad-hoc signed) | Rust 1.87+ (`cargo`) with the `x86_64-apple-darwin` target; network for the first crate fetch (or `CARGO_NET_OFFLINE=true` with a filled cache); `TRANSLATOR_TEST=1` runs the wrapper tests ([`../src/translator/README.md`](../src/translator/README.md)) |
| `radv.sh apply` / `radv.sh` / `radv.sh wsi` | `libvulkan_radeon.dylib` for the Metal plugin; `libvulkan_radeon_wsi.dylib` for windowed Vulkan apps | `MESA_DIR` = Mesa checkout at f5cb8ee0; meson, ninja, glslangValidator, python3 with mako, pyyaml, markupsafe, packaging |
| `ffmpeg.sh` | `libavcodec_phx.61.dylib`, `libavutil_phx.59.dylib` into `FFMPEG_PREFIX` (default `deps/ffmpeg-lib/prefix`) | network for the first clone (FFmpeg n7.1), `VULKAN_HEADERS` |
| `phxdec.sh` | `libphxdec_hevc.dylib` | `FFMPEG_PREFIX` = FFmpeg n7.1 + `patches/ffmpeg` built as shared `libavcodec_phx` / `libavutil_phx` (LGPL, no GPL parts); `VULKAN_HEADERS` |
| `audio.sh` | `VermilionAudio.kext` (a Lilu plugin: DP audio through Apple's AppleGFXHDA) | `MKSDK`; the Lilu SDK from Lilu's DEBUG release (fetched and checked by sha256, or `LILU_SDK`); the same optional link gate as `accel.sh` |
| `tools.sh` | `phxctl`, `mesboot`, `vcn_write_test`, `submit_test`, `phxaudio` | - |
| `metaltest.sh` | `metaltest` (the boot daemon's Metal-device probe, `tools/metaltest/metaltest.m`) | - |

Plugins, dylibs and kexts must be ad-hoc signed (`codesign -fs -`): WindowServer falls back to the firmware
framebuffer with an unsigned plugin. The scripts do it.

## Build the boot and accelerator kexts

```sh
MKSDK=/path/to/MacKernelSDK ASIC=navi32 python3 scripts/build/kexts.py
```

`ASIC=navi32` selects the RX 7800 XT / RX 7700 XT board configuration. The default is `navi31`. Both components use the same `PHX_PIPE_DIG` and `PHX_PIPE_HPD` overrides. The boot kext also accepts `PHX_PIPE_OTG`.

The boot build uses `src/vermilion-boot/phx_c3_image.inc` when present. Otherwise it generates a temporary header from `$PHX_FW/dcn_3_2_0_dmcub.bin`. The firmware directory defaults to `~/gpu/fw/$ASIC`. Completed bundles go to `build/`, or `VERMILION_OUT`. Both builds and any configured link check finish before a paired build updates its outputs.

## Build and test windowed Vulkan on Navi 32

With a clean Mesa checkout at `f5cb8ee032adabef599ae892ec4e42d796b84da9`, apply the patch series once. The named WSI build has its own build directory and output filename. The original no-argument command retains its output name, including when using a legacy `RADV_PLATFORMS` override.

```sh
export MESA_DIR=/path/to/mesa
sh scripts/build/radv.sh apply
sh scripts/build/radv.sh wsi
VULKAN_HEADERS="$MESA_DIR/include" sh scripts/build/vkwsi.sh
```

On the RX 7800 XT, pass the new dylib to the probe directly. The test only captures its own window.

```sh
build/vkwsi "$PWD/build/libvulkan_radeon_wsi.dylib" --size 640x360 --resize 1278x718 --verify
sh scripts/test/compare-wsi.sh /path/to/baseline/libvulkan_radeon_wsi.dylib "$PWD/build/libvulkan_radeon_wsi.dylib" 3840x2160
```

The default staging path caches a Metal buffer per swapchain image and waits for its Metal reader before reusing it. On a compatible BGRA8 UNORM or sRGB drawable, `MESA_NAVI32_WSI_DIRECT=1` requests a Vulkan copy into the drawable's IOSurface pages. The Vulkan and Metal devices must resolve to the same physical PCI device. Other formats and incompatible layouts use staging. A returning drawable can reuse the import held by a ready swapchain slot. Set `MESA_NAVI32_WSI_TRACE=1` to print frame counts, imports and cache hits at swapchain destruction. These switches apply to windowed Vulkan applications; the desktop's existing Metal ICD is separate.

The same build emits `radeon_wsi.x86_64.json` with a relative path to the ICD. Keep the JSON and dylib together. A Vulkan application that uses the Khronos loader can select them for its own process:

```sh
VK_DRIVER_FILES="$PWD/build/radeon_wsi.x86_64.json" /path/to/vulkan-app
```

The [hardware qualification](../.agents/findings/2026-12-03-navi32-window-present.md) includes the grouped workload measurements and the presentation checks. With a configured Mesa WSI checkout, `MESA_DIR=/path/to/mesa python3 scripts/test/wsi-staging.py` tests the Metal reader fence.

## Stage a release Metal plugin

Supply an existing Vermilion-compatible bundle and a new output name. The template can be a copy of a working bundle or the board repository's `PostInstall/GPUBundles/NVMTLDriver.bundle`.

```sh
VULKAN_HEADERS=/path/to/Vulkan-Headers/include \
  sh scripts/build/plugin.sh --stage-bundle /path/to/template/NVMTLDriver.bundle build/staged/NVMTLDriver.bundle
```

On the RX 7800 XT machine, test the staged bundle through a process-local Metal device before upgrading:

```sh
sh scripts/test/metal.sh build/staged/NVMTLDriver.bundle
```

The no-argument build writes the standalone executable to `VERMILION_OUT` for driver development. Staging builds the x86_64 executable with `NVMTL_RELEASE=1`, copies the template's plist, libraries and resources, and verifies the ad-hoc signature of the resulting bundle. Choose a new output path for each build you want to keep. The template supplies the translator and any bundled decoders. The board's PostInstall template requires the AIR reader described in [the Navi 32 install guide](NAVI32-INSTALL.md#5-the-air-reader-windowserver-needs-it). RADV lives alongside the bundle.

## Tests (no hardware)

```sh
bash tests/mock/run.sh            # boot daemon (tools/phxctl/phxboot-navi31.sh)
bash tests/mock/b15test.sh        # display power recipe and watchdog (tools/phxctl/b15_boot.sh)
bash tests/mock/m7test.sh         # second monitor at boot (m7_boot.sh, m7_phase.sh)
bash tests/mock/dettest.sh        # det.sh
bash tests/mock/bringup_warm_test.sh   # bringup_navi31.sh refuses a warm GPU
bash tests/mock/audio_match_test.sh   # audio_match.sh (one AppleGFXHDA attach per boot, no detach)
bash tests/mock/phxctl_serve_test.sh
```
The mutation runners (`*_mut.sh`, `hotplug0_mut.py`) check that the suites catch broken variants; see
[`../tests/mock/README.md`](../tests/mock/README.md). `p0prefetch_test.sh` needs a register dump of the target
(`P0PF_DUMP`) and is skipped without one.

For a cross-build, set `BOOT_KC` to the target machine’s `BootKernelExtensions.kc` when running `scripts/dev/preflight.sh <bundle> --opencore`. Set `LINKGATE_EXPORTS` to the symbol lists from that same system. The version check uses `fork/main` when available and otherwise the branch’s configured upstream. Use `PREFLIGHT_BASE` to select a different release baseline.
