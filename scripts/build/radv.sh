#!/bin/sh
# SPDX-License-Identifier: MIT
# radv.sh [apply|wsi]: RADV (Mesa Vulkan driver) with the Darwin backend.
#   radv.sh apply   apply patches/mesa (git am) to MESA_DIR, a clean Mesa checkout at f5cb8ee0
#                   (https://gitlab.freedesktop.org/mesa/mesa, f5cb8ee032adabef599ae892ec4e42d796b84da9)
#   radv.sh         build libvulkan_radeon.dylib for the Metal plugin
#   radv.sh wsi     build the app-facing libvulkan_radeon_wsi.dylib (VK_EXT_metal_surface and swapchains)
#   Existing RADV_PLATFORMS overrides on the no-argument command retain the legacy output name.
# Needs meson, ninja, glslangValidator and python3 with mako, pyyaml, markupsafe, packaging.
. "$(dirname "$0")/lib.sh"
: "${MESA_DIR:?set MESA_DIR to a Mesa checkout at f5cb8ee0}"
PLAT=${RADV_PLATFORMS:-}
NAME=libvulkan_radeon.dylib
case "$#:${1:-}" in
  0:) ;;
  1:apply) git -C "$MESA_DIR" am "$ROOT"/patches/mesa/*.patch; exit 0 ;;
  1:wsi) PLAT=macos; NAME=libvulkan_radeon_wsi.dylib ;;
  *) echo "usage: $0 [apply|wsi]" >&2; exit 2 ;;
esac
BD=build-x86_64${PLAT:+-$PLAT}
B="$MESA_DIR/$BD"
if [ ! -d "$B" ]; then
  X="$OUT/mesa-x86_64${PLAT:+-$PLAT}-cross.ini"
  printf "[binaries]\nc = ['clang', '-arch', 'x86_64']\ncpp = ['clang++', '-arch', 'x86_64']\nobjc = ['clang', '-arch', 'x86_64']\nar = 'ar'\nstrip = 'strip'\n\n[built-in options]\nc_args = ['-mmacosx-version-min=14.0', '-ffile-prefix-map=%s=/mesa']\ncpp_args = ['-mmacosx-version-min=14.0', '-ffile-prefix-map=%s=/mesa']\nobjc_args = ['-mmacosx-version-min=14.0', '-ffile-prefix-map=%s=/mesa']\nc_link_args = ['-mmacosx-version-min=14.0']\ncpp_link_args = ['-mmacosx-version-min=14.0']\n\n[host_machine]\nsystem = 'darwin'\ncpu_family = 'x86_64'\ncpu = 'x86_64'\nendian = 'little'\n" "$MESA_DIR" "$MESA_DIR" "$MESA_DIR" > "$X"
  (cd "$MESA_DIR" && meson setup "$BD" -Dbuildtype=release -Dvulkan-drivers=amd -Dgallium-drivers= -Dplatforms="$PLAT" \
    -Dllvm=disabled -Dglx=disabled -Degl=disabled -Dgbm=disabled -Dopengl=false -Dgles1=disabled -Dgles2=disabled \
    -Dxmlconfig=disabled -Dvalgrind=disabled -Dlibunwind=disabled -Dzstd=disabled -Dbuild-tests=false -Dvulkan-layers= \
    -Dtools= -Dvideo-codecs=all_free,h264dec,h265dec --cross-file="$X")
fi
ninja -C "$B" src/amd/vulkan/libvulkan_radeon.dylib
cp "$B/src/amd/vulkan/libvulkan_radeon.dylib" "$OUT/$NAME"
sign "$OUT/$NAME"
echo "built $OUT/$NAME"
if [ "${1:-}" = wsi ]; then
  # The loader resolves this relative library path beside the manifest. Both
  # files can travel together without replacing the ICD loaded by Metal.
  python3 "$MESA_DIR/src/vulkan/util/vk_icd_gen.py" --api-version 1.4 \
    --xml "$MESA_DIR/src/vulkan/registry/vk.xml" --sizeof-pointer 8 \
    --icd-lib-path . --icd-filename "$NAME" --out "$OUT/radeon_wsi.x86_64.json"
  echo "manifest: $OUT/radeon_wsi.x86_64.json"
fi
