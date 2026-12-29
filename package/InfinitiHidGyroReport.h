// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once

#include <stdint.h>

constexpr uint8_t kInfinitiGyroUsagePage = 0x20;
constexpr uint8_t kInfinitiGyroUsage = 0x7a;
constexpr uint8_t kInfinitiGyroReportId = 1;
constexpr uint32_t kInfinitiGyroRateHz = 50U;
constexpr uint32_t kInfinitiGyroReportIntervalUs = 1000000U / kInfinitiGyroRateHz;
constexpr int32_t kInfinitiGyroLimitMrad = 100000;

// Standard Sensor-page Gyrometer and angular-velocity X/Y/Z.
// SI Rotation, radians per second (0xf012), exponent -3.
// Signed 32-bit fields preserve the SSC transformation's milli-radian units
// across the full sensor range, including rates above 32.767 rad/s.
constexpr uint8_t kInfinitiGyroDescriptor[] = {
    0x05, kInfinitiGyroUsagePage,
    0x09, kInfinitiGyroUsage,
    0xa1, 0x01,
    0x85, kInfinitiGyroReportId,
    0x17, 0x60, 0x79, 0xfe, 0xff, 0x27, 0xa0, 0x86, 0x01, 0x00, // Logical ±100000.
    0x37, 0x60, 0x79, 0xfe, 0xff, 0x47, 0xa0, 0x86, 0x01, 0x00, // Physical ±100000.
    0x66, 0x12, 0xf0, 0x55, 0x0d,
    0x0a, 0x57, 0x04, 0x0a, 0x58, 0x04, 0x0a, 0x59, 0x04,
    0x75, 0x20, 0x95, 0x03, 0x81, 0x02,
    0xc0,
    // Publish the Apple rotation rate usage on the same interface.
    // The first collection owns the only report and the standard XYZ axes.
    0x06, 0x00, 0xff, 0x09, 0x09, 0xa1, 0x01, 0xc0
};

struct InfinitiHidGyroReport {
    uint8_t id;
    uint8_t axes[3][4];
};
static_assert(sizeof(InfinitiHidGyroReport) == 13);

constexpr bool infinitiPackHidGyro(int32_t x, int32_t y, int32_t z, InfinitiHidGyroReport &out)
{
    const int32_t axes[] = {x, y, z};
    for (const auto value : axes)
        if (value < -kInfinitiGyroLimitMrad || value > kInfinitiGyroLimitMrad) return false;

    out.id = kInfinitiGyroReportId;
    for (unsigned i = 0; i < 3; ++i) {
        const auto bits = static_cast<uint32_t>(axes[i]);
        for (unsigned byte = 0; byte < 4; ++byte)
            out.axes[i][byte] = static_cast<uint8_t>(bits >> (8U * byte));
    }
    return true;
}

#if defined(KERNEL)
extern "C" int infiniti_hid_submit_gyro(const InfinitiHidGyroReport &report, uint64_t timestamp);
#endif
