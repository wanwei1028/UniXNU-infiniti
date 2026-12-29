// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "NativeCompositorTiming.hpp"
#include <cassert>
#include <cstdio>
using namespace xmetal::driver;
int main() {
    CompositorTiming c{};
    assert(!c.collecting() && !c.report());
    c.created=24000000; c.committed=25000000; c.dispatched=25200000;
    c.entered=25300000; c.locked=25800000; c.submitted=26000000; c.accepted=26100000;
    assert(c.collecting()); c.fence=1; c.batches=1;
    assert(c.valid() && !c.collecting() && !c.report());
    c.previous=13500001; assert(!c.report());
    c.previous=13500000; assert(c.report());
    c.previous=0; c.accepted=32000000; assert(c.report());
    c.blocked=100000; c.surfaces=100000; assert(c.valid());
    ++c.blocked; assert(!c.valid()); c.blocked=UINT64_MAX; assert(!c.valid());
    c.blocked=0; c.entered=1; assert(!c.report());
    c.entered=25300000; c.accepted=26100000; c.requested=5000000; c.admitted=23000000;
    assert(c.valid() && c.report() && c.longFrame());
    c.admitted=24000001; assert(!c.valid());
    c.admitted=4999999; assert(!c.valid());
    c.requested=0; assert(!c.valid());
    {
        CompositorWindow w{};
        CompositorTiming a{};
        a.created=1; a.committed=1000001; a.dispatched=1100001;
        a.entered=1500001; a.locked=1500002; a.submitted=2200002;
        a.accepted=2300002; a.fence=a.batches=1;
        a.recorded=42; a.expanded=67;
        assert(!a.report() && !w.add(a,false) && !w.add(a,false) && w.accepted==1);
        auto b=a; b.counted=false; b.batches=2;
        assert(!w.add(b,false) && w.split==1);
        b.counted=false; b.batches=1; b.video.elapsed=1;
        assert(!w.add(b,false) && w.invalid==1);
        b.counted=false; b.video.elapsed=0;
        assert(!w.add(b,true) && w.split==2);
        b=a; b.counted=false; b.retries=1;
        assert(!w.add(b,false) && w.split==3);
        b=a; b.counted=false;
        b.created=980000001; b.committed+=1000000000; b.dispatched+=1000000000;
        b.entered+=1000000000; b.locked+=1000000000; b.submitted+=1000000000;
        b.accepted+=1000000000; b.surfaces=500000; b.video.elapsed=250000;
        assert(w.add(b,false) && w.over16==1 && w.record.ns==22000000 && w.record.over2==1);
        assert(w.accepted==2 && w.recorded==84 && w.expanded==134 && w.large==2);
        assert(w.video.ns==250000 && w.surface.ns==500000 && w.session.ns==1400000);
        assert(w.total.ns==w.record.ns+w.queued.ns+w.encode.ns+w.lock.ns+w.session.ns+w.driver.ns);
    }
    ReportBudget host;
    for (unsigned i=1;i<=5;++i) assert(host.allowHost(i,false));
    assert(!host.allowHost(6,false));
    for (unsigned i=7;i<=9;++i) assert(host.allowHost(i,true));
    assert(!host.allowHost(10,true));
    assert(host.allowHost(1000000001,false) && host.sequence==11 && host.omitted==2);
    for (unsigned i=0;i<64;++i)
        assert(coalesceSubmitMarker(i&1,i&2,i&4,i&8,i&16,i&32)==(i==43));
    ReportBudget b;
    for (unsigned i=1; i<=256; ++i) assert(b.allow(i,256));
    assert(!b.allow(257,256) && !b.allow(30000000000ULL,256));
    assert(b.allow(30000000001ULL,256) && b.sequence==259 && b.omitted==2);
    std::puts("PASS compositor clocks, phase bounds, sparse cadence and explicit report loss");
}
