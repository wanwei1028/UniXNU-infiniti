// SPDX-License-Identifier: BSD-2-Clause-Patent
// Host simulator. No device I/O.
#include "InfinitiTsens.h"
#include <cassert>
#include <cstdio>
#include <climits>

using namespace infiniti_tsens;

static void testBinding()
{
    uint8_t raw[] = {
        0x00,0xa0,0x22,0x0c, 0x00,0x30,0x22,0x0c, 12,0,0,0,
        0x00,0xc0,0x22,0x0c, 0x00,0x50,0x22,0x0c,  4,0,0,0,
    };
    assert(matchesBinding(raw, sizeof(raw)));
    uint8_t v2[] = {
        0x00,0xa0,0x22,0x0c, 0x00,0x30,0x22,0x0c, 12,0,0,0,
        0x00,0xc0,0x22,0x0c, 0x00,0x50,0x22,0x0c,  4,0,0,0,
        0x00,0xe0,0x22,0x0c, 0x00,0x70,0x22,0x0c, 12,0,0,0,
    };
    assert(!matchesBinding(v2, sizeof(v2)));
    assert(!matchesBinding(raw, sizeof(raw), Binding::CpuGpuV2));
    assert(!matchesBinding(nullptr, sizeof(v2), Binding::CpuGpuV2));
    assert(!matchesBinding(v2, sizeof(v2), Binding::None));
    assert(!matchesBinding(v2, sizeof(v2), static_cast<Binding>(9)));
    for (unsigned n = 0; n <= sizeof(v2) + 1; ++n)
        assert(matchesBinding(v2, n, Binding::CpuGpuV2) == (n == sizeof(v2)));
    for (auto &byte : v2) {
        for (unsigned bit = 1; bit < 256; bit <<= 1) {
            byte ^= bit;
            assert(!matchesBinding(v2, sizeof(v2), Binding::CpuGpuV2));
            byte ^= bit;
        }
    }
    assert(!matchesBinding(nullptr, sizeof(raw)));
    assert(!matchesBinding(raw, sizeof(raw) - 1));
    assert(!matchesBinding(raw, sizeof(raw) + 1));
    for (auto &byte : raw) {
        byte ^= 1;
        assert(!matchesBinding(raw, sizeof(raw)));
        byte ^= 1;
    }
}

// Static responses for exhaustive mask tests. Advance the expected channel
// only after its valid, bus-error or three-read response has completed.
static uint32_t fixedWord(unsigned &index, unsigned &attempt, uint32_t word)
{
    if (word == UINT32_MAX || (word & validBit) || ++attempt == 3) {
        ++index;
        attempt = 0;
    }
    return word;
}

struct Mock {
    uint32_t ctrl = 1, ready = 1, lastReady = 1;
    uint32_t words[12]{};
    unsigned reads = 0, polls = 0;
    Sample run(unsigned domain) {
        reads = polls = 0;
        unsigned attempt = 0;
        return sample(domain, [&](unsigned offset) {
            assert(offset == 4);
            return ctrl;
        }, [&](unsigned offset) {
            if (offset == 0xe4) return ++polls == 1 ? ready : lastReady;
            assert(offset == 0xa0 + 4 * reads);
            assert(reads < (domain ? 4U : 12U));
            return fixedWord(reads, attempt, words[reads]);
        });
    }
};

