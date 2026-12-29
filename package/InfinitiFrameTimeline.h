// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <stdint.h>

// Optional board diagnostics. No address leaves this private writer index.
// Submit serializes publishers. Display never spins on a preempted publisher.
namespace infiniti_frame {
struct Writers {
    struct Entry {
        uint64_t first, middle, last;
        uint32_t epoch, fence;
    };
    Entry entries[256];
    uint32_t serial;
    uint32_t count;
    template<class Target>
    void note(uint32_t epoch, uint32_t fence, const Target *targets, unsigned n, bool complete) {
        if (complete && !n) return;
        __atomic_fetch_add(&serial, 1u, __ATOMIC_ACQ_REL);
        auto next = __atomic_load_n(&count, __ATOMIC_RELAXED);
        if (!complete) next = 0; // A writer of unknown extent invalidates prior associations.
        else for (unsigned i = 0; i < n; ++i) {
            const auto &src = targets[i];
            auto &dst = entries[next++ & 255];
            __atomic_store_n(&dst.first, src.first_pa, __ATOMIC_RELAXED);
            __atomic_store_n(&dst.middle, src.mid_pa, __ATOMIC_RELAXED);
            __atomic_store_n(&dst.last, src.last_pa, __ATOMIC_RELAXED);
            __atomic_store_n(&dst.epoch, epoch, __ATOMIC_RELAXED);
            __atomic_store_n(&dst.fence, fence, __ATOMIC_RELAXED);
        }
        __atomic_store_n(&count, next, __ATOMIC_RELAXED);
        __atomic_fetch_add(&serial, 1u, __ATOMIC_RELEASE);
    }
    uint32_t lookup(uint64_t first, uint64_t middle, uint64_t last, uint32_t epoch, uint32_t latest) const {
        const auto seq = __atomic_load_n(&serial, __ATOMIC_ACQUIRE);
        if ((seq & 1) || !first || !middle || !last) return 0;
        const auto n = __atomic_load_n(&count, __ATOMIC_RELAXED);
        for (uint32_t i = 0; i < n && i < 256; ++i) {
            const auto &e = entries[(n - 1 - i) & 255];
            const auto a = __atomic_load_n(&e.first, __ATOMIC_RELAXED);
            const auto b = __atomic_load_n(&e.middle, __ATOMIC_RELAXED);
            const auto c = __atomic_load_n(&e.last, __ATOMIC_RELAXED);
            if (a != first || b != middle || c != last) {
                // A later subrange may put the display's middle page first.
                // Only disjoint samples permit searching for an older writer.
                auto overlaps = [&](uint64_t page) { return page == first || page == middle || page == last; };
                if (overlaps(a) || overlaps(b) || overlaps(c)) return 0;
                continue;
            }
            const auto fence = __atomic_load_n(&e.fence, __ATOMIC_RELAXED);
            if (latest - fence >= 256 || __atomic_load_n(&e.epoch, __ATOMIC_RELAXED) != epoch) return 0;
            __atomic_thread_fence(__ATOMIC_ACQUIRE);
            return seq == __atomic_load_n(&serial, __ATOMIC_RELAXED) ? fence : 0;
        }
        return 0;
    }
};

// Each record is immutable after publication. No allocation or printing on
// the submission/latch paths. One dedicated worker drains both lists.
template<class T, unsigned N> struct Journal {
    struct Slot { T row; unsigned ready; };
    Slot slots[N];
    unsigned next, printed;
    void push(const T &value) {
        if (__atomic_load_n(&next, __ATOMIC_RELAXED) >= N) return;
        unsigned i = __atomic_fetch_add(&next, 1u, __ATOMIC_RELAXED);
        if (i >= N) return;
        slots[i].row = value;
        __atomic_store_n(&slots[i].ready, 1u, __ATOMIC_RELEASE);
    }
    bool complete() const { return printed == N; }
    template<class Print> void drain(Print print, unsigned limit = N) {
        while (limit && printed < N && __atomic_load_n(&slots[printed].ready, __ATOMIC_ACQUIRE)) {
            print(printed, slots[printed].row);
            ++printed;
            --limit;
        }
    }
};
struct Job {
    uint64_t queue, submit, start, end, retire;
    uint32_t epoch, fence, ring, stamped, replays, age;
};
struct Frame {
    uint64_t request, query, surface, global, flip, latch;
    uint32_t epoch, producer, pending0, pending1, target, flags;
    enum : uint32_t { Invalid = 256, Fault = 512, Late = 1024, Pending = 2048, Vsync = 4096 };
};
// The fixed boot journal fills before most interactions. Keep only recent
// retirements and the three longest gaps per display-observer interval.
// Neither the IRQ path nor the display workloop waits for an observer.
struct LiveGaps {
    struct Slot { Job job; bool busy; };
    struct Point { uint64_t previous; Frame frame; };
    // One display observer drains the preceding bank. Never scan the
    // work-interval ring or allocate while holding the display writer.
    struct History {
        struct Pair { uint64_t previous, submit, latch; };
        Pair samples[160];
        uint32_t count, overflow;
    };
    History banks[2];
    uint32_t bank, pressure;
    struct Window {
        Point peaks[3];
        uint32_t vsync, matched, cp2, cp35, cp6, cp833, priorSubmit, lateSubmit, lateRetire;
        uint32_t hinted, twoSlots, threeSlots, fourSlots, longer;
        uint32_t distinct, repeats, invalid, intervals, over12, over20, over50, over100, dropped;
    };
    Slot jobs[512];
    Window window;
    uint64_t previous, lastRequest;
    uint32_t epoch, lastProducer, lost;
    bool writing, pressureActive;

