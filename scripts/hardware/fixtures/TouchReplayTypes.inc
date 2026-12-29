// SPDX-License-Identifier: BSD-2-Clause-Patent
// Board HID report logic used by the synthetic contact replay.
using Point = InfinitiTouchPoint;
using TouchReport = InfinitiTouchReport;

constexpr uint16_t normalize(uint32_t value, unsigned max)
{
    return infinitiNormalizeTouch(value, max);
}

constexpr TouchReport packTouch(const Point (&points)[contacts], unsigned active, unsigned previous)
{
    return infinitiPackTouch(points, active, previous);
}
