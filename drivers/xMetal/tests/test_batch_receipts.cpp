// SPDX-License-Identifier: BSD-2-Clause-Patent
// Host transport only. Exercise the driver's real compositor path with
// discontiguous receipts, never an inferred successor.
#include "HostChannel.hpp"
#include <time.h>
using namespace xmetal::driver;
using namespace xmetal::driver::test;
namespace {
struct Peer final : Channel {
    Events events{};
    HostChannel host{events};
    NativeAdrenoSharedStatus status{};
    unsigned count=0;
    bool merge=false, corrupt=false;
    Peer() {
        status.magic=NativeAdrenoStatusPageMagic;
        status.version=NativeAdrenoStatusPageVer;
        status.recovery_epoch=4;
        host.params.flags|=NativeAdrenoParamsStatusPage;
        host.device.va_size=64u<<20;
    }
    bool concurrentWait() const override { return true; }
    bool hardwareFifo() const override { return true; }
    bool mergeHardwareSegments() const override { return merge; }
    bool useStatusPage() const override { return true; }
    IOReturn call(uint32_t method,const void *in,size_t n,void *out,size_t m) override {
        if (method==NativeAdrenoMethodSubmit) {
            CHECK(n==sizeof(NativeAdrenoAbiSubmit) && m==sizeof(NativeAdrenoAbiSubmitReply));
            const auto &sub=*static_cast<const NativeAdrenoAbiSubmit *>(in);
            CHECK(sub.buffer_count && sub.buffer_count<=128);
            status.submitted=100+3*++count;
            if (count==2 && corrupt) ++status.seq;
            *static_cast<NativeAdrenoAbiSubmitReply *>(out)={status.submitted};
            return kIOReturnSuccess;
        }
        if (method==NativeAdrenoMethodWaitFence) return kIOReturnSuccess;
        return host.call(method,in,n,out,m);
    }
    IOReturn map(uint32_t id,void **ptr,uint64_t *size) override {
        if (id!=NativeAdrenoStatusPageType) return host.map(id,ptr,size);
        *ptr=&status; *size=sizeof(status); return kIOReturnSuccess;
    }
    IOReturn unmap(uint32_t id,void *ptr) override {
        return id==NativeAdrenoStatusPageType ? kIOReturnSuccess : host.unmap(id,ptr);
    }
    IOReturn close() override { return host.close(); }
};
void run(bool merge,bool corrupt,unsigned groups) {
    auto ch=std::make_unique<Peer>();
    auto *raw=ch.get();
    raw->merge=merge; raw->corrupt=corrupt;
    std::shared_ptr<Session> s;
    CHECK(!Session::open(std::move(ch),s));
    std::unique_ptr<Buffer> a,b;
    CHECK(!s->newBuffer(256,a) && !s->newBuffer(256,b));
    Session::Batch batch(*s);
    for (unsigned i=0;i<groups;++i) {
        Copy cp{a.get(),0,b.get(),0,256};
        CHECK(!batch.blit(&cp,1));
        if (i+1<groups) batch.encoderBoundary();
    }
    SubmissionTimes t{};
    auto &c=t.compositor;
    c.created=c.committed=c.dispatched=clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    Session::Ticket ticket;
    CHECK(!batch.submit(1000000000ULL,ticket,{nullptr,nullptr,&t}));
    CHECK(c.batches==raw->count && c.epochValid && c.epoch==4 && c.fence==103);
    if (corrupt || groups==1) CHECK(!c.takeSplit(false));
    else {
        auto bad=c;
        CHECK(!bad.takeSplit(true) && !bad.takeSplit(false));
        bad=c; ++bad.retries; CHECK(!bad.takeSplit(false));
        bad=c; bad.epochValid=false; CHECK(!bad.takeSplit(false));
        if (c.batches>1) {
            CHECK(c.split.fence==106 && c.split.submitted>=c.accepted);
            bad=c; bad.split.fence=c.fence; CHECK(!bad.takeSplit(false));
            bad=c; bad.split.submitted=c.accepted-1; CHECK(!bad.takeSplit(false));
            CHECK(c.split.reason==(merge ? BatchSample::MultipleCuts : BatchSample::MergeDisabled));
        } else {
            CHECK(merge && groups==65 && c.split.reason==BatchSample::Packed);
            CHECK(!c.split.fence && c.split.entries==128 && c.split.cut==127);
        }
        CHECK(c.split.roots==groups && c.takeSplit(false) && !c.takeSplit(false));
    }
    raw->status.seq=2;
    Completion done{};
    CHECK(!s->retire(ticket,done) && done.retired);
    a.reset(); b.reset();
    CHECK(!s->close());
}
}
int main() {
    BatchSampleBudget budget;
    CHECK(!budget.select(0) && budget.select(1)==1);
    CHECK(!budget.select(1000000000) && budget.select(1000000001)==3);
    CHECK(!budget.select(1));
    run(false,false,1);
    run(false,false,2);
    run(false,true,2);
    run(true,false,65);
    run(true,false,129);
    std::puts("PASS compositor pair receipts, bounded sampling, disjoint fences, missing epoch, packing and multiple cuts");
}
