// SPDX-License-Identifier: BSD-2-Clause-Patent
#ifndef INFINITI_WAKE_GESTURE_H
#define INFINITI_WAKE_GESTURE_H

#include <stdint.h>

namespace infiniti_wake {

constexpr uint32_t kDetected = 1U;
constexpr uint32_t kDismissed = 2U;
constexpr uint64_t kFallbackDelayMs = 300U;

struct Type6Report {
    uint8_t bytes[25];
};

inline bool pack(uint32_t flags, uint32_t orientation, uint64_t detectedUs,
                 uint64_t deliveredUs, Type6Report &report)
{
    const auto notification = static_cast<uint8_t>(flags & 0xffU);
    if (notification != kDetected && notification != kDismissed) return false;
    const auto orient = static_cast<uint8_t>(orientation >= 1U && orientation <= 4U ? orientation : 1U);
    report = {{6U, notification, 0U, 1U, 1U, 1U, orient}};
    // CoreMotion 24A446 reads little-endian uint64_t timestamps at offsets 9 and 17.
    for (unsigned i = 0; i < 8U; ++i) {
        report.bytes[9U + i] = static_cast<uint8_t>(detectedUs >> (8U * i));
        report.bytes[17U + i] = static_cast<uint8_t>(deliveredUs >> (8U * i));
    }
    return true;
}

enum class FallbackAction { Idle, Pending, Fire };

// The sensor lock serializes this timer with the board's display transition hook.
struct Fallback {
    uint64_t deadlineMs;

    void cancel() { deadlineMs = 0; }

    void arm(uint32_t notification, bool displayOn, bool enabled, uint64_t nowMs)
    {
        if (notification != kDetected || displayOn || !enabled || deadlineMs != 0U) return;
        deadlineMs = nowMs <= UINT64_MAX - kFallbackDelayMs ? nowMs + kFallbackDelayMs : UINT64_MAX;
    }

    FallbackAction poll(bool displayOn, uint64_t nowMs)
    {
        if (displayOn) cancel();
        if (deadlineMs == 0U) return FallbackAction::Idle;
        if (nowMs < deadlineMs) return FallbackAction::Pending;
        cancel();
        return FallbackAction::Fire;
    }
};

} // namespace infiniti_wake
#endif