    void retire(const Job &job) {
        if (job.ring >= 2u || !job.fence) return;
        auto &slot = jobs[job.fence % 512];
        if (__atomic_test_and_set(&slot.busy, __ATOMIC_ACQUIRE)) return;
        slot.job = job;
        __atomic_clear(&slot.busy, __ATOMIC_RELEASE);
    }
    static bool valid(const Frame &f) {
        return f.request && f.producer && f.target && !(f.flags & (0xf11u | ~0x1f7fu)) &&
            bool(f.flags & 2) == bool(f.pending0) &&
            bool(f.flags & 4) == bool(f.pending1) &&
            !(f.pending0 && f.pending1) &&
            (!f.pending0 || f.pending0 == f.producer) &&
            (!f.pending1 || f.pending1 == f.producer) &&
            f.target - f.producer < 256 &&
            bool(f.flags & 32) == (bool(f.flags & 64) && !f.global) &&
            (f.global || (f.flags & 64)) && (!f.global || (f.query <= f.global && f.global <= f.flip)) &&
            f.query && f.query <= f.surface && f.surface <= f.flip && f.flip <= f.latch;
    }
    bool match(const Frame &f, Job &out) {
        if (!valid(f)) return false;
        auto &slot = jobs[f.producer % 512];
        if (__atomic_test_and_set(&slot.busy, __ATOMIC_ACQUIRE)) return false;
        const auto j = slot.job;
        __atomic_clear(&slot.busy, __ATOMIC_RELEASE);
        if (j.ring >= 2u || ((f.flags & 2) && j.ring != 0u) || ((f.flags & 4) && j.ring != 1u) ||
            j.epoch != f.epoch || j.fence != f.producer || j.replays || j.age >= 64 ||
            j.stamped != 31 || !j.start || j.start >= j.end || !j.submit ||
            j.submit > j.retire || j.submit > f.query) return false;
        out = j;
        return true;
    }
    // Low-priority observer only. KMD retirement may trail the CP, so the
    // overlap is evidence of an outstanding fence, not pure queue latency.
    // Reject wrap, incomplete samples and recycled slots. Never wait on IRQ.
    bool predecessor(const Job &job, Job &out) {
        if (job.ring >= 2u || job.fence < 2 || job.replays || job.age >= 64 ||
            job.stamped != 31 || !job.start || job.start >= job.end ||
            !job.submit || job.submit > job.retire) return false;
        auto &slot = jobs[(job.fence - 1) % 512];
        if (__atomic_test_and_set(&slot.busy, __ATOMIC_ACQUIRE)) return false;
        const auto prior = slot.job;
        __atomic_clear(&slot.busy, __ATOMIC_RELEASE);
        if (prior.epoch != job.epoch || prior.ring != job.ring || prior.fence != job.fence - 1 ||
            prior.replays || prior.age >= 64 || prior.stamped != 31 ||
            !prior.start || prior.start >= prior.end || prior.end > job.start ||
            !prior.submit || prior.submit > job.submit || prior.submit > prior.retire ||
            prior.retire > job.retire) return false;
        out = prior;
        return true;
    }
    // Counts cover every distinct interval, independent of peak selection.
    // CP ticks are 19.2 MHz. The end stamp precedes final GPU retirement.
    unsigned sample(const Frame &f, uint64_t us) {
        auto &w=window;
        if (!(f.flags & Frame::Vsync) || us<4000 || us>33333) return 0;
        ++w.vsync;
        Job j{};
        if (!match(f,j) || j.retire>f.latch) return 0;
        const auto ticks=j.end-j.start;
        // Check plausibility against CPU submit/retire span with rounding.
        if (ticks>640000 || (ticks*10/192)>j.retire-j.submit+2) return 0;
        ++w.matched;
        w.cp2+=ticks>38400;
        w.cp35+=ticks>67200;
        w.cp6+=ticks>115200;
        w.cp833+=ticks>160000;
        w.priorSubmit+=j.submit<previous;
        w.lateSubmit+=j.submit>previous && j.submit-previous>8333;
        w.lateRetire+=j.retire>previous && j.retire-previous>8333;
        auto &h=banks[bank];
        if (h.count<160) h.samples[h.count++]={previous,j.submit,f.latch};
        else ++h.overflow;
        if (j.retire<=previous || f.latch-j.submit>33333) return 0;
        if (ticks>115200) return 3;
        if (ticks>92160) return 2;
        if (ticks>67200) return 1;
        return pressureActive && ticks>38400 ? 1 : 0;
    }
    unsigned observe(const Frame &f) {
        if (__atomic_test_and_set(&writing, __ATOMIC_ACQUIRE)) {
            __atomic_fetch_add(&lost, 1u, __ATOMIC_RELAXED);
            return 0;
        }
        unsigned hint=0, nextPressure=0;
        const auto missed = __atomic_exchange_n(&lost, 0u, __ATOMIC_RELAXED);
        window.dropped += missed;
        if (missed || f.epoch != epoch) previous = 0;
        if (!valid(f) || (previous && (f.latch <= previous || f.request == lastRequest))) {
            previous = 0;
            ++window.invalid;
        } else {
            lastRequest = f.request;
            epoch = f.epoch;
            if (previous && lastProducer == f.producer) {
                ++window.repeats;
            } else {
                ++window.distinct;
                if (previous) {
                    const auto us = f.latch - previous;
                    ++window.intervals;
                    window.twoSlots+=us>12500 && us<=20833;
                    window.threeSlots+=us>20833 && us<=29166;
                    window.fourSlots+=us>29166 && us<=37500;
                    window.longer+=us>37500;
                    nextPressure=sample(f,us);
                    // Require two consecutive, freshly matched producers.
                    hint=nextPressure<pressure ? nextPressure : pressure;
                    window.hinted+=hint!=0;
                    window.over12 += us > 12500;
                    window.over20 += us > 20833;
                    window.over50 += us > 50000;
                    window.over100 += us > 100000;
                    if (us > 12500) {
                        Point point{previous, f};
                        for (auto &peak : window.peaks) {
                            if (point.frame.latch - point.previous > peak.frame.latch - peak.previous) {
                                const auto smaller = peak;
                                peak = point;
                                point = smaller;
                            }
                        }
                    }
                }
                lastProducer = f.producer;
                previous = f.latch;
            }
        }
        pressure=nextPressure;
        pressureActive=hint!=0;
        __atomic_clear(&writing, __ATOMIC_RELEASE);
        return hint;
    }
    // Only the serialized observer may access the history until its next take.
    bool take(Window &out, const History **history=nullptr) {
        if (__atomic_test_and_set(&writing, __ATOMIC_ACQUIRE)) return false;
        out = window;
        window = {};
        if (history) {
            *history=&banks[bank];
            bank^=1;
        }
        banks[bank].count=banks[bank].overflow=0;
        __atomic_clear(&writing, __ATOMIC_RELEASE);
        return out.distinct || out.repeats || out.invalid || out.dropped;
    }
};

}
bool infinitiTimelineEnabled();
void infinitiTimelineJob(const infiniti_frame::Job &);
struct NativeAdrenoWriteTarget;
void infinitiTimelineWriters(uint32_t, uint32_t, const NativeAdrenoWriteTarget *, unsigned, bool);
uint32_t infinitiTimelineFind(uint64_t, uint64_t, uint64_t, uint32_t, uint32_t);
void infinitiTimelineFrame(const infiniti_frame::Frame &);
