# SPDX-License-Identifier: MIT
"""Upgrade or restore an already provisioned Navi 32 Metal bundle on macOS."""
import argparse
import fcntl
import os
from pathlib import Path
import plistlib
import shutil
import stat
import subprocess
import sys
import tempfile

from stage_plugin import rename_bundle, verify_template


DEFAULT_TARGET = Path("/Library/GPUBundles/NVMTLDriver.bundle")


def verify(bundle):
    macos = bundle / "Contents/MacOS"
    for path in bundle.rglob("*"):
        mode = path.lstat().st_mode
        if stat.S_ISLNK(mode):
            if os.path.isabs(os.readlink(path)) or bundle not in path.resolve(strict=True).parents:
                raise ValueError(f"link leaves the bundle: {path}")
        elif not (stat.S_ISDIR(mode) or stat.S_ISREG(mode)):
            raise ValueError(f"unsupported bundle entry: {path}")
    verify_template(bundle)
    if plistlib.loads((bundle / "Contents/Info.plist").read_bytes()).get("CFBundleIdentifier") != "com.nullmoth.NVMTLDriver":
        raise ValueError(f"unexpected bundle identifier: {bundle}")
    for name in ("NVMTLDriver", "libnvmtl_translate.dylib", "air-runtime/libLLVM.dylib"):
        if not (macos / name).is_file():
            raise ValueError(f"missing runtime component: {macos / name}")
    if not os.access(macos / "NVMTLDriver", os.X_OK):
        raise ValueError(f"plugin executable lacks execute permission: {macos / 'NVMTLDriver'}")
    subprocess.run(["codesign", "--verify", "--deep", "--strict", bundle], check=True)
    for path in macos.rglob("*.dylib"):
        subprocess.run(["codesign", "--verify", "--strict", path], check=True)
    signature = subprocess.run(["codesign", "-d", "--arch", "x86_64", "--verbose=4", bundle],
                               stderr=subprocess.PIPE, text=True, check=True).stderr
    cdhash = next((s[7:] for s in signature.splitlines() if s.startswith("CDHash=")), "")
    if not cdhash:
        raise ValueError(f"no x86_64 code directory hash: {bundle}")
    return cdhash, {p.relative_to(macos) for p in macos.rglob("*.dylib")}


def is_saved_backup(source, target, cdhash):
    directory = source.parent
    if (source.name != target.name or directory.parent != target.parent or
            not directory.name.startswith(".nvmtl-backup-")):
        return False
    st = directory.stat()
    if st.st_uid != os.geteuid() or st.st_mode & 0o077:
        return False
    receipt = directory / "previous-cdhash"
    try:
        st = receipt.lstat()
    except FileNotFoundError:
        return False
    return (stat.S_ISREG(st.st_mode) and st.st_uid == os.geteuid() and not st.st_mode & 0o022
            and st.st_size == len(cdhash) + 1 and receipt.read_bytes() == cdhash.encode() + b"\n")


def install(source, target):
    source = source.resolve(strict=True)
    if not source.is_dir() or not (source / "Contents/Info.plist").is_file():
        raise ValueError(f"expected a complete staged bundle: {source}")
    target = target.parent.resolve(strict=True) / target.name
    if target.name != DEFAULT_TARGET.name or target.is_symlink() or not target.is_dir():
        raise ValueError(f"expected an existing NVMTLDriver.bundle directory: {target}")
    if source == target or source in target.parents or target in source.parents:
        raise ValueError("the candidate and target must be separate bundle directories")
    uid = os.geteuid()
    parent = target.parent.stat()
    if parent.st_uid != uid or parent.st_mode & 0o022:
        raise ValueError(f"the installation parent must be owned by the installing user and protected from other writers: {target.parent}")
    for ancestor in target.parents:
        st = ancestor.stat()
        if st.st_uid not in (0, uid) or (st.st_mode & 0o022 and not st.st_mode & stat.S_ISVTX):
            raise ValueError(f"installation path is writable by another user: {ancestor}")
    if target == DEFAULT_TARGET and uid != 0:
        raise ValueError("the system installation requires root")
    # The parent inode stays in place across swaps. A second updater waits, then verifies the new state.
    fd = os.open(target.parent, os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        for path in (target, *target.rglob("*")):
            st = path.lstat()
            if st.st_uid != uid or (not stat.S_ISLNK(st.st_mode) and st.st_mode & 0o022):
                raise ValueError(f"unexpected owner or write permissions on installed entry: {path}")
        old_hash, old_libraries = verify(target)
        directory = Path(tempfile.mkdtemp(prefix=".nvmtl-backup-", dir=target.parent))
        backup = directory / target.name
        try:
            subprocess.run(["ditto", "--noacl", source, backup], check=True)
            new_hash, new_libraries = verify(backup)
            missing = old_libraries - new_libraries
            if missing and not is_saved_backup(source, target, new_hash):
                raise ValueError("candidate is missing installed libraries: " + ", ".join(map(str, sorted(missing))))
            if new_hash == old_hash:
                shutil.rmtree(directory)
                print(f"Already installed: {target} ({old_hash})")
                return
            gid = target.stat().st_gid
            for path in (backup, *backup.rglob("*")):
                st = path.lstat()
                if (st.st_uid, st.st_gid) != (uid, gid):
                    os.chown(path, uid, gid, follow_symlinks=False)
                if not stat.S_ISLNK(st.st_mode):
                    path.chmod(0o755 if stat.S_ISDIR(st.st_mode) or st.st_mode & 0o111 else 0o644)
            subprocess.run(["codesign", "--verify", "--deep", "--strict", backup], check=True)
            # A rollback may remove libraries introduced by this upgrade. Bind that exception
            # to the exact signed bundle that will occupy our private backup directory.
            receipt = directory / "previous-cdhash"
            with os.fdopen(os.open(receipt, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as output:
                output.write(old_hash + "\n")
        except BaseException:
            shutil.rmtree(directory)
            raise
        # After a successful exchange 'backup' holds the original. Never schedule its cleanup.
        print(f"Rollback bundle after exchange: {backup}", flush=True)
        try:
            rename_bundle(backup, target, 0x00000002)  # RENAME_SWAP
        except OSError as exc:
            raise OSError(f"{exc}; verified candidate retained at {backup}") from exc
        print(f"Installed {target} ({new_hash}); previous version {old_hash}")
    finally:
        os.close(fd)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="signed staged bundle or a saved rollback bundle")
    parser.add_argument("--target", type=Path, default=DEFAULT_TARGET, help="existing provisioned NVMTLDriver.bundle")
    args = parser.parse_args()
    os.environ["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
    try:
        install(args.source, args.target)
    except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError) as exc:
        sys.exit(f"install_plugin.py: {exc}")
