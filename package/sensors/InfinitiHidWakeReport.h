// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once

#include "InfinitiWakeGesture.h"

constexpr uint16_t kInfinitiWakeUsagePage = 0xff0c;
constexpr uint8_t kInfinitiWakeUsage = 3;
constexpr uint8_t kInfinitiWakeReportID = 1;

struct InfinitiHidWakeReport {
    uint8_t reportID;
    infiniti_wake::Type6Report payload;
};
static_assert(sizeof(InfinitiHidWakeReport) == 26U);

constexpr uint8_t kInfinitiWakeDescriptor[] = {
    0x06, 0x0c, 0xff,       // Vendor Sensor page.
    0x09, kInfinitiWakeUsage,
    0xa1, 0x01,             // Application: stock HID Sensor personality matches ff0c:3.
    0x06, 0x00, 0xff,
    0x09, 0x23,
    0xa1, 0x00,             // Physical: IOHIDEventDriver treats ff00:23 as a vendor message.
    0x85, kInfinitiWakeReportID,
    0x06, 0x0c, 0xff,
    0x09, kInfinitiWakeUsage,
    0x15, 0x00,
    0x26, 0xff, 0x00,
    0x75, 0x08,
    0x95, sizeof(infiniti_wake::Type6Report),
    0x81, 0x02,             // Input: one usage for the 25-byte Type-6 data element.
    0xc0, 0xc0,
};
