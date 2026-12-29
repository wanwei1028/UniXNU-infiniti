// SPDX-License-Identifier: BSD-2-Clause-Patent
// Saved PLK110 routing and synthetic counter samples. Build on the host only.
#include "InfinitiMdpSample.h"
#include <cassert>
#include <cstdio>
#include <initializer_list>

using namespace infiniti_mdp;

static void periodic()
{
    static_assert(commandMode(0, 9, 0x180037));
    static_assert(!commandMode(1, 9, 0x180037));
    static_assert(!commandMode(0, 1, 0x180037));
    static_assert(!commandMode(0, 9, UINT32_MAX));
    CounterWindow monitor{};
    monitor.previous = {Source::Mdp, 0x800004, 0x80000001, 103, 0, 0, 0, 0};
    constexpr uint64_t period = 1000644;
    uint64_t tick, dt;
    uint32_t first;
    auto step = [&](uint64_t start, uint32_t frame, State expected,
                    unsigned reject = 0, unsigned span = 2) {
        unsigned checks = 0, loads = 0, stamps = 0;
        const auto result = monitor.capture([&] { return ++checks != reject; },
            [&](unsigned reg) {
                assert(reg == mdpCountOffset && checks == 1 && !loads);
                ++loads;
                return frame;
            }, [&] { return start + span * stamps++; },
            [](uint64_t a, uint64_t b) { assert(a <= b); return b - a; },
            tick, dt, first);
        assert(result.state == expected && checks == (reject == 1 ? 1U : 2U));
        assert(loads == unsigned(reject != 1) && stamps == (reject ? 1U : 2U));
        if (result.state != State::Good) assert(!result.countHz && !result.delta);
        return result;
    };
    step(period, 132, State::Baseline);
    auto r = step(2 * period, 252, State::Good);
    assert(r.delta == 120 && r.countHz == 120 && dt == period && first == 132 && tick == 2 * period + 1);
    r = step(3 * period, 252, State::Good);
    assert(!r.delta && !r.countHz); // no count advance, not proof of panel sleep
    step(4 * period, 3, State::Implausible);
    step(5 * period, 303, State::Implausible);
    step(6 * period, 423, State::Good);
    step(8 * period, 663, State::BadInterval);
    step(7 * period, 543, State::BadInterval);
    step(7 * period + 100, 543, State::BadInterval);
    step(8 * period, 663, State::Changed, 1);
    step(9 * period, 783, State::Baseline);
    step(10 * period, 903, State::Changed, 2);
    step(11 * period, 1023, State::Baseline);
    step(12 * period, 1143, State::SlowRead, 0, 500);
    step(13 * period, 1263, State::Baseline);
    monitor.reset(); // suppressed window, no continuity across idle or shutdown
    step(14 * period, UINT32_MAX - 39u, State::Baseline);
    r = step(15 * period, 80, State::Good);
    assert(r.delta == 120 && r.countHz == 120 && first > monitor.previous.frames);
}

int main()
{
    periodic();
    static_assert(mdpCountOffset == 0x0a4 && legacyCountOffset == 0x0ac);
    static_assert(vsyncConfigOffset == 0x288 && heightConfigOffset == 0x28c);
    static_assert(supported(0xd0000000, 0xd0000000, 0, 2));
    static_assert(!supported(0xd0000000, 0xd1000000, 0, 2));
    static_assert(!supported(canoe, canoe, 0, 0));
    static_assert(!supported(canoe, canoe, 0, 6));
    static_assert(!supported(canoe, canoe, 0x100, 2));
    static_assert(source(0x00800000, 0x80000001) == Source::Mdp);
    static_assert(source(selectBit, 0) == Source::Mdp);
    static_assert(source(0, 0) == Source::Legacy);
    static_assert(source(UINT32_MAX, 0) == Source::Unknown);
    static_assert(source(0, UINT32_MAX) == Source::Unknown);

    unsigned mdpReads = 0, legacyReads = 0, configReads = 0, autoReads = 0;
    uint32_t config = 0x00800000, automatic = 0x80000001, count = 61, legacy = 456;
    bool tornConfig = false, tornAuto = false;
    auto read = [&](unsigned offset) -> uint32_t {
        assert(!(offset & 3U) && offset + sizeof(uint32_t) <= 0x4bc);
        switch (offset) {
        case configOffset: ++configReads; return config ^ (tornConfig && !(configReads & 1U) ? 1U : 0U);
        case autoRefreshOffset: ++autoReads; return automatic ^ (tornAuto && !(autoReads & 1U) ? 1U : 0U);
        case mdpCountOffset: ++mdpReads; return count;
        case legacyCountOffset: ++legacyReads; return legacy;
        case lineOffset: return 0x80000339;
        case tearOffset: return 0xd74;
        case tearLineOffset: return 826;
        default: assert(false); return 0;
        }
    };
    auto a = sample(read);
    assert(a.frames == 61 && a.legacy == 456 && a.line == 825 && a.tearLine == 826);
    assert(a.selected == Source::Mdp && mdpReads == 1 && legacyReads == 1);
    count = 65;
    legacy = 462;
    auto b = sample(read);
    auto result = measure(a, b, 51021);
    assert(result.state == State::Good && result.delta == 4 && result.countHz == 78);
    assert(b.frames == 65 && b.legacy == 462 && mdpReads == 2 && legacyReads == 2);
    for (uint64_t us : {0ULL, 9999ULL, 1000001ULL, ~0ULL})
        assert(measure(a, b, us).state == State::BadInterval);

    b.tear += 6U << 16;
    b.frames = a.frames;
    result = measure(a, b, 51021);
    assert(result.state == State::Good && !result.delta && !result.countHz);
    b.frames = a.frames - 1;
    assert(measure(a, b, 51021).state == State::Implausible);
    b.frames = a.frames + 256;
    assert(measure(a, b, 51021).state == State::Implausible);
    for (uint32_t start = 0; start < 6; ++start) {
        a.frames = UINT32_MAX - start;
        b.frames = a.frames + 6;
        result = measure(a, b, 50000);
        assert(result.state == State::Good && result.delta == 6 && result.countHz == 120);
    }
    a.frames = b.frames = UINT32_MAX;
    result = measure(a, b, 50000);
    assert(result.state == State::Good && !result.delta && !result.countHz);

    automatic = 0;
    auto other = sample(read);
    assert(other.selected == Source::Legacy && other.frames == legacy);
    assert(mdpReads == 2 && legacyReads == 3);
    assert(measure(a, other, 50000).state == State::Changed);
    config = selectBit;
    auto programmed = sample(read);
    assert(programmed.selected == Source::Mdp && mdpReads == 3 && legacyReads == 4);
    assert(measure(a, programmed, 50000).state == State::Changed);
    tornConfig = true;
    assert(sample(read).selected == Source::Unknown);
    tornConfig = false;
    tornAuto = true;
    auto broken = sample(read);
    assert(broken.selected == Source::Unknown && measure(broken, b, 50000).state == State::Unknown);
    tornAuto = false;
    automatic = UINT32_MAX;
    assert(sample(read).selected == Source::Unknown && mdpReads == 5 && legacyReads == 6);
    std::puts("PASS PLK110 route, counter selection, deduplication, wraps, resets, zero, torn samples and display ticks");
}
