// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "InfinitiMiniClpcTrace.h"
#include <atomic>
#include <cassert>
#include <cstdio>
#include <thread>
static IcWiRing ring{};
static void push(uint64_t a,uint64_t b,uint64_t d,uint64_t n,unsigned k)
{
    const IcWi wi{a,b,d,n,k};
    icw_push(&ring,&wi);
}
int main()
{
    // XNU LOWPRI (4) needs the third urgency bit without shifting XMWI1 counts.
    const uint64_t idle=icw_meta(ICW_COMPOSITOR,false,'E',3,0);
    const uint64_t lowpri=icw_meta(ICW_COMPOSITOR,false,'E',3,4);
    assert((idle^lowpri)==(1ULL<<34));
    IcPeak full{};
    full.render.value.meta=lowpri;
    full.render.count=ICW_CAP;
    full.render.covers=1;
    const auto fullTag=icw_tag(&full,&full.render);
    assert(((fullTag>>12)&2047)==ICW_CAP && ((fullTag>>23)&2047)==1);
    assert((fullTag&((1ULL<<34)|4095))==lowpri);
    auto gap=[] {return icw_peak(&ring,100,150,210);};
    assert(gap().flags==(ICW_ACTIVE|ICW_SHORT));
    push(10,20,30,35,ICW_SERVER);
    push(22,100,30,101,ICW_SERVER); // previous endpoint only
    push(210,250,230,251,ICW_SERVER); // latch endpoint only
    push(141,170,155,169,ICW_SERVER); // impossible future finish
    push(160,140,165,174,ICW_SERVER); // invalid order
    push(116,200,114,215,ICW_CLIENT); // invalid deadline
    assert(!gap().render.count && !gap().client.count);
    auto tag=icw_meta(ICW_COMPOSITOR,true,'P',5,3);
    push(118,166,155,171,tag);
    push(120,130,135,131,ICW_CLIENT);
    push(27,8,0,137,ICW_LATENCY);
    push(19,13,0,147,ICW_LATENCY);
    push(99,88,0,155,ICW_LATENCY); // after submit
    auto s=gap();
    assert(s.flags==(ICW_ACTIVE|ICW_LAT) && s.normal==27 && s.realtime==13);
    assert(s.render.count==1 && s.render.covers==1 && icw_unique(&s,&s.render));
    assert((icw_tag(&s,&s.render)&4095)==tag);
    assert((tag&7)==ICW_COMPOSITOR && (tag&8) && ((tag>>4)&3)==2 && ((tag>>6)&15)==5 && tag>>10==3);
    assert(s.client.count==1 && !s.client.covers && icw_unique(&s,&s.client));
    push(180,200,199,201,icw_meta(ICW_SERVER,true,'E',3,2));
    s=gap();
    assert(s.render.count==2 && s.render.covers==1 && icw_unique(&s,&s.render));
    assert(s.render.value.start==118);
    auto missing=icw_peak(&ring,100,0,210);
    assert((missing.flags&ICW_NO_SUBMIT) && !missing.render.covers && !icw_unique(&missing,&missing.render));
    push(150,190,199,201,ICW_SERVER);
    s=gap();
    assert(s.render.count==3 && s.render.covers==2 && !icw_unique(&s,&s.render));
    assert((icw_tag(&s,&s.render)&4095)==0);
    assert(icw_peak(&ring,111,210,100).flags&ICW_SHORT);
    ring.slot[1].seq=3; // interrupted producer, stale slot
    s=gap();assert((s.flags&ICW_HOLE) && !icw_unique(&s,&s.client));
    for(unsigned i=0;i<2*ICW_CAP;++i)push(300+i,320+i,310+i,330+i,ICW_SERVER);
    s=gap();assert(!s.render.count && (s.flags&ICW_SHORT) && (s.flags&ICW_WRAPPED));
    IcWi w{};assert(!icw_read(&ring,1,&w));
    std::puts("PASS isolated classes, CPU class, miss, endpoint, latency, overlap, ambiguity, holes and wrap");
    static IcWiRing stress{};
    std::atomic<unsigned> done{0};
    auto writer=[&](unsigned base) {
        for(unsigned i=1;i<=60000;++i) {
            uint64_t a=base+i;
            IcWi v{a,a+1,a+2,a+3,a+4};
            icw_push(&stress,&v);
        }
        ++done;
    };
    std::thread w1(writer,1),w2(writer,70001);
    unsigned read=0;
    do {
        auto n=__atomic_load_n(&stress.head,__ATOMIC_ACQUIRE);
        for(unsigned i=0;i<64 && n>i;++i) if(icw_read(&stress,n-i,&w)){
            assert(w.start+1==w.finish && w.start+2==w.deadline && w.start+3==w.notify && w.start+4==w.meta);
            ++read;
        }
    }while(done.load()!=2);
    w1.join();w2.join();
    assert(read && __atomic_load_n(&stress.head,__ATOMIC_RELAXED)==120000);
    std::puts("PASS two producers and concurrent reader, 120000 reservations, no torn timestamps");
}
