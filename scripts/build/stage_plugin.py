# SPDX-License-Identifier: MIT
"""Implementation of plugin.sh --stage-bundle on macOS."""
import ctypes
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
from xml.parsers.expat import ExpatError


def verify_template(bundle):
    contents = bundle / "Contents"
    macos = contents / "MacOS"
    info = contents / "Info.plist"
    if contents.is_symlink() or macos.is_symlink() or info.is_symlink():
        raise ValueError("Contents, Contents/MacOS and Info.plist must be local to the template")
    try:
        with info.open("rb") as source:
            metadata = plistlib.load(source)
    except (plistlib.InvalidFileException, ExpatError) as exc:
        raise ValueError(f"invalid property list: {info}") from exc
    expected = {"CFBundleExecutable": "NVMTLDriver", "CFBundlePackageType": "BNDL",
                "NSPrincipalClass": "NVMTLDevice"}
    for key, value in expected.items():
        if not isinstance(metadata, dict) or metadata.get(key) != value:
            raise ValueError(f"{info}: expected {key} = {value}")
    old = macos / "NVMTLDriver"
    libraries = list(macos.rglob("*.dylib"))
    if os.path.lexists(old):
        libraries.append(old)
    for path in libraries:
        if not path.is_file() or bundle not in path.resolve().parents:
            raise ValueError(f"template code must be a file inside the bundle: {path}")
        if subprocess.run(["lipo", path, "-verify_arch", "x86_64"]).returncode:
            raise ValueError(f"template code lacks an x86_64 Mach-O slice: {path}")


def publish(staged, destination):
    # macOS renamex_np(RENAME_EXCL) publishes the complete bundle only if the name is free.
    # Unlike a check followed by rename(), this also protects a concurrently created empty directory.
    rename = ctypes.CDLL(None, use_errno=True).renamex_np
    rename.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
    if rename(os.fsencode(staged), os.fsencode(destination), 0x00000004) != 0:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), str(destination))


def stage(template, destination):
    template = template.resolve(strict=True)
    if not template.is_dir():
        raise NotADirectoryError(f"expected a bundle directory: {template}")
    destination = destination.parent.resolve() / destination.name
    if destination.suffix != ".bundle":
        raise ValueError("choose a new output path ending in .bundle")
    if os.path.lexists(destination):
        raise FileExistsError(f"output already exists: {destination}")
    if template in destination.parents:
        raise ValueError("choose an output outside the template")
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".nvmtl-stage-", dir=destination.parent) as temp:
        work = Path(temp)
        staged = work / "NVMTLDriver.bundle"
        subprocess.run(["ditto", template, staged], check=True)
        verify_template(staged)
        build = work / "build"
        env = dict(os.environ, VERMILION_OUT=str(build), PLUGIN_DEFS="-DNVMTL_RELEASE=1")
        subprocess.run(["sh", Path(__file__).with_name("plugin.sh")], env=env, check=True)
        contents = staged / "Contents"
        binary = contents / "MacOS" / "NVMTLDriver"
        binary.parent.mkdir(exist_ok=True)
        # Replace the directory entry so an executable symlink cannot redirect the write.
        if os.path.lexists(binary):
            binary.unlink()
        (build / "NVMTLDriver").replace(binary)
        # Rebuild the outer resource seal. Its old files may have been copied as symlinks.
        seal = contents / "_CodeSignature"
        if os.path.lexists(seal):
            seal.rename(work / "old-signature")
        subprocess.run(["lipo", binary, "-verify_arch", "x86_64"], check=True)
        subprocess.run(["codesign", "--force", "--sign", "-", staged], check=True)
        subprocess.run(["codesign", "--verify", "--deep", "--strict", staged], check=True)
        publish(staged, destination)
    print(f"Staged x86_64 release bundle at {destination}")


if __name__ == "__main__":
    try:
        stage(Path(sys.argv[1]), Path(sys.argv[2]))
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        sys.exit(f"plugin.sh: {exc}")
