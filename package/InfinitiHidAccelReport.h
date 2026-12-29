// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once

#include <stdint.h>

constexpr uint8_t kInfinitiAccelUsagePage = 0x20;
constexpr uint8_t kInfinitiAccelUsage = 0x73;
constexpr uint8_t kInfinitiAccelReportId = 1;
constexpr uint32_t kInfinitiAccelReportIntervalUs = 40000U;

// Sensor page Acceleration Axis X/Y/Z, three signed milli-g values.
// HID unit G (0x1a) with exponent -3 yields g in the event driver's IOFixed conversion.
constexpr uint8_t kInfinitiAccelDescriptor[] = {
    0x05, kInfinitiAccelUsagePage,
    0x09, kInfinitiAccelUsage,
    0xa1, 0x01,
    0x85, kInfinitiAccelReportId,
    0x16, 0x01, 0x80, 0x26, 0xff, 0x7f, // Logical [-32767, 32767].
    0x36, 0x01, 0x80, 0x46, 0xff, 0x7f, // Physical [-32767, 32767].
    0x65, 0x1a, 0x55, 0x0d,
    0x0a, 0x53, 0x04, 0x0a, 0x54, 0x04, 0x0a, 0x55, 0x04,
    0x75, 0x10, 0x95, 0x03, 0x81, 0x02,
    0xc0,
    // Publish the Apple acceleration usage on the same interface.
    // The first collection owns the only report and the standard XYZ axes.
    0x06, 0x00, 0xff, 0x09, 0x03, 0xa1, 0x01, 0xc0
};

struct InfinitiHidAccelReport {
    uint8_t id;
    uint8_t axes[3][2];
};
static_assert(sizeof(InfinitiHidAccelReport) == 7);

constexpr bool infinitiPackHidAccel(int32_t x, int32_t y, int32_t z, InfinitiHidAccelReport &out)
{
    const int32_t axes[] = {x, y, z};
    for (const auto value : axes)
        if (value < -32767 || value > 32767) return false;

    out.id = kInfinitiAccelReportId;
    for (unsigned i = 0; i < 3; ++i) {
        const uint16_t bits = static_cast<uint16_t>(axes[i]);
        out.axes[i][0] = static_cast<uint8_t>(bits);
        out.axes[i][1] = static_cast<uint8_t>(bits >> 8);
    }
    return true;
}

#if defined(KERNEL)
extern "C" int infiniti_hid_submit_accel(const InfinitiHidAccelReport &report, uint64_t timestamp);
#endif