static void testGpu()
{
    const auto v2 = Binding::CpuGpuV2;
    assert(bankCount(v2) == 3 && banks[gpuBank].sensors == 12 && banks[gpuBank].mask == 0x7ff);
    assert(!rangeFor(Binding::None, 0, Window::Temperature).length);
    assert(!rangeFor(Binding::CpuV1, gpuBank, Window::Temperature).length);
    assert(!rangeFor(v2, UINT_MAX, Window::Temperature).length);
    assert(!rangeFor(v2, gpuBank, static_cast<Window>(7)).length);
    const auto tm = rangeFor(v2, gpuBank, Window::Temperature);
    const auto ctrl = rangeFor(v2, gpuBank, Window::Control);
    assert(tm.address == 0x0c22e000 && tm.length == 0xe8 && ctrl.address == 0x0c227000 && ctrl.length == 8);
    for (unsigned domain = 0; domain <= 3; ++domain) {
        for (unsigned offset = 0; offset < 0x200; ++offset) {
            const unsigned n = domain == 0 ? 12 : domain == 1 ? 4 : domain == 2 ? 11 : 0;
            const bool ok = n && (offset == 0xe4 || (offset >= 0xa0 && offset < 0xa0 + 4*n && !(offset & 3)));
            assert(canRead(v2, domain, Window::Temperature, offset) == ok);
            assert(canRead(v2, domain, Window::Control, offset) == (n && offset == 4));
        }
    }
    assert(!canRead(v2, gpuBank, Window::Temperature, UINT_MAX - 3));
    assert(!canRead(v2, gpuBank, Window::Temperature, 0xcc));
    unsigned count = 0, controls = 0, ready = 0;
    uint32_t controlBefore = 1, controlAfter = 1, readyBefore = 1, readyAfter = 1;
    uint32_t words[11]{};
    auto read = [&](unsigned domain) {
        count = controls = ready = 0;
        unsigned attempt = 0;
        return sample(domain, [&](unsigned off) {
            assert(off == 4 && controls < 2);
            return controls++ ? controlAfter : controlBefore;
        }, [&](unsigned off) {
            if (off == 0xe4) {
                assert(ready < 2);
                return ready++ ? readyAfter : readyBefore;
            }
            assert(count < 11 && off == 0xa0 + 4 * count);
            return fixedWord(count, attempt, words[count]);
        }, v2);
    };
    assert(read(3).state == State::BadBank && !count && !controls && !ready);
    for (unsigned mask = 0; mask <= 0x7ff; ++mask) {
        for (unsigned i = 0; i < 11; ++i)
            words[i] = (mask & (1U << i)) ? (validBit | (0x1fU << 16) | (400+i)) : UINT32_MAX;
        const auto r = read(gpuBank);
        assert(count == 11 && controls == 2 && ready == 2 && r.validMask == mask);
        const auto e = r.evidence();
        int channel = -1;
        for (int i = 0; i < 11; ++i) if (mask & (1U << i)) channel = i;
        assert(e.validMask == mask && e.channel == channel);
        assert(e.raw == (mask ? words[channel] : 0U));
        if (mask == 0x7ff) assert(r.state == State::Good && r.hottestDeciC == 410);
        else assert(r.state == State::Incomplete);
    }
    for (int value = -2048; value <= 2047; ++value) {
        for (auto &word : words) word = validBit | (uint32_t(value) & 0xfffU);
        const auto r = read(gpuBank);
        assert(r.state == State::Good && r.hottestDeciC == value);
        assert(r.evidence().channel == 0 && r.evidence().raw == words[0]);
    }
    words[10] = 200;
    assert(read(gpuBank).state == State::Incomplete);
    words[10] = validBit;
    controlBefore = 3;
    assert(read(gpuBank).state == State::Disabled && !count && controls == 1 && !ready);
    controlBefore = 1;
    readyBefore = UINT32_MAX;
    assert(read(gpuBank).state == State::NotReady && !count);
    readyBefore = 1;
    controlAfter = 0;
    assert(read(gpuBank).state == State::NotReady && count == 11 && controls == 2);
    controlAfter = 1;
    readyAfter = UINT32_MAX;
    assert(read(gpuBank).state == State::NotReady && count == 11 && ready == 2);
    readyAfter = 1;
    assert(read(gpuBank).state == State::Good);
}

