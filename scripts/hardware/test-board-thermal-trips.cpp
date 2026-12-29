// SPDX-License-Identifier: BSD-2-Clause-Patent
// Host-only PLK110 FDT trip requests. No physical access or scheduling changes.
#include "InfinitiBoardThermalTrips.h"
#include <cassert>
#include <cstdio>
using namespace infiniti_board_thermal;
static void set(Scan &s, Zone z, int v)
{
    s.samples[static_cast<unsigned>(z)] = {v, true};
}
static void expect(Policy &p, Scan s, unsigned pause, unsigned hotplug, bool valid = true)
{
    assert(p.update(s) == valid);
    assert(p.requests().pause == pause && p.requests().hotplug == hotplug);
}
int main()
{
    static_assert(count == 23);
    static_assert(!rule(Zone::Count).pause.mask);
    for (unsigned n = 0; n < count; ++n) {
        Policy p{};
        const auto z = static_cast<Zone>(n);
        const auto r = rule(z);
        Scan s{};
        expect(p, s, 0, 0, false);
        auto feed = [&](int val, unsigned pause, unsigned hot) {
            ++s.observedUs;
            set(s, z, val);
            expect(p, s, pause, hot);
        };
        feed(r.pause.rise - 1, 0, 0);
        feed(r.pause.rise, r.pause.mask, 0);
        assert(p.requests().observed == (1U << n));
        if (r.hotplug.mask) {
            feed(r.hotplug.rise - 1, r.pause.mask, 0);
            feed(r.hotplug.rise, r.pause.mask, r.hotplug.mask);
        }
        feed(r.pause.fall, r.pause.mask, r.hotplug.mask);
        feed(INT32_MIN, r.pause.mask, r.hotplug.mask);
        feed(INT32_MAX, r.pause.mask, r.hotplug.mask);
        assert(!p.requests().observed);
        ++s.observedUs;
        s.samples[n] = {0, false};
        expect(p, s, r.pause.mask, r.hotplug.mask);
        set(s, z, 100);
        expect(p, s, r.pause.mask, r.hotplug.mask, false);
        expect(p, Scan{1}, r.pause.mask, r.hotplug.mask, false);
        feed(r.pause.fall - 1, 0, 0);
    }
    Policy p{};
    Scan s{1};
    set(s, Zone::Llc10, 112000);
    set(s, Zone::Llc11, 109000);
    set(s, Zone::Cpu70, 114000);
    expect(p, s, 0xc0, 0x80);
    s = {2};
    set(s, Zone::Llc10, 107999);
    set(s, Zone::Llc11, 109000); // never crossed its own upper trip
    expect(p, s, 0x80, 0x80);
    s = {3};
    set(s, Zone::Llc11, 114000);
    set(s, Zone::Cpu70, 106000);
    expect(p, s, 0xc0, 0xc0);
    s = {4};
    set(s, Zone::SysTherm0, 80000);
    set(s, Zone::Llc10, 30000); // cannot release Llc11
    expect(p, s, 0xfc, 0xf8);
    s = {5};
    set(s, Zone::SysTherm0, 69999);
    expect(p, s, 0xc0, 0xc0);
    s = {6};
    set(s, Zone::Llc11, 100000);
    set(s, Zone::Pmh0110I, 95000);
    expect(p, s, 0xc0, 0);
    s = {7};
    set(s, Zone::Pmh0110I, 94999);
    expect(p, s, 0, 0);
    std::puts("PASS 23 independent trip sources, equality, missing, invalid, replay and overlap");
}
