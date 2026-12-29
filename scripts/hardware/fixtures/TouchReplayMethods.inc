// SPDX-License-Identifier: BSD-2-Clause-Patent
// Board HID report logic used by the synthetic contact replay.
IOReturn InfinitiHidInput::send(const void *bytes, unsigned size, uint64_t timestamp)
{
    auto *loop = getWorkLoop();
    SendArgs args{bytes, size, timestamp};
    const IOReturn rc = loop && reportBuffer ? loop->runAction(sendAction, this, &args) : kIOReturnNotReady;
    if (capturingTouchTrace) capturedTouchTrace.observe(*static_cast<const TouchReport *>(bytes), rc);
    return rc;
}

void InfinitiHidInput::touch(const uint32_t *xs, const uint32_t *ys, unsigned mask, unsigned maxX, unsigned maxY, uint64_t sampleTimeAbs)
{
    if (!maxX || !maxY) return;
    Point points[contacts];
    __builtin_memcpy(points, last, sizeof(points));
    bool changed = mask != previous;
    for (unsigned id = 0; id < contacts; ++id) {
        if (!(mask & (1U << id))) continue;
        const Point p{normalize(xs[id], maxX), normalize(ys[id], maxY)};
        changed |= p.x != last[id].x || p.y != last[id].y;
        points[id] = p;
    }
    if (!changed) return;
    const auto report = packTouch(points, mask, previous);
    const IOReturn rc = send(&report, sizeof(report), sampleTimeAbs);
    if (rc == kIOReturnSuccess) {
        __builtin_memcpy(last, points, sizeof(last));
        previous = mask;
        if (mask) {
            __atomic_fetch_add(&deliveredTouchEpoch, 1U, __ATOMIC_RELAXED);
        }
    }
    const unsigned n = ++touchReports;
    if (n <= 5 || n == 50 || n == 200)
        IOLog("Infiniti HID: touch #%u contacts=%u status=%#x\n", n, report.count, rc);
}

void InfinitiHidInput::tracedTouch(const uint32_t *xs, const uint32_t *ys, unsigned mask,
    unsigned maxX, unsigned maxY, uint64_t sampleTimeAbs, InfinitiTouchTraceStats *trace)
{
    if (trace) {
        capturedTouchTrace = {};
        capturingTouchTrace = true;
    }
    touch(xs, ys, mask, maxX, maxY, sampleTimeAbs);
    if (trace) {
        capturingTouchTrace = false;
        *trace = capturedTouchTrace;
    }
}
