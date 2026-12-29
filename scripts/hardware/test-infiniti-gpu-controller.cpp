// SPDX-License-Identifier: BSD-2-Clause-Patent
// Memory-only replay of the same HFI state machine used by the board.
#include "InfinitiGpuController.h"
#include <cassert>
#include <cstdio>
#include <initializer_list>
using namespace infiniti_gpu_load;
using namespace sm8850gpu;

struct Sim {
    uint32_t q[hfiSize / 4]{};
    uint64_t now = 100000;
    uint64_t xo = 1920000;
    uint32_t busy = 0xfffffe00, posts = 0;
    bool on = true, known = true, queued = false, configured = true;
    uint32_t activities = 0, touches = 0, displayWaits = 0;
    unsigned ceiling = peak;
    bool raced = false;
    bool permitDecrease() const { return !raced; }
    Controller controller;
    Sim() {
        assert(initQueues(q, hfiIova));
        assert(controller.start(*this, 5, at(peak), now));
    }
    bool online() const { return on; }
    bool approved(Vote v) const { return valid(v); }
    uint32_t load(unsigned i) const { assert(i < 4096); return q[i]; }
    void store(unsigned i, uint32_t w) {
        assert(i == 17 || i == 28 || (i>=1024 && i<2048));
        q[i] = w;
    }
    void barrier() {}
    void notify() { ++posts; }
    void notice(dcvs::Response) {}
    Observation observe() const { return {{1,xo,xo+1,busy,configured},now,now+1}; }
    bool fences(bool &out) const { out = queued; return known; }
    Result run() { return controller.run(*this, now, ceiling, activities, touches, displayWaits); }
    Result step(uint32_t elapsed, unsigned util, bool newWork = false, bool newTouch = false, bool newDisplayWait = false) {
        assert(util <= 100);
        const uint64_t dt = uint64_t(elapsed) * 192 / 10;
        now += elapsed;
        busy += uint32_t(dt * util / 100);
        xo += dt;
        if (newWork) ++activities;
        if (newTouch) ++touches;
        if (newDisplayWait) ++displayWaits;
        return run();
    }
    Result ack(unsigned kind=0, unsigned error=0) {
        const auto &c=controller.channel();
        assert(c.pending());
        auto pos=q[29]+2048;
        q[pos] = kind ? (0x10300 | hfiDcvs) : 0x1037e;
        q[pos+1] = c.pendingHeader();
        q[pos+2] = error;
        q[29] = (q[29]+4)&1023;
        q[16] = q[17];
        return step(30,0);
    }
};

