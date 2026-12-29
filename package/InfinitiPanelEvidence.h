// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once

#include "InfinitiMdpSample.h"
#include <stddef.h>
#include <stdint.h>

// Offline validation of snapshots supplied by the actual PLK110 display
// owner. This code never reads MMIO or configures a panel, GPIO or IRQ.
namespace infiniti_panel {
constexpr uint64_t counterHz = 19200000, mask = (1ULL << 56) - 1;
// Require a copy of the enabled command source, not a guess from
// capabilities. OnePlusOSS sde_hw_intf.c:1202-1208 sets bit 5 conditionally.
constexpr uint32_t cmdTeSource = (1u << 5) | 1u;
enum class State {
    Good, Unknown, InvalidMode, WrongClock, NotStable, Missing, Discontinuous,
    Stale, NoChange, Insufficient
};

struct VsyncCopy {
    uint64_t session, routeEpoch;
    uint32_t mdss, mdp, selectors, active, timing, tearEnable, tearSync;
    uint32_t controlBefore, controlAfter;
    uint32_t firstHi, firstLo, lastHi, lastLo;
    uint64_t archBefore, archAfter;
    uint32_t clockHz, maxAgeTicks;
    bool ownerQualified;
};
struct Interval {
    uint64_t first, last, delta;
};

// OnePlusOSS 4c03af1d sde_hw_intf_get_vsync_timestamp uses 0x218:0x214
// for command mode. 0x220:0x21c belongs to the video path. The acquisition
// owner must independently supply route lifetime, source and clock binding.
// Reject ambiguous source control even if the enable bit is set.
constexpr State timestamp(const VsyncCopy &v, uint64_t &ticks)
{
    ticks = 0;
    if (!v.ownerQualified || !v.session || !v.routeEpoch || !v.maxAgeTicks || v.maxAgeTicks > counterHz)
        return State::Unknown;
    if (v.clockHz != counterHz || v.archBefore > mask || v.archAfter > mask)
        return State::WrongClock;
    if (!infiniti_mdp::supported(v.mdss, v.mdp, v.selectors, v.active) ||
        !infiniti_mdp::commandMode(v.timing, v.tearEnable, v.tearSync) ||
        v.controlBefore != cmdTeSource)
        return State::InvalidMode;
    if (v.controlBefore != v.controlAfter || v.firstHi != v.lastHi ||
        v.firstLo != v.lastLo) return State::NotStable;
    const uint64_t event = (uint64_t(v.firstHi) << 32) | v.firstLo;
    if (!event || event > mask) return State::Missing;
    // Reject ambiguous rollover, future and stale samples. maxAgeTicks
    // must come from the confirmed active mode, never from a target vote.
    if (((v.archAfter - v.archBefore) & mask) > counterHz / 1000 ||
        ((v.archAfter - event) & mask) > v.maxAgeTicks) return State::Stale;
    ticks = event;
    return State::Good;
}

// The two endpoints may enclose several vsync events. Without a verified
// event count their difference is an elapsed interval, never a frame period.
constexpr State elapsed(const VsyncCopy &a, const VsyncCopy &b, Interval &out)
{
    out = {};
    uint64_t first = 0, last = 0;
    if (const auto rc = timestamp(a, first); rc != State::Good) return rc;
    if (const auto rc = timestamp(b, last); rc != State::Good) return rc;
    if (a.session != b.session || a.routeEpoch != b.routeEpoch || a.tearSync != b.tearSync ||
        a.maxAgeTicks != b.maxAgeTicks)
        return State::Discontinuous;
    const uint64_t gap = (b.archBefore - a.archAfter) & mask;
    const uint64_t diff = (last - first) & mask;
    if (!gap || gap > counterHz || diff > counterHz * 2 + counterHz / 500)
        return State::Discontinuous;
    if (!diff) return State::NoChange;
    out = {first, last, diff};
    return State::Good;
}

// Saved AD296 config 0x6e41 sets SOFTWARE_MARKER. The vendor driver
// estimates test_te.refresh_rate from RD_PTR/WR_PTR and skips TEST_TE IRQ
// registration. Only an independently verified raw capture can qualify.
enum class Source { Unknown, IndependentRaw, SoftwareMarker, ProgrammedMinimum, HostVsync, VendorFiltered };
struct TestTeEdge {
    uint64_t session, routeEpoch, sequence, tick;
    uint32_t clockHz, gpio, dropped;
    bool rising, qualified;
    Source source;
};
struct Cadence {
    uint64_t totalTicks, minTicks, maxTicks;
    size_t intervals;
};

// Distinct test TE on GPIO85. A qualified source requires a current panel
// binding, known pin mux, power, clock, edge continuity and delivery loss
// accounting by its owner. An IRQ callback counter alone cannot qualify it.
// This measures the electrical edge period. It cannot prove visible pixels.
inline State measure(const TestTeEdge *edges, size_t n, Cadence &result)
{
    result = {};
    if (!edges || !n || n > 4096) return State::Missing;
    if (n < 4) return State::Insufficient; // Require three full intervals.
    Cadence measured{};
    for (size_t i = 0; i < n; ++i) {
        const auto &e = edges[i];
        if (!e.session || !e.routeEpoch || !e.qualified || e.source != Source::IndependentRaw ||
            !e.rising || e.gpio != 85)
            return State::InvalidMode;
        if (e.tick > mask || e.clockHz != counterHz) return State::WrongClock;
        if (e.dropped || e.session != edges[0].session || e.routeEpoch != edges[0].routeEpoch)
            return State::Discontinuous;
        if (!i) continue;
        const auto &p = edges[i - 1];
        if (p.sequence == UINT64_MAX || e.sequence != p.sequence + 1)
            return State::Discontinuous;
        const uint64_t delta = (e.tick - p.tick) & mask;
        // Reject duplicates and implausible intervals. These wide guards
        // only detect broken captures. They never snap a reading to a mode.
        if (delta < counterHz / 200 || delta > 2 * counterHz)
            return State::Discontinuous;
        if (i == 1 || delta < measured.minTicks) measured.minTicks = delta;
        if (delta > measured.maxTicks) measured.maxTicks = delta;
        measured.totalTicks += delta;
        ++measured.intervals;
    }
    result = measured;
    return State::Good;
}
} // namespace infiniti_panel
