// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <stdint.h>

namespace infiniti_cpu {
// XNU PROCESSOR_CPU_LOAD_INFO returns 32-bit cumulative counters in 10 ms
// units (osfmk/kern/clock.c clock_timebase_init, processor.c processor_info).
// A snapshot is invalid for a missing, offline or failed processor query.
struct Ticks {
    uint32_t user, system, idle;
    bool valid;
};

struct Load {
    int busy[8];       // permille per logical CPU, -1 for unavailable
    int mean[2];       // weighted by each CPU's observed ticks
    int peak[2];       // busiest CPU in the domain, not a temporal maximum
    unsigned valid;
};

constexpr int permille(uint64_t busy, uint64_t total)
{
    return total ? int((busy * 1000 + total / 2) / total) : -1;
}

inline Load cpuLoad(const Ticks (&before)[8], const Ticks (&after)[8], uint64_t elapsedUs)
{
    Load out{};
    uint64_t busy[2]{}, total[2]{};
    // Each counter is independently truncated to ticks. Reject gaps in the
    // accounting (including counter resets) rather than filling them as idle.
    constexpr uint64_t tickUs = 10000;
    const auto expected = elapsedUs / tickUs;
    for (unsigned i = 0; i < 8; ++i) {
        out.busy[i] = -1;
        if (!before[i].valid || !after[i].valid || !expected || expected > UINT32_MAX) continue;
        const uint64_t user = uint32_t(after[i].user - before[i].user);
        const uint64_t system = uint32_t(after[i].system - before[i].system);
        const uint64_t idle = uint32_t(after[i].idle - before[i].idle);
        const auto active = user + system;
        const auto observed = active + idle;
        if (!observed || observed + 3 < expected || observed > expected + 3) continue;
        out.valid |= 1U << i;
        out.busy[i] = permille(active, observed);
        const unsigned d = i < 6 ? 0 : 1;
        busy[d] += active;
        total[d] += observed;
        if (out.busy[i] > out.peak[d]) out.peak[d] = out.busy[i];
    }
    constexpr unsigned masks[] = {0x3f, 0xc0};
    for (unsigned d = 0; d < 2; ++d) {
        if ((out.valid & masks[d]) != masks[d]) out.mean[d] = out.peak[d] = -1;
        else out.mean[d] = permille(busy[d], total[d]);
    }
    return out;
}
} // namespace infiniti_cpu