// A 10 ms control cadence, 80 ms idle threshold and a finite, memory-only
// workload. Hold the synthetic demand fixed across votes to isolate the
// eligibility logic. This does not predict frame times, clocks or watts.
static void closedLoopScroll120()
{
    for (unsigned startPerf : {14u, 18u})
    for (unsigned workUsAt902 : {2300u, 2700u, 3100u, 3500u}) {
        Sim s;
        if (startPerf != peak) {
            s.ceiling = startPerf;
            assert(s.step(100, 0) == Result::Waiting && s.ack() == Result::Sampling);
            s.ceiling = peak;
        }
        assert(s.controller.channel().lastAccepted() == at(startPerf));
        constexpr uint64_t xo = infiniti_gpu_busy::xoHz;
        constexpr uint64_t framePeriod = xo * frameUs120 / 1000000ULL;
        const uint64_t workAt902Ticks = uint64_t(workUsAt902) * 192ULL / 10ULL;
        uint64_t nextFrame = s.xo;
        uint64_t remainingWork = 0;
        auto advance = [&](uint64_t elapsedUs) {
            const uint64_t endXo = s.xo + uint64_t(elapsedUs) * 192ULL / 10ULL;
            const uint64_t perfKhz = gxBinFc[s.controller.channel().lastAccepted().perf].khz;
            while (s.xo < endXo) {
                const uint64_t stop = endXo < nextFrame ? endXo : nextFrame;
                const uint64_t dt = stop - s.xo;
                const uint64_t scaledNeed = (remainingWork * 902000ULL + perfKhz - 1ULL) / perfKhz;
                const uint64_t busyTicks = dt < scaledNeed ? dt : scaledNeed;
                s.busy += uint32_t(busyTicks);
                const uint64_t done = busyTicks == scaledNeed
                    ? remainingWork
                    : busyTicks * perfKhz / 902000ULL;
                remainingWork = done >= remainingWork ? 0 : remainingWork - done;
                s.xo = stop;
                if (stop == nextFrame) {
                    ++s.activities;
                    ++s.displayWaits;
                    nextFrame += framePeriod;
                    remainingWork += workAt902Ticks;
                }
            }
            s.now += elapsedUs;
            s.queued = remainingWork != 0;
            return s.run();
        };
        // Simulate 5 seconds of 120 Hz scroll with continuous touch refresh every 120 ms.
        const unsigned basePosts = s.posts;
        unsigned steadyPosts = 0;
        unsigned minPerf = startPerf;
        for (unsigned tick = 0; tick < 625; ++tick) {
            if (tick % 15 == 0) ++s.touches;
            const unsigned before = s.posts;
            auto r = advance(sampleUs);
            if (r == Result::Waiting) {
                assert(s.controller.channel().requested().perf >= cliff2Ceiling);
                r = s.ack();
            }
            assert(r == Result::Sampling);
            const unsigned cur = s.controller.channel().lastAccepted().perf;
            if (cur < minPerf) minPerf = cur;
            assert(cur >= cliff2Ceiling && cur != frameFloor);
            if (tick >= 125) steadyPosts += s.posts - before;
        }
        assert(steadyPosts <= 8); // 4 seconds steady scroll => <= 2 votes/sec
        // Verify thermal ceiling clamps immediately even during active scroll and upHold.
        s.ceiling = thermalCap90;
        assert(advance(sampleUs) == Result::Waiting);
        assert(s.controller.channel().requested() == at(thermalCap90));
        assert(s.ack() == Result::Sampling && s.controller.channel().lastAccepted() == at(thermalCap90));
        // Stop motion & touch and verify clean park to 1/1 within <= 250 ms.
        s.ceiling = peak;
        const uint64_t stopUs = s.now;
        remainingWork = 0;
        s.queued = false;
        uint64_t parkUs = 0;
        for (unsigned i = 0; i < 40; ++i) {
            const auto d = s.controller.delay(s.now);
            s.now += d;
            s.xo += uint64_t(d) * 192ULL / 10ULL;
            auto r = s.run();
            if (r == Result::Waiting) {
                if (s.controller.channel().requested() == at(1)) {
                    assert(s.ack() == Result::Idle);
                    parkUs = s.now - stopUs;
                    break;
                }
                assert(s.ack() == Result::Sampling);
            } else if (r == Result::Idle) {
                parkUs = s.now - stopUs;
                break;
            }
        }
        assert(parkUs > 0 && parkUs <= 250000);
        assert(s.controller.channel().lastAccepted() == at(1));
        std::printf("PASS closed-loop 120Hz scroll start=%u work=%uus: min=%u/%u totalVotes=%u steadyVotes=%u/4s park=%.1fms\n",
                    startPerf, workUsAt902, minPerf, at(minPerf).bw, s.posts - basePosts, steadyPosts, double(parkUs) / 1000.0);
    }
}