static void testV2Validity()
{
    // The ADT versions select physical banks. Both use TSENS v2 silicon.
    for (unsigned profile = 1; profile <= 2; ++profile) {
        const auto binding = profile == 1 ? Binding::CpuV1 : Binding::CpuGpuV2;
        for (unsigned domain = 0; domain < bankCount(binding); ++domain) {
            const unsigned count = domain == 0 ? 12 : domain == 1 ? 4 : 11;
            const unsigned full = (1U << count) - 1;
            unsigned controls, loads, polls;
            auto read = [&](unsigned mask, unsigned pre, unsigned post, unsigned endCtrl) {
                controls = loads = polls = 0;
                unsigned attempt = 0;
                return sample(domain, [&](unsigned offset) {
                    assert(offset == 4 && controls < 2);
                    return controls++ ? endCtrl : 1U;
                }, [&](unsigned offset) {
                    if (offset == 0xe4) {
                        assert(polls < 2);
                        return polls++ ? post : pre;
                    }
                    assert(loads < count && offset == 0xa0 + 4 * loads);
                    const unsigned i = loads;
                    // Alternate missing VALID and all-ones words. Neither can
                    // contribute to the group mask or produce a temperature.
                    return fixedWord(loads, attempt, mask & (1U << i) ? (1U << 21) | (400 + i) :
                        (i & 1) ? UINT32_MAX : 2047U);
                }, binding);
            };
            for (unsigned pre = 0; pre < 2; ++pre) {
                for (unsigned post = 0; post < 2; ++post) {
                    for (unsigned mask = 0; mask <= full; ++mask) {
                        const auto r = read(mask, pre, post, 1);
                        assert(controls == 2 && polls == 2 && loads == count);
                        assert(r.trdy.before == int(pre) && r.trdy.after == int(post));
                        assert(r.validMask == mask);
                        if (mask == full) {
                            assert(r.state == State::Good && r.hottestDeciC == int(399 + count));
                            assert(r.peak().complete && r.peak().deciC == r.hottestDeciC);
                            assert(r.partialPeakDeciC == INT32_MIN);
                        } else {
                            assert(r.state == State::Incomplete && !r.hottestDeciC);
                            int expected = INT32_MIN;
                            for (unsigned i = 0; i < count; ++i)
                                if (mask & (1U << i)) expected = 400 + int(i);
                            assert(!r.peak().complete && r.peak().deciC == expected);
                            assert(r.peak().present() == (mask != 0));
                            assert(!r.peak().mayUpdate(1000));
                        }
                    }
                }
            }
            const auto invalidPre = read(full, UINT32_MAX, 0, 1);
            assert(invalidPre.state == State::NotReady && !invalidPre.validMask && !loads);
            assert(invalidPre.trdy.before == -2 && invalidPre.trdy.after == -1);
            const auto invalidPost = read(full, 0, UINT32_MAX, 1);
            assert(invalidPost.state == State::NotReady && !invalidPost.validMask && loads == count);
            assert(invalidPost.trdy.before == 0 && invalidPost.trdy.after == -2);
            assert(!invalidPre.peak().present() && !invalidPost.peak().present());
            assert(!read(1, 0, UINT32_MAX, 1).peak().present());
            for (unsigned end = 0; end <= 3; ++end) {
                if (end == 1) continue;
                const auto reset = read(full, 0, 0, end);
                assert(reset.state == State::NotReady && !reset.validMask && !reset.hottestDeciC);
                assert(controls == 2 && loads == count && polls == 2);
                assert(!reset.peak().present() && !read(1, 0, 0, end).peak().present());
            }
            assert(read(full, 0, 0, UINT32_MAX).state == State::NotReady);
            assert(read(full, 0, 0, 1).state == State::Good);
        }
    }
}

static void testTransientInvalid()
{
    constexpr uint32_t hot = validBit | 971U;
    struct Case { uint32_t words[3]; unsigned reads; bool good; };
    constexpr Case cases[] = {
        {{hot, 0, 0}, 1, true},
        {{2047, hot, 0}, 2, true},
        {{2047, 2047, hot}, 3, true},
        {{971, 971, 971}, 3, false},
        {{0, 1, 2}, 3, false},
        {{UINT32_MAX, hot, hot}, 1, false},
        {{0, UINT32_MAX, hot}, 2, false},
        {{0, 0, UINT32_MAX}, 3, false},
    };
    constexpr Binding profiles[] = {Binding::CpuV1, Binding::CpuGpuV2};
    for (const auto binding : profiles) {
        for (unsigned bank = 0; bank < bankCount(binding); ++bank) {
            const unsigned channels = bank == 0 ? 12 : bank == 1 ? 4 : 11;
            for (unsigned focus = 0; focus < channels; ++focus) {
                for (const auto &tc : cases) {
                    unsigned visits[12]{};
                    const auto result = sample(bank, [](unsigned) { return 1U; }, [&](unsigned off) {
                        if (off == readyOffset) return 0U;
                        assert(off >= statusOffset && (off & 3U) == 0);
                        const unsigned i = (off - statusOffset) / 4;
                        assert(i < channels);
                        const unsigned attempt = visits[i]++;
                        assert(attempt < (i == focus ? tc.reads : 1U));
                        return i == focus ? tc.words[attempt] : validBit | 410U;
                    }, binding);
                    assert(result.state == (tc.good ? State::Good : State::Incomplete));
                    assert(result.hottestDeciC == (tc.good ? 971 : 0));
                    const auto e = result.evidence();
                    assert(e.channel == (tc.good ? int(focus) : (focus == 0 ? 1 : 0)));
                    assert(e.raw == (tc.good ? hot : (validBit | 410U)));
                    assert(result.validMask == (banks[bank].mask & ~(tc.good ? 0U : 1U << focus)));
                    for (unsigned i = 0; i < channels; ++i)
                        assert(visits[i] == (i == focus ? tc.reads : 1U));
                }
            }
        }
    }
}

