// SPDX-License-Identifier: BSD-2-Clause-Patent
// clang++ -std=c++17 -Wall -Wextra -Werror -fsanitize=address,undefined \
//   scripts/test_cpu_counters.cpp -o /tmp/test_cpu_counters
#include "InfinitiCpuCounters.h"
#include <cassert>
#include <cstdio>

using namespace infiniti_cpu;

template<unsigned N> Reading sample(const uint32_t (&sequence)[N])
{
    unsigned n = 0;
    auto next = [&](unsigned offset) {
        assert(n < N && offset == (n % 3 == 1 ? 0U : 4U));
        return sequence[n++];
    };
    const auto result = readGclk(next);
    assert(n == N);
    return result;
}

constexpr Reading good(uint64_t cycles) { return {State::Good, cycles}; }

static void testActiveSpan()
{
    for (int i = -1; i <= 8; ++i) {
        for (int j = -1; j <= 8; ++j) {
            for (unsigned switched = 0; switched < 2; ++switched) {
                const auto s = activeSpan(i, j, 7, 7 + switched, good(4), {10, 12},
                                          good(604), {20, 22});
                if (i != j || i < 0 || i >= 8 || switched)
                    assert(s.error && !s.cycles && !s.minTicks && !s.maxTicks);
                else
                    assert(!s.error && s.cycles == 600 && s.minTicks == 7 && s.maxTicks == 13);
            }
        }
    }
    // Check timestamp order and one-tick quantization including boundary values.
    for (uint64_t a=0; a<12; ++a)
        for (uint64_t b=0; b<12; ++b)
            for (uint64_t c=0; c<12; ++c)
                for (uint64_t d=0; d<12; ++d) {
                    const auto span = activeSpan(6,6,4,4,good(1),{a,b},good(2),{c,d});
                    if (!a || b < a || c < b+2 || d < c)
                        assert(span.error && !span.cycles && !span.minTicks && !span.maxTicks);
                    else
                        assert(!span.error && span.minTicks == c-b-1 && span.maxTicks == d-a+1);
                }
    const auto check = [](Reading first, Reading last) {
        return activeSpan(0,0,9,9,first,{1,2},last,{90,98});
    };
    assert(check(good(2), good(2)).error);
    assert(check(good(4), good(3)).error);
    assert(check(good(0), {State::Unstable, 0}).error);
    assert(check({State::Unmapped, 0}, good(100)).error);
    assert(activeSpan(7,7,UINT32_MAX,0,good(1),{2,3},good(4),{5,6}).error);
    const auto high = activeSpan(6,6,2,2,good(0),{1,1},good(1),{UINT64_MAX,UINT64_MAX});
    assert(high.error);
    assert(check(good(0), good(UINT64_MAX)).error);
    assert(check(good(UINT64_MAX), good(UINT64_MAX)).error);
    const auto nearMax = activeSpan(6,6,2,2,good(0),{UINT64_MAX-12,UINT64_MAX-11},
                                     good(1),{UINT64_MAX-2,UINT64_MAX});
    assert(!nearMax.error && nearMax.minTicks == 8 && nearMax.maxTicks == 13);
    std::puts("PASS active local GCLK bounds, 200 dispatch cases and 20736 timing cases");
}

int main()
{
    testActiveSpan();
    // One sample spanning a low-word carry must be retried as a whole.
    constexpr uint32_t carried[] = {1, 0xfffffff0, 2, 2, 0x20, 2};
    const auto next = sample(carried);
    assert(next.state == State::Good && next.cycles == 0x200000020ULL);
    const auto span = delta(good(0x1fffffff0ULL), next, 100);
    assert(span.state == State::Good && span.cycles == 48);

    // Four torn reads exhaust the bound. The old probe fabricated a fifth
    // pair, and mistook a same-high-word reset for 4294967280 cycles.
    constexpr uint32_t torn[] = {1, 1, 2, 2, 2, 3, 3, 3, 4, 4, 4, 5};
    const auto bad = sample(torn);
    assert(bad.state == State::Unstable);
    assert(delta(good(1), bad, 100).state == State::Unstable);
    assert(delta(bad, good(2), 100).state == State::NoBaseline);
    assert(delta(good(0x100000020ULL), good(0x100000010ULL), 100).state == State::Regressed);
    assert(delta(good(0x200000001ULL), good(0x100000010ULL), 100).state == State::Regressed);
    assert(delta(good(1), {State::Unmapped, 0}, 100).state == State::Unmapped);
    assert(delta(good(1), good(2), 0).state == State::NoInterval);
    const auto idle = delta(good(0), good(0), 100);
    assert(idle.state == State::Good && idle.cycles == 0);
    assert(delta(good(0), good(UINT64_MAX), 1).cycles == UINT64_MAX);

    // Boot 76, observation interval 11017 us. GCLK can stop during idle.
    const auto c0 = delta(good(0x325b0a153), good(0x325d450a1), 11017);
    const auto c1 = delta(good(0x7dea853), good(0x80389c9), 11017);
    assert(c0.state == State::Good && c0.cycles == 0x23af4e);
    assert(c1.state == State::Good && c1.cycles == 0x24e176);
    std::puts("PASS: 64-bit GCLK carry, unstable reads, reset, unavailable, idle and boot 76 replay");
}