static void sparseWork()
{
    for (unsigned per100 : {15u, 20u, 24u, 25u, 30u, 40u, 48u, 50u}) {
        for (unsigned initialPhase = 0; initialPhase < 100; ++initialPhase) {
            Sim s;
            unsigned phase = initialPhase;
            bool seenWork = false;
            for (unsigned tick = 0; tick < 300; ++tick) {
                phase += per100;
                const bool work = phase >= 100;
                if (work) { phase -= 100; seenWork = true; }
                const auto r = s.step(sampleUs, work ? 5 : 0, work);
                if (r == Result::Waiting) {
                    const auto req = s.controller.channel().requested();
                    assert(req.perf >= (seenWork ? frameFloor : activeFloor) && req.perf < peak);
                    assert(s.ack() == Result::Sampling);
                } else assert(r == Result::Sampling);
            }
            assert(s.posts >= 1 && s.controller.channel().lastAccepted() == at(frameFloor));
            assert(!s.controller.idleTransitions);
            for (unsigned i = 0; i < idleUs / sampleUs + 8; ++i) {
                const auto r = s.step(sampleUs, 0);
                assert(r != Result::Failed);
                if (r == Result::Waiting) {
                    if (s.controller.channel().requested() == at(1)) break;
                    assert(s.controller.channel().requested().perf >= activeFloor &&
                           s.controller.channel().requested().perf < frameFloor);
                    assert(s.ack() == Result::Sampling);
                }
            }
            assert(s.controller.channel().requested() == at(1));
            assert(s.ack() == Result::Idle && s.controller.idleTransitions == 1);
            assert(s.step(sampleUs, 0, true) == Result::Waiting);
            assert(s.ack() == Result::Sampling && s.controller.channel().lastAccepted() == at(wakeFloor));
        }
    }
    // Without frameActive, 4 ticks confirm single-step candidate; during frameActive, 6 ticks are required.
    for (unsigned pct = 1; pct <= 99; ++pct) {
        Sim s;
        const auto dt = sampleUs * 192u / 10u;
        const auto duty = infiniti_gpu_busy::measure({1,1,2,0,true},
            {1,dt+1,dt+2,dt*pct/100,true});
        const auto before = decide(at(peak),peak,duty,false,true,false);
        const unsigned expected = before.index < frameFloor ? frameFloor : before.index;
        assert(s.step(sampleUs, pct, true) == Result::Sampling);
        if (expected == peak) {
            assert(s.step(sampleUs,0) == Result::Sampling && !s.posts);
        } else {
            for (unsigned k = 1; k < downStreakActiveTicks - 1; ++k)
                assert(s.step(sampleUs,0) == Result::Sampling && !s.posts);
            assert(s.step(sampleUs,0) == Result::Waiting);
            assert(s.controller.channel().requested() == at(expected));
            assert(!s.controller.idleTransitions && s.ack() == Result::Sampling);
        }
    }
    for (unsigned fault = 0; fault < 4; ++fault) {
        Sim s;
        assert(s.step(sampleUs, 24, true) == Result::Sampling);
        s.queued = fault == 0;
        s.known = fault != 1;
        s.configured = fault != 2;
        s.raced = fault == 3;
        for (unsigned k = 1; k < downStreakActiveTicks; ++k)
            assert(s.step(sampleUs, 0) == Result::Sampling && !s.posts);
        assert(s.controller.cancelledDecreases == unsigned(s.raced) && !s.controller.idleTransitions);
        s.raced = s.queued = false;
        s.configured = s.known = true;
        assert(s.step(sampleUs, 0) == Result::Sampling && !s.posts);
    }
    // Without queued work, a quiet or very low window scales down by 1 OPP after 6 active-window ticks.
    for (unsigned mode = 0; mode < 2; ++mode) {
        Sim s;
        assert(s.step(sampleUs, mode == 0 ? 0 : 24, true) == Result::Sampling);
        if (mode == 1) ++s.busy;
        for (unsigned k = 1; k < downStreakActiveTicks - 1; ++k)
            assert(s.step(sampleUs, mode == 0 ? 0 : 6) == Result::Sampling && !s.posts);
        assert(s.step(sampleUs, mode == 0 ? 0 : 6) == Result::Waiting && s.posts == 1);
        assert(s.controller.channel().requested() == at(peak - 1) && s.ack() == Result::Sampling);
    }
    Sim limited;
    assert(limited.step(sampleUs, 24, true) == Result::Sampling);
    limited.queued = limited.raced = true;
    limited.ceiling = 2;
    assert(limited.step(sampleUs, 0) == Result::Waiting);
    assert(limited.controller.channel().requested() == at(2) && limited.ack() == Result::Sampling);
    std::puts("PASS 800 sparse sequences, 99 measured targets, 4 blockers, quiet downscale, ceiling and idle resume");
}

