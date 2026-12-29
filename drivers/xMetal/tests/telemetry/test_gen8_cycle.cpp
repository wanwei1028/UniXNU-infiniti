// SPDX-License-Identifier: BSD-2-Clause-Patent
// Run the same hardware sequence as the resident PLK110 owner against
// disjoint register files. No device, firmware, kernel or physical mapping.
#include "InfinitiGen8Cycle.h"
#include <cassert>
#include <cstdio>
#include <map>
#include <vector>

namespace {
namespace gen=infiniti_gen8;
using namespace gen::canoe;
constexpr uint64_t kernel=(1ull<<48)|0x4000;
enum Fault { None,ClockEnable,ClockDisable,SupplyRaise,SupplyDrop,NoGxIdle,NoHalt,
             GxStuck,GxClockOnly,NoSlumber,CxVoted,CxBusy,CxOffReadError,CxNoWake,
             NoAck,RscBusy,Sources,Rebuild,NoHfi,IrqMask,Dirty,ResetHeld,ResetMissed,
             LostGmuMask,LostAoMask,LateGmu,LateAo,SlumberFault,WakeFault,AoUnmask,UnmaskFault };
enum Event { Mask,Reset,Drain,Halt,Raise,GxOff,Drop,Slumber,LlccSleep,ClocksOff,CxOff,CxOn,
             ClocksOn,Wake,ClearHalt,Start,Unmask };
enum Space { Cc,Gcc,Gmu,Gx,Ctl,Rscc };
struct Peer;
struct Region {
    Peer &peer;
    Space space;
    mutable std::map<unsigned,uint32_t> regs{};
    uint32_t read(unsigned off) const;
    void write(unsigned off,uint32_t val) const;
};
struct Peer {
    Region cc{*this,Cc},gcc{*this,Gcc},gmu{*this,Gmu},gx{*this,Gx},ctl{*this,Ctl},rscc{*this,Rscc};
    std::vector<Event> order;
    Fault fault=None;
    bool cxOn=true,armed=true,rails=false,ok=true,nonSticky=false;
    unsigned starts=0;
    Peer()
    {
        cc.regs[cxHw]=high;
        cc.regs[cxStatus]=up;
        for (unsigned off:permanent) cc.regs[off]=1;
        for (unsigned off:branches) cc.regs[off]=1;
        gcc.regs[0]=3;
        ctl.regs[4]=up;
        gx.regs[haltAck]=haltMask;
        rscc.regs[rscStatus]=1u<<31;
        for (unsigned off:tcs) rscc.regs[4*off]=1;
    }
    bool ready() const {return armed;}
    bool clean() const {return fault!=Dirty;}
    bool valid() const {return ok;}
    bool sources() const {return fault!=Sources;}
    void delay(unsigned us) const {assert(us>0 && us<=100);}
    void llccSleep()
    {
        assert(cxOn && !rails && clean() && gmuFaultFree(gmu));
        assert((rscc.read(rscStatus)&(1u<<30)) && (gmu.read(gxState)&1));
        assert(ctl.read(4)==down && (gx.read(halt)&arbiter)==arbiter &&
               (gx.read(haltAck)&arbiter)==arbiter && gmu.read(cm3)==1);
        assert(gcc.read(0)&1);
        for (unsigned off:branches) assert(branchActive(cc,off,true));
        order.push_back(LlccSleep);
    }
    bool supply(bool on)
    {
        assert(cxOn && on!=rails);
        rails=on;
        order.push_back(on?Raise:Drop);
        return fault!=(on?SupplyRaise:SupplyDrop);
    }
    bool rebuild(uint64_t table,gen::HfiVote &v)
    {
        assert(table==kernel && cxOn && !rails && gmu.read(cm3)==1 && !(gx.read(halt)&haltMask));
        ++starts;
        order.push_back(Start);
        if (fault==Rebuild) return false;
        gx.regs[halt]=0;
        gmu.regs[cm3]=fault==ResetHeld;
        gmu.regs[gxState]=0;
        ctl.regs[0]=0;
        ctl.regs[4]=up;
        v={fault==NoHfi?0u:5u,7,4};
        return true;
    }
};
uint32_t Region::read(unsigned off) const
{
    assert(!(off&3));
    if (!peer.cxOn) assert(space==Cc && (off==cx || off==cxStatus || off==cxHw));
    return regs[off];
}
void Region::write(unsigned off,uint32_t val) const
{
    assert(peer.cxOn || (space==Cc && off==cx));
    const auto f=peer.fault;
    auto &order=peer.order;
    if (space==Gmu) {
        if (off==gmuMask) {
            order.push_back(val==UINT32_MAX?Mask:Unmask);
            if (val==UINT32_MAX ? f==LostGmuMask : f==IrqMask) return;
        }
        if (off==aoMask) {
            if (val==UINT32_MAX ? f==LostAoMask : f==AoUnmask) return;
            if (f==UnmaskFault && val!=UINT32_MAX) regs[aoIrq-itcm]=aoFaults;
        }
        if (off==gm(0x23b10) && f==LateGmu) regs[gmuIrq-itcm]=gmuFault;
        if (off==cm3) {
            assert(val==1);
            if (f==ResetMissed) return;
            if (!regs[cm3]) order.push_back(Reset);
        }
        if (off==request) {
            if (val==1) {
                order.push_back(Slumber);
                assert(peer.ctl.read(4)==down && !peer.rails);
                peer.rscc.regs[rscStatus]=(1u<<31)|(f==NoSlumber?0u:(1u<<30));
                regs[gxState]=f==GxClockOnly?2:3;
                if (f==SlumberFault) regs[aoIrq-itcm]=aoFaults;
            } else if (val==2) {
                order.push_back(Wake);
                regs[ack]=f==NoAck?0:2;
                peer.rscc.regs[busy]=f==RscBusy;
                peer.rscc.regs[rscStatus]=1u<<31;
                if (f==WakeFault) regs[gmuIrq-itcm]=gmuFault;
            } else regs[ack]=0;
        }
    } else if (space==Gx) {
        if (off==drain) {
            assert(regs[reinit]==1 && peer.gmu.read(cm3)==1 && !val);
            order.push_back(Drain);
            val=f==NoGxIdle?0:gxIdle;
        } else if (off==halt) {
            if (val==arbiter) {
                order.push_back(Halt);
                regs[haltAck]=f==NoHalt?0:haltMask;
                if (f==LateAo) peer.gmu.regs[aoIrq-itcm]=aoFaults;
            } else {
                assert(val==8);
                order.push_back(ClearHalt);
                regs[haltAck]=haltMask;
            }
        } else assert(off==reinit);
    } else if (space==Ctl) {
        assert(off==0 && peer.rails && (peer.gx.read(halt)&arbiter)==arbiter &&
               (peer.gx.read(haltAck)&arbiter)==arbiter);
        assert((val&0xfff000u)==0x22f000u);
        if (!(val&collapse)) {regs[off]=val;return;}
        order.push_back(GxOff);
        regs[4]=f==GxStuck?up:down;
    } else if (space==Cc && off==cx) {
        assert((val&0xfff000u)==0x228000u);
        if (peer.cxOn && !(val&collapse)) {regs[off]=val;return;}
        if (val&collapse) {
            assert(peer.cxOn && !(peer.gcc.read(0)&1) && (peer.gmu.read(gxState)&1));
            for (unsigned b:branches) if (!aonBranch(b)) assert(!(regs[b]&1));
            peer.cxOn=false;
            regs[cxHw]=f==CxVoted?high:0;
            regs[cxStatus]=f==CxBusy?up:(f==CxOffReadError?UINT32_MAX:down);
            peer.gx.regs[reinit]=0;
            order.push_back(CxOff);
        } else {
            assert(!peer.cxOn);
            peer.cxOn=f!=CxNoWake;
            regs[cxHw]=peer.cxOn?high:0;
            regs[cxStatus]=peer.cxOn?up:down;
            order.push_back(CxOn);
        }
    } else if (space==Cc) {
        if ((val&1)?(f==ClockEnable):(f==ClockDisable)) return;
        if (val&1) {
            val&=~high;
            if (peer.nonSticky && nonStickyEnable(off)) val=(val&~1u)|nonStickyMask;
        }
        else if (off==0x90e4) val|=high;
    } else if (space==Gcc) {
        assert(!off && (val&2));
        order.push_back(val&1?ClocksOn:ClocksOff);
    } else assert(false);
    regs[off]=val;
}

struct Run {
    Cycle<Peer> owner;
    Peer &peer=owner.io;
    gen::PowerOwner p=owner.owner();
    uint64_t id=0;
    gen::Context c{};
    gen::HfiVote v{};
    Run()
    {
        c.ring={ringIova,ringWords*4};
        c.shadows={rptrIova,page};
        assert(p.complete() && !stop() && !resume() && !boot());
    }
    bool stop() {return p.stop(p.cookie,&id);}
    bool off() {return p.stopped(p.cookie,id);}
    bool boot() {return p.boot(p.cookie,id,kernel,c,v);}
    bool verify() {return p.verify(p.cookie,id,kernel,c);}
    bool resume() {return p.resume(p.cookie,id);}
    void failClosed()
    {
        p.isolate(p.cookie);
        const auto n=peer.order.size();
        assert(!owner.admit() && !off() && !boot() && !verify() && !resume() && !stop());
        p.isolate(p.cookie);
        assert(peer.order.size()==n);
    }
};
void cycles()
{
    Run r;
    assert(r.owner.admit() && !r.owner.admit());
    for (unsigned id=1;id<=2;++id) {
        r.peer.order.clear();
        assert(r.stop() && r.id==id && !r.stop() && r.off() && r.off());
        assert(!r.p.stopped(r.p.cookie,id-1) && !r.p.boot(r.p.cookie,id-1,kernel,r.c,r.v));
        r.c.ring.addr+=4096;
        assert(!r.boot() && !r.v.sequence);
        r.c.ring.addr-=4096;
        assert(r.boot() && r.v.sequence==5 && r.v.perf==7 && r.v.bandwidth==4);
        assert(!r.off() && !r.resume() && r.verify());
        assert(!r.p.verify(r.p.cookie,id,kernel+4096,r.c) && !r.resume());
        assert(r.verify() && r.verify() && r.resume() && !r.resume() && !r.verify());
        assert((r.peer.order==std::vector<Event>{Mask,Reset,Drain,Halt,Raise,GxOff,Drop,Slumber,LlccSleep,
            ClocksOff,CxOff,CxOn,ClocksOn,Wake,ClearHalt,Start,Unmask}));
    }
    assert(r.peer.starts==2);
    r.failClosed();
    assert(!r.peer.cxOn);
}
void failures()
{
    for (Fault f:{ClockDisable,SupplyRaise,SupplyDrop,NoGxIdle,NoHalt,GxStuck,GxClockOnly,
                  NoSlumber,CxVoted,CxBusy,CxOffReadError,Dirty,ResetMissed}) {
        Run r;
        assert(r.owner.admit());
        r.peer.fault=f;
        assert(!r.stop() && !r.id && !r.off() && !r.boot() && !r.peer.starts);
        unsigned releases=0;
        for (Event event:r.peer.order) if (event==LlccSleep) ++releases;
        assert(releases==unsigned(f==ClockDisable || f==CxVoted || f==CxBusy || f==CxOffReadError));
        r.failClosed();
    }
    for (unsigned off:tcs) {
        Run r;
        assert(r.owner.admit());
        r.peer.rscc.regs[4*off]=off==tcs[0]?UINT32_MAX:0;
        assert(!r.stop() && r.peer.order==std::vector<Event>{Mask});
        r.failClosed();
    }
    for (Fault f:{ClockEnable,CxNoWake,NoAck,RscBusy,Sources,Rebuild,NoHfi,ResetHeld}) {
        Run r;
        assert(r.owner.admit() && r.stop());
        r.peer.fault=f;
        assert(!r.boot() && !r.v.sequence && !r.resume());
        r.failClosed();
    }
    Run late;
    assert(late.owner.admit() && late.stop() && late.off());
    late.peer.cc.regs[cxHw]=high;
    assert(!late.off());
    late.peer.cc.regs[cxHw]=0;
    assert(!late.off() && !late.boot() && !late.peer.starts);
    late.failClosed();
    for (Fault f:{LostGmuMask,LostAoMask,LateGmu,LateAo,SlumberFault}) {
        Run r;
        assert(r.owner.admit());
        r.peer.fault=f;
        assert(!r.stop() && !r.id && r.peer.cxOn && !r.peer.starts);
        if (f==SlumberFault) assert(r.peer.order.back()==Slumber);
        else if (f==LateAo) assert(r.peer.order.back()==Halt && !r.peer.rails);
        else assert(r.peer.order==std::vector<Event>{Mask});
        if (f==LateGmu) assert(r.peer.gmu.read(gmuIrq-itcm)==gmuFault);
        if (f==LateAo || f==SlumberFault) assert(r.peer.gmu.read(aoIrq-itcm)==aoFaults);
        r.failClosed();
    }
    Run wake;
    assert(wake.owner.admit() && wake.stop());
    wake.peer.fault=WakeFault;
    assert(!wake.boot() && !wake.peer.starts && wake.peer.gmu.read(gmuIrq-itcm)==gmuFault);
    wake.failClosed();
    for (Fault f:{IrqMask,AoUnmask,UnmaskFault}) {
        Run irq;
        assert(irq.owner.admit() && irq.stop() && irq.boot() && irq.verify());
        irq.peer.fault=f;
        assert(!irq.resume() && irq.peer.gmu.read(gmuMask)==UINT32_MAX &&
            irq.peer.gmu.read(aoMask)==UINT32_MAX);
        if (f==UnmaskFault) assert(irq.peer.gmu.read(aoIrq-itcm)==aoFaults);
        irq.peer.fault=None;
        assert(!irq.verify() && !irq.resume());
        irq.failClosed();
    }
    for (unsigned state:{0u,down,up|down,UINT32_MAX}) {
        Run r;
        r.peer.ctl.regs[4]=state;
        assert(!r.owner.admit() && !r.stop() && r.peer.order.empty());
    }
    for (unsigned mode:{hwControl,overrideBit,collapse,UINT32_MAX}) {
        Run hw;
        hw.peer.cc.regs[cx]=mode;
        assert(!hw.owner.admit() && !hw.stop() && hw.peer.order.empty());
        Run gx;
        gx.peer.ctl.regs[0]=mode;
        assert(!gx.owner.admit() && !gx.stop() && gx.peer.order.empty());
    }
    Run noVotes;
    noVotes.peer.rscc.regs[4*tcs[9]]=0;
    assert(!noVotes.owner.admit() && noVotes.peer.order.empty());
    for (unsigned badHalt:{client,arbiter,haltMask,UINT32_MAX}) {
        Run halted;
        halted.peer.gx.regs[halt]=badHalt;
        assert(!halted.owner.admit() && halted.peer.order.empty());
    }
    for (unsigned okHalt:{0u,8u}) {
        Run idle;
        idle.peer.gx.regs[halt]=okHalt;
        idle.peer.gx.regs[haltAck]=haltMask;
        idle.peer.rscc.regs[rscStatus]=0x80000000u;
        assert(idle.owner.admit());
    }
    Run stale;
    assert(stale.owner.admit());
    stale.peer.rscc.regs[rscStatus]=1u<<30;
    assert(!stale.stop() && stale.peer.order.empty());
    Run lost;
    assert(lost.owner.admit() && lost.stop() && lost.boot());
    lost.peer.ok=false;
    assert(!lost.verify() && !lost.resume());
    lost.failClosed();
}

struct Mmu {
    std::map<unsigned,uint32_t> r{{0,0x406},{0x20,0x4c017e18},{0x24,0x40000015},{0x28,0x5511}};
    unsigned writes=0;
    bool ignore=false,lateFault=false;
    uint32_t read(unsigned off) const {return r.count(off)?r.at(off):0;}
    uint64_t read64(unsigned off) const {return read(off)|(uint64_t(read(off+4))<<32);}
    void write(unsigned off,uint32_t value) {
        assert(off==0xc04 || off==0x804 || off==0x1008 || off==0x1808 ||
               (off>=cbOffset(2) && off<cbOffset(3)));
        ++writes;
        if (ignore && off==0x804) return;
        if (lateFault && off==cbOffset(2) && !value) r[off+0x58]=2;
        r[off]=off==cbOffset(2)+0x58?0:value;
    }
    void write64(unsigned off,uint64_t value) {write(off,value);write(off+4,value>>32);}
    bool wait(unsigned off,uint32_t mask,uint32_t want,unsigned) {return (read(off)&mask)==want;}
};
void routes()
{
    const uint64_t root=0x100004000ull;
    Mmu io;
    io.r[0x800]=high;
    io.r[0x808]=high|1;
    io.r[0x80c]=high|2;
    io.r[0xc0c]=1;
    assert(!routing(io,root,true) && reinstallGmu(io,root) && routing(io,root,true));
    assert(reinstallGmu(io,root) && !routing(io,root+4096,false));
    Mmu tolerated=io;
    tolerated.r[cbOffset(2)]&=~0x1000u;
    tolerated.r[cbOffset(2)+0x10]|=0x60;
    assert(routing(tolerated,root,true) && reinstallGmu(tolerated,root));
    for (unsigned bit:{0x8u,0x80u,0x200u,high}) {
        Mmu bad=io;
        bad.r[cbOffset(2)]|=bit;
        assert(!routing(bad,root,true) && !reinstallGmu(bad,root) && io.writes==bad.writes);
    }
    Mmu late=io;
    late.lateFault=true;
    assert(!reinstallGmu(late,root) && late.read(0xc04)==0x20000 && late.read(cbOffset(2)+0x58)==2);
    for (unsigned off:{0u,0x20u,0x24u,0x28u,0x48u,0x804u,0xc04u,cbOffset(2),cbOffset(2)+4,
                       cbOffset(2)+0x20,cbOffset(2)+0x24,cbOffset(2)+0x28,cbOffset(2)+0x2c,
                       cbOffset(2)+0x30,cbOffset(2)+0x38}) {
        Mmu bad=io;
        bad.r[off]^=1;
        assert(!reinstallGmu(bad,root) && bad.writes==io.writes);
    }
    for (unsigned match:{high|5,high|4|(1u<<16),UINT32_MAX}) {
        Mmu bad;
        bad.r[0x810]=match;
        assert(!reinstallGmu(bad,root) && !bad.writes);
    }
    Mmu alias;
    alias.r[0x814]=high|8;
    alias.r[0xc14]=2;
    assert(!reinstallGmu(alias,root) && !alias.writes);
    Mmu bad;
    bad.ignore=true;
    assert(!reinstallGmu(bad,root) && bad.read(0xc04)==0x20000);
    uint32_t words[ringWords+1]={};
    words[11]=0xabcdef;
    assert(!padRing(words,12,11) && !padRing(words,14,14) && padRing(words,12,12));
    assert(words[11]==0xabcdef && !words[ringWords]);
    for (unsigned i=12;i<ringWords;i+=2) assert(words[i]==pkt7(0x10,1) && !words[i+1]);
}
void nonStickyCanoeClocks()
{
    Run r;
    r.peer.nonSticky=true;
    for (unsigned off:{0x9004u,0x9008u,0x90bcu,0x93e8u,0x93ecu}) r.peer.cc.regs[off]=nonStickyMask;
    assert(r.owner.admit());
    for (unsigned id=1;id<=2;++id) {
        r.peer.order.clear();
        assert(r.stop() && r.id==id && r.off() && r.boot() && r.verify() && r.resume());
        for (unsigned off:{0x9004u,0x9008u,0x90bcu,0x93e8u,0x93ecu})
            assert(r.peer.cc.read(off)==nonStickyMask);
        assert((r.peer.cc.read(0x90d4u)&1u) && (r.peer.cc.read(0x90e8u)&1u));
    }
    r.failClosed();
    for (unsigned off:{0x90bcu,0x93ecu}) {
        Run halted;
        halted.peer.cc.regs[off]=high|nonStickyMask;
        assert(!halted.owner.admit());
        Run zero;
        zero.peer.cc.regs[off]=0u;
        assert(!zero.owner.admit());
    }
    for (unsigned off:{0x9004u,0x9008u,0x93e8u}) {
        Run haltedPerm;
        haltedPerm.peer.fault=ClockEnable;
        haltedPerm.peer.cc.regs[off]=high|nonStickyMask;
        assert(!haltedPerm.owner.admit());
        Run zeroPerm;
        zeroPerm.peer.fault=ClockEnable;
        zeroPerm.peer.cc.regs[off]=0u;
        assert(!zeroPerm.owner.admit());
    }
    Run nonStickyZero;
    nonStickyZero.peer.nonSticky=true;
    nonStickyZero.peer.cc.regs[0x90bcu]=0u;
    assert(!nonStickyZero.owner.admit());
    Run otherReg;
    otherReg.peer.cc.regs[0x90e4u]=nonStickyMask;
    assert(!otherReg.owner.admit());
}
}
int main()
{
    cycles();
    failures();
    nonStickyCanoeClocks();
    routes();
    std::puts("PASS Canoe CX/GX collapse, GBIF/RSCC, LLCC release order, restart generations, GMU/AO mask and fault retention, non-sticky CBCR, CB2/SID5, ring wrap");
}
