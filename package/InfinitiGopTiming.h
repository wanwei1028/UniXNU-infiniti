// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <stdint.h>

namespace infiniti_gop {
// Accepted offer -> valid mapped response -> successful completion received.
// These are host-visible handoff times, not panel vblank or GPU execution timestamps.
struct Summary {
    uint64_t pending, client, peak;
    uint32_t count, lost;
};

class Window {
    Summary data{};
    bool locked = false;
    uint32_t lost = 0;

    void miss() { __atomic_fetch_add(&lost, 1u, __ATOMIC_RELAXED); }

public:
    // Completion never waits for the periodic reader. A busy sample is reported as lost.
    void record(uint64_t begin, uint64_t ready, uint64_t end)
    {
        if (!begin) return; // observation disabled at offer
        if (ready < begin || end < ready || __atomic_test_and_set(&locked, __ATOMIC_ACQUIRE)) {
            miss();
            return;
        }
        const uint64_t total = end - begin;
        if (data.count == UINT32_MAX || total > UINT64_MAX - data.pending - data.client) {
            miss();
        } else {
            data.pending += ready - begin;
            data.client += end - ready;
            if (total > data.peak) data.peak = total;
            ++data.count;
        }
        __atomic_clear(&locked, __ATOMIC_RELEASE);
    }

    Summary take()
    {
        if (__atomic_test_and_set(&locked, __ATOMIC_ACQUIRE)) return {}; // retain for next tick
        auto result = data;
        data = {};
        __atomic_clear(&locked, __ATOMIC_RELEASE);
        result.lost = __atomic_exchange_n(&lost, 0u, __ATOMIC_RELAXED);
        return result;
    }
};
} // namespace infiniti_gop