static bool pairedLoad()
{
    const auto dt = sampleUs * 192u / 10u;
    const auto duty = infiniti_gpu_busy::measure({1,1,2,0,true},{1,dt+1,dt+2,dt*24/100,true});
    const unsigned target = decide(at(peak),peak,duty,false,true,false).index;
    for (unsigned first : {24u,8u}) {
        Sim s;
        assert(s.step(sampleUs,first,true) == Result::Sampling);
        for (unsigned k = 1; k < downStreakActiveTicks - 1; ++k)
            assert(s.step(sampleUs, k == 1 ? 32 - first : 24, true) == Result::Sampling);
        assert(s.step(sampleUs,24,true) == Result::Waiting);
        const auto requested = s.controller.channel().requested();
        if (!(requested == at(target))) {
            std::printf("FAIL %u%% then %u%% busy voted %u, expected %u\n",
                        first,32-first,requested.perf,target);
            return false;
        }
        assert(s.ack() == Result::Sampling);
        unsigned idleSteps = 0;
        while (!s.controller.channel().pending() || !(s.controller.channel().requested() == at(1))) {
            assert(++idleSteps <= 32);
            const auto d = s.controller.delay(s.now);
            const auto r = s.step(d, 0);
            if (r == Result::Waiting) {
                if (s.controller.channel().requested() == at(1)) break;
                assert(s.controller.channel().requested().perf < target);
                assert(s.ack() == Result::Sampling);
            } else {
                assert(r == Result::Sampling);
            }
        }
        assert(s.controller.lastIdleUs == idleUs);
        assert(s.controller.channel().requested() == at(1) && s.ack() == Result::Idle);
        assert(s.step(1,0,true) == Result::Waiting && s.ack() == Result::Sampling);
        assert(s.controller.channel().lastAccepted() == at(wakeFloor));
    }
    Sim s;
    assert(s.step(sampleUs,100,true) == Result::Sampling);
    for (unsigned n = 0; n < 12*idleUs/sampleUs; ++n) {
        const auto r = s.step(sampleUs,5,true);
        if (r == Result::Waiting) assert(s.ack() == Result::Sampling);
        else assert(r == Result::Sampling);
    }
    assert(s.controller.channel().lastAccepted() == at(scrollFloor));
    for (unsigned n = 0; n < 6*frameWindowUs/sampleUs; ++n) {
        const auto r = s.step(sampleUs,5,false);
        if (r == Result::Waiting) assert(s.ack() == Result::Sampling);
        else assert(r == Result::Sampling);
    }
    assert(s.controller.channel().lastAccepted() == at(activeFloor));
    assert(s.step(100, 0, false, true) == Result::Waiting);
    assert(s.controller.channel().requested() == at(scrollFloor) && s.ack() == Result::Sampling);
    assert(s.controller.channel().lastAccepted() == at(scrollFloor));
    // Mid-window displayWait does not bypass sampleUs or discard GPU load sampling.
    const uint32_t windowsBefore = s.controller.knownWindows;
    assert(s.step(100, 15, false, false, true) == Result::Sampling);
    assert(s.controller.channel().lastAccepted() == at(scrollFloor));
    // Continuous 120Hz 15% load + displayWait every frame settles to scrollFloor (10/4), never 18/11.
    for (unsigned k = 0; k < 16; ++k) {
        const auto r = s.step(sampleUs, 15, true, false, true);
        if (r == Result::Waiting) assert(s.ack() == Result::Sampling);
        else assert(r == Result::Sampling);
        assert(s.controller.channel().lastAccepted().perf <= scrollFloor);
    }
    assert(s.controller.knownWindows > windowsBefore + 10);
    assert(s.controller.channel().lastAccepted() == at(scrollFloor));
    // 35% load at 16/9 cleanly downscales by 1 OPP after active streak even with continuous displayWait.
    {
        Sim d16;
        d16.ceiling = 16;
        assert(d16.step(100, 0) == Result::Waiting && d16.ack() == Result::Sampling);
        assert(d16.controller.channel().lastAccepted() == at(16));
        d16.ceiling = peak;
        for (unsigned k = 0; k < downStreakActiveTicks - 1; ++k)
            assert(d16.step(sampleUs, 35, true, false, true) == Result::Sampling);
        assert(d16.step(sampleUs, 35, true, false, true) == Result::Waiting);
        assert(d16.controller.channel().requested() == at(15) && d16.ack() == Result::Sampling);
    }
    // Gentle displayWait hint under 50% load nudges +1 per sample up to cliff2Ceiling, never peak.
    {
        Sim gentle;
        gentle.ceiling = cliff1Floor;
        assert(gentle.step(100, 0) == Result::Waiting && gentle.ack() == Result::Sampling);
        gentle.ceiling = peak;
        for (unsigned k = 0; k < 8; ++k) {
            const auto r = gentle.step(sampleUs, 50, true, false, true);
            if (r == Result::Waiting) assert(gentle.ack() == Result::Sampling);
            else assert(r == Result::Sampling);
            assert(gentle.controller.channel().lastAccepted().perf <= cliff2Ceiling);
        }
        assert(gentle.controller.channel().lastAccepted() == at(cliff2Ceiling));
    }
    std::puts("PASS paired 24/8 and 8/24 demand, scrollFloor/activeFloor decay, 96 ms idle, prompt wake, touch and gentle displayWait");
    return true;
}

