# SPDX-License-Identifier: MIT
"""Run with python3 tests/mock/vram_clear_delta_test.py."""
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from uuid import UUID

TOOL = Path(__file__).resolve().parents[2] / "tools/validation/vram_clear_delta.py"
COUNTERS = """mode=1 procs=bench selftest=1 broken=0
pool [1024, 16272) MiB: used 10 MiB (peak 20), free 15238 MiB, largest 15200 MiB, 2 extents; allocs 7 frees 1 fails 0 lost 0 KiB
clears 12, 15 MiB, avg 100 us, max 330 us, failed 0; fallbacks to system memory 0 (no space 0); refused: CPU map 0, scanout 0; leaked ranges 0
"""


def capture(session=None, seconds=100, usec=552387):
    lines = []
    if session is not None:
        lines.append(f"kern.bootsessionuuid: {session}")
    if seconds is not None:
        lines.append(f"kern.boottime: {{ sec = {seconds}, usec = {usec} }}")
    return "\n".join(lines + [COUNTERS])


class BootIdentityTest(unittest.TestCase):
    def check(self, before, after, code, message):
        with tempfile.TemporaryDirectory() as directory:
            a, b = Path(directory) / "a", Path(directory) / "b"
            a.write_text(before)
            b.write_text(after)
            run = subprocess.run([sys.executable, TOOL, a, b], capture_output=True, text=True)
        output = run.stdout + run.stderr
        self.assertEqual(run.returncode, code, output)
        self.assertIn(message, output)
        self.assertNotRegex(output, r"[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}")

    def test_matching_session_controls_wall_clock_adjustment(self):
        session = str(UUID(int=0xabc))
        self.check(capture(session.upper()), capture(session, seconds=130), 0, "Successful GPU clears")

    def test_different_session_overrides_identical_boot_time(self):
        self.check(capture(UUID(int=1)), capture(UUID(int=2)), 1, "different boot sessions")

    def test_legacy_microsecond_drift(self):
        self.check(capture(), capture(usec=797422), 0, "Weak boot check")

    def test_legacy_drift_across_seconds_with_one_uuid(self):
        self.check(capture(UUID(int=1), usec=950000), capture(seconds=101, usec=10000), 0, "Weak boot check")

    def test_distinct_legacy_times(self):
        self.check(capture(), capture(seconds=300), 1, "restart or wall-clock adjustment")

    def test_counter_only(self):
        self.check(capture(seconds=None), capture(seconds=None), 0, "assuming the same boot")


if __name__ == "__main__":
    unittest.main()
