// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "InfinitiFrameTimeline.h"
#include <cassert>
#include <cstdio>
#include <thread>
using namespace infiniti_frame;

static Frame frame(uint32_t id, uint64_t latch, uint32_t epoch=5)
{
    return {id,latch-3000,latch-2500,0,latch-2000,latch,epoch,id,id,0,id,4194};
}
static Job job(uint32_t id, uint64_t latch)
{
    return {3,latch-5000,8000,27200,latch-2400,5,id,0,31,0,2};
}
int main()
{
    {
        LiveGaps g{};
        LiveGaps::Window w{};
        const LiveGaps::History *history=nullptr;
        uint64_t now=100000;
        unsigned id=1;
        assert(!g.observe(frame(id,now)));
        auto step=[&](uint64_t ticks,unsigned gap=8333, unsigned bad=0) {
            now+=gap;
            auto f=frame(++id,now);
            auto j=job(id,now);
            j.submit=now-11000;
            j.end=j.start+ticks;
            if (bad==1) ++j.replays;
            if (bad==2) f.flags&=~Frame::Vsync;
            if (bad==3) j.retire=now+1;
            if (bad==4) j.retire=now-8400;
            if (bad==5) j.age=64;
            if (bad==6) --j.stamped;
            g.retire(j);
            return g.observe(f);
        };
        assert(!step(67200));
        assert(!step(67201));
        assert(step(93000)==1);
        assert(step(115201,16666)==2);
        assert(step(120000,24900)==3);
        assert(step(120000,33333)==3);
        assert(g.take(w,&history) && w.matched==6 && w.cp35==5 && w.cp6==3);
        assert(w.twoSlots==1 && w.threeSlots==1 && w.fourSlots==1 && w.hinted==4);
        assert(history->count==6 && !history->overflow && w.priorSubmit==3);
        assert(step(120000)==3);
        assert(!step(120000,33334));
        for (unsigned bad=1; bad<=6; ++bad) {
            assert(!step(120000));
            assert(!step(120000,8333,bad));
        }
        assert(!step(640001));
        assert(!step(180000)); // CP longer than the enclosing submit-retire span.
        assert(!step(120000));
        assert(!step(20000));
        for (unsigned n=0;n<161;++n) step(120000);
        assert(history->count==6 && !history->overflow); // preceding bank immutable
        assert(g.take(w,&history) && history->count==160 && history->overflow==w.matched-160);
        assert(!step(120000,8333,2));
        assert(!step(120000));
        assert(g.take(w,&history) && history->count==1 && !history->overflow);
        // Schmitt-trigger maintain: enter on 2x >3.5 ms, stay active while >2.0 ms, exit at <=2.0 ms.
        assert(!step(40000));
        assert(!step(70000));
        assert(!step(40000)); // single spike >3.5 ms must not arm maintain
        assert(!step(70000));
        assert(step(70000)==1 && g.pressureActive);
        assert(step(38401)==1 && g.pressureActive);
        assert(step(50000)==1 && g.pressureActive);
        assert(!step(38400) && !g.pressureActive);
        assert(!step(40000) && !g.pressureActive);
        assert(!step(120000));
        assert(step(120000)==3 && g.pressureActive);
        assert(step(40000)==1 && g.pressureActive);
        assert(!step(40000,8333,2) && !g.pressureActive);
        assert(!step(40000) && !g.pressureActive);
        std::puts("PASS all-interval coverage, CP pressure, Schmitt maintain, timing bounds, history rollover and expiry");
    }
    LiveGaps trace{};
    LiveGaps::Window win{};
    assert(!trace.take(win));
    trace.observe(frame(1,10000));
    auto repeat=frame(1,18000);
    ++repeat.request;
    trace.observe(repeat);
    assert(trace.take(win) && win.distinct==1 && win.repeats==1 && !win.intervals);
    uint64_t now=10000;
    uint32_t id=2;
    for (unsigned gap : {12500,12501,20833,20834,50000,50001,100000,100001,800000}) {
        ++id;
        now+=gap;
        trace.observe(frame(id,now));
        trace.retire(job(id,now));
    }
    assert(trace.take(win) && win.distinct==9 && win.intervals==9 && win.over12==8 && win.over20==6);
    assert(win.over50==4 && win.over100==2);
    assert(win.peaks[0].frame.latch==now && win.peaks[0].previous==now-800000);
    assert(win.peaks[2].frame.latch-win.peaks[2].previous==100000);
    auto f=win.peaks[0].frame;
    Job j{};
    assert(trace.match(f,j) && j.end-j.start==19200);
    {
        Job prior{}, candidate = job(id-1,now-1200);
        candidate.start = 1000;
        candidate.end = j.start;
        candidate.queue = 9;
        assert(candidate.retire > j.submit);
        for (unsigned i=0; i<11; ++i) {
            auto bad = candidate;
            if (i==0) ++bad.epoch;
            if (i==1) bad.fence += 512;
            if (i==2) ++bad.replays;
            if (i==3) bad.age=64;
            if (i==4) --bad.stamped;
            if (i==5) bad.start=bad.end;
            if (i==6) ++bad.end;
            if (i==7) bad.submit=j.submit+1;
            if (i==8) bad.retire=j.retire+1;
            if (i==9) bad.submit=0;
            if (i==10) bad.retire=bad.submit-1;
            trace.retire(bad);
            assert(!trace.predecessor(j,prior) && !prior.fence);
        }
        trace.retire(candidate);
        auto &guard=trace.jobs[(id-1)%512].busy;
        guard=true;
        assert(!trace.predecessor(j,prior));
        guard=false;
        auto first=j;
        first.fence=1;
        assert(!trace.predecessor(first,prior));
        assert(trace.predecessor(j,prior) && prior.queue!=j.queue && prior.retire==candidate.retire);
        candidate.queue=j.queue;
        candidate.retire=j.submit-1;
        trace.retire(candidate);
        assert(trace.predecessor(j,prior) && prior.retire<j.submit && prior.queue==j.queue);
        std::puts("PASS observer predecessor, overlap, cross-queue, stale, busy and missing fence");
    }
    trace.retire(job(id+512,now));
    assert(!trace.match(f,j));
    for (int i=0;i<7;++i) {
        auto bad=job(id,now);
        if (i==0) bad.stamped=30;
        if (i==1) ++bad.epoch;
        if (i==2) ++bad.replays;
        if (i==3) bad.age=64;
        if (i==4) bad.end=bad.start;
        if (i==5) bad.retire=bad.submit-1;
        if (i==6) bad.submit=bad.retire;
        trace.retire(bad);
        assert(!trace.match(f,j));
    }
    for (unsigned flag:{1,4,16,256,512,1024,2048,8192}) {
        auto bad=f;
        bad.flags|=flag;
        trace.observe(bad);
    }
    trace.observe(frame(30,now+30000));
    trace.observe(frame(31,now+60000,6));
    trace.writing=true;
    trace.observe(frame(32,now+90000,6));
    assert(!trace.take(win));
    trace.writing=false;
    trace.observe(frame(33,now+120000,6));
    assert(trace.take(win) && win.dropped==1 && win.invalid==8 && !win.intervals);
    std::thread writer([&] {
        for (unsigned i=100;i<30000;++i) {
            trace.retire(job(i,now+i*17000ULL));
            trace.observe(frame(i,now+i*17000ULL));
        }
    });
    auto consume=[&] {
        if (trace.take(win)) for (const auto &point:win.peaks)
            if (point.previous && trace.match(point.frame,j))
                assert(j.fence==point.frame.producer && j.submit==point.frame.latch-5000);
    };
    for (unsigned i=0;i<50000;++i) consume();
    writer.join();
    consume();
    std::puts("PASS live display gaps, 512-slot wrap, replay, stale stamps, cross-window repeats and concurrent snapshots");
}