static void deadlines()
{
    Sim s;
    const uint64_t startNow = s.now;
    const uint64_t target = idleUs - 3000;
    const unsigned full = unsigned((target - sampleUs) / 11000);
    unsigned expectedPerf = peak;
    for (unsigned i = 0; i < full; ++i) {
        const auto r = s.step(11000, 0);
        if (r == Result::Waiting) {
            assert(s.controller.channel().requested() == at(--expectedPerf) && s.ack() == Result::Sampling);
        } else assert(r == Result::Sampling);
    }
    const auto lastStep = s.step(uint32_t(startNow + target - s.now), 0);
    if (lastStep == Result::Waiting) {
        assert(s.controller.channel().requested() == at(--expectedPerf) && s.ack() == Result::Sampling);
    } else assert(lastStep == Result::Sampling);
    const auto expectedRemaining = startNow + idleUs - s.now;
    const auto remaining = s.controller.delay(s.now);
    const unsigned basePosts = s.posts;
    assert(s.step(uint32_t(remaining - 1), 0) == Result::Sampling && s.posts == basePosts);
    const auto due = s.step(1, 0);
    Sim lost;
    assert(lost.step(idleUs, 0) == Result::Waiting);
    assert(lost.step(sampleUs, 0) == Result::Waiting);
    const auto retry = lost.controller.delay(lost.now);
    std::printf("Idle recheck %u us after %llu ms, lost IRQ retry %u us\n",
                remaining, static_cast<unsigned long long>(target / 1000), retry);
    std::fflush(stdout);
    assert(remaining == expectedRemaining && due == Result::Waiting && s.controller.channel().requested() == at(1));
    assert(retry == sampleUs && lost.ack() == Result::Idle);
    assert(lost.controller.lastResponseUs == sampleUs+30 && lost.controller.lastIdleUs == idleUs);
    assert(s.ack() == Result::Idle && s.controller.lastIdleUs == idleUs);
    assert(s.step(1, 0, true) == Result::Waiting && s.ack() == Result::Sampling);
    assert(s.controller.acknowledgedUps == 1 && s.controller.lastResponseUs == 30);
    assert(s.step(idleUs - 1030, 0) == Result::Sampling && s.controller.delay(s.now) == 1000);
    assert(s.step(1000, 100) == Result::Sampling && s.controller.delay(s.now) == sampleUs - 1000);
    assert(s.step(sampleUs - 1000, 0) == Result::Sampling && s.controller.maxLoad < 1400);
    assert(s.controller.channel().lastAccepted() == at(wakeFloor));
    // Heavy 100% load from wakeFloor (461 MHz) steps 8 -> cliff2Ceiling (902 MHz) -> peak (1200 MHz).
    assert(s.step(sampleUs, 100, true) == Result::Waiting && s.ack() == Result::Sampling);
    assert(s.controller.channel().lastAccepted() == at(cliff2Ceiling));
    assert(s.step(sampleUs, 100, true) == Result::Sampling);
    assert(s.step(sampleUs, 100, true) == Result::Waiting && s.ack() == Result::Sampling);
    assert(s.controller.acknowledgedUps == 3 && s.controller.channel().lastAccepted() == at(peak));
    for (unsigned mode = 0; mode < 5; ++mode) {
        Sim t;
        assert(t.step(idleUs - 1000, 0) == Result::Sampling);
        t.configured = mode != 0;
        t.known = mode != 1;
        t.queued = mode == 2;
        if (mode == 3) {
            // 100% busy in 1000 us window is early-returned without polling (no vote).
            assert(t.step(1000, 100, false) == Result::Sampling);
            assert(!t.posts && !t.controller.idleTransitions && t.controller.delay(t.now) > 1);
        } else if (mode == 4) {
            // newWork resets idle timer without voting.
            assert(t.step(1000, 0, true) == Result::Sampling);
            assert(!t.posts && !t.controller.idleTransitions && t.controller.delay(t.now) > 1);
        } else {
            assert(t.step(1000, 0, false) == Result::Sampling);
            assert(!t.posts && !t.controller.idleTransitions && t.controller.delay(t.now) > 1);
        }
    }
}

// Model the observed 100 ms static refresh with a short burst after each wake.
static void staticRefresh()
{
    Sim s;
    assert(s.step(idleUs, 0) == Result::Waiting && s.ack() == Result::Idle);
    const auto start = s.now;
    const auto baseline = s.posts;
    const auto windows = s.controller.knownWindows;
    for (unsigned frame = 1; frame <= 60; ++frame) {
        const auto deadline = start + 100000ULL * frame;
        assert(s.now < deadline && s.step(unsigned(deadline - s.now), 0, true) == Result::Waiting);
        assert(s.controller.channel().requested() == at(wakeFloor));
        assert(s.ack() == Result::Sampling);
        for (unsigned i = 0; i < 20; ++i) {
            auto r = s.step(s.controller.delay(s.now), i == 0 ? 14 : 0);
            if (r == Result::Waiting) r = s.ack();
            if (r == Result::Idle) break;
            assert(r == Result::Sampling);
        }
        assert(s.controller.channel().lastAccepted() == at(1));
        assert(!s.controller.channel().pending());
    }
    std::printf("10 Hz / 60 refreshes: %u votes, %u sampled windows, %llu us last idle delay\n",
        s.posts - baseline, s.controller.knownWindows - windows,
        static_cast<unsigned long long>(s.controller.lastIdleUs));
    std::fflush(stdout);
    assert(s.posts - baseline <= 126 && s.controller.knownWindows - windows < 540);
    assert(s.step(1, 0, false, true) == Result::Waiting);
    assert(s.controller.channel().requested() == at(scrollFloor));
    assert(s.ack() == Result::Sampling);
    for (unsigned i = 1; i <= 19; ++i) {
        auto r = s.step(sampleUs, 0);
        if (r == Result::Waiting) r = s.ack();
        assert(r == Result::Sampling);
    }
    assert(s.step(sampleUs, 0) == Result::Waiting && s.controller.channel().requested() == at(1));
    assert(s.ack() == Result::Idle);
}

