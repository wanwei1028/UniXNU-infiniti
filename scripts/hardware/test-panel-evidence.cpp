// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "InfinitiPanelEvidence.h"
#include <cassert>
#include <cstdio>
#include <initializer_list>
using namespace infiniti_panel;

int main()
{
    auto snapshot = [](uint64_t tick) {
        const auto hi = uint32_t(tick >> 32), lo = uint32_t(tick);
        return VsyncCopy{42, 8, 0xd0000000, 0xd0000000, 0, 2, 0, 9, 0x18003c, 0x21, 0x21,
                         hi, lo, hi, lo, (tick + 330) & mask, (tick + 404) & mask, counterHz, 160000, true};
    };
    const auto a = snapshot(1000), b = snapshot(961000);
    Interval i{};
    assert(elapsed(a, b, i) == State::Good && i.delta == 960000);
    assert(elapsed(snapshot(mask - 79), snapshot(160000 - 80), i) == State::Good && i.delta == 160000);
    assert(elapsed(b, a, i) == State::Discontinuous && !i.delta);
    auto reject = [&](auto change, State status) {
        auto m = b; change(m);
        i = {9, 9, 9};
        assert(elapsed(a, m, i) == status && !i.first && !i.last && !i.delta);
    };
    reject([](auto &m) { m.ownerQualified = false; }, State::Unknown);
    reject([](auto &m) { m.timing = 1; }, State::InvalidMode);
    reject([](auto &m) { m.active = 6; }, State::InvalidMode);
    reject([](auto &m) { m.tearEnable = 1; }, State::InvalidMode);
    reject([](auto &m) { m.tearSync = 0xfffffff0; }, State::InvalidMode);
    reject([](auto &m) { m.tearSync &= ~(1u << 19); }, State::InvalidMode);
    reject([](auto &m) { m.maxAgeTicks = 0; }, State::Unknown);
    reject([](auto &m) { m.maxAgeTicks = 400; }, State::Stale);
    reject([](auto &m) { m.maxAgeTicks = 320000; }, State::Discontinuous);
    reject([](auto &m) { m.tearSync = UINT32_MAX; }, State::InvalidMode);
    reject([](auto &m) { m.tearSync &= ~(1u << 20); }, State::InvalidMode);
    reject([](auto &m) { m.controlBefore = m.controlAfter = 1; }, State::InvalidMode);
    reject([](auto &m) { m.controlBefore = m.controlAfter = 0x11; }, State::InvalidMode);
    reject([](auto &m) { ++m.controlAfter; }, State::NotStable);
    reject([](auto &m) { ++m.firstHi; }, State::NotStable);
    reject([](auto &m) { ++m.lastLo; }, State::NotStable);
    reject([](auto &m) { m.firstHi = m.lastHi = 1u << 24; }, State::Missing);
    reject([](auto &m) { ++m.session; }, State::Discontinuous);
    reject([](auto &m) { ++m.routeEpoch; }, State::Discontinuous);
    reject([](auto &m) { m.clockHz = 1000000; }, State::WrongClock);
    reject([](auto &m) { m.archAfter += counterHz; }, State::Stale);
    reject([](auto &m) { m.firstLo = m.lastLo = 1000; }, State::Stale);
    auto same = a;
    same.archBefore += 100;
    same.archAfter += 100;
    assert(elapsed(a, same, i) == State::NoChange && !i.delta);

    TestTeEdge e[5]{};
    Cadence c{};
    unsigned valid = 0, invalid = 0;
    for (unsigned hz : {1u, 10u, 20u, 30u, 60u, 120u}) {
        const uint64_t period = counterHz / hz;
        for (unsigned r = 0; r < 128; ++r) {
            for (unsigned k = 0; k < 5; ++k)
                e[k] = {42, 8, r + k, (mask - r + period * k) & mask, counterHz, 85, 0, true, true, Source::IndependentRaw};
            assert(measure(e, 5, c) == State::Good && c.intervals == 4 &&
                   c.totalTicks == 4 * period && c.minTicks == period && c.maxTicks == period);
            ++valid;
            auto bad = [&](auto mutate) {
                auto old = e[2]; mutate(e[2]);
                assert(measure(e, 5, c) != State::Good && !c.intervals && !c.totalTicks);
                e[2] = old; ++invalid;
            };
            bad([](auto &x) { ++x.sequence; });
            bad([](auto &x) { x.dropped = 1; });
            bad([](auto &x) { x.gpio = 86; });
            for (auto source : {Source::Unknown, Source::SoftwareMarker, Source::ProgrammedMinimum,
                                Source::HostVsync, Source::VendorFiltered})
                bad([&](auto &x) { x.source = source; });
            bad([](auto &x) { x.qualified = false; });
            bad([](auto &x) { x.rising = false; });
            bad([](auto &x) { x.clockHz = 1000; });
            bad([](auto &x) { ++x.routeEpoch; });
            bad([&](auto &x) { x.tick = e[1].tick; });
            bad([&](auto &x) { x.tick = e[1].tick - 1; });
        }
    }
    assert(measure(e, 3, c) == State::Insufficient && !c.intervals);
    assert(measure(nullptr, 4, c) == State::Missing && !c.intervals);
    e[1].tick += 10;
    assert(measure(e, 5, c) == State::Good && c.minTicks == 159990 && c.maxTicks == 160010);
    std::printf("PASS synthetic test TE trains=%u rejects=%u, separate 56-bit INTF timestamp checks\n", valid, invalid);
}
