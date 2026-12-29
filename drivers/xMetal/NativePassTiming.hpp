// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "Sm8850CpInit.h"
#include <cstdint>
#include <cstring>

namespace xmetal::driver {

// Owned by Session. Both encoding and successful retirement run under lock_.
// No shader or application allocation is retained by the history.
struct NativePassTiming {
    // Coverage is ceil(256 * estimated fragments / visible pixels).
    // Destination reads are a separate class, not an assumed multiplier on GPU time.
    static constexpr uint32_t one = 256, maxCoverage = 64*one;
    static uint32_t coverage(uint64_t fragments,uint64_t pixels) {
        if (!fragments || !pixels || fragments>(1ull<<40)) return 0;
        const auto q=1+(fragments*one-1)/pixels;
        return q<=maxCoverage ? uint32_t(q) : 0;
    }
    struct Key {
        uint32_t width, height, stride, draws, coverage, format, load, reads;
        uint64_t programs;
        uint32_t gridX=0, gridY=0, tilePixels=0, gmemBytes=0;
        uint32_t drawPitch=0, primitivePitch=0;
        bool comparable(const Key &k) const {
            return width == k.width && height == k.height && stride == k.stride &&
                   draws == k.draws && format == k.format && load == k.load && reads == k.reads &&
                   programs == k.programs && gridX==k.gridX && gridY==k.gridY &&
                   tilePixels==k.tilePixels && gmemBytes==k.gmemBytes &&
                   drawPitch==k.drawPitch && primitivePitch==k.primitivePitch;
        }
        bool operator==(const Key &k) const { return coverage==k.coverage && comparable(k); }
    };
    struct Threshold {
        uint32_t low=0, high=0, cutoff=0;
        // A cutoff is only meaningful *between* the measured endpoints.
        // Keep the old policy within a small indifference zone around the crossing.
        bool recommend(uint32_t q,bool &useGmem) const {
            if (!low || q<=low || q>=high || cutoff<=low || cutoff>=high) return false;
            const uint32_t guard=(high-low+9)/10;
            if (q<cutoff && cutoff-q>=guard) {useGmem=false; return true;}
            if (q>cutoff && q-cutoff>=guard) {useGmem=true; return true;}
            return false;
        }
    };
    // Evidence for one crossing. Publish all four means together so readers
    // never have to join records by shader address or submission order.
    struct Crossing {
        Threshold interval{};
        uint32_t lowTicks[2]{},highTicks[2]{},oldest=0;
    };
    enum class Source : uint8_t { Planner, Trial, Exact, Interpolated };
    struct Sample {
        uint64_t serial;
        unsigned slot;
        bool gmem, measure;
        Source source=Source::Planner;
        bool visibility=false;
    };
    struct History {
        Key key;
        uint64_t serial, used, visits, mean[2];
        unsigned valid[2];
        bool best;
        uint64_t measured[2]{};
        bool qualified(uint64_t now) const {
            return valid[0]>=3 && valid[1]>=3 && now-measured[0]<=2048 && now-measured[1]<=2048;
        }
    };
    // No address, program identity or application inputs leave the session.
    struct Decision {
        uint32_t width=0,height=0,format=0,draws=0,reads=0,load=0,gridX=0,gridY=0;
        uint32_t tilePixels=0,gmemBytes=0,coverage=0;
        uint64_t sysTicks=0,gmemTicks=0;
        Threshold threshold{};
        Source source=Source::Planner;
        bool gmem=false,measure=false;
    } last{};
    History history[64]{};
    uint64_t clock = 0;
    uint64_t accepted = 0, rejected = 0, switches = 0, interpolated=0;
    unsigned reports=0;
    // First failed constraint per group. Count actual choices separately
    // from accepted timer readings, including unknown coverage.
    enum class Gate : uint8_t {
        Disabled, Scanout, Query, NoShader, SideEffects, TileOnly, Area, Attachments,
        Multisample, Memoryless, Store, Nonlinear, ExactHeight, Fixed, Single,
        Budget, NoAlternative, NoCoverage, Eligible, Count
    };
    struct Gates {
        uint64_t counts[unsigned(Gate::Count)]{};
        uint64_t total = 0;
        bool note(Gate gate) {
            const unsigned i=unsigned(gate);
            if (i>=unsigned(Gate::Count) || total==UINT64_MAX) return false;
            ++counts[i];
            ++total;
            // A bounded number of snapshots even for long-running sessions.
            return !(total & (total-1));
        }
    } gates{};
    static bool logEnabled(const char *env, bool registry) {
        return env ? !std::strcmp(env, "1") : registry;
    }
    // No rate limit on learning. Limit journal traffic independently per
    // session and per axis. Keep a separate allowance for late crossings.
    static bool logSample(uint64_t n) {
        return n && (n<=128 || (n<=32768 && !(n%256)));
    }
    Threshold threshold(const Key &key,Crossing *out=nullptr) const {
        if (out) *out={};
        // Interpolate the signed cost difference only if both modes have
        // repeated, fresh timings and all decisive samples agree on direction.
        const History *low=nullptr, *high=nullptr;
        if (!key.coverage || !key.gridX || !key.gridY || !key.tilePixels || !key.gmemBytes) return {};
        for (const auto &h:history) {
            if (!h.serial || !h.key.coverage || !h.qualified(clock) || !h.key.comparable(key)) continue;
            if (h.mean[0]*10<h.mean[1]*9 && (!low || h.key.coverage>low->key.coverage)) low=&h;
            if (h.mean[1]*10<h.mean[0]*9 && (!high || h.key.coverage<high->key.coverage)) high=&h;
        }
        if (!low || !high || low->key.coverage>=high->key.coverage) return {};
        const uint64_t a=low->mean[1]-low->mean[0], b=high->mean[0]-high->mean[1];
        const uint32_t l=low->key.coverage, r=high->key.coverage;
        const uint32_t cut=l+uint32_t(((r-l)*a+(a+b)/2)/(a+b));
        if (cut<=l || cut>=r) return {};
        if (out) {
            out->interval={l,r,cut};
            for (unsigned i=0;i<2;++i) {
                out->lowTicks[i]=uint32_t(low->mean[i]);
                out->highTicks[i]=uint32_t(high->mean[i]);
                const auto older=low->measured[i]<high->measured[i]?low->measured[i]:high->measured[i];
                if (clock-older>out->oldest) out->oldest=uint32_t(clock-older);
            }
        }
        return {l,r,cut};
    }
    Sample choose(const Key &key, bool fallback) {
        unsigned slot = 0;
        for (unsigned i = 0; i < 64; ++i) {
            if (history[i].serial && history[i].key == key) { slot = i; break; }
            if (history[i].used < history[slot].used) slot = i;
        }
        auto &h = history[slot];
        ++clock;
        if (!h.serial || !(h.key == key) ||
            (h.valid[0] && clock-h.measured[0]>2048) || (h.valid[1] && clock-h.measured[1]>2048))
            h = {key, clock, 0, 0, {}, {}, fallback};
        h.used = clock;
        const auto n = ++h.visits;
        const auto cut=threshold(key);
        Sample s{h.serial,slot,fallback,false};
        if (h.qualified(clock)) {
            s.gmem=n%64 ? h.best : !h.best;
            s.measure=!(n%16);
            s.source=n%64 ? Source::Exact : Source::Trial;
        } else {
            if (cut.recommend(key.coverage,s.gmem)) {
                s.source=Source::Interpolated;
            }
            // Learn both modes. Sparse, previously unseen coverage buckets
            // start with the learned side, then test the other candidate.
            s.measure=n<=12 || !(n%32);
            if (s.measure) {
                const bool initial=s.gmem;
                s.gmem=h.valid[0]==h.valid[1] ? (n&1 ? initial : !initial) : h.valid[0]>h.valid[1];
                if (s.gmem!=initial) s.source=Source::Trial;
            }
        }
        if (s.source==Source::Interpolated) ++interpolated;
        last={key.width,key.height,key.format,key.draws,key.reads,key.load,key.gridX,key.gridY,
              key.tilePixels,key.gmemBytes,key.coverage,h.mean[0],h.mean[1],cut,s.source,s.gmem,s.measure};
        return s;
    }
    void complete(Sample s, uint64_t start, uint64_t end,Crossing *out=nullptr) {
        if (out) *out={};
        if (!s.measure || s.slot >= 64 || !s.serial || history[s.slot].serial != s.serial ||
            !start || end <= start || end - start > 1920000) { ++rejected; return; }
        auto &h = history[s.slot];
        auto &v = h.valid[s.gmem];
        auto &mean = h.mean[s.gmem];
        const uint64_t ticks = end - start;
        if (v < 3) { mean = (mean * v + ticks) / (v + 1); ++v; }
        else mean = (3 * mean + ticks + 2) / 4;
        h.measured[s.gmem]=clock;
        ++accepted;
        // Require at least 10% improvement. Both estimates use the same AON clock.
        if (h.valid[0] >= 3 && h.valid[1] >= 3 && h.mean[!h.best] * 10 < h.mean[h.best] * 9) {
            h.best = !h.best;
            ++switches;
        }
        // Acquire on retirement, including the last frame of a short run.
        // Limit reports per axis without limiting learning or selection.
        if (out && reports<128 && h.qualified(clock)) {
            const auto cut=threshold(h.key,out);
            if (cut.cutoff && (h.key.coverage==cut.low || h.key.coverage==cut.high)) ++reports;
            else *out={};
        }
    }
    static constexpr unsigned words = 8;
    static void stamp(uint32_t *dst, uint64_t address) {
        using sm8850gpu::pkt7;
        const uint32_t packet[words] = {
            pkt7(0x26,0), pkt7(0x59,1), 1, pkt7(0x3e,3),
            0x08e7u | (2u<<18) | (1u<<30), uint32_t(address), uint32_t(address>>32), pkt7(0x12,0)
        };
        std::memcpy(dst, packet, sizeof(packet));
    }
    static bool wrap(uint32_t *root, size_t capacity, size_t bytes, uint64_t address) {
        // Only relocate IB1. The child and any binning buffers retain their absolute IOVAs.
        const size_t n = bytes / 4;
        if (!root || !bytes || (bytes & 3) || !address || (address & 7) || address > UINT64_MAX-15 ||
            n > capacity || capacity - n < 2*words || n > 0xfffff-2*words) return false;
        std::memmove(root + words, root, bytes);
        stamp(root, address);
        stamp(root + n + words, address + 8);
        return true;
    }
};

// Second, independent comparison for eligible GMEM passes. Its horizontal
// axis is draw count. A histogram with different tile dimensions, shader,
// average coverage, layout, or VSC pitch must never supply this threshold.
struct NativeVisibilityTiming {
    NativePassTiming timings{};
    struct Decision {
        uint32_t gridX=0,gridY=0,draws=0;
        NativePassTiming::Threshold threshold{};
        uint64_t directTicks=0,binnedTicks=0;
        NativePassTiming::Source source=NativePassTiming::Source::Planner;
        bool binned=false,measure=false;
    } last{};
    NativePassTiming::Sample choose(NativePassTiming::Key key,uint32_t drawPitch,uint32_t primitivePitch) {
        const auto draws=key.draws;
        if (!draws || !drawPitch || !primitivePitch || uint64_t(key.gridX)*key.gridY<3)
            return {};
        // Reuse the two-cost estimator with direct=0 and binned=1.
        key.draws=key.coverage?(key.coverage+draws-1)/draws:0;
        key.coverage=draws;
        key.drawPitch=drawPitch;
        key.primitivePitch=primitivePitch;
        auto s=timings.choose(key,true);
        s.visibility=true;
        const auto &d=timings.last;
        last={d.gridX,d.gridY,draws,d.threshold,d.sysTicks,d.gmemTicks,d.source,s.gmem,s.measure};
        return s;
    }
};
}