static void burstRelease()
{
    // Alternating 44% and idle polls repeatedly restore the peak EMA.
    // The AO read spans a tick, so 12 elapsedMin samples are just short
    // of 96 ms. The thirteenth can vote only if the ring is drained.
    for (unsigned mode = 0; mode < 10; ++mode) {
        Sim s;
        for (unsigned i = 0; i < 12; ++i)
            assert(s.step(sampleUs, i % 2 ? 44 : 0, i % 2) == Result::Sampling && !s.posts);
        s.known = mode != 1;
        s.queued = mode == 2;
        s.raced = mode == 3;
        s.configured = mode != 4;
        if (mode == 9) s.ceiling = thermalCap90;
        auto result = s.step(mode == 5 ? 11000 : sampleUs, mode == 6 ? 80 : 0, false,
                             mode == 7, mode == 8);
        if (mode == 0 || mode == 9) {
            assert(result == Result::Waiting && s.posts == 1);
            assert(s.controller.channel().requested() == at(mode ? thermalCap90 : peak - 1));
            assert(s.ack() == Result::Sampling);
        } else {
            assert(result == Result::Sampling && !s.posts);
            assert(s.controller.cancelledDecreases == unsigned(mode == 3));
            // One partial queue window may finish on the next observation.
            // All other interruptions need a fresh history.
            if (mode != 2) {
                s.known = s.configured = true;
                s.raced = false;
                assert(s.step(sampleUs, 44, true) == Result::Sampling && !s.posts);
            }
        }
    }
    // A job crossing one queue boundary is still charged in full.
    for (unsigned pct : {20u, 30u}) {
        Sim s;
        for (unsigned i = 0; i < 13; ++i) {
            s.queued = i % 3 == 1;
            auto result = s.step(sampleUs, i % 3 ? pct : 0, s.queued);
            if (i == 12 && pct == 20) {
                assert(result == Result::Waiting && s.controller.channel().requested() == at(peak - 1));
            } else assert(result == Result::Sampling && !s.posts);
        }
    }
    puts("PASS turbo burst release, AO brackets, fence race, busy split, thermal override");
}

static void highVoteHoldReasons()
{
    Sim s;
    auto &h=s.controller.highHolds;
    assert(s.step(sampleUs,100,true)==Result::Sampling && h[unsigned(Hold::Demand)]==1);
    assert(s.step(sampleUs,5,true)==Result::Sampling && h[unsigned(Hold::RecentWork)]==1);
    s.known=false;
    assert(s.step(sampleUs,0)==Result::Sampling && h[unsigned(Hold::UnknownFence)]==1);
    s.known=true;
    assert(s.step(sampleUs*3,1)==Result::Sampling && h[unsigned(Hold::InvalidWindow)]==1);
    s.queued=true;
    assert(s.step(sampleUs,5)==Result::Sampling && h[unsigned(Hold::Queued)]==1);
    Sim d;
    d.ceiling=cliff2Ceiling;
    assert(d.step(100,0)==Result::Waiting && d.ack()==Result::Sampling);
    for(auto n:d.controller.highHolds)assert(!n);
    d.ceiling=peak;
    d.controller.displayFloor=cliff2Ceiling;
    for(unsigned k=0;k<downStreakActiveTicks;++k)assert(d.step(sampleUs,2,true)==Result::Sampling);
    assert(d.controller.highHolds[unsigned(Hold::Display)]==1);
    assert(d.controller.highHolds[unsigned(Hold::Streak)]==downStreakActiveTicks-1);
    d.controller.displayFloor=0;
    d.ceiling=1;
    assert(d.step(300,0)==Result::Waiting && d.ack()==Result::Sampling);
    for(int k=0;k<3;++k) assert(d.step(sampleUs,3,true)==Result::Sampling);
    unsigned total=0;
    for(auto n:d.controller.highHolds) total+=n;
    assert(total==downStreakActiveTicks);
    State z{};
    z.noteUp(100000);
    constexpr unsigned ticks=sampleUs*192/10;
    infiniti_gpu_busy::Interval empty{infiniti_gpu_busy::Status::Ok,0,ticks,ticks,0,0,0};
    assert(z.choose(100000+sampleUs,at(peak),peak,empty,false,true,false)==peak && z.hold==Hold::Boost);
    puts("PASS all 8 high hold buckets, transition, ACK and low-ceiling exclusions");
}

