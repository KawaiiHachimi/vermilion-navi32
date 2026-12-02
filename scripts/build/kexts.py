#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Build the x86_64 Vermilion boot and accelerator kexts on macOS."""
import argparse
import ctypes
import fcntl
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
KEXT_NAMES = {"boot": "VermilionBoot", "accel": "VermilionAccel"}


def board_config():
    asic = os.environ.get("ASIC") or "navi31"
    if asic not in ("navi31", "navi32"):
        raise ValueError(f"unsupported ASIC {asic!r}; choose navi31 or navi32")
    dig = os.environ.get("PHX_PIPE_DIG") or ("4" if asic == "navi32" else "1")
    hpd = os.environ.get("PHX_PIPE_HPD") or ("4" if asic == "navi32" else "")
    flags = [f"-DPHX_PIPE_DIG={dig}"]
    if hpd:
        flags.append(f"-DPHX_PIPE_HPD={hpd}")
    return asic, flags


def build(part, sdk, work, asic, pipe, raw):
    src = ROOT / "src" / f"vermilion-{part}"
    name = KEXT_NAMES[part]
    kext = work / f"{name}.kext"
    binary = kext / "Contents/MacOS" / name
    binary.parent.mkdir(parents=True)
    objects = []
    target = ["-arch", "x86_64", "-mmacosx-version-min=11.0"]
    common = [*target, "-mkernel", "-nostdinc", "-I", sdk / "Headers",
              "-DKERNEL", "-DKERNEL_PRIVATE", "-DDRIVER_PRIVATE", "-DAPPLE", "-DNeXT",
              "-fno-builtin", "-fno-common", "-Wall"]
    for prefix, replacement in [(ROOT, "/vermilion"), (Path.home(), "/build")]:
        common.extend([f"-ffile-prefix-map={prefix}={replacement}", f"-fdebug-prefix-map={prefix}={replacement}"])
    common.extend(pipe)
    cpp = ["-std=c++17", "-fapple-kext", "-fno-rtti", "-fno-exceptions"]

    def compile(source, obj, flags, compiler="clang++"):
        objfile = work / (obj + ".o")
        subprocess.run([compiler, *common, *flags, "-c", src / source, "-o", objfile], check=True)
        objects.append(objfile)

    libs = ["-lkmod", "-lcc_kext"]
    if part == "boot":
        if os.environ.get("PHX_PIPE_OTG"):
            common.append("-DPHX_PIPE_OTG=" + os.environ["PHX_PIPE_OTG"])
        if not (src / "phx_c3_image.inc").is_file():
            firmware = Path(os.environ.get("PHX_FW") or Path.home() / "gpu/fw" / asic) / "dcn_3_2_0_dmcub.bin"
            if not firmware.is_file():
                raise FileNotFoundError(f"missing {firmware}; set PHX_FW or generate src/vermilion-boot/phx_c3_image.inc")
            subprocess.run([sys.executable, ROOT / "tools/firmware/c3_image.py", "--fw", firmware,
                            "--out", work / "phx_c3_image.inc"], check=True)
            common.extend(["-I", work])
        common.append("-Os")
        compile("kmod_info.c", "kmod_info", ["-x", "c"], "clang")
        compile("PhxBringup.cpp", "PhxBringup", cpp)
    else:
        common.extend(["-I", src, *cpp, "-O2", "-Wno-unused-parameter", "-Wno-inconsistent-missing-override"])
        unit_flags = ["-I", src / "accel", "-I", src / "accel/iofam", "-I", src / "accel/re",
                      "-DNMX_ACCEL", "-DNM_TAHOE", "-DPHX_FB", "-Wno-unused-function", "-Wno-unused-variable"]
        compile("accel/nvrm-accel.cpp", "accel", unit_flags)
        for unit in ("phxfb", "phxagdc", "phxsurfmap_k", "phxrotate_k"):
            compile(f"accel/{unit}.cpp", unit, [])
        libs.insert(0, "-lkmodc++")

    subprocess.run(["clang++", *target, "-nostdlib", "-Xlinker", "-kext", "-L", sdk / "Library/x86_64",
                    *libs, *objects, "-o", binary], check=True)
    shutil.copy2(src / "Info.plist", kext / "Contents/Info.plist")
    if part == "accel":
        subprocess.run(["codesign", "--force", "--sign", "-", kext], check=True)
        exports = Path(os.environ.get("LINKGATE_EXPORTS") or ROOT / "build/linkgate")
        if not raw and (exports.is_dir() or os.environ.get("LINKGATE_EXPORTS")):
            subprocess.run([sys.executable, ROOT / "scripts/build/linkgate.py", kext, exports], check=True)
    data = binary.read_bytes()
    if any(os.fsencode(path) in data for path in (ROOT, Path.home(), work)):
        raise ValueError(f"{name} still contains a local build path")
    return [kext, *objects] if raw else [kext]


def publish(products, output):
    # Stage and output share a filesystem. A swap preserves the old bundle until all replacements succeed.
    swap = ctypes.CDLL(None, use_errno=True).renamex_np
    swap.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)

    def exchange(a, b):
        if swap(os.fsencode(a), os.fsencode(b), 0x00000002):  # Darwin RENAME_SWAP
            error = ctypes.get_errno()
            raise OSError(error, os.strerror(error), str(b))

    changed = []
    directory = os.open(output, os.O_RDONLY)
    try:
        fcntl.flock(directory, fcntl.LOCK_EX)
        for product in products:
            dest = output / product.name
            exists = os.path.lexists(dest)
            if exists:
                exchange(product, dest)
            else:
                product.rename(dest)
            changed.append((product, dest, exists))
    except BaseException:
        for product, dest, existed in reversed(changed):
            if existed:
                exchange(product, dest)
            else:
                dest.rename(product)
        raise
    finally:
        os.close(directory)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("part", choices=KEXT_NAMES, nargs="?", help="build only one kext (default: both)")
    parser.add_argument("--source-build", metavar="MKSDK", help=argparse.SUPPRESS)
    args = parser.parse_args()
    raw = args.source_build is not None
    if raw and not args.part:
        parser.error("source builds require a component")
    sdk_path = args.source_build or os.environ.get("MKSDK")
    if not sdk_path:
        parser.error("set MKSDK to the MacKernelSDK checkout")
    sdk = Path(sdk_path).resolve()
    if not (sdk / "Headers").is_dir() or not (sdk / "Library/x86_64").is_dir():
        raise ValueError(f"{sdk} needs MacKernelSDK Headers and Library/x86_64")
    asic, pipe = board_config()
    parts = [args.part] if args.part else list(KEXT_NAMES)
    output = (ROOT / f"src/vermilion-{args.part}/build" if raw else Path(os.environ.get("VERMILION_OUT") or ROOT / "build")).resolve()
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".kext-build-", dir=output) as tmp:
        products = []
        for part in parts:
            products.extend(build(part, sdk, Path(tmp), asic, pipe, raw))
        publish(products, output)
    for part in parts:
        print(f"built {output / (KEXT_NAMES[part] + '.kext')} ({asic})")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        sys.exit(f"kexts: {exc}")
