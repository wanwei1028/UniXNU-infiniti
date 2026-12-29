// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "InfinitiSubboardThermal.h"
#include <cassert>
#include <cstdio>
using namespace infiniti_subboard;

static Output measure(Selector &s, int32_t n, int32_t g, uint64_t now)
{
    return s.update(fromNtc(true, n, now), fromAdspCache(true, g, now), now, 1000000);
}

static void recheck(unsigned mask)
{
    Selector s;
    assert(measure(s, 402, 440, 40).selection == Selection::Ntc);
    auto sample = measure(s, 1000, 405, 100);
    assert(sample.selection == Selection::Held && !sample.measured());
    assert(sample.reading.deciC == 402 && sample.reading.timeUs == 40);
    assert(measure(s, -300, -200, 150).selection == Selection::Held);
    uint64_t now = 100100;
    assert(s.deadlineUs() == now && !s.requestPair(now - 1));
    unsigned n = 0;
    while (s.requestPair(now)) {
        assert(!s.requestPair(now));
        assert(n < 4 && !s.failed());
        auto gauge = fromOem67(true, 4300, now);
        assert(!s.supplyPair(fromNtc(true, 1000, now - 1), gauge, now));
        assert(!s.supplyPair(fromNtc(true, 1000, now + 1), gauge, now));
        const auto t = (mask & (1u << n)) ? -301 : 300;
        assert(s.supplyPair(fromNtc(true, t, now), gauge, now));
        assert(!s.supplyPair(fromNtc(true, 1000, now), gauge, now));
        now += 10000;
        assert(s.deadlineUs() == now && !s.requestPair(now - 1));
        ++n;
    }
    unsigned bad = 0;
    while (bad < 4 && (mask & (1u << bad))) ++bad;
    assert(n == (bad == 4 ? 4 : bad + 1));
    assert(!s.pending() && s.failed() == (bad >= 3));
    if (s.failed()) {
        s.onPowerChange(false,false);
        assert(s.failed());
        assert(measure(s, 310, 387, now).selection == Selection::Gauge);
        s.onPowerChange(mask & 8, !(mask & 8));
        assert(!s.failed());
    }
    assert(measure(s, 310, 387, now).selection == Selection::Ntc);
}

int main()
{
    static_assert(fromOem67(true, -1245, 0).deciC == -125);
    static_assert(fromOem67(true, 1245, 0).deciC == 125);
    static_assert(fromOem67(true, INT32_MIN, 0).deciC == -214748365);
    static_assert(fromOem67(true, INT32_MAX, 0).deciC == 214748365);
    for (int32_t x = -4000; x <= 12700; ++x) {
        const auto expected = (x < 0 ? -1 : 1) * ((x < 0 ? -x : x) + 5) / 10;
        assert(fromOem67(true, x, 0).deciC == expected);
    }
    for (int t = -410; t <= 1300; ++t) {
        for (int g = -400; g <= 1000; ++g) {
            Selector s;
            const auto v = measure(s,t,g,0);
            if (g <= -400) {
                assert(v.selection == Selection::Unavailable && !s.pending());
            } else if (t >= 1000 || (t <= -300 && g >= -200)) {
                assert(v.selection == Selection::Gauge && v.reading.deciC == g && s.pending());
            } else if (t <= -400) {
                assert(v.selection == Selection::Unavailable && !s.pending());
            } else {
                assert(v.selection == Selection::Ntc && v.reading.deciC == t && !s.pending());
            }
        }
    }
    for (unsigned i=0; i<16; ++i) recheck(i);

    Selector s;
    int32_t out = 99;
    assert(!gkiDeciC({}, 0, out) && out == 99);
    for(int32_t t = -399; t <= 999; ++t) {
        auto x = measure(s,t,-201, 1);
        assert(gkiDeciC(x, 0, out) && out == t);
        if (t >= -380) assert(gkiDeciC(x, 5, out) && out == (t < 250 ? t - 5 : t));
    }
    auto a = measure(s, 243, 400, 50);
    assert(!gkiDeciC(a, INT32_MIN, out));
    assert(!gkiDeciC(a, INT32_MAX, out));
    auto b = measure(s, 1000, 400, 60);
    assert(!gkiDeciC(b, 0, out));
    assert(s.requestPair(100060));
    s.cancelRecheck();
    assert(!s.pending() && !s.failed());
    assert(s.update({}, fromOem67(true, 4200, 60), 61, 10).selection == Selection::Unavailable);
    assert(s.update(fromNtc(true, 420, 60), {}, 61, 10).selection == Selection::Unavailable);
    assert(s.update(fromNtc(true, 420, 62), fromOem67(true, 4300, 60), 61, 10).selection == Selection::Unavailable);
    assert(s.update(fromNtc(true, 420, 60), fromOem67(true, 4300, 61), 71, 10).selection == Selection::Unavailable);
    assert(s.update(fromNtc(true, 1000, 200), fromOem67(true, 4300, 200), 200, 10).selection == Selection::Gauge);
    assert(s.pending() && s.deadlineUs()==100200);
    constexpr auto cache = fromAdspCache(true, 333, 50);
    constexpr auto oem = fromOem67(true, 4200, 60);
    static_assert(chooseGauge(cache,oem,60,10).deciC==333);
    static_assert(chooseGauge(cache,oem,61,10).deciC==420);
    static_assert(chooseGauge(cache,oem,71,10).source==Source::Missing);
    static_assert(chooseGauge(cache,oem,49,10).source==Source::Missing);
    std::puts("PASS 16701 signed conversions, 2397111 NTC/gauge pairs, all 16 delayed-read masks, freshness and BMS compensation");
}