int main() {
    burstRelease();
    highVoteHoldReasons();
    staticRefresh();
    closedLoopScroll120();
    // Every interruption of an isolated burst must suppress the shortened tail.
    for (unsigned mode = 0; mode < 9; ++mode) {
        Sim s;
        assert(s.step(idleUs, 0) == Result::Waiting && s.ack() == Result::Idle);
        const auto start = s.now;
        for (unsigned frame = 1; frame <= 4; ++frame) {
            const auto deadline = start + 100000ULL * frame + (frame == 4 && mode == 8 ? 40000 : 0);
            assert(s.now < deadline);
            assert(s.step(unsigned(deadline - s.now), 0, true) == Result::Waiting);
            assert(s.ack() == Result::Sampling);
            for (unsigned i = 1; i <= 24; ++i) {
                const bool perturb = frame == 4 && i == 2;
                s.known = !(perturb && mode == 0);
                s.queued = perturb && mode == 1;
                s.configured = !(perturb && mode == 2);
                s.ceiling = perturb && mode == 3 ? thermalCap85 : peak;
                auto r = s.step(s.controller.delay(s.now), perturb && mode == 4 ? 30 : 0,
                                perturb && mode == 5, perturb && mode == 6, perturb && mode == 7);
                if (r == Result::Waiting) r = s.ack();
                if (r == Result::Idle) break;
                assert(r == Result::Sampling);
            }
            assert(s.controller.channel().lastAccepted() == at(1));
            if (frame == 4) assert(s.controller.lastIdleUs >= idleUs);
        }
    }
    if (!pairedLoad()) return 1;
    deadlines();
    sparseWork();
    using infiniti_gpu_busy::Status;
    auto a=Observation{{1,1000,1001,0,true},500,501};
    auto b=Observation{{1,2000,2001,500,true},552,553};
    assert(interval(a,b).status==Status::Ok);
    ++b.gpu.generation;
    assert(interval(a,b).status!=Status::Ok);
    --b.gpu.generation;
    b.earliestUs+=1000; b.latestUs+=1000;
    assert(interval(a,b).status!=Status::Ok);
    for (unsigned n : {0u,1u}) {
        Sim s;
        assert(s.run()==Result::Sampling);
        for (unsigned k=0;k<downStreakTicks-1;++k) assert(s.step(sampleUs,0)==Result::Sampling);
        assert(s.step(sampleUs,0)==Result::Waiting);
        assert(s.controller.channel().requested()==at(peak-1) && s.ack(n)==Result::Sampling);
        unsigned stepPosts=1;
        for (unsigned i=downStreakTicks+1;i<idleUs/sampleUs;++i) {
            auto r=s.step(sampleUs,0);
            if (r==Result::Waiting) {
                assert(s.controller.channel().requested().perf==peak-1-stepPosts);
                assert(s.ack(n)==Result::Sampling);
                ++stepPosts;
            } else assert(r==Result::Sampling);
        }
        assert(s.posts==stepPosts);
        assert(s.step(sampleUs-30,0)==Result::Waiting);
        assert(s.controller.channel().lastAccepted()==at(peak-stepPosts));
        assert(s.controller.channel().requested()==at(1));
        assert(s.ack(n)==Result::Idle);
        assert(s.controller.channel().lastAccepted()==at(1));
        assert(s.step(240000000,0)==Result::Idle && s.posts==stepPosts+1);
        assert(s.step(10,0,true)==Result::Waiting);
        assert(s.controller.channel().requested()==at(initial));
        assert(s.ack(n)==Result::Sampling);
        s.queued=true;
        assert(s.step(sampleUs,99,true)==Result::Waiting);
        assert(s.controller.channel().requested()==at(cliff2Ceiling));
        assert(s.ack(n)==Result::Sampling);
        assert(s.step(sampleUs,99,true)==Result::Sampling);
        assert(s.step(sampleUs,99,true)==Result::Waiting);
        assert(s.controller.channel().requested()==at(peak));
        assert(s.ack(n)==Result::Sampling);
        assert(s.controller.channel().lastAccepted()==at(peak));
        s.ceiling=7;
        assert(s.step(20,100,true)==Result::Waiting);
        assert(s.ack(n)==Result::Sampling);
        assert(s.controller.channel().lastAccepted()==at(7));
        s.known=false;
        assert(s.step(200000,0)==Result::Sampling);
        assert(s.controller.missedFences==1);
        s.known=true;s.queued=false;
        assert(s.step(idleUs + sampleUs,0)==Result::Waiting);
        assert(s.ack(n)==Result::Idle);
        assert(s.controller.channel().sends==stepPosts+6 && s.controller.channel().acknowledgements==stepPosts+6);
        assert(s.controller.knownWindows && s.controller.idleTransitions==2);
    }
    { Sim s;
      assert(s.step(idleUs,0)==Result::Waiting);
      assert(s.controller.delay(s.now)==sampleUs);
      assert(s.step(sampleUs,0,true)==Result::Waiting);
      assert(s.ack()==Result::Waiting && s.posts==2);
      assert(s.controller.channel().requested()==at(initial));
      assert(s.ack()==Result::Sampling);
    }
    { Sim s;
      assert(s.step(idleUs,0)==Result::Waiting);
      assert(s.step(999999,0)==Result::Waiting);
      assert(s.controller.delay(s.now)==1 && s.step(1,0)==Result::Failed);
      assert(s.controller.channel().error()==dcvs::Failure::Timeout);
      assert(s.controller.channel().lastAccepted()==at(peak)); }
    { Sim s; s.configured=false; s.queued=true;
      for(int i=0;i<30;i++) assert(s.step(sampleUs,99,true)==Result::Sampling);
      assert(!s.controller.knownWindows && s.posts==0);
      s.on=false; assert(s.run()==Result::Failed); }
    { Sim s; assert(s.step(idleUs,0)==Result::Waiting);
      assert(s.ack(1,1)==Result::Failed && !s.controller.channel().acknowledgements); }
    { Sim s;
      assert(s.step(idleUs,100)==Result::Sampling && s.posts==0);
      s.configured = false;
      assert(s.step(sampleUs,0)==Result::Sampling && s.posts==0);
      s.configured = true;
      assert(s.step(sampleUs,0)==Result::Sampling && s.posts==0);
      assert(s.step(sampleUs,0)==Result::Waiting && s.posts==1);
      assert(s.controller.channel().requested()==at(1) && s.ack()==Result::Idle);
      s.known=false;
      assert(s.step(500,100,true)==Result::Waiting);
      assert(s.ack()==Result::Sampling);
      assert(s.step(sampleUs,97,true)==Result::Waiting);
      assert(s.controller.channel().requested()==at(cliff2Ceiling));
      assert(s.ack()==Result::Sampling);
      // Contended fence reads never unlock turbo beyond cliff2Ceiling; once known, 2 windows unlock peak.
      assert(s.step(sampleUs,97,true)==Result::Sampling);
      assert(s.step(sampleUs,97,true)==Result::Sampling);
      s.known=true;
      assert(s.step(sampleUs,97,true)==Result::Sampling);
      assert(s.step(sampleUs,97,true)==Result::Waiting);
      assert(s.controller.channel().requested()==at(peak)); }
    { Sim s; s.raced=true;
      assert(s.step(idleUs,0)==Result::Sampling && !s.posts);
      assert(!s.controller.channel().pending() && s.controller.cancelledDecreases==1);
      assert(!s.controller.idleTransitions && s.q[17]==0);
      s.raced=false;
      assert(s.step(sampleUs,90,true)==Result::Sampling);
      assert(s.step(idleUs,0)==Result::Waiting && s.posts==1);
      assert(s.ack()==Result::Idle); }
    { Sim s;
      s.raced=true; s.queued=true; s.ceiling=7;
      assert(s.step(200,100,true)==Result::Waiting);
      assert(s.controller.channel().requested()==at(7));
      assert(s.ack()==Result::Sampling && s.controller.channel().lastAccepted()==at(7)); }
    Sim burst;
    for(unsigned i=0; i<100000; ++i) {
        const unsigned phase=i%110;
        burst.ceiling=(i/200)%2?7:peak;
        burst.queued=phase<6;
        burst.known=(i%137)!=0;
        const auto res=burst.step(sampleUs,phase<6?95:(phase<34?30:0),phase<34);
        assert(res!=Result::Failed);
        if (res==Result::Waiting) {
            assert(burst.controller.channel().requested().perf<=burst.ceiling);
            assert(burst.ack(i&1)!=Result::Failed);
        }
        assert(burst.controller.channel().lastAccepted().perf<=burst.ceiling);
    }
    const auto &c=burst.controller.channel();
    assert(c.sends==c.acknowledgements && c.sends==burst.posts && c.sends>2048);
    std::printf("PASS 100000 samples, %u acknowledged transitions, %u idle entries, timeout, in-flight wake, cap, AO and rejection checks\n",
                burst.posts,burst.controller.idleTransitions);
}
