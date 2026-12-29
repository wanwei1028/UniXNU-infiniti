// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "NativePassTiming.hpp"
#include <cassert>
#include <initializer_list>
#include <cstdio>
using namespace xmetal::driver;
int main()
{
    assert(NativePassTiming::logEnabled(nullptr,true));
    assert(!NativePassTiming::logEnabled(nullptr,false));
    assert(!NativePassTiming::logEnabled("0",true));
    assert(!NativePassTiming::logEnabled("10",true));
    assert(NativePassTiming::logEnabled("1",false));
    unsigned reports=0;
    for (unsigned i=0;i<=65536;++i) reports+=NativePassTiming::logSample(i);
    assert(reports==256 && !NativePassTiming::logSample(UINT64_MAX));
    NativePassTiming::Gates gates{};
    using Gate=NativePassTiming::Gate;
    assert(!gates.note(Gate::Count) && !gates.total);
    unsigned reportsByGroup=0;
    for (unsigned i=0;i<65536;++i)
        reportsByGroup+=gates.note(i%4==1 ? Gate::NoCoverage : Gate::Eligible);
    assert(reportsByGroup==17 && gates.total==65536);
    assert(gates.counts[unsigned(Gate::NoCoverage)]==16384 && gates.counts[unsigned(Gate::Eligible)]==49152);
    gates.total=UINT64_MAX;
    assert(!gates.note(Gate::Disabled) && gates.total==UINT64_MAX && !gates.counts[0]);
    puts("PASS tile eligibility, independent unknown coverage and bounded cumulative snapshots");
    NativePassTiming a{};
    NativePassTiming::Key key{1272, 2772, 5120, 34, 8, 2, 1, 0, 123};
    for (unsigned i = 0; i < 6; ++i) {
        auto p = a.choose(key, true);
        assert(p.measure);
        a.complete(p, 1200, 1200 + (p.gmem ? 25000 : 12500));
    }
    assert(!a.choose(key, true).gmem && a.switches == 1 && a.accepted == 6);
    for (unsigned i = 0; i < 256; ++i) {
        auto p = a.choose(key, true);
        if (p.measure) a.complete(p, 1, p.gmem ? 10001 : 40001);
    }
    assert(a.switches == 2 && a.choose(key, false).gmem);
    auto stale = a.choose(key, false);
    stale.measure = true;
    for (unsigned i = 0; i < 64; ++i) { key.draws = 200+i; a.choose(key, true); }
    a.complete(stale, 1, 10);
    auto sample = a.choose(key, false);
    a.complete(sample, 0, 15);
    a.complete(sample, 1, 1920002);
    a.complete(sample, 1, 1);
    assert(a.rejected == 4);
    NativePassTiming b{};
    for (int i = 0; i < 6; ++i) {
        auto s = b.choose(key, false);
        b.complete(s, 1, s.gmem ? 9501 : 10001);
    }
    assert(!b.choose(key, false).gmem);
    using Timing=NativePassTiming;
    assert(Timing::coverage(1,1000)==1 && Timing::coverage(7500,5000)==384);
    assert(!Timing::coverage(0,10) && !Timing::coverage(11,0) && !Timing::coverage(UINT64_MAX,7));
    Timing learn{};
    Timing::Key family{1272,2772,10240,8,0,115,2,0,88,1,2,2100000,18u<<20};
    Timing::Crossing evidence{};
    auto feed=[&](uint32_t q,uint64_t sys,uint64_t gmem) {
        family.coverage=q;
        for (unsigned i=0;i<6;++i) {
            auto s=learn.choose(family,true);assert(s.measure);
            learn.complete(s,123,123+(s.gmem ? gmem : sys),&evidence);
            if (i<5) assert(!evidence.interval.cutoff);
        }
    };
    feed(128,1000,1500);
    assert(!learn.threshold(family).cutoff && !evidence.interval.cutoff);
    feed(640,3000,2500);
    assert(learn.reports==1 && evidence.interval.cutoff==384 && evidence.oldest==7);
    assert(evidence.lowTicks[0]==1000 && evidence.lowTicks[1]==1500 &&
           evidence.highTicks[0]==3000 && evidence.highTicks[1]==2500);
    learn.complete({},0,0,&evidence);
    assert(!evidence.interval.cutoff && !evidence.oldest && learn.reports==1);
    auto capped=learn;
    capped.reports=128;
    auto extra=capped.choose(family,true);
    extra.measure=true;
    capped.complete(extra,1,2501,&evidence);
    assert(!evidence.interval.cutoff && capped.accepted==13 && capped.threshold(family).cutoff);
    auto boundary=learn.threshold(family);
    assert(boundary.low==128 && boundary.high==640 && boundary.cutoff==384);
    bool mode=false;
    assert(!boundary.recommend(384,mode) && !boundary.recommend(1024,mode));
    family.coverage=256;
    assert(!learn.choose(family,true).gmem && learn.last.source==Timing::Source::Interpolated);
    family.coverage=512;
    assert(learn.choose(family,false).gmem && learn.last.source==Timing::Source::Interpolated);
    assert(learn.last.tilePixels==2100000 && learn.last.gridY==2 && learn.last.gmemBytes==(18u<<20));
    for (auto field:{&Timing::Key::width,&Timing::Key::height,&Timing::Key::draws,&Timing::Key::load,
                     &Timing::Key::reads,&Timing::Key::gridY,&Timing::Key::gridX,&Timing::Key::tilePixels,
                     &Timing::Key::gmemBytes,&Timing::Key::format,&Timing::Key::stride}) {
        auto different=family;
        ++(different.*field);
        assert(!learn.threshold(different).cutoff);
    }
    auto different=family;
    ++different.programs;
    assert(!learn.threshold(different).cutoff);
    // Unknown coverage never teaches a threshold. Reversed evidence cancels it.
    auto old=learn;
    family.coverage=0;
    assert(!learn.threshold(family).cutoff);
    feed(768,1000,2500);
    assert(!learn.threshold(family).cutoff);
    old.clock+=2049;
    assert(!old.threshold(family,&evidence).cutoff && !evidence.interval.cutoff);
    std::puts("PASS learned GMEM crossover, bounded interpolation, stale and conflicting timing rejection");
    NativeVisibilityTiming vsc{};
    family.gridY=2;
    assert(!vsc.choose(family,4160,16448).visibility);
    family.gridY=3;
    for (unsigned n:{2u,10u}) {
        family.draws=n;
        family.coverage=n*128;
        for (unsigned i=0;i<6;++i) {
            auto s=vsc.choose(family,4160,16448);
            assert(s.visibility && s.measure);
            vsc.timings.complete(s,1,1+(s.gmem ? 2000 : n==2 ? 1000 : 3000),&evidence);
        }
    }
    assert(vsc.timings.reports==1 && evidence.interval.cutoff==6);
    assert(evidence.lowTicks[0]==1000 && evidence.lowTicks[1]==2000 &&
           evidence.highTicks[0]==3000 && evidence.highTicks[1]==2000);
    family.draws=4; family.coverage=512;
    assert(!vsc.choose(family,4160,16448).gmem && vsc.last.threshold.cutoff==6);
    family.draws=8; family.coverage=1024;
    assert(vsc.choose(family,4160,16448).gmem && vsc.last.source==Timing::Source::Interpolated);
    assert(vsc.choose(family,8256,16448).gmem && !vsc.last.threshold.cutoff);
    family.programs^=uint64_t(8256^4160)<<32;
    assert(vsc.choose(family,8256,16448).gmem && !vsc.last.threshold.cutoff);
    std::puts("PASS retired crossing costs, age, log cap, stale reports and VSC pitch collision isolation");
    std::puts("PASS separate VSC draw threshold, 3-tile floor, pitch and average coverage isolation");
    uint32_t root[24] = {7,8,9,10};
    root[20] = 0xdeadbeef;
    assert(!NativePassTiming::wrap(root, 19, 16, 0x100000000));
    assert(!NativePassTiming::wrap(root, 20, 16, 0x100000001));
    assert(NativePassTiming::wrap(root, 20, 16, 0x100000000));
    for (unsigned i : {0u,12u}) {
        assert(root[i] == sm8850gpu::pkt7(0x26,0) && root[i+1] == sm8850gpu::pkt7(0x59,1));
        assert(root[i+3] == sm8850gpu::pkt7(0x3e,3) && (root[i+4] & 0x3ffff) == 0x08e7);
        assert(root[i+5] == (i ? 8 : 0) && root[i+6] == 1);
    }
    assert(root[8]==7 && root[11]==10 && root[20]==0xdeadbeef);
    std::puts("PASS A840 timestamp packets, adaptation, hysteresis, eviction and invalid samples");
}
