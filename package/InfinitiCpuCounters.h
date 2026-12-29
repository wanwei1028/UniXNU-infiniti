// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <stdint.h>

namespace infiniti_cpu {
// One 64-bit cycle counter per cluster, not one per CPU. The counters can stop
// in idle. Their rate over the measured wall interval is not the selected OPP.
enum class State { Good, Unmapped, Unstable, NoBaseline, NoInterval, Regressed };

struct Reading {
    State state;
    uint64_t cycles;
};

// Reuse the PLK110's observed 32-bit MMIO accesses. A rollover between either
// half invalidates the pair. Never return an unchecked pair after the retry cap.
template<class ReadWord>
inline Reading readGclk(ReadWord load)
{
    for (unsigned i = 0; i < 4; ++i) {
        const uint32_t high = load(4U);
        const uint32_t low = load(0U);
        if (high == load(4U)) return {State::Good, (uint64_t(high) << 32) | low};
    }
    return {State::Unstable, 0};
}

constexpr Reading delta(Reading before, Reading after, uint64_t elapsedUs)
{
    if (after.state != State::Good) return after;
    if (before.state != State::Good) return {State::NoBaseline, 0};
    if (!elapsedUs) return {State::NoInterval, 0};
    if (after.cycles < before.cycles) return {State::Regressed, 0};
    return {State::Good, after.cycles - before.cycles};
}

// Bound the instant of the low-word load in the final coherent high/low/high
// read. The elapsed time between loads has an additional tick of uncertainty
// at either end of its range, because timestamps have finite resolution.
struct Stamp { uint64_t before, after; };
struct ActiveSpan {
    const char *error;
    uint64_t cycles = 0, minTicks = 0, maxTicks = 0;
};

// Local CPU only. An unchanged XNU thread switch count excludes a switch
// away and back to the same CPU. No bound on a different domain is implied.
// A remote domain can gate at any point in this wall interval.
constexpr ActiveSpan counterSpan(Reading first, Stamp a, Reading last, Stamp b)
{
    if (first.state != State::Good || last.state != State::Good ||
        first.cycles == UINT64_MAX || last.cycles == UINT64_MAX)
        return {"unavailable"};
    if (!a.before || a.after < a.before || b.before <= a.after || b.after < b.before ||
        b.before - a.after <= 1 || b.after - a.before >= UINT64_MAX / 1000000000ULL)
        return {"bad-time"};
    if (last.cycles < first.cycles) return {"regressed"};
    if (last.cycles == first.cycles) return {"stopped"};
    return {nullptr, last.cycles - first.cycles, b.before - a.after - 1, b.after - a.before + 1};
}

constexpr ActiveSpan activeSpan(int cpu, int endCpu, uint64_t switches, uint64_t endSwitches,
                                Reading first, Stamp a, Reading last, Stamp b)
{
    if (cpu < 0 || cpu >= 8 || cpu != endCpu || switches != endSwitches)
        return {"rescheduled"};
    return counterSpan(first, a, last, b);
}
} // namespace infiniti_cpu
