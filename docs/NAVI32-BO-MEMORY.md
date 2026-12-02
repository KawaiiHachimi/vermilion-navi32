# Navi 32 BO backing and headroom

Build 170 adds a read-only form of N48N QueryInfo. A caller sends the scalar
`PHXN_QUERY_MEMORY_V1` with an exact-size `phxn_memory_report` output. The
zero-input legacy shape, BO domain bits, per-client admission and allocator
remain compatible with b169. The new snapshot can be read at the point that an
existing native client wants its own figures. Opening another client gives a
separate session, even within the same process.

| Value | Units and scope |
|---|---|
| Device VRAM, assigned and kernel-mapped BAR0 | Bytes. These values overlap; the BAR is a window into VRAM. |
| Visible / high pool capacity, free, largest extent | Bytes under the allocator lock. A parked CPU mapping, an unretired or quarantined extent, and gaps lost to fragmentation still constrain allocation. The largest extent is a raw span before request-specific alignment. Uninitialized pools report zero. |
| Session and global BO bytes | Six disjoint buckets classify underlying BO payload as physical visible VRAM, physical high VRAM, system pages published as visible VRAM, system pages published as high VRAM, ordinary GTT, or imported host pages. A host import measures pinned BO length; multiple imports can refer to the same host pages. |
| Deferred and scanout-alias | Subsets of the session buckets. Deferred BOs stay charged until retirement. A registered scanout mapping can refer to a fixed display slot while its BO still holds its original backing. |
| Visible / high headroom | The lower of remaining session admission and physical pool free space, zero for a client outside the current placement policy. This is an instantaneous upper bound; individual requests also need an aligned extent, free handles and a successful clear. |

The session BO table is read under its client lock. Device-wide BO buckets are
sampled independently, so global changes by another client need not align
exactly with the pool sample. Pool bytes include allocator granularity and
outstanding ranges that have no live BO. Allocator metadata, descriptor anchors
and fixed driver reservations are outside the BO payload sums. Legacy
`debug.phxvm` keeps its logical-domain totals.

## Check an installed build

```sh
xcrun clang++ -arch x86_64 -std=c++17 -O2 tools/validation/bo-memory-report.cpp \
  -framework IOKit -framework CoreFoundation -o /tmp/bo-memory-report
/tmp/bo-memory-report
/tmp/bo-memory-report --check
```

The normal read reports the old per-session limits on b169 and explicitly
identifies the missing extended report. On b170 the check allocates four
128 KiB BOs using normal API calls and samples two independent connections.
Run it under an ordinary process name to verify the system-backed compatibility
domains. For the local-pool case, run the same test binary under an **already
qualified benchmark name** in a temporary directory, with sufficient space in
both pools. Leave the desktop and the configured process list in place.