static void testLowerBound()
{
    for (int value = -2048; value <= 2047; ++value) {
        Mock m;
        m.words[0] = validBit | (uint32_t(value) & 0xfffu);
        m.words[1] = UINT32_MAX;
        m.words[2] = 0x7ffu;
        m.words[3] = validBit | 0x800u;
        const auto r = m.run(1);
        assert(r.state == State::Incomplete && r.validMask == 9 && !r.hottestDeciC);
        const auto peak = r.peak();
        assert(!peak.complete && peak.present() && peak.deciC == value);
        assert(peak.mayUpdate(value-1) && !peak.mayUpdate(value) && !peak.mayUpdate(value+1));
    }
    Readings scan{Binding::CpuV1};
    scan.group[0] = {700, true};
    scan.group[1] = {600, true};
    assert(scan.die().complete && scan.die().deciC == 700);
    scan.binding = Binding::CpuGpuV2;
    assert(!scan.die().complete && scan.die().deciC == 700);
    scan.group[gpuBank] = {1001, false};
    assert(!scan.die().complete && scan.die().deciC == 1001);
    scan.group[gpuBank] = {650, true};
    assert(scan.die().complete && scan.die().deciC == 700);
    assert(Readings{}.die().complete && !Readings{}.die().present());
}

static void testEvidence()
{
    Mock m;
    auto empty = [](Evidence e) {
        assert(e.channel == -1 && e.raw == 0 && e.validMask == 0);
    };
    empty(Readings{}.evidence[gpuBank]);
    empty(m.run(2).evidence()); // unsupported v1 GPU bank
    empty(m.run(1).evidence()); // all channels invalid
    m.words[0] = validBit | 0x800U;
    m.words[1] = validBit | 0xa50f0ff6U; // -1.0 C, including non-temperature status bits
    m.words[2] = validBit | 0xff6U;
    m.words[3] = 0x7ffU; // hotter but missing VALID
    const auto partial = m.run(1);
    assert(!partial.peak().complete && partial.peak().deciC == -10);
    const auto e = partial.evidence();
    assert(e.validMask == 7 && e.channel == 1 && e.raw == m.words[1]);
    m.words[3] = validBit | (1U << 18) | 1001U;
    const auto full = m.run(1);
    assert(full.peak().complete && full.peak().deciC == 1001);
    assert(full.evidence().channel == 3 && full.evidence().raw == m.words[3]);
    m.lastReady = UINT32_MAX; // discard the entire scan on invalid final TRDY read
    empty(m.run(1).evidence());
    m.ctrl = 0;
    empty(m.run(1).evidence());
    unsigned controls = 0;
    const auto reset = sample(1, [&](unsigned) { return ++controls == 1 ? 1U : 3U; },
        [&](unsigned off) { return off == readyOffset ? 1U : m.words[(off-statusOffset)/4]; });
    empty(reset.evidence());
}

int main()
{
    testEvidence();
    testLowerBound();
    testTransientInvalid();
    testV2Validity();
    testBinding();
    testGpu();
    Mock m;
    assert(m.run(2).state == State::BadBank && !m.reads && !m.polls);
    m.ctrl = 0;
    assert(m.run(0).state == State::Disabled && !m.reads && !m.polls);
    m.ctrl = 3;
    assert(m.run(1).state == State::Disabled && !m.reads && !m.polls);
    m.ctrl = 1;
    m.ready = 0;
    assert(m.run(1).state == State::Incomplete && m.reads == 4);
    m.ready = UINT32_MAX;
    assert(m.run(0).state == State::NotReady && !m.reads);
    m.ready = 1;
    for (unsigned domain = 0; domain < 2; ++domain) {
        const unsigned count = domain ? 4 : 12;
        const unsigned mask = (1U << count) - 1;
        assert(m.run(domain).state == State::Incomplete && m.reads == count);
        for (auto &w : m.words) w = validBit | 0xff6; // -1.0 C
        assert(m.run(domain).hottestDeciC == -10);
        m.words[count - 1] = validBit | (1U << 18) | 583;
        const auto ok = m.run(domain);
        assert(ok.state == State::Good && ok.hottestDeciC == 583 && ok.validMask == mask);
        for (unsigned i = 0; i < count; ++i) {
            const auto saved = m.words[i];
            m.words[i] = 400;
            const auto partial = m.run(domain);
            assert(partial.state == State::Incomplete && partial.validMask == (mask ^ (1U << i)));
            m.words[i] = UINT32_MAX;
            assert(m.run(domain).state == State::Incomplete);
            m.words[i] = saved;
        }
        m.lastReady = UINT32_MAX;
        assert(m.run(domain).state == State::NotReady);
        m.lastReady = 1;
        assert(m.run(domain).state == State::Good);
        for (auto &w : m.words) w = 0;
    }
    std::puts("PASS CPU v1 + CPU/GPU v2 bindings, 4096 codes, 2048 GPU masks, read bounds, v2 VALID across TRDY states, bounded retries and recovery");
}
