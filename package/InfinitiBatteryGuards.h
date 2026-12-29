// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "InfinitiOdmThermal.h"

namespace infiniti_odm {
// Separate clocks and retained values for BATTMGR and the optional NTC.
// A quiet source may hold its own last vote, never the other sensor's peak.
struct BatteryGuards {
    Battery::Snapshot bat{}, ntc{};

    Battery::Snapshot update(uint64_t batWord, uint64_t ntcWord, uint64_t nowMs)
    {
        bat = Battery::snapshot(batWord, nowMs, bat.guardCentiC);
        ntc = Battery::snapshot(ntcWord, nowMs, ntc.guardCentiC);
        if (bat.guardCentiC == ntc.guardCentiC)
            return {bat.guardCentiC, bat.fresh && ntc.fresh};
        return bat.guardCentiC > ntc.guardCentiC ? bat : ntc;
    }
};

// One serialized publisher in the battery work loop. Use acquisition time
// including sleep. A stale or out-of-order reply cannot refresh a cold vote.
class SubboardGuard {
    uint64_t word_ = 0;
public:
    uint64_t load() const { return __atomic_load_n(&word_, __ATOMIC_ACQUIRE); }
    void publish(int32_t centiC, uint64_t sampledUs, uint64_t nowMs)
    {
        const uint64_t at = sampledUs / 1000;
        const uint64_t word = Battery::encode(centiC, at);
        const uint64_t prior = load();
        if (!word || !sampledUs || at > nowMs || nowMs - at > Battery::maxAgeMs ||
            ((prior & 0x7fff) && at <= (prior >> 16))) {
            __atomic_fetch_or(&word_, Battery::lostLink, __ATOMIC_ACQ_REL);
            return;
        }
        __atomic_store_n(&word_, word, __ATOMIC_RELEASE);
    }
};
} // namespace infiniti_odm
