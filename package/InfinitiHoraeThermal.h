// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "InfinitiOdmThermal.h"
#include "InfinitiShellThermal.h"

namespace infiniti_horae {
enum class Display : uint8_t { Unknown, Off, On };

// Exact inclusive crossings of the shell maximum in milli-C. An observed
// mTemp (whole degrees) at a level change does not establish these values.
struct Edge {
    int32_t rise = INT32_MAX, fall = INT32_MIN;
    uint32_t riseMs = UINT32_MAX, fallMs = UINT32_MAX; // absent, not zero dwell
};

// One immutable, qualified global context and a contiguous range only.
// A missing edge splits a range. Never bridge it or extend the end rows.
// Scene selections, HAL severity and charger levels are not global gears.
struct Profile {
    Display display = Display::Unknown;
    int first = -1, last = -1;
    int32_t minMilliC = 0, maxMilliC = 0;
    uint16_t maxAgeMs = 0;
    Edge edges[sizeof(infiniti_odm::kGlobal) / sizeof(infiniti_odm::kGlobal[0]) - 1]{};

    constexpr bool valid() const
    {
        if ((display != Display::On && display != Display::Off) || !maxAgeMs ||
            first < 0 || first >= last || last > int(sizeof(edges) / sizeof(edges[0])) ||
            minMilliC >= maxMilliC || minMilliC == INT32_MIN || maxMilliC == INT32_MAX) return false;
        for (int i = first; i < last; ++i) {
            const Edge &e = edges[i];
            if (e.fall < minMilliC || e.rise > maxMilliC || e.fall >= e.rise) return false;
            if (e.riseMs == UINT32_MAX || e.fallMs == UINT32_MAX) return false;
            if (i > first && (e.rise <= edges[i - 1].rise || e.fall <= edges[i - 1].fall)) return false;
        }
        return true;
    }
};

enum class Status : uint8_t { Unqualified, Stale, Outside, NeedSeed, Observed, Stable, Pending, Changed };

struct Decision {
    Status status;
    int gear = -1;
    uint64_t observedMs = 0;
    uint16_t maxAgeMs = 0;

    // Invoked once per new measurement, never on polling ticks. Invalidate
    // drops boost but keeps existing normal CPU, GPU and park restrictions.
    bool forward(infiniti_odm::SharedGear &target, uint64_t nowMs) const
    {
        if (gear >= 0) return target.publish(gear, observedMs, nowMs, maxAgeMs);
        target.invalidate();
        return false;
    }
};

// One serialized owner, mach_continuous_time. Require a trusted seed after
// gaps and display/context changes. Never assume boot starts in gear zero.
class Selector {
    const Profile *profile_ = nullptr;
    int gear_ = -1, pending_ = -1;
    uint64_t lastUs_ = 0, sinceUs_ = 0;

    Decision stop(Status reason)
    {
        gear_ = pending_ = -1;
        return {reason};
    }
public:
    // The caller supplies one immutable profile per validated context, with
    // static lifetime. Observed is a simultaneous confirmed global selection.
    [[nodiscard]] Decision step(const Profile &p, Display display,
                                const infiniti_shell::Surfaces &s, uint64_t nowUs,
                                int observed = -1)
    {
        if (!p.valid() || p.display != display) return stop(Status::Unqualified);
        int32_t t;
        const uint64_t us = s.front.timestampUs;
        if (!us || us != s.frame.timestampUs || us != s.back.timestampUs ||
            s.front.milliC == INT32_MIN || s.frame.milliC == INT32_MIN || s.back.milliC == INT32_MIN ||
            !infiniti_shell::maximumMilliC(s, nowUs, uint64_t(p.maxAgeMs) * 1000, t))
            return stop(Status::Stale);
        const uint64_t at = us / 1000;
        if (lastUs_ && at <= lastUs_ / 1000) return stop(Status::Stale);
        if (&p != profile_ || us - lastUs_ > uint64_t(p.maxAgeMs) * 1000) {
            profile_ = &p;
            gear_ = pending_ = -1;
        }
        lastUs_ = us;
        if (t < p.minMilliC || t > p.maxMilliC) return stop(Status::Outside);
        if (observed != -1) {
            if (observed < p.first || observed > p.last) return stop(Status::Outside);
            gear_ = observed;
            pending_ = -1;
            return {Status::Observed, gear_, at, p.maxAgeMs};
        }
        if (gear_ < 0) return stop(Status::NeedSeed);

        const bool up = gear_ < p.last && t >= p.edges[gear_].rise;
        const bool down = gear_ > p.first && t <= p.edges[gear_ - 1].fall;
        if (!up && !down) {
            pending_ = -1;
            return {Status::Stable, gear_, at, p.maxAgeMs};
        }
        // A multi-level jump needs separate evidence for skipped gears.
        if ((up && gear_ + 1 < p.last && t >= p.edges[gear_ + 1].rise) ||
            (down && gear_ - 1 > p.first && t <= p.edges[gear_ - 2].fall))
            return stop(Status::NeedSeed);
        const int next = up ? gear_ + 1 : gear_ - 1;
        if (pending_ != next) {
            pending_ = next;
            sinceUs_ = us;
        }
        const uint32_t dwell = up ? p.edges[gear_].riseMs : p.edges[gear_ - 1].fallMs;
        if (us - sinceUs_ < uint64_t(dwell) * 1000)
            return {Status::Pending, gear_, at, p.maxAgeMs};
        gear_ = next;
        pending_ = -1;
        return {Status::Changed, gear_, at, p.maxAgeMs};
    }
};
} // namespace infiniti_horae
