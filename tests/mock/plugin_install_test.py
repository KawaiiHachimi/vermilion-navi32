# SPDX-License-Identifier: MIT
"""Exercise the macOS installer using signed fixtures in a private temporary directory."""
from concurrent.futures import ThreadPoolExecutor
import hashlib
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest


ENTRY = Path(__file__).resolve().parents[2] / "scripts/build/plugin.sh"


@unittest.skipUnless(sys.platform == "darwin", "requires macOS codesign and atomic directory exchange")
class PluginInstallTest(unittest.TestCase):
    def test_upgrade_retry_rollback_and_rejections(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch).resolve()
            target = root / "installed" / "NVMTLDriver.bundle"
            candidate = root / "release" / target.name
            macos = target / "Contents/MacOS"
            (macos / "air-runtime").mkdir(parents=True)
            (target / "Contents/Info.plist").write_bytes(plistlib.dumps({
                "CFBundleExecutable": "NVMTLDriver", "CFBundlePackageType": "BNDL",
                "CFBundleIdentifier": "com.nullmoth.NVMTLDriver", "NSPrincipalClass": "NVMTLDevice",
            }))
            def run(*args):
                return subprocess.run(args, check=True, capture_output=True)
            for filename, kind in (("NVMTLDriver", "-bundle"), ("libnvmtl_translate.dylib", "-dynamiclib"),
                                   ("air-runtime/libLLVM.dylib", "-dynamiclib"), ("optional.dylib", "-dynamiclib")):
                code = macos / filename
                subprocess.run(["clang", "-arch", "x86_64", kind, "-x", "c", "-", "-o", code],
                               input=b"int fixture(void) { return 1; }", check=True)
                run("codesign", "--force", "-s", "-", code)
            resource = Path("Contents/Resources/version")
            (target / resource).parent.mkdir()
            (target / resource).write_bytes(b"old")
            run("codesign", "--force", "-s", "-", target)
            candidate.parent.mkdir()
            run("ditto", target, candidate)
            added = candidate / "Contents/MacOS/new-runtime.dylib"
            subprocess.run(["clang", "-arch", "x86_64", "-dynamiclib", "-x", "c", "-", "-o", added],
                           input=b"int another_runtime(void) { return 2; }", check=True)
            run("codesign", "--force", "-s", "-", added)
            (candidate / resource).write_bytes(b"new")
            run("codesign", "--force", "-s", "-", candidate)

            def install(bundle, destination=target):
                return subprocess.run(["sh", ENTRY, "--install-bundle", bundle, "--target", destination],
                                      capture_output=True, text=True, umask=0)
            def backups():
                return list(target.parent.glob(".nvmtl-backup-*/NVMTLDriver.bundle"))
            def snapshot(bundle):
                return {str(p.relative_to(bundle)): hashlib.sha256(p.read_bytes()).digest()
                        for p in bundle.rglob("*") if p.is_file()}

            old, new = snapshot(target), snapshot(candidate)
            with ThreadPoolExecutor(max_workers=3) as executor:
                results = list(executor.map(install, [candidate] * 3))
            for result in results:
                self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(sum("Already installed:" in r.stdout for r in results), 2)
            self.assertEqual(snapshot(target), new)
            [backup] = backups()
            self.assertEqual(snapshot(backup), old)
            restaged = root / "restaged" / target.name
            restaged.parent.mkdir()
            run("ditto", backup, restaged)
            self.assertNotEqual(install(restaged).returncode, 0)
            self.assertEqual(snapshot(target), new)
            receipt = backup.parent / "previous-cdhash"
            original_receipt = receipt.read_bytes()
            receipt.write_bytes(b"0" * 40 + b"\n")
            self.assertNotEqual(install(backup).returncode, 0)
            self.assertEqual(snapshot(target), new)
            receipt.write_bytes(original_receipt)
            restored = install(backup)
            self.assertEqual(restored.returncode, 0, restored.stderr)
            self.assertEqual(snapshot(target), old)
            self.assertEqual(snapshot(backup), old)
            self.assertEqual(len(backups()), 2)
            self.assertIn(new, [snapshot(b) for b in backups()])

            (candidate / resource).write_bytes(b"tampered")
            self.assertNotEqual(install(candidate).returncode, 0)
            (candidate / "Contents/MacOS/optional.dylib").unlink()
            run("codesign", "--force", "-s", "-", candidate)
            self.assertNotEqual(install(candidate).returncode, 0)
            alias = root / "alias" / target.name
            alias.parent.mkdir()
            alias.symlink_to(target, target_is_directory=True)
            self.assertNotEqual(install(backup, alias).returncode, 0)
            (target / resource).chmod(0o666)
            self.assertNotEqual(install(backup).returncode, 0)
            self.assertEqual(snapshot(target), old)
            self.assertEqual(len(backups()), 2)


if __name__ == "__main__":
    unittest.main()
