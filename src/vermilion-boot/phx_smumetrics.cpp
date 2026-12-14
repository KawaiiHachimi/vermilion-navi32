// SPDX-License-Identifier: MIT
// phx_smumetrics.cpp (b223): GPU monitoring from the SMU metrics table (temperatures, power, clocks, activity, fan).
// Part of the PhxBringup.cpp translation unit (included there, after phx_cursor.cpp); not compiled on its own.
//
// The table is what tools/phxctl/smumetrics.py reads on the Mac: SMU message 0x12 (TransferTableSmu2Dram) with table 5
// writes SmuMetrics_t (392 bytes) to VRAM 0x9000000, read back through the BAR0 aperture. The message goes through
// PhxBringup::smuMessage, which holds smuLock, so it cannot interleave with the memory-clock keeper's messages.
//   debug.phxsmu_metrics     (read, any user) one text line with a fresh reading (cached for 200 ms)
//   debug.phxsmu_metrics_ms  (root) 0 = no background read (default); 200..60000 = read every N ms and publish the
//                            values as properties of the PhxBringup service (ioreg -l | grep phx-gpu-)
// Read-only toward the GPU: no register write, no display state touched. 20 failed reads in a row stop the background read.

static IOLock *gSmLock;
static thread_call_t gSmCall;
static int gSmMs, gSmInit;                 // gSmMs under gSmLock
static phxsmu::Metrics gSm;                // the last good reading, under gSmLock
static int gSmRc = -1;                     // -1 never read, 0 ok, 1 no driver, 2 SMU message failed, 3 VRAM read failed, 4 table empty or garbage
static uint32_t gSmReads, gSmFails, gSmFailRun, gSmSmuRc, gSmSmuResp;
static uint64_t gSmAtMs;
static constexpr uint32_t kSmMinMs = 200, kSmMaxMs = 60000, kSmCacheMs = 200, kSmMaxFailRun = 20;
static constexpr uint32_t kSmTableOff = 0x9000000;   // where SMU message 0x12, arg 5 puts SmuMetrics_t (smumetrics.py)

static uint64_t smNowMs() {
    uint64_t ns = 0;
    absolutetime_to_nanoseconds(mach_absolute_time(), &ns);
    return ns / 1000000ull;
}

// Caller holds gSmLock. One SMU read plus decode; updates the counters.
static int smReadLocked() {
    int rc = 0;
    uint32_t w[phxsmu::kTableBytes / 4];
    phxsmu::Metrics m;
    if (!gPhx) {
        rc = 1;
    } else {
        uint32_t resp = 0, arg = 0;
        const IOReturn r = gPhx->smuMessage(0x12, 5, &resp, &arg);
        gSmSmuRc = (uint32_t)r;
        gSmSmuResp = resp;
        if (r != kIOReturnSuccess || resp != 1) rc = 2;
        else if (gPhx->vramRead(kSmTableOff, phxsmu::kTableBytes / 4, w) != kIOReturnSuccess) rc = 3;
        else if (!phxsmu::parse(reinterpret_cast<const uint8_t *>(w), sizeof w, m)) rc = 4;
        else { gSm = m; gSmAtMs = smNowMs(); }
    }
    gSmReads++;
    if (rc) { gSmFails++; gSmFailRun++; } else gSmFailRun = 0;
    gSmRc = rc;
    return rc;
}

static void smPublish(const phxsmu::Metrics &m) {
    if (!gPhx) return;
    gPhx->setProperty("phx-gpu-temp-edge", (unsigned long long)m.tempEdgeC, 32);
    gPhx->setProperty("phx-gpu-temp-hotspot", (unsigned long long)m.tempHotspotC, 32);
    gPhx->setProperty("phx-gpu-temp-mem", (unsigned long long)m.tempMemC, 32);
    gPhx->setProperty("phx-gpu-power-socket-w", (unsigned long long)m.socketW, 32);
    gPhx->setProperty("phx-gpu-power-board-w", (unsigned long long)m.boardW, 32);
    gPhx->setProperty("phx-gpu-clock-gfx-mhz", (unsigned long long)m.gfxAvgMHz, 32);
    gPhx->setProperty("phx-gpu-clock-mem-mhz", (unsigned long long)m.uclkMHz, 32);
    gPhx->setProperty("phx-gpu-activity-pct", (unsigned long long)m.gfxActivity, 32);
    gPhx->setProperty("phx-gpu-fan-pct", (unsigned long long)m.fanPercent, 32);
}

static void smArm() {
    uint64_t d;
    clock_interval_to_deadline((uint32_t)gSmMs, kMillisecondScale, &d);
    thread_call_enter_delayed(gSmCall, d);
}

