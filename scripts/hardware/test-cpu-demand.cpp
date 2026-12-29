// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "InfinitiCpuDemand.h"
#include <cassert>
#include <cstdio>
using namespace infiniti_cpu;

static Load constant(int e, int p) {
    return {{e,e,e,e,e,e,p,p},{e,p},{e,p},0xff};
}
static void run() {
    constexpr unsigned epochs[] = {0,1,899999,900000,1000000,1500000,1500001,3000000};
    for (auto dt:epochs) {
        DemandWindows w{};
        const auto a=w.sample(constant(99,0),dt,true), b=w.sample(constant(0,99),dt,true);
        assert(!a.sustained && a.report);
        if (dt>=900000 && dt<=1500000) {
            assert(a.known==3 && a.low==3 && a.zero==2);
            assert(b.sustained==3 && b.report && b.zero==1);
        } else assert(!(a.known|b.known|a.low|b.low|a.zero|b.zero|b.sustained));
    }
    for (int busy=0;busy<=1000;++busy) {
        for (unsigned cpu=0;cpu<8;++cpu) {
            DemandWindows w{};
            auto l=constant(0,0);
            w.sample(l,1000000,false);
            const unsigned d=unsigned(cpu>=6);
            l.busy[cpu]=l.peak[d]=busy;
            l.mean[d]=busy/(d?2:6);
            const auto out=w.sample(l,1000000,false);
            assert(out.known==3 && out.peak[d]==busy);
            assert(out.sustained==(busy<100?3:(3u^(1u<<d))));
            assert(out.zero==(busy?3u^(1u<<d):3u));
        }
    }
    for (unsigned mask=0;mask<=255;++mask) {
        DemandWindows w{};
        auto l=constant(0,0);
        w.sample(l,1000000,false);
        l.valid=mask;
        const auto a=w.sample(l,1000000,false);
        const unsigned expected=unsigned((mask&63)==63)+2*unsigned((mask&192)==192);
        assert(a.known==expected && a.low==expected && a.zero==expected && a.sustained==expected);
        assert(w.sample(constant(0,0),1000000,false).sustained==expected);
        assert(w.sample(constant(0,0),1000000,false).sustained==3);
    }
    DemandWindows w{};
    auto l=constant(5,7);
    assert(w.sample(l,1000000,false).report);
    assert(w.sample(l,1000000,false).report);
    for(unsigned i=1;i<=256;++i) assert(w.sample(l,1000000,false).report==(i%16==0));
    for(unsigned i=1;i<=256;++i) assert(!w.sample(l,1000000,true).report);
    l.busy[0]=-1;
    assert(w.sample(l,1000000,true).known==2);
    l.busy[0]=1001;
    assert(w.sample(l,1000000,true).known==2);
    l.busy[0]=5; l.mean[1]=8;
    assert(w.sample(l,1000000,true).known==1);
    l.mean[1]=7; l.peak[0]=0;
    assert(w.sample(l,1000000,true).known==2);
    l.valid=0x1ff;
    assert(!w.sample(l,1000000,true).known);
}
int main(int argc,char **) {
    run();
    if (argc==1) {
        std::puts("PASS demand: 8008 per-core cases, 256 validity masks, timing, 512 log intervals and corrupt counters");
        return 0;
    }
    // Optional read-only replay, one normalized saved CPU report per row.
    DemandWindows w{};
    for (;;) {
        unsigned reset=0, dt=0;
        Load l{};
        const int n=std::scanf("%u %u %u",&reset,&dt,&l.valid);
        if(n==EOF) break;
        assert(n==3 && reset<=1);
        if(reset) w={};
        for(int &v:l.busy) assert(std::scanf("%d",&v)==1);
        for(int &v:l.mean) assert(std::scanf("%d",&v)==1);
        for(int &v:l.peak) assert(std::scanf("%d",&v)==1);
        auto d=w.sample(l,dt,true);
        std::printf("%u %u %u %u %u\n",d.known,d.low,d.sustained,d.zero,unsigned(d.report));
    }
}
