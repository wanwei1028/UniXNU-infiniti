// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <stdint.h>

// The GOP driver's event indices are arm, notify, idle, late, timer start,
// and refresh attribute generation. None is a physical panel interrupt.
namespace infiniti_refresh {
struct Sample {
    uint64_t ticks;
    unsigned hz;
};

class FirstEvents {
    enum { Empty, Writing, Complete };
    struct Entry {
        unsigned state;
        Sample sample;
    } entries[6]{};
public:
    template<class Clock>
    void record(unsigned event, unsigned hz, Clock clock)
    {
        if (event >= 6) return;
        auto &entry = entries[event];
        if (__atomic_load_n(&entry.state, __ATOMIC_RELAXED) != Empty) return;
        unsigned expect = Empty;
        if (!__atomic_compare_exchange_n(&entry.state, &expect, Writing, false,
                                        __ATOMIC_RELAXED, __ATOMIC_RELAXED)) return;
        entry.sample = {clock(), hz};
        __atomic_store_n(&entry.state, Complete, __ATOMIC_RELEASE);
    }

    unsigned snapshot(Sample (&out)[6]) const
    {
        unsigned mask = 0;
        for (unsigned i = 0; i != 6; ++i) {
            if (__atomic_load_n(&entries[i].state, __ATOMIC_ACQUIRE) != Complete) {
                out[i] = {};
                continue;
            }
            out[i] = entries[i].sample;
            mask |= 1U << i;
        }
        return mask;
    }
};

// Service callbacks only. Raw gaps have no relationship to measured panel
// scanout unless an independent source establishes it. Never join windows.
enum class Stage : unsigned { Accepted, NotifySent, Retired };

struct Spacing {
    uint64_t first;
    uint32_t count, span, shortest, longest;

    bool add(uint64_t now)
    {
        if (!now || count == UINT32_MAX) return false;
        if (!count) first = now;
        if (now < first || now - first > UINT32_MAX) return false;
        const auto delta = uint32_t(now - first);
        if (count) {
            if (delta <= span) return false;
            const auto gap = delta - span;
            if (count == 1 || gap < shortest) shortest = gap;
            if (gap > longest) longest = gap;
        }
        span = delta;
        ++count;
        return true;
    }
};

struct Batch {
    Spacing accepted, sent, retired;
    uint64_t lost;
    uint32_t generation;
    bool mixed, badTime;
};

class Cadence {
    Batch pending{};
    uint64_t attempts = 0, seen = 0;
    bool busy = false;

public:
    // Never wait on the display workloop. An attempt racing the snapshot
    // is counted once, either as a callback or as a missed observation.
    template<class Clock>
    void record(Stage stage, uint32_t generation, Clock clock)
    {
        const uint64_t ticket = __atomic_add_fetch(&attempts, 1ULL, __ATOMIC_RELAXED);
        if (__atomic_test_and_set(&busy, __ATOMIC_ACQUIRE)) return;
        const uint64_t advance = ticket - seen;
        if (advance && advance <= UINT64_MAX / 2) {
            pending.lost += advance - 1;
            seen = ticket;
            if (!pending.generation) pending.generation = generation;
            if (!generation || pending.generation != generation) pending.mixed = true;
            auto &stream = stage == Stage::Accepted ? pending.accepted :
                stage == Stage::NotifySent ? pending.sent : pending.retired;
            if (!stream.add(clock())) pending.badTime = true;
        }
        __atomic_clear(&busy, __ATOMIC_RELEASE);
    }

    bool take(Batch &out)
    {
        if (__atomic_test_and_set(&busy, __ATOMIC_ACQUIRE)) return false;
        const auto total = __atomic_load_n(&attempts, __ATOMIC_RELAXED);
        pending.lost += total - seen;
        seen = total;
        out = pending;
        pending = {};
        __atomic_clear(&busy, __ATOMIC_RELEASE);
        return true;
    }
};
} // namespace infiniti_refresh
