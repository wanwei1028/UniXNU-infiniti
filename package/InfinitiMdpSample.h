// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <stdint.h>

// OnePlusOSS Canoe 4c03af1d, sde_hw_catalog.c, sde_hw_intf.c
// sde_hw_intf_get_frame_count and sde_hw_intf_get_vsync_info.
// The source is an INTF counter. It cannot identify DDIC scan timing.
namespace infiniti_mdp {
constexpr uint32_t canoe = 0xd0000000U, selectBit = 1U << 31;
constexpr unsigned configOffset = 0x004, mdpCountOffset = 0x0a4, legacyCountOffset = 0x0ac;
constexpr unsigned lineOffset = 0x0b0, vsyncConfigOffset = 0x288, heightConfigOffset = 0x28c;
constexpr unsigned tearOffset = 0x298, tearLineOffset = 0x2b0, autoRefreshOffset = 0x2b4;

constexpr bool supported(uint32_t mdss, uint32_t mdp, uint32_t selectors, uint32_t active)
{
    // Only the single command-mode INTF1 route observed on PLK110.
    return mdss == canoe && mdp == canoe && selectors == 0 && active == 2;
}

constexpr bool commandMode(uint32_t timing, uint32_t tearEnable, uint32_t tearSync)
{
    return !timing && tearEnable == 9 && (tearSync & ~0x7ffffu) == 0x180000u;
}

enum class Source { Unknown, Legacy, Mdp };
constexpr Source source(uint32_t config, uint32_t automatic)
{
    if (config == UINT32_MAX || automatic == UINT32_MAX) return Source::Unknown;
    return ((config | automatic) & selectBit) ? Source::Mdp : Source::Legacy;
}

struct Sample {
    Source selected;
    uint32_t config, automatic, frames, legacy, line, tear, tearLine;
};

template<class Read>
Sample sample(Read read)
{
    Sample out{};
    out.config = read(configOffset);
    out.automatic = read(autoRefreshOffset);
    out.selected = source(out.config, out.automatic);
    if (out.selected == Source::Unknown) return out;

    // Each physical counter is read at most once per endpoint.
    out.legacy = read(legacyCountOffset);
    out.frames = out.selected == Source::Mdp ? read(mdpCountOffset) : out.legacy;
    out.line = read(lineOffset) & 0xffffU;
    out.tear = read(tearOffset);
    out.tearLine = read(tearLineOffset);
    if (read(configOffset) != out.config || read(autoRefreshOffset) != out.automatic)
        out.selected = Source::Unknown;
    return out;
}

enum class State { Good, Unknown, Changed, BadInterval, Implausible, Baseline, SlowRead };
struct Measurement { State state; uint32_t delta; uint64_t countHz; };

constexpr Measurement measure(const Sample &a, const Sample &b, uint64_t dtUs, bool periodic = false)
{
    if (a.selected == Source::Unknown || b.selected == Source::Unknown) return {State::Unknown, 0, 0};
    if (a.selected != b.selected || a.config != b.config || a.automatic != b.automatic)
        return {State::Changed, 0, 0};
    // The startup read brackets a 50 ms sleep. A display observer tick is just over 1 s.
    if (periodic ? dtUs < 900000 || dtUs > 1500000 : dtUs < 10000 || dtUs > 1000000)
        return {State::BadInterval, 0, 0};
    const uint32_t n = b.frames - a.frames;
    // PLK110 advertises at most 165 Hz. Allow an extra count for boundary skew.
    // A reset near wrap is indistinguishable from a plausible modular delta.
    if (n > (165ULL * dtUs + 999999ULL) / 1000000ULL + 1ULL)
        return {State::Implausible, 0, 0};
    // Zero in a short interval is not proof of an idle panel. Do not substitute TE.
    return {State::Good, n, (uint64_t(n) * 1000000ULL + dtUs / 2ULL) / dtUs};
}
// One writer on the existing display observer. Every counter endpoint must
// match the boot route and mode on both sides of the *single* frame read.
// A gap must never be joined to the last sample before the display went quiet.
struct CounterWindow {
    Sample previous;
    uint64_t lastTick;
    void reset() { lastTick = 0; }

    template<class Stable, class Read, class Clock, class Micros>
    Measurement capture(Stable stable, Read read, Clock now, Micros micros,
                        uint64_t &tick, uint64_t &dtUs, uint32_t &first)
    {
        const uint64_t prior = lastTick;
        reset();
        first = previous.frames;
        dtUs = 0;
        const auto begin = tick = now();
        if (!stable()) return {State::Changed, 0, 0};
        const uint32_t frames = read(mdpCountOffset);
        if (!stable()) return {State::Changed, 0, 0};
        const auto end = now();
        // Do not turn a delayed or interrupted MMIO bracket into a precise time.
        if (!begin || end < begin || micros(begin, end) >= 500)
            return {State::SlowRead, 0, 0};
        tick = begin + (end - begin) / 2;
        lastTick = tick;
        const Sample before = previous;
        previous.frames = frames;
        if (!prior) return {State::Baseline, 0, 0};
        if (prior < tick) dtUs = micros(prior, tick);
        return measure(before, previous, dtUs, true);
    }
};
} // namespace infiniti_mdp
