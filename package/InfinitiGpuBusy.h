// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <stdint.h>

// Pure arithmetic for the Gen8 GMUCX XOCLK_0 GPU-busy counter.
// No MMIO, power transitions, clocks, HFI messages or shared mutable state.
namespace infiniti_gpu_busy {
constexpr uint32_t xoHz = 19200000U;
constexpr uint64_t modulus = 1ULL << 32;

// Only the low byte selects counter zero. The other selector fields may be in use.
constexpr bool configured(uint32_t busyMask, uint32_t xoSelect, uint32_t enabled)
{
    return busyMask == 0xff000000U && (xoSelect & 0xffU) == 0x20U && enabled == 1U;
}

struct Sample {
    uint64_t generation;     // Nonzero lifetime of the enabled, configured counter.
    uint64_t before, after;  // Increasing 19.2 MHz timestamps bracketing one counter read.
    uint32_t busy;           // XOCLK_L_0. Zero is a valid reading.
    bool valid;              // Only if powered, configured, stable, and every read succeeded.
};

enum class Status : uint8_t {
    Unavailable, Generation, Clock, WrapAmbiguous, ImpossibleBusy, Ok
};

struct Interval {
    Status status;
    uint32_t busyTicks;
    uint32_t elapsedMin, elapsedMax;
    uint32_t busyUs;         // Rounded down, preserving the original ticks above.
    uint32_t minBasisPoints, maxBasisPoints;
};

constexpr Interval measure(const Sample &a, const Sample &b)
{
    Interval out{};
    if (!a.valid || !b.valid) return out;
    if (!a.generation || a.generation != b.generation) {
        out.status = Status::Generation;
        return out;
    }
    if (a.before > a.after || b.before > b.after || b.before <= a.after) {
        out.status = Status::Clock;
        return out;
    }
    const uint64_t longest = b.after - a.before;
    const uint64_t shortest = b.before - a.after;
    if (longest >= modulus) {
        out.status = Status::WrapAmbiguous;
        return out;
    }
    const uint32_t busy = uint32_t(b.busy - a.busy);
    if (busy > longest) {
        out.status = Status::ImpossibleBusy;
        return out;
    }
    // The true duration is between the brackets and cannot be shorter than
    // the busy time. A fully busy interval may overlap either timestamp read.
    const uint64_t possibleMin = shortest < busy ? busy : shortest;
    out.status = Status::Ok;
    out.busyTicks = busy;
    out.elapsedMin = uint32_t(shortest);
    out.elapsedMax = uint32_t(longest);
    out.busyUs = uint32_t(uint64_t(busy) * 10U / 192U);
    out.minBasisPoints = uint32_t(uint64_t(busy) * 10000U / longest);
    out.maxBasisPoints = uint32_t((uint64_t(busy) * 10000U + possibleMin - 1) / possibleMin);
    return out;
}
} // namespace infiniti_gpu_busy
