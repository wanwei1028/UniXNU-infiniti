// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <stddef.h>
#include <stdint.h>

namespace infiniti_tsens {
// PLK110 Canoe FDT and Android iomem. A descriptor matches a fixed profile,
// never a user-provided register address. A binding is not a power guarantee.
enum class Binding : uint8_t { None, CpuV1, CpuGpuV2 };
struct Bank {
    uint32_t tm, srot, sensors, mask;
};
constexpr unsigned gpuBank = 2;
constexpr Bank banks[] = {
    {0x0c22a000, 0x0c223000, 12, 0xfff}, // TSENS1: CPU0..5
    {0x0c22c000, 0x0c225000,  4, 0x00f}, // TSENS3: CPU6..7
    {0x0c22e000, 0x0c227000, 12, 0x7ff}, // TSENS5: GPU0..10; channel 11 is DDR
};

constexpr unsigned bankCount(Binding binding)
{
    return binding == Binding::CpuGpuV2 ? 3U : binding == Binding::CpuV1 ? 2U : 0U;
}

// Each little-endian triple is TM, SROT and the physical sensor count.
// The exact observation masks are part of the fixed table, not the descriptor.
inline bool matchesBinding(const uint8_t *bytes, size_t length, Binding binding = Binding::CpuV1)
{
    const unsigned n = bankCount(binding);
    if (!n || !bytes || length != n * 12U) return false;
    auto take = [&bytes](uint32_t value) {
        for (unsigned i = 0; i < 4; ++i)
            if (*bytes++ != ((value >> (8 * i)) & 0xffU)) return false;
        return true;
    };
    for (unsigned i = 0; i < n; ++i) {
        const auto &bank = banks[i];
        if (!take(bank.tm) || !take(bank.srot) || !take(bank.sensors)) return false;
    }
    return true;
}

// OnePlusOSS d56830f6 and common 4f5102fd, drivers/thermal/qcom/tsens-v2.c
// and tsens.c. Signed 12-bit deci-Celsius and per-sensor validity.
constexpr unsigned controlOffset = 4, statusOffset = 0xa0, readyOffset = 0xe4;
constexpr uint32_t validBit = 1U << 21;
enum class Window : uint8_t { Control, Temperature };
struct Range {
    uint32_t address, length;
};
constexpr Range rangeFor(Binding binding, unsigned domain, Window window)
{
    if (domain >= bankCount(binding)) return {};
    if (window == Window::Control) return {banks[domain].srot, controlOffset + 4};
    if (window == Window::Temperature) return {banks[domain].tm, readyOffset + 4};
    return {};
}
constexpr bool canRead(Binding binding, unsigned domain, Window window, unsigned offset)
{
    if (domain >= bankCount(binding)) return false;
    if (window == Window::Control) return offset == controlOffset;
    if (window != Window::Temperature) return false;
    if (offset == readyOffset) return true;
    if (offset < statusOffset || (offset & 3U)) return false;
    const unsigned channel = (offset - statusOffset) / 4;
    return channel < banks[domain].sensors && (banks[domain].mask & (1U << channel));
}
static_assert(!canRead(Binding::CpuGpuV2, gpuBank, Window::Temperature, statusOffset + 44),
              "The GPU observer must never read DDR");
static_assert(readyOffset + 4 <= 0x1ff && statusOffset + 4 * 12 <= readyOffset,
              "Read windows must fit the DT resources");

enum class State { Good, Disabled, NotReady, Incomplete, BadBank };
// TRDY bit snapshots are diagnostic. -1 means unread, -2 an invalid bus word.
struct Trdy {
    int before = -1, after = -1;
};
// With a missing channel the highest VALID sample is only a lower bound.
// Such a bound may increase protection but can never authorize cooling.
struct Peak {
    int deciC = INT32_MIN;
    bool complete = false;
    constexpr bool present() const { return deciC != INT32_MIN; }
    constexpr bool mayUpdate(int previousDeciC) const
    {
        return present() && (complete || deciC > previousDeciC);
    }
    constexpr unsigned guardSeverity(unsigned previous, unsigned proposed) const
    {
        return !complete && proposed < previous ? previous : proposed;
    }
};
// Diagnostic metadata for this scan only. Preserve the full VALID status
// word (including flags) without another MMIO read or a cached fallback.
struct Evidence {
    uint32_t validMask = 0;
    int channel = -1;
    uint32_t raw = 0;
};
struct Readings {
    Binding binding = Binding::None;
    Peak group[3]{};
    Evidence evidence[3]{};
    constexpr Peak die() const
    {
        Peak result{INT32_MIN, true}; // Without a binding, battery policy runs independently.
        for (unsigned i = 0; i < bankCount(binding); ++i) {
            if (group[i].deciC > result.deciC) result.deciC = group[i].deciC;
            result.complete = result.complete && group[i].complete;
        }
        return result;
    }
};
struct Sample {
    State state;
    uint32_t validMask;
    int hottestDeciC; // usable only for Good
    Trdy trdy{};
    int partialPeakDeciC = INT32_MIN;
    int hottestChannel = -1;
    uint32_t hottestRaw = 0;
    constexpr Evidence evidence() const { return {validMask, hottestChannel, hottestRaw}; }
    constexpr Peak peak() const
    {
        if (state == State::Good) return {hottestDeciC, true};
        if (state == State::Incomplete && validMask) return {partialPeakDeciC, false};
        return {};
    }
};

template<class LoadControl, class LoadStatus>
inline Sample sample(unsigned domain, LoadControl control, LoadStatus status,
                     Binding binding = Binding::CpuV1)
{
    if (domain >= bankCount(binding)) return {State::BadBank, 0, 0};
    const uint32_t ctrl = control(controlOffset);
    if ((ctrl & 3U) != 1U) return {State::Disabled, 0, 0}; // enabled and out of reset
    // Both ADT profiles describe qcom,tsens-v2. OnePlusOSS d56830f6
    // tsens-v2.c uses get_temp_tsens_valid. Only VER_0 waits for global
    // TRDY in get_temp_common. Sample each v2 temperature and its VALID
    // bit in the same load, even during a conversion. Keep rejecting
    // all-ones reads. Never report a partial group as a complete reading.
    const auto readTrdy = [&]() {
        const uint32_t word = status(readyOffset);
        return word == UINT32_MAX ? -2 : int(word & 1U);
    };
    Trdy trdy;
    trdy.before = readTrdy();
    if (trdy.before < 0) return {State::NotReady, 0, 0, trdy};
    const auto &bank = banks[domain];
    int hottest = -2048, channel = -1;
    uint32_t raw = 0;
    uint32_t mask = 0;
    for (unsigned i = 0; i < bank.sensors; ++i) {
        if (!(bank.mask & (1U << i))) continue; // skip before any load
        // OnePlusOSS tsens_hw_to_mC allows up to three reads during a
        // conversion. A bus error ends this channel immediately. Even if
        // two invalid words agree, require VALID before lifting a cap.
        const unsigned offset = statusOffset + 4U * i;
        uint32_t word = status(offset);
        for (unsigned retry = 0; retry < 2 && word != UINT32_MAX && !(word & validBit); ++retry)
            word = status(offset);
        if (word == UINT32_MAX || !(word & validBit)) continue;
        const int temp = int(word & 0xfffU) - ((word & 0x800U) ? 4096 : 0);
        // The first VALID channel wins ties, including the signed minimum.
        if (!mask || temp > hottest) {
            hottest = temp;
            channel = int(i);
            raw = word;
        }
        mask |= 1U << i;
    }
    trdy.after = readTrdy();
    if (trdy.after < 0 || (control(controlOffset) & 3U) != 1U)
        return {State::NotReady, 0, 0, trdy};
    if (mask != bank.mask)
        return {State::Incomplete, mask, 0, trdy, mask ? hottest : INT32_MIN, channel, raw};
    return {State::Good, mask, hottest, trdy, INT32_MIN, channel, raw};
}
} // namespace infiniti_tsens
