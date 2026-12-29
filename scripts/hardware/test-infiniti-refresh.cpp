// SPDX-License-Identifier: BSD-2-Clause-Patent
// Host test. clang++ -std=c++17 -pthread scripts/test-infiniti-refresh.cpp -o /tmp/observer
#include "InfinitiRefreshObserver.h"
#include <atomic>
#include <cassert>
#include <cstdio>
#include <thread>
#include <vector>

using namespace infiniti_refresh;

int main()
{
    FirstEvents empty;
    Sample initial[6]{};
    assert(empty.snapshot(initial) == 0);
    for (auto &entry : initial) assert(!entry.ticks && !entry.hz);
    empty.record(6, 120, []() -> uint64_t { assert(false); return 0; });
    empty.record(~0U, 120, []() -> uint64_t { assert(false); return 0; });
    empty.record(4, 120, []() -> uint64_t { return 19200000; });
    empty.record(4, 24, []() -> uint64_t { assert(false); return 0; });
    empty.record(5, 120, []() -> uint64_t { return 19200003; });
    assert(empty.snapshot(initial) == 0x30);
    assert(initial[4].ticks == 19200000 && initial[4].hz == 120);
    assert(initial[5].ticks == 19200003 && initial[5].hz == 120);
    assert(initial[1].ticks == 0 && initial[1].hz == 0);

    FirstEvents events;
    std::atomic<unsigned> workers{0}, reads{0};
    std::vector<std::thread> threads;
    for (unsigned id = 1; id <= 8; ++id) {
        threads.emplace_back([&, id] {
            workers.fetch_add(1);
            while (workers.load() < 8) std::this_thread::yield();
            for (unsigned n = 0; n < 4096; ++n) {
                for (unsigned k = 0; k < 6; ++k) {
                    unsigned event = (id + k) % 6;
                    events.record(event, id, [&] {
                        reads.fetch_add(1);
                        return (uint64_t(id) << 32) | event;
                    });
                }
            }
        });
    }
    auto validate = [](const Sample (&samples)[6], unsigned mask) {
        for (unsigned i = 0; i < 6; ++i) {
            if (mask & (1U << i)) {
                assert(samples[i].hz >= 1 && samples[i].hz <= 8);
                assert(samples[i].ticks == ((uint64_t(samples[i].hz) << 32) | i));
            } else {
                assert(samples[i].ticks == 0 && samples[i].hz == 0);
            }
        }
    };
    unsigned prior = 0;
    for (unsigned n = 0; n < 4096; ++n) {
        Sample current[6];
        unsigned mask = events.snapshot(current);
        assert((mask & prior) == prior);
        validate(current, mask);
        prior = mask;
    }
    for (auto &thread : threads) thread.join();
    Sample last[6];
    assert(events.snapshot(last) == 0x3f);
    validate(last, 0x3f);
    assert(reads.load() == 6);
    std::puts("PASS: one timestamp per event, independent first occurrence and concurrent publication");
}
