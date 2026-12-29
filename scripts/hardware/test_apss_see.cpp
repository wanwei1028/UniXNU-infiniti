// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "InfinitiApssResidency.h"
#include "InfinitiSeeSleepState.h"
#include <array>
#include <cassert>
#include <cstdio>
#include <cstdint>

static void testResidency()
{
    using namespace infiniti_apss;
    Tracker tracker;
    auto capture = [&](uint32_t count, uint32_t enter, uint32_t exit, uint32_t total) {
        const uint32_t words[] = {7, count, enter, 1, exit, 1, total, 1};
        return tracker.sample([&](unsigned i) { return words[i]; }, sizeof(words));
    };
    assert(capture(31, 100, 120, 50).status == Status::Baseline);
    // Last sleep was 30 ticks, at most 60 ticks elapsed since our last exit.
    auto impossible = capture(33, 150, 180, 111);
    if (impossible.status != Status::Discontinuity)
        std::printf("REJECT impossible APSS delta got %s count=%u ticks=%llu max=60\n",
            statusName(impossible.status), impossible.countDelta,
            static_cast<unsigned long long>(impossible.tickDelta));
    std::fflush(stdout);
    assert(impossible.status == Status::Discontinuity && !impossible.tickDelta && !impossible.countDelta);
    assert(capture(32, 150, 180, 81).status == Status::Discontinuity);
    assert(capture(31, 100, 120, 50).status == Status::Unchanged);
    const auto next = capture(32, 150, 180, 80);
    assert(next.status == Status::Advanced && next.tickDelta == 30 && next.countDelta == 1);
    const auto exact = capture(34, 200, 240, 140);
    assert(exact.status == Status::Advanced && exact.tickDelta == 60 && exact.countDelta == 2);
}

static void testSee()
{
    using namespace infiniti_see;
    constexpr auto bytes = QCOM_SMP2P_ITEM_BYTES;
    std::array<uint32_t, bytes / 4u> words{};
    QcomSmp2p local{};
    qcom_smp2p_init_out(&local, words.data(), 2, 0);
    Observer observer;
    auto poll = [&]() {return observer.sample(words.data(), bytes, 0, 2);};
    assert(observer.sample(nullptr, bytes, 0, 2) == Event::Unavailable);
    assert(poll() == Event::Quiet);
    assert(qcom_smp2p_add_entry(&local, "slave-kernel") == 0);
    assert(qcom_smp2p_add_entry(&local, "sleepstate_seeX") == 1);
    assert(poll() == Event::Quiet);
    const int slot = qcom_smp2p_add_entry(&local, "sleepstate_see");
    assert(slot == 2);
    qcom_smp2p_update(&local, slot, UINT32_MAX, 0x80ff0101u);
    auto saved = words;
    assert(poll() == Event::Baseline && observer.sensor() == 0x80ffu && observer.apState() == 1u);
    assert(poll() == Event::Quiet && words == saved);
    qcom_smp2p_update(&local, 0, UINT32_MAX, 6u);
    assert(poll() == Event::Quiet);
    qcom_smp2p_update(&local, slot, UINT32_MAX, 0x12340001u);
    assert(poll() == Event::Changed && observer.sensor() == 0x1234u && observer.apState() == 0u && observer.line());
    qcom_smp2p_update(&local, slot, UINT32_MAX, 0x12340000u);
    assert(poll() == Event::Changed && !observer.line());
    words[4] ^= QCOM_SMP2P_FLAG_RESTART_DONE;
    assert(poll() == Event::Baseline);
    assert(observer.sample(words.data(), bytes - 1, 0, 2) == Event::Unavailable);
    assert(poll() == Event::Baseline);
    assert(observer.sample(words.data(), bytes, 2, 0) == Event::Unavailable);
    assert(poll() == Event::Baseline);
    words[3] = 0x00110010;
    assert(poll() == Event::Unavailable);
    assert(poll() == Event::Quiet);
    words[3] = 0x00030010;
    assert(poll() == Event::Baseline);
    words[0] = 0;
    assert(poll() == Event::Unavailable);
}

int main()
{
    testResidency();
    testSee();
    std::puts("PASS APSS completed interval bounds, SEE fields, endpoint, restart and read-only controls");
}
