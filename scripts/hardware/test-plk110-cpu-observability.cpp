// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "InfinitiCpuDvfs.h"
#include <cassert>
#include <cstdio>

using namespace infiniti_dvfs;

namespace {
constexpr uint64_t s = 1000000ULL;
constexpr uint64_t startupEnd = 1 + 40 * 30 * s;
constexpr unsigned cool[kDomains]{100, 100};
constexpr unsigned hot[kDomains]{85, 55};
constexpr unsigned warm[kDomains]{100, 70};
constexpr unsigned busy[kDomains]{820, 340};

CpuStatusLogTracker afterStartup()
{
    CpuStatusLogTracker log(1);
    for (unsigned i = 1; i <= 40; ++i) {
        assert(log.observe(1 + i * 30 * s, false, false, 0, false, cool, busy).startup);
    }
    return log;
}

void testStartupCadence()
{
    constexpr unsigned low[kDomains]{320, 140};
    CpuStatusLogTracker log(1);
    uint64_t previous = 1;
    for (unsigned i = 0; i < 40; ++i) {
        const bool sleeping = i % 2 == 0;
        const uint64_t next = previous + 30 * s + i;
        assert(!log.observe(previous + 30 * s - 1, sleeping, true, 100, true, hot, low));
        const auto out = log.observe(next, sleeping, true, 200, true, cool, busy);
        assert(out.startup && !out.touch && !out.wi && out.changedCaps == 0);
        assert(out.busyPct[0] == 57 && out.busyPct[1] == 24);
        previous = next;
    }
    assert(!log.observe(previous + 30 * s, false, false, 0, false, cool, busy));
}

void testLongUptimeAndRateLimit()
{
    auto log = afterStartup();
    const uint64_t idleEnd = startupEnd + 7 * 86400 * s;
    for (uint64_t now = startupEnd + 60 * s; now < idleEnd; now += 60 * s) {
        assert(!log.observe(now, false, false, 0, false, cool, busy));
    }
    auto out = log.observe(idleEnd, false, true, 0, false, cool, busy);
    assert(out && out.touch && !out.startup && !out.wi && out.changedCaps == 0);
    assert(out.busyPct[0] == 82 && out.busyPct[1] == 34);
    unsigned reports = 0;
    for (unsigned i = 1; i <= 6 * 3600; ++i) {
        out = log.observe(idleEnd + i * s, false, true, 3, true, cool, busy);
        assert(static_cast<bool>(out) == (i % 10 == 0));
        if (out) {
            assert(out.touch && out.wi && !out.startup && out.changedCaps == 0);
            ++reports;
        }
    }
    assert(reports == 2160);
}

void testMeaningfulWorkIntervals()
{
    auto log = afterStartup();
    uint64_t t = startupEnd + 60 * s;
    assert(!log.observe(t, false, false, 1, false, cool, busy));
    t += 250001;
    assert(!log.observe(t, false, false, 1, false, cool, busy));
    const auto stream = log.observe(t += 250000, false, false, 1, false, cool, busy);
    assert(stream && stream.wi && !stream.touch && stream.changedCaps == 0);

    assert(!log.observe(t + 8 * s, false, false, 0, true, cool, busy));
    const auto miss = log.observe(t += 10 * s, false, false, 0, false, cool, busy);
    assert(miss && miss.wi && !miss.touch);
    assert(!log.observe(t + 10 * s - 1, false, false, 0, true, cool, busy));
    assert(!log.observe(t + 12 * s, false, false, 0, false, cool, busy));
    const auto batch = log.observe(t + 13 * s, false, false, 2, false, cool, busy);
    assert(batch && batch.wi && !batch.touch);
}

void testThermalCoalescingAndRecovery()
{
    auto log = afterStartup();
    const uint64_t t = startupEnd;
    assert(!log.observe(t + 1 * s, false, false, 0, false, hot, busy));
    assert(!log.observe(t + 2 * s, false, false, 0, false, warm, busy));
    const auto recovered = log.observe(t + 10 * s, false, false, 0, false, cool, busy);
    assert(recovered && recovered.changedCaps == 3 && !recovered.touch && !recovered.wi);
    assert(recovered.minCapPct[0] == 85 && recovered.minCapPct[1] == 55);
    assert(!log.observe(t + 20 * s, false, false, 0, false, cool, busy));
    const auto next = log.observe(t + 21 * s, false, false, 0, false, warm, busy);
    assert(next && next.changedCaps == 2 && next.minCapPct[0] == 100 && next.minCapPct[1] == 70);
}

void testSleepAndWake()
{
    auto log = afterStartup();
    const uint64_t t = startupEnd;
    assert(!log.observe(t + 9 * s, false, true, 3, true, cool, busy));
    assert(!log.observe(t + 9 * s + 1, true, true, 20, true, cool, busy));
    assert(!log.observe(t + 10 * s, false, false, 20, true, cool, busy));
    assert(!log.observe(t + 10 * s + 1, false, false, 1, false, cool, busy));
    assert(!log.observe(t + 11 * s, true, false, 900, true, hot, busy));
    assert(!log.observe(t + 600 * s, true, false, 900, true, cool, busy));
    const auto resumed = log.observe(t + 601 * s, false, false, 900, true, cool, busy);
    assert(resumed && resumed.changedCaps == 3 && !resumed.wi && !resumed.touch);
    assert(resumed.minCapPct[0] == 85 && resumed.minCapPct[1] == 55);
    assert(!log.observe(t + 611 * s, true, false, 0, false, cool, busy));
    const auto touchWake = log.observe(t + 612 * s, false, true, 0, false, cool, busy);
    assert(touchWake && touchWake.touch && !touchWake.wi && touchWake.changedCaps == 0);
    assert(!log.observe(t + 620 * s, false, true, 0, false, cool, busy));
    const auto recentTouch = log.observe(t + 622 * s, false, false, 0, false, cool, busy);
    assert(recentTouch && recentTouch.touch && !recentTouch.wi && recentTouch.changedCaps == 0);
}

void testClockRollback()
{
    CpuStatusLogTracker log(10 * s);
    for (unsigned i = 1; i < 40; ++i) {
        assert(log.observe((10 + i * 30) * s, false, false, 0, false, cool, busy).startup);
    }
    assert(!log.observe(0, false, false, 0, false, cool, busy));
    assert(!log.observe(30 * s - 1, false, false, 0, false, cool, busy));
    assert(log.observe(30 * s, false, false, 0, false, cool, busy).startup);
    assert(!log.observe(60 * s, false, false, 0, false, cool, busy));
    assert(log.observe(61 * s, false, true, 0, false, cool, busy).touch);
    assert(!log.observe(69 * s, false, true, 2, true, hot, busy));
    assert(!log.observe(68 * s, false, false, 0, false, cool, busy));
    assert(!log.observe(78 * s, false, false, 0, false, cool, busy));
    assert(log.observe(78 * s + 1, false, false, 2, false, cool, busy).wi);
}
} // namespace

int main()
{
    testStartupCadence();
    testLongUptimeAndRateLimit();
    testMeaningfulWorkIntervals();
    testThermalCoalescingAndRecovery();
    testSleepAndWake();
    testClockRollback();
    std::puts("PASS: startup cadence, long-uptime rate bound, WI, thermal recovery, sleep and clock rollback");
}
