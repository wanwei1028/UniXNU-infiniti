// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once

#include <stdint.h>

constexpr unsigned kInfinitiTouchContacts = 10;
constexpr uint32_t kInfinitiTouchReportIntervalUs = 8333U;
constexpr uint32_t kInfinitiButtonReportIntervalUs = 8000U;

using InfinitiTouchSinkFn = void (*)(
    const uint32_t *xs,
    const uint32_t *ys,
    unsigned mask,
    unsigned maxX,
    unsigned maxY,
    uint64_t sampleTimeAbs);

struct InfinitiTouchPoint {
    uint16_t x;
    uint16_t y;
};

struct InfinitiTouchReport {
    uint8_t id;
    uint8_t finger[kInfinitiTouchContacts][6];
    uint8_t count;
};
static_assert(sizeof(InfinitiTouchReport) == 62);

struct InfinitiTouchTraceStats {
    unsigned tips = 0, lifts = 0, records = 0;
    int status = 0;
    bool attempted = false;

    void observe(const InfinitiTouchReport &report, int rc)
    {
        for (const auto &finger : report.finger) {
            tips += (finger[0] & 1U) != 0;
            lifts += (finger[0] & 3U) == 2U;
        }
        records = report.count;
        status = rc;
        attempted = true;
    }
};

using InfinitiTouchTraceSinkFn = void (*)(
    const uint32_t *, const uint32_t *, unsigned, unsigned, unsigned, uint64_t, InfinitiTouchTraceStats *);

constexpr uint16_t infinitiNormalizeTouch(uint32_t value, unsigned max)
{
    return uint16_t((uint64_t(value <= max ? value : max) * 32767U + max / 2U) / max);
}

constexpr InfinitiTouchReport infinitiPackTouch(
    const InfinitiTouchPoint (&points)[kInfinitiTouchContacts],
    unsigned active,
    unsigned previous)
{
    InfinitiTouchReport report{3, {}, 0};
    for (unsigned id = 0; id < kInfinitiTouchContacts; ++id) {
        const unsigned bit = 1U << id;
        auto *finger = report.finger[id];
        finger[1] = uint8_t(id);
        if (!((active | previous) & bit)) {
            finger[0] = 0;
            continue;
        }
        const auto &p = points[id];
        finger[0] = (active & bit) ? 3U : 2U;
        finger[2] = uint8_t(p.x);
        finger[3] = uint8_t(p.x >> 8);
        finger[4] = uint8_t(p.y);
        finger[5] = uint8_t(p.y >> 8);
        ++report.count;
    }
    return report;
}

extern "C" {
void native_touch_set_sink(InfinitiTouchSinkFn);
void native_touch_set_trace_sink(InfinitiTouchTraceSinkFn);
void native_buttons_set_sink(void (*)(unsigned));
void infiniti_hid_send_wake_pulse(void);
bool infiniti_hid_start_pickup();
int infiniti_hid_submit_pickup(uint32_t notification, uint32_t orientation, uint64_t timestamp);
}