static bool smSetup() {
    if (gSmInit) return true;
    IOLock *l = IOLockAlloc();
    if (l && !OSCompareAndSwapPtr(nullptr, l, &gSmLock)) IOLockFree(l);
    if (!gSmLock) return false;
    IOLockLock(gSmLock);
    if (!gSmInit) {
        gSmCall = thread_call_allocate([](thread_call_param_t, thread_call_param_t) {
            bool again = false, ok = false;
            phxsmu::Metrics m{};
            IOLockLock(gSmLock);
            if (gSmMs) {
                if (smReadLocked() == 0) { m = gSm; ok = true; }
                again = gSmFailRun < kSmMaxFailRun;
                if (!again) gSmMs = 0;   // the firmware stopped answering: stop asking
            }
            IOLockUnlock(gSmLock);
            if (ok) smPublish(m);
            if (again) smArm();
        }, nullptr);
        if (gSmCall) gSmInit = 1;
    }
    IOLockUnlock(gSmLock);
    return gSmInit != 0;
}

static int phxSmuMetricsSysctl SYSCTL_HANDLER_ARGS {
    (void)oidp; (void)arg1; (void)arg2;
    if (req->newptr) return EPERM;
    char buf[320];
    if (!gPhx || !smSetup()) {
        snprintf(buf, sizeof buf, "no driver");
        return SYSCTL_OUT(req, buf, strlen(buf) + 1);
    }
    phxsmu::Metrics m{};
    int rc;
    uint32_t reads, fails, smuRc, smuResp;
    int ms;
    IOLockLock(gSmLock);
    if (gSmRc != 0 || smNowMs() - gSmAtMs >= kSmCacheMs) smReadLocked();
    rc = gSmRc; m = gSm; reads = gSmReads; fails = gSmFails; smuRc = gSmSmuRc; smuResp = gSmSmuResp; ms = gSmMs;
    IOLockUnlock(gSmLock);
    if (rc == 0)
        snprintf(buf, sizeof buf,
                 "ok edge %u hot %u mem %u C | socket %u board %u W | gfxclk avg %u target %u soc %u uclk %u fclk %u MHz | act %u%% fan %u%% | reads %u fails %u bg %d ms",
                 (unsigned)m.tempEdgeC, (unsigned)m.tempHotspotC, (unsigned)m.tempMemC, (unsigned)m.socketW, (unsigned)m.boardW,
                 (unsigned)m.gfxAvgMHz, (unsigned)m.gfxTargetMHz, (unsigned)m.socMHz, (unsigned)m.uclkMHz, (unsigned)m.fclkMHz,
                 (unsigned)m.gfxActivity, (unsigned)m.fanPercent, (unsigned)reads, (unsigned)fails, ms);
    else
        snprintf(buf, sizeof buf, "rc=%d (1 no driver, 2 SMU message, 3 VRAM read, 4 table empty) smu_rc=0x%x resp=%u | reads %u fails %u bg %d ms",
                 rc, (unsigned)smuRc, (unsigned)smuResp, (unsigned)reads, (unsigned)fails, ms);
    return SYSCTL_OUT(req, buf, strlen(buf) + 1);
}
SYSCTL_PROC(_debug, OID_AUTO, phxsmu_metrics, CTLTYPE_STRING | CTLFLAG_RD | CTLFLAG_LOCKED, nullptr, 0, phxSmuMetricsSysctl, "A",
            "b223 one fresh GPU reading from the SMU metrics table: temperatures, power, clocks, activity, fan");

static int phxSmuMsSysctl SYSCTL_HANDLER_ARGS {
    int v = gSmMs;
    const int err = sysctl_handle_int(oidp, &v, 0, req);
    if (err || !req->newptr) return err;
    if (proc_suser(req->p)) return EPERM;
    if (v != 0 && (v < (int)kSmMinMs || v > (int)kSmMaxMs)) return EINVAL;
    if (!gPhx || !smSetup()) return ENXIO;
    IOLockLock(gSmLock);
    const int was = gSmMs;
    gSmMs = v;
    if (v && !was) gSmFailRun = 0;
    IOLockUnlock(gSmLock);
    if (v && !was) smArm();
    else if (!v && was) thread_call_cancel_wait(gSmCall);
    return 0;
}
SYSCTL_PROC(_debug, OID_AUTO, phxsmu_metrics_ms, CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_LOCKED, nullptr, 0, phxSmuMsSysctl, "I",
            "b223 root: 0 = no background GPU reading (default), 200..60000 = read the SMU table every N ms and publish phx-gpu-* properties on the PhxBringup service");

/* b224: start the background read by itself (1000 ms) so any app can read the phx-gpu-* values; -phxsmuoff keeps it off */
static void phxSmuMetricsAutostart() {
    char tmp[8];
    if (PE_parse_boot_argn("-phxsmuoff", tmp, sizeof tmp)) return;
    if (!gPhx || !smSetup()) return;
    IOLockLock(gSmLock);
    const int was = gSmMs;
    if (!was) { gSmMs = 1000; gSmFailRun = 0; }
    IOLockUnlock(gSmLock);
    if (!was) smArm();
}

// PhxBringup::stop: no read after the provider goes.
static void phxSmuMetricsStop() {
    if (!gSmInit) return;
    IOLockLock(gSmLock);
    gSmMs = 0;
    IOLockUnlock(gSmLock);
    thread_call_cancel_wait(gSmCall);
}
