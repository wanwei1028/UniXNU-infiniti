// SPDX-License-Identifier: BSD-2-Clause-Patent
// Run the actual board adapter with private register spaces and power, IRQ,
// HFI and SMMU peers. No real power management API or MMIO is called.
#include "InfinitiGpuRuntime.h"
#include "InfinitiGen8Recovery.h"
#include "Sm8850CpInit.h"
#include "Sm8850GpuRegs.h"
#include "Sm8850Irq.h"
#include <cassert>
#include <cstdio>
#include <optional>
#include <vector>
namespace infiniti_gen8 { Engine engine{}; Recovery recovery{}; }
namespace {
using namespace sm8850gpu;
namespace gen=infiniti_gen8;
InfinitiGpuHardware hardware{};
gen::PowerOwner powerOwner{};
uintptr_t setupSmmu=0;
unsigned powerOffline=0;
enum Step { PauseClock,PauseIrqs,Collapse,Prove,Boot,Verify,Power,Irqs,Clock,Isolate };
std::vector<Step> calls;
Step failure=Isolate;
bool invoke(Step s) {calls.push_back(s);return failure!=s;}
constexpr uint64_t kernel=(1ull<<48)|0x6000;
struct Context {
    uint64_t table=kernel;
    int readTtbr0(uint64_t *v) const {*v=table;return 0;}
} vm;
Context *NativeAdrenoGpuContextObject(){return &vm;}
uint32_t gx[0x10000],gmu[(gmuEnd-itcm)/4];
uint32_t read(uintptr_t base,unsigned offset) {
    assert(!(offset%4) && ((base==hardware.gmu && offset<sizeof(gmu)) ||
        (base==hardware.gx && offset<sizeof(gx))));
    return reinterpret_cast<uint32_t *>(base)[offset/4];
}
void write(uintptr_t base,unsigned offset,uint32_t value) {
    assert(base==hardware.gx && offset==rbbmInt0Mask*4);
    gx[rbbmInt0Mask]=value;
}
bool healthy() {return true;}
bool infinitiGpuPauseClock() {return invoke(PauseClock);}
bool infinitiGpuPauseIrqs() {return invoke(PauseIrqs);}
bool infinitiGpuResumeIrqs() {return invoke(Irqs);}
bool infinitiGpuResumeClock(unsigned n,unsigned perf,unsigned bw) {
    assert(!powerOffline && n==7 && perf==3 && bw==2);
    return invoke(Clock);
}
}
bool infinitiGpuResetEligible(){return !powerOffline;}
bool infinitiGpuFaulted(){return false;}
bool infinitiGpuSwitchIdle(){return true;}
static bool routes=true;
bool infiniti_gen8::activePowerRoutes(bool requireKernel){assert(requireKernel);return routes;}
#include "InfinitiGen8Power.inc"
int main() {
    {
        // Keep the existing 100 us spin budget. An ACTIVE sample exactly
        // at the boundary is valid. A later or unreadable state is not.
        gen::Engine engine{};
        NativeAdrenoPreemptIo io{};
        static unsigned elapsed, reads, activeAt, badAt;
        engine.delay=[](unsigned us) { assert(us==1 && elapsed<100); ++elapsed; };
        io.read32=[](void *,uint32_t reg,uint32_t *value) {
            assert(reg==gen::powerState && reads==elapsed);
            ++reads;
            *value=elapsed==badAt ? UINT32_MAX : elapsed>=activeAt ? 0x10u : 0x11u;
            return 0;
        };
        const gen::Access bus{engine,io,0};
        for (unsigned bad : {UINT32_MAX,0u,99u,100u}) {
            for (unsigned when=0;when<=101;++when) {
                elapsed=reads=0;
                activeAt=when;
                badAt=bad;
                const bool ready=bus.active();
                assert(ready==(when<=100 && when<bad));
                const unsigned stop=when<bad ? when : bad;
                assert(elapsed==(stop<100 ? stop : 100) && reads==elapsed+1);
            }
        }
        std::puts("PASS Gen8 final GMU ACTIVE sample, unchanged wait budget and invalid read rejection");
    }
    {
        gen::Readers readers{};
        static std::optional<gen::Readers::Access> reader;
        static unsigned waits=0,releaseAfter=0;
        auto delay=[](unsigned us){
            assert(us==10);
            if (++waits==releaseAfter) reader.reset();
        };
        for (auto target:{1000u,1001u}) {
            waits=0;
            releaseAfter=target;
            reader.emplace(readers);
            assert(reader->held);
            assert(readers.pause(delay)==(target==1000u) && waits==1000u);
            assert(!gen::Readers::Access(readers).held);
            reader.reset();
            readers.open();
        }
        std::puts("PASS Gen8 reader drain includes the final wait and keeps admission closed");
    }
    const gen::PowerOwner p{nullptr,
        [](void *,uint64_t *g){assert(powerOffline && !gx[rbbmInt0Mask]);*g=1;return invoke(Collapse);},
        [](void *,uint64_t){return invoke(Prove);},
        [](void *,uint64_t,uint64_t,const gen::Context &,gen::HfiVote &v){
            v={7,3,2};return invoke(Boot);},
        [](void *,uint64_t,uint64_t,const gen::Context &){return invoke(Verify);},
        [](void *,uint64_t){return invoke(Power);},
        [](void *){invoke(Isolate);}};
    assert(!infinitiGpuProvidePowerOwner({}) && infinitiGpuProvidePowerOwner(p) &&
        !infinitiGpuProvidePowerOwner(p));
    const auto &owner=gen::recovery.owner;
    hardware.gx=uintptr_t(gx);hardware.gmu=uintptr_t(gmu);
    gen::Context c{};
    gx[ringBase]=c.ring.addr=0x100000;
    gx[rptrAddr]=c.shadows.addr=0x108000;
    gx[bvRptrAddr]=gx[rptrAddr]+8;
    gx[ringCntl]=ringControl;
    uint64_t generation=0;
    auto stop=[&]{return owner.stop(nullptr,&generation);};
    auto verify=[&]{return owner.verify(nullptr,generation,kernel,c);};
    auto resume=[&]{return owner.resume(nullptr,generation);};
    auto isolate=[&]{
        owner.isolate(nullptr);
        assert(powerOffline);
        if (failure==PauseIrqs || failure==PauseClock) {
            // No power callback is safe if either drain remains unproven.
            assert(!calls.empty() && calls.back()==PauseIrqs);
            for (auto st:calls) assert(st!=Isolate && st!=Collapse);
            gen::Readers::Access denied(gen::recovery.readers);
            assert(!denied.held);
        }
        else assert(calls.back()==Isolate);
        powerOffline=0;
        gen::recovery.readers.open();
        gen::recovery.clockDrained=gen::recovery.irqsDrained=false;
        calls.clear();
    };
    {
        gen::Readers::Access first(gen::recovery.readers);
        assert(first.held && !stop());
        gen::Readers::Access late(gen::recovery.readers);
        owner.isolate(nullptr);
        assert(!late.held && calls.back()!=Isolate);
    }
    gen::recovery.readers.open();powerOffline=0;calls.clear();
    gx[rbbmInt0Status]=a840FaultMask;
    assert(!stop() && calls.size()==2);
    isolate();
    gx[rbbmInt0Status]=0;
    for(auto st:{PauseClock,PauseIrqs,Collapse}) {
        failure=st;
        assert(!stop() && calls.back()==st);
        isolate();
    }
    failure=Isolate;
    assert(stop() && generation==1 && owner.stopped(nullptr,generation));
    assert(owner.boot(nullptr,generation,kernel,c,gen::recovery.vote));
    assert(verify() && resume() && gx[rbbmInt0Mask]==a840IntMask);
    assert((calls==std::vector<Step>{PauseClock,PauseIrqs,Collapse,Prove,Boot,Verify,Power,Irqs,Clock}));
    assert(!gen::recovery.clockDrained && !gen::recovery.irqsDrained);
    // A previous successful reset cannot cover a later failed worker drain.
    calls.clear();
    failure=PauseClock;
    assert(!stop() && calls==std::vector<Step>{PauseClock});
    isolate();
    failure=Isolate;
    std::puts("PASS Gen8 failed HFI drain keeps rails pinned across isolation and a second cycle");
    for (auto reg:{ringBase,ringBase+1,rptrAddr,rptrAddr+1,bvRptrAddr,bvRptrAddr+1,
                   ringCntl,rptrReg,wptrReg,gen::control}) {
        gx[reg]^=1;
        assert(!verify());
        gx[reg]^=1;
    }
    for (auto reg:{gen::powerState,gen::fenceStatus}) {
        auto &v=gmu[(gpuReg(reg)-itcm)/4];
        v=1;assert(!verify());v=0;
    }
    vm.table=kernel^4096;assert(!verify());vm.table=kernel;
    routes=false;
    gx[rbbmInt0Mask]=0;
    assert(!verify() && !resume() && !gx[rbbmInt0Mask] && calls.back()==Power);
    routes=true;
    failure=Verify;assert(!verify());
    failure=Isolate;gx[rbbmInt0Status]=cpSwIrq;
    assert(!resume());gx[rbbmInt0Status]=0;
    for (auto st:{Power,Irqs,Clock}) {
        failure=st;
        assert(!resume() && calls.back()==st);
        isolate();
    }
    std::puts("PASS Gen8 board power sequencing, IRQ/HFI handoff, CP/GMU/TTBR readback and isolation");
}
