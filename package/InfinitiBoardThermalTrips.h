// SPDX-License-Identifier: BSD-2-Clause-Patent
// Offline PLK110 physical trip policy. No register bindings or device I/O.
// FDT pause and hotplug are independent requests, not proof of an applied
// action, and not the user-space shell temperature or a processor gear.
#pragma once
#include <stdint.h>

namespace infiniti_board_thermal {
enum class Zone : uint8_t {
    Cpu00, Cpu01, Cpu10, Cpu11, Cpu20, Cpu21, Cpu30, Cpu31,
    Cpu40, Cpu41, Cpu50, Cpu51, Cpu60, Cpu61, Cpu70, Cpu71,
    Llc00, Llc01, Llc10, Llc11, SysTherm0, Pmh0110G, Pmh0110I, Count
};
constexpr unsigned count = static_cast<unsigned>(Zone::Count);

struct Trip {
    int32_t rise, fall; // Linux thermal-zone units. Hysteresis exits strictly below fall.
    uint8_t mask;
};
struct Rule {
    Trip pause, hotplug;
};

constexpr Rule rule(Zone z)
{
    const auto i = static_cast<unsigned>(z);
    if (i < 20) {
        // Each CPU has two sensors. C0 LLC pauses 2..5, C1 LLC pauses 6..7.
        const uint8_t cpus = uint8_t(i < 16 ? 1U << (i / 2) : i < 18 ? 0x3cU : 0xc0U);
        return {{112000, 108000, cpus}, {114000, 108000, cpus}};
    }
    switch (z) {
    case Zone::SysTherm0: return {{78000, 70000, 0xfc}, {80000, 70000, 0xf8}};
    case Zone::Pmh0110G: return {{95000, 95000, 0x3c}, {}};
    case Zone::Pmh0110I: return {{95000, 95000, 0xc0}, {}};
    default: return {};
    }
}

struct Input {
    int32_t value = INT32_MIN;
    bool valid = false;
};
struct Scan {
    // Only verified sources freshly sampled in this scan may be marked valid.
    // A new tick must not relabel a cached value. Missing channels stay empty.
    uint64_t observedUs = 0;
    Input samples[count]{};
};

struct Requests {
    uint8_t pause = 0, hotplug = 0;
    uint32_t observed = 0;
};

class Policy {
    uint64_t lastUs_ = 0;
    uint32_t paused_ = 0, hotplugged_ = 0;
    Requests requests_{};

    static void latch(uint32_t &bits, uint32_t bit, Trip t, int32_t value)
    {
        if (!t.mask) return;
        if (value >= t.rise) bits |= bit;
        else if (value < t.fall) bits &= ~bit;
    }
public:
    // Serialized, one scan per tick. Every physical source has its own latch.
    // A missing, duplicate or out-of-order update never retracts a hot vote.
    bool update(const Scan &scan)
    {
        if (scan.observedUs <= lastUs_) return false;
        lastUs_ = scan.observedUs;
        requests_ = {};
        for (unsigned i = 0; i < count; ++i) {
            const auto &s = scan.samples[i];
            const Rule r = rule(static_cast<Zone>(i));
            const uint32_t bit = 1U << i;
            if (s.valid && s.value != INT32_MIN && s.value != INT32_MAX) {
                requests_.observed |= bit;
                latch(paused_, bit, r.pause, s.value);
                latch(hotplugged_, bit, r.hotplug, s.value);
            }
            if (paused_ & bit) requests_.pause |= r.pause.mask;
            if (hotplugged_ & bit) requests_.hotplug |= r.hotplug.mask;
        }
        return true;
    }
    Requests requests() const { return requests_; }
};
static_assert(count < 32);
} // namespace infiniti_board_thermal
