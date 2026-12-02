#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Run the native Metal reader-fence regression on macOS.

Set MESA_DIR to the patched Mesa tree already configured and built with
RADV_PLATFORMS=macos. The test uses its generated headers and compile defines
but builds the host executable for this Mac. An offscreen layer supplies the
drawable; no Vulkan ICD installation or on-screen window is required.
"""
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile


def main():
    if not os.environ.get("MESA_DIR"):
        sys.exit(__doc__)
    mesa = Path(os.environ["MESA_DIR"]).resolve()
    database = mesa / "build-x86_64-macos" / "compile_commands.json"
    if not database.is_file():
        sys.exit(f"build the macOS WSI target first: missing {database}")
    entry = next((row for row in json.loads(database.read_text())
                  if Path(row["file"]).name == "wsi_common_metal_layer.m"), None)
    if not entry:
        sys.exit(f"the build at {database.parent} has no Metal WSI")
    args = entry.get("arguments") or shlex.split(entry["command"])
    flags = [f for f in args if f.startswith(("-D", "-I", "-std=", "-mmacosx-version-min="))]
    source = Path(__file__).resolve().parents[2] / "tests/mesa-wsi/staging_fence.m"
    with tempfile.TemporaryDirectory() as tmp:
        binary = Path(tmp) / "staging-fence"
        subprocess.run(["xcrun", "clang", f"-I{mesa}/src/vulkan/wsi", *flags, "-fblocks", "-fno-objc-arc",
                        "-ffunction-sections", "-fdata-sections", "-Wl,-dead_strip",
                        str(source), "-o", str(binary), "-framework", "Metal",
                        "-framework", "QuartzCore", "-framework", "Foundation",
                        "-framework", "CoreGraphics", "-framework", "IOSurface",
                        "-framework", "IOKit"], cwd=entry["directory"], check=True)
        subprocess.run([str(binary)], check=True, timeout=20)


if __name__ == "__main__":
    main()
