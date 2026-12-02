#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Compare two saved VermilionBoot VRAM-counter snapshots without touching a GPU.

Capture `sysctl kern.bootsessionuuid kern.boottime debug.phxbo_vram_stat` before
and after an ordinary workload, then run `python3 tools/validation/vram_clear_delta.py before after`.
For legacy snapshots, wall-clock boot times less than one second apart are a
weak same-boot check. With counters alone, verify the boot independently.
Counters cover the entire machine. The comparison omits the session UUID.
"""
import argparse
from pathlib import Path
import re
import sys
from uuid import UUID


def read_snapshot(path):
    content = path.read_text()
    # Anchor the high (GPU-only) pool so the separate BAR-visible pool cannot match.
    patterns = (
        r"\bmode=(?P<mode>\d+) procs=(?P<procs>[^\n]*?) selftest=(?P<selftest>-?\d+) broken=(?P<broken>\d+)",
        r"^pool \[(?P<base>\d+), (?P<end>\d+)\) MiB: used (?P<used>\d+) MiB .*?"
        r"free (?P<free>\d+) MiB, largest (?P<largest>\d+) MiB, .*?; allocs (?P<allocs>\d+) frees (?P<frees>\d+)",
        r"^clears (?P<clears>\d+), (?P<mib>\d+) MiB, avg (?P<avg>\d+) us, max \d+ us, failed (?P<failed>\d+); "
        r"fallbacks to system memory (?P<fallbacks>\d+) \(no space (?P<no_space>\d+)\); .*?leaked ranges (?P<leaked>\d+)",
    )
    values = {}
    for pattern in patterns:
        matches = list(re.finditer(pattern, content, re.MULTILINE))
        if len(matches) != 1:
            raise ValueError(f"{path}: expected one complete VRAM snapshot")
        values.update({key: value if key == "procs" else int(value)
                       for key, value in matches[0].groupdict().items()})
    boot = re.search(r"kern\.boottime:\s*\{\s*sec\s*=\s*(\d+),\s*usec\s*=\s*(\d+)", content)
    values["boot_us"] = int(boot[1]) * 1_000_000 + int(boot[2]) if boot else None
    sessions = re.findall(r"^kern\.bootsessionuuid:[ \t]*(.*)$", content, re.MULTILINE)
    if len(sessions) > 1:
        raise ValueError(f"{path}: multiple boot session identifiers")
    try:
        values["session"] = UUID(sessions[0].strip()) if sessions else None
    except ValueError:
        raise ValueError(f"{path}: invalid boot session identifier") from None
    return values


def compare(before, after):
    if before["session"] is not None and after["session"] is not None:
        if before["session"] != after["session"]:
            raise ValueError("snapshots belong to different boot sessions")
    elif before["boot_us"] is not None and after["boot_us"] is not None:
        if abs(after["boot_us"] - before["boot_us"]) >= 1_000_000:
            raise ValueError("legacy boot times differ by at least one second; "
                             "a restart or wall-clock adjustment prevents comparison")
        print("Weak boot check: legacy wall-clock boot times agree to within one second.")
    else:
        print("No comparable boot identifier; assuming the same boot.")
    if (before["base"], before["end"]) != (after["base"], after["end"]):
        raise ValueError("VRAM pool boundaries changed")
    cumulative = ("clears", "mib", "failed", "fallbacks", "no_space", "leaked", "allocs", "frees")
    delta = {key: after[key] - before[key] for key in cumulative}
    if any(value < 0 for value in delta.values()):
        raise ValueError("a cumulative counter decreased; check boot, reset, and capture order")
    if any(before[key] != after[key] for key in ("mode", "procs", "selftest", "broken")):
        print("VRAM placement settings or qualification changed during the interval.")
    print(f"Successful GPU clears: {delta['clears']}, approximately {delta['mib']} MiB")
    # The kext truncates each cumulative mean to integer microseconds. Reconstruct
    # its interval conservatively; the failure path never charges gVramClearNs.
    old = before["avg"] * before["clears"]
    new = after["avg"] * after["clears"]
    lower = max(0, new - old - before["clears"])
    upper = new - old + after["clears"]
    if delta["clears"] and upper >= lower:
        print(f"Successful clear time (summed, rounded averages): {lower / 1e6:.6f} to {upper / 1e6:.6f} s")
    print(f"Failed clears: {delta['failed']}; system fallbacks: {delta['fallbacks']}; "
          f"no-space events: {delta['no_space']}; leaked ranges: {delta['leaked']}")
    print(f"High-pool usage: {before['used']} -> {after['used']} MiB; "
          f"allocations minus frees: {before['allocs'] - before['frees']} -> {after['allocs'] - after['frees']}")
    print(f"High-pool free at end: {after['free']} MiB; largest free extent: {after['largest']} MiB")
    print("Clear time covers successful vramFill calls, including lock wait. "
          "The range assumes quiescent snapshots. Failed calls and later GPU work are unmeasured.")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    args = parser.parse_args()
    try:
        compare(read_snapshot(args.before), read_snapshot(args.after))
    except (ValueError, OSError) as error:
        print(error, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
