// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <stdint.h>

namespace infiniti_dvfs {
enum C1ThermalState : uint32_t {
    kC1ThermalOpen = 0u,
    kC1ThermalConstrained = 1u,
    kC1ThermalParked = 2u,
};

// Battery readings are diagnostic only for CPU scheduling.
// A verified OEM core-count limit and emergency trips take precedence in
// publishSchedHints. Only the C1 die and sleep take part in this fallback.
constexpr uint32_t updateC1ThermalState(uint32_t prevState, bool c1Valid, int c1DeciC,
                                        bool sleeping)
{
    if (sleeping || (c1Valid && c1DeciC >= 910)) {
        return kC1ThermalParked;
    }
    if (prevState >= kC1ThermalParked) {
        if (c1Valid && c1DeciC < 850) {
            return kC1ThermalConstrained;
        }
        return kC1ThermalParked;
    }
    if (prevState == kC1ThermalOpen) {
        if (c1Valid && c1DeciC >= 850) {
            return kC1ThermalConstrained;
        }
        return kC1ThermalOpen;
    }
    if (c1Valid && c1DeciC < 800) {
        return kC1ThermalOpen;
    }
    return kC1ThermalConstrained;
}

} // namespace infiniti_dvfs
