// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "InfinitiHoraeThermal.h"
#include <cassert>
#include <cstdio>
#include <initializer_list>

using namespace infiniti_horae;

static infiniti_shell::Surfaces surfaces(uint64_t us, int mC)
{
    return {{mC - 1, us, true}, {mC, us, true}, {mC - 2, us, true}};
}

// Synthetic boundaries only. The real events below contain no dwell times.
constexpr Profile fixture(Display d)
{
    Profile p{d, 12, 14, 30000, 37000, 500};
    p.edges[12] = {32000, 31000, 250, 500};
    p.edges[13] = {35000, 34000, 0, 0};
    return p;
}
constexpr Profile on = fixture(Display::On), off = fixture(Display::Off);
static_assert(on.valid() && off.valid() && !Profile{}.valid());

static void validate()
{
    Profile p = on;
    p.edges[12].fall = 32000;
    assert(!p.valid());
    p = on;
    p.edges[13].fall = 31000;
    assert(!p.valid());
    p = on;
    p.edges[13] = {35000, 34000}; // missing dwell
    assert(!p.valid());
    p = on;
    p.first = 11; // gap
    assert(!p.valid());
    p = on;
    p.last = 20;
    assert(!p.valid());
    p = on;
    p.maxAgeMs = 0;
    assert(!p.valid());

    // PLK110 2026-12-28 screen_off events. Whole-degree mTemp from the
    // Battery triplets alone cannot qualify a global profile, on or off.
    constexpr int temp[] = {34, 32, 31, 28}, gear[] = {4, 3, 2, 1};
    constexpr Profile unknown{};
    Selector s;
    infiniti_odm::SharedGear chan{};
    for (int i = 0; i < 4; ++i) {
        const auto ms = uint64_t(i + 1) * 1000;
        for (auto d : {Display::On, Display::Off}) {
            auto v = s.step(unknown, d, surfaces(ms * 1000, temp[i] * 1000), ms * 1000, gear[i]);
            assert(v.status == Status::Unqualified && !v.forward(chan, ms));
            assert(chan.load().gear == -1);
        }
    }
}

static void transitions()
{
    Selector s;
    infiniti_odm::SharedGear chan{};
    infiniti_odm::GlobalPolicy cpu{}, gpu{};
    auto feed = [&](uint64_t us, int t, int gear, Status expected, int observed = -1) {
        const auto decision = s.step(on, Display::On, surfaces(us, t), us, observed);
        assert(decision.status == expected && decision.gear == gear);
        assert(decision.forward(chan, us / 1000) == (gear >= 0));
        cpu.observe(chan.load(), us / 1000);
        gpu.observe(chan.load(), us / 1000);
        assert(cpu.fresh() == (gear >= 0) && cpu.fresh() == gpu.fresh());
        assert(cpu.limits().parkC1 == gpu.limits().parkC1);
        if (gear >= 0) {
            assert(cpu.selectedGear() == gear && cpu.limits().parkC1 == (gear >= 13));
            assert(gpu.limits().gpuHz == infiniti_odm::kGpuHz[gear - 8]);
        }
    };
    feed(10000, 31999, -1, Status::NeedSeed);
    feed(20000, 31999, 12, Status::Observed, 12);
    feed(30000, 32000, 12, Status::Pending);
    feed(200000, 31999, 12, Status::Stable); // interrupted dwell
    feed(205500, 32000, 12, Status::Pending);
    feed(455499, 32000, 12, Status::Pending); // avoid early rounding
    feed(457000, 32000, 13, Status::Changed);
    feed(477000, 31001, 13, Status::Stable);
    feed(480000, 35000, 14, Status::Changed);
    feed(481000, 34000, 13, Status::Changed);
    feed(482000, 31000, 13, Status::Pending);
    feed(982000, 31000, 12, Status::Changed);
    feed(990000, 35000, -1, Status::NeedSeed); // cannot infer skipped levels
    feed(1000000, 35000, 14, Status::Observed, 14);
    feed(1100000, 31000, -1, Status::NeedSeed);
    assert(cpu.limits().parkC1 && gpu.limits().gpuHz == 342000000);
    feed(1200000, 32000, 13, Status::Observed, 13);
    feed(1250000, 31000, 13, Status::Pending);
    feed(1750001, 31000, -1, Status::NeedSeed); // gap, not cooling
    assert(cpu.limits().parkC1);
    feed(1760000, 29999, -1, Status::Outside, 12);
    feed(1770000, 37001, -1, Status::Outside, 14);
    feed(1780000, 32000, -1, Status::Outside, 19);
    assert(cpu.limits().parkC1);
}

static void continuity()
{
    Selector s;
    constexpr Profile other = on;
    auto eval = [&](const Profile &p, Display d, uint64_t us, int g = -1) {
        return s.step(p, d, surfaces(us, 32000), us, g).status;
    };
    assert(eval(on, Display::On, 1000, 13) == Status::Observed);
    assert(eval(on, Display::Off, 2000) == Status::Unqualified);
    assert(eval(on, Display::On, 3000) == Status::NeedSeed);
    assert(eval(on, Display::On, 4000, 13) == Status::Observed);
    assert(eval(other, Display::On, 5000) == Status::NeedSeed);
    assert(eval(off, Display::Off, 6000, 13) == Status::Observed);
    assert(eval(off, Display::Off, 6000, 12) == Status::Stale);
    assert(eval(off, Display::Off, 5000, 12) == Status::Stale);
    assert(eval(off, Display::Off, 7000) == Status::NeedSeed);
    auto x = surfaces(8000, 31000);
    auto stale = [&](uint64_t now) {
        assert(s.step(off, Display::Off, x, now, 12).status == Status::Stale);
    };
    stale(7999);
    stale(508001);
    x.back.valid = false;
    stale(8000);
    x.back.valid = true;
    x.frame.timestampUs = 7999;
    stale(8000);
    x.frame.timestampUs = 8000;
    x.front.milliC = INT32_MIN;
    stale(8000);
}

int main()
{
    validate();
    transitions();
    continuity();
    std::puts("PASS Horae selection: gaps, display, source time, bidirectional dwell, CPU/GPU limits");
}
