// SPDX-License-Identifier: BSD-2-Clause-Patent
// Host test of three independent streams. Does not simulate a display.
#include "InfinitiRefreshObserver.h"
#include <atomic>
#include <cassert>
#include <cstdio>
#include <thread>
#include <vector>

using namespace infiniti_refresh;
int main()
{
    Cadence c;
    Batch b{};
    assert(c.take(b) && !b.lost && !b.accepted.count);
    const uint64_t origin = 12345678901234ULL;
    for (unsigned i = 0; i < 120; ++i) {
        uint64_t t = origin + uint64_t(i) * 160000;
        c.record(Stage::Accepted, 1, [=] { return t; });
        if (!(i % 2)) c.record(Stage::Retired, 1, [=] { return t + 1; });
    }
    assert(c.take(b) && !b.lost && !b.mixed && !b.badTime);
    assert(b.accepted.count == 120 && b.accepted.span == 119 * 160000);
    assert(b.accepted.shortest == 160000 && b.accepted.longest == 160000);
    assert(b.retired.count == 60 && b.retired.span == 59 * 320000);
    assert(!b.sent.count && !b.sent.span && !b.sent.shortest);
    c.record(Stage::NotifySent, 1, [] { return 1; });
    assert(c.take(b) && b.sent.count == 1 && !b.sent.span && !b.sent.longest);
    c.record(Stage::NotifySent, 1, [] { return 1; });
    c.record(Stage::NotifySent, 1, [] { return 1; });
    assert(c.take(b) && b.badTime);
    c.record(Stage::Retired, 1, [] { return 2; });
    c.record(Stage::Retired, 1, [] { return 1; });
    assert(c.take(b) && b.badTime);
    c.record(Stage::Accepted, 1, [] { return 0; });
    assert(c.take(b) && b.badTime);
    c.record(Stage::Accepted, 1, [] { return 1; });
    c.record(Stage::Accepted, 2, [] { return 2; });
    assert(c.take(b) && b.mixed);
    c.record(Stage::Accepted, 0, [] { return 1; });
    assert(c.take(b) && b.mixed);
    // Reader cannot steal an in-flight event. Reentrant callbacks never block.
    c.record(Stage::Accepted, 3, [&] {
        c.record(Stage::NotifySent, 3, []() -> uint64_t { assert(false); return 0; });
        assert(!c.take(b));
        return origin;
    });
    assert(c.take(b) && b.accepted.count == 1 && !b.sent.count && b.lost == 1);
    assert(c.take(b) && !b.lost && !b.accepted.count);
    Spacing s{};
    assert(s.add(origin) && s.add(origin + UINT32_MAX));
    assert(s.span == UINT32_MAX && s.longest == s.span && s.shortest == s.span);
    assert(!s.add(origin + UINT32_MAX + 1));
    s.count = UINT32_MAX;
    assert(!s.add(origin + 1));

    uint64_t recorded = 0, missed = 0, now = origin;
    std::atomic<unsigned> go{0};
    std::vector<std::thread> writers;
    constexpr unsigned threads = 4, samples = 100000;
    for (unsigned i = 0; i < threads; ++i) {
        writers.emplace_back([&, i] {
            ++go;
            while (go.load() < threads) std::this_thread::yield();
            for (unsigned k = 0; k < samples; ++k)
                c.record(Stage(i % 3), 7, [&] { return ++now; });
        });
    }
    auto drain = [&] {
        if (!c.take(b)) return;
        assert(!b.mixed && !b.badTime);
        recorded += b.accepted.count + b.retired.count + b.sent.count;
        missed += b.lost;
        for (auto p : {b.accepted, b.sent, b.retired}) {
            if (p.count >= 2) {
                assert(p.shortest && p.shortest <= p.longest);
                assert(uint64_t(p.count - 1) * p.shortest <= p.span);
                assert(uint64_t(p.count - 1) * p.longest >= p.span);
            } else assert(!p.span && !p.shortest && !p.longest);
        }
    };
    for (unsigned k = 0; k < samples; ++k) drain();
    for (auto &writer : writers) writer.join();
    drain();
    assert(recorded + missed == uint64_t(threads) * samples && recorded);
    std::puts("PASS independent service callbacks, singletons, gaps, loss, invalid epochs and 400000 concurrent attempts");
}
