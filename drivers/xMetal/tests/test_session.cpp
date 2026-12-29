// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "HostChannel.hpp"
#include "../NativeAdrenoFlexABI.hpp"
#include "../NativeResourceTracker.hpp"
#include <thread>
using namespace xmetal::driver;
using namespace xmetal::driver::test;

struct Fixture {
    Events e;
    HostChannel *wire;
    std::shared_ptr<Session> s;
    std::unique_ptr<Buffer> a, b;
    Fixture()
    {
        auto channel = std::make_unique<HostChannel>(e);
        wire = channel.get();
        CHECK(!Session::open(std::move(channel), s));
    }
    void twoBuffers()
    {
        CHECK(!s->newBuffer(8196, a) && !s->newBuffer(8200, b));
        std::memset(a->contents(), 0x45, a->length());
        std::memset(b->contents(), 0x97, b->length());
    }
    void finish()
    {
        a.reset(); b.reset();
        CHECK(!s->close() && !s->close());
        CHECK(e.closes == 1 && e.queueCloses == 1 && !e.abandoned);
        CHECK(e.frees == e.allocations && e.maps == e.unmaps);
        CHECK(s->newBuffer(1, a) == kIOReturnNotOpen);
    }
};

static void negotiate()
{
    for (unsigned scenario = 0; scenario < 13; ++scenario) {
        Events e;
        auto w = std::make_unique<HostChannel>(e);
        switch (scenario) {
        case 0: w->params.flags &= ~NativeAdrenoParamsOwnedCoherent; break;
        case 1: w->params.input_bits = 38; break;
        case 2: w->params.output_bits = 35; break;
        case 3: w->device.chip_id = 0x44050a01; break;
        case 4: w->device.flags = 0; break;
        case 5: w->device.reserved = 1; break;
        case 6: w->device.va_size = UINT64_MAX - 4095; break;
        case 7: w->device.va_start++; break;
        case 8: w->device.va_start = 0; break;
        case 9: w->params.max_bo_bytes = 4095; break;
        case 10: w->failMethod = NativeAdrenoMethodGetDeviceInfo; break;
        case 11: w->failMethod = NativeAdrenoMethodCreateQueue; break;
        case 12: w->failMethod = NativeAdrenoMethodGetStatus; break;
        }
        std::shared_ptr<Session> s;
        CHECK(Session::open(std::move(w), s) == (scenario < 10 ? kIOReturnUnsupported : kIOReturnIOError));
        CHECK(!s && e.closes == 1 && !e.allocations && !e.queueCloses);
    }
}

static void transfer()
{
    Fixture f, foreign;
    f.twoBuffers(); foreign.twoBuffers();
    auto &s = f.s;
    CHECK(s->info().va_start == 0x200000000 && s->maxBufferLength() == (1 << 20));
    CHECK(s->close() == kIOReturnBusy);
    auto *from = static_cast<uint8_t *>(f.a->contents());
    auto *to = static_cast<uint8_t *>(f.b->contents());
    for (size_t i = 0; i < f.a->length(); ++i) from[i] = uint8_t(i * 17 ^ (i >> 8));
    Completion r{};
    constexpr uint64_t deadline = 1000000000;
    Copy list[] = {{f.a.get(), 0, f.b.get(), 4, 8192}, {f.b.get(), 12, f.a.get(), 0, 32}};
    CHECK(!s->execute(list, 2, deadline, r) && r.retired && r.fence == 1);
    for (size_t i = 0; i < f.b->length(); ++i) {
        const size_t x = i - 4;
        CHECK(to[i] == ((i < 4 || i >= 8196) ? 0x97 : uint8_t(x * 17 ^ (x >> 8))));
    }
    CHECK(!std::memcmp(from, to + 12, 32));
    // All copies validate before any submission, including the logical tail.
    const Copy invalid[] = {{nullptr, 0, f.a.get(), 0, 4},
        {f.a.get(), UINT64_MAX, f.b.get(), 0, 4},
        {f.a.get(), 0, f.b.get(), 0, UINT64_MAX},
        {f.a.get(), 8192, f.b.get(), 0, 8},
        {f.a.get(), 0, f.b.get(), 8200, 4},
        {f.a.get(), 0, f.a.get(), 4, 8},
        {f.a.get(), 0, foreign.a.get(), 0, 8},
        {f.a.get(), 0, f.b.get(), 0, 0}};
    for (const auto &bad : invalid) {
        list[1] = bad;
        CHECK(s->execute(list, 2, deadline, r) == kIOReturnBadArgument && !r.fence && !r.retired);
    }
    list[1] = {f.b.get(), 1, f.a.get(), 0, 4};
    CHECK(s->execute(list, 2, deadline, r) == kIOReturnUnsupported && !r.retired);
    CHECK(s->execute(list, 1, 999, r) == kIOReturnBadArgument);
    CHECK(s->execute(list, 1, UINT64_MAX, r) == kIOReturnBadArgument);
    CHECK(f.e.submissions == 1 && f.e.waits == 1);
    std::vector<Copy> big(147, {f.a.get(), 0, f.b.get(), 0, 4});
    CHECK(!s->execute(big.data(), big.size(), deadline, r) && r.retired && f.e.allocations == 4);
    // Independent callers use the same queue and command allocation.
    std::vector<std::thread> threads;
    for (unsigned j = 0; j < 4; ++j) {
        threads.emplace_back([&] {
            Completion done;
            for (unsigned k = 0; k < 128; ++k)
                CHECK(!s->execute(list, 1, deadline, done) && done.retired);
        });
    }
    for (auto &t : threads) t.join();
    CHECK(f.e.submissions == 514 && f.e.waits == 514 && f.e.allocations == 4);
    f.finish(); foreign.finish();
}

static void batchRecording()
{
    Fixture f;
    f.twoBuffers();
    auto &s = *f.s;
    Completion done{1, 2, 3, true};
    Copy copy{f.a.get(),0,f.b.get(),0,4};
    Session::Batch empty(s);
    CHECK(empty.execute(1000000,done)==kIOReturnBadArgument && !done.retired && !done.fence);
    Session::Batch invalid(s);
    CHECK(!invalid.blit(&copy,1));
    CHECK(invalid.blit(nullptr,1)==kIOReturnBadArgument);
    CHECK(invalid.execute(1000000,done)==kIOReturnBadArgument && !done.retired && !done.fence);
    Session::Batch shortWait(s);
    CHECK(!shortWait.blit(&copy,1));
    CHECK(shortWait.execute(999,done)==kIOReturnBadArgument && !done.retired && !done.fence);
    CHECK(!f.e.submissions && f.e.allocations==2);
    Session::Batch once(s);
    CHECK(!once.blit(&copy,1));
    copy.destinationOffset = UINT64_MAX;
    CHECK(!once.execute(1000000,done) && done.retired && done.fence==1);
    CHECK(!std::memcmp(f.a->contents(),f.b->contents(),4));
    CHECK(once.execute(1000000,done)==kIOReturnNotPermitted && !done.retired && !done.fence);
    CHECK(f.e.submissions==1 && f.e.waits==1 && f.e.allocations==3 && f.e.frees==1);
    f.finish();
}

static void resources()
{
    Fixture f;
    auto &s = f.s;
    CHECK(s->newBuffer(0, f.a) == kIOReturnBadArgument);
    CHECK(s->newBuffer(UINT64_MAX, f.a) == kIOReturnBadArgument);
    for (auto method : {NativeAdrenoMethodBoAlloc, NativeAdrenoMethodBoMap, NativeAdrenoMethodBoCpuMap}) {
        f.wire->failMethod = method;
        CHECK(s->newBuffer(4, f.a) == kIOReturnIOError && !f.a && f.wire->bos.empty());
    }
    f.wire->failMethod = 0;
    f.wire->failMap = true;
    CHECK(s->newBuffer(1, f.a) == kIOReturnNoMemory && !f.a && f.wire->bos.empty());
    f.wire->failMap = false;
    for (bool *flag : {&f.wire->wrongVA, &f.wire->wrongSize}) {
        *flag = true;
        Session::AllocDetail detail{};
        CHECK(s->newBuffer(1, f.a, &detail) == kIOReturnBadMessageID && !f.a && f.wire->bos.empty());
        CHECK(detail.error == kIOReturnBadMessageID && !detail.cleanup && detail.stage &&
              !std::strcmp(detail.stage, f.wire->wrongVA ? "map-va-mismatch" : "channel-len-mismatch"));
        *flag = false;
    }
    CHECK(!s->newBuffer(1 << 20, f.a));
    auto va = f.e.lastVA;
    CHECK(!s->newBuffer(1 << 20, f.b));
    std::unique_ptr<Buffer> extra;
    CHECK(s->newBuffer(1, extra) == kIOReturnNoSpace && !extra);
    f.a.reset();
    CHECK(!s->newBuffer(10, f.a) && f.e.lastVA == va);
    f.finish();
}

static void completionFailures()
{
    for (unsigned scenario = 0; scenario < 7; ++scenario) {
        Fixture f;
        f.twoBuffers();
        uint64_t timeout = 1000000000;
        IOReturn expected = kIOReturnIOError;
        switch (scenario) {
        case 0: timeout = 1000; expected = kIOReturnTimeout; break;
        case 1: f.wire->zeroFence = true; expected = kIOReturnBadMessageID; break;
        case 2: f.wire->faultOnWait = true; expected = kIOReturnAborted; break;
        case 3: f.wire->suspendOnWait = true; expected = kIOReturnAborted; break;
        case 4: ++f.wire->suspends; expected = kIOReturnAborted; break;
        case 5: f.wire->failMethod = NativeAdrenoMethodSubmit; break;
        case 6: f.wire->failMethod = NativeAdrenoMethodWaitFence; break;
        }
        Completion r;
        Copy c{f.a.get(), 0, f.b.get(), 0, 4};
        CHECK(f.s->execute(&c, 1, timeout, r) == expected && !r.retired);
        const auto submissions = f.e.submissions;
        CHECK(f.s->execute(&c, 1, timeout, r) == expected && !r.retired);
        CHECK(submissions == f.e.submissions);
        f.a.reset(); f.b.reset();
        CHECK(f.s->newBuffer(4, f.a) == expected);
        CHECK(f.s->close() == expected && !f.e.queueCloses && !f.e.frees);
        CHECK(f.e.maps == f.e.unmaps && f.e.closes == 1 && f.e.abandoned == 3);
    }
    Fixture f;
    f.twoBuffers();
    f.wire->failUnmap = true;
    f.a.reset();
    CHECK(f.s->newBuffer(4, f.a) == kIOReturnIOError && !f.e.frees);
    f.wire->failUnmap = false;
    f.b.reset();
    CHECK(f.s->close() == kIOReturnIOError && f.e.abandoned == 2);
}

static void allocationMismatches()
{
    struct FaultChannel final : Channel {
        HostChannel host;
        void *aliasAddress = nullptr;
        bool unalignedAddress = false;
        bool badCpuLen = false;
        bool scribbleOnMapFail = false;
        explicit FaultChannel(Events &e) : host(e) {}
        uint64_t registryID() const override { return host.registryID(); }
        IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t m) override
        {
            const auto status = host.call(method, in, n, out, m);
            if (!status && method == NativeAdrenoMethodBoCpuMap && badCpuLen) {
                NativeAdrenoAbiBoCpuMapReply reply{};
                std::memcpy(&reply, out, sizeof(reply));
                reply.bytes -= 4096;
                std::memcpy(out, &reply, sizeof(reply));
            }
            return status;
        }
        IOReturn map(uint32_t token, void **address, uint64_t *bytes) override
        {
            if (scribbleOnMapFail) {
                *address = reinterpret_cast<void *>(uintptr_t(0xdead0000));
                return kIOReturnNoMemory;
            }
            const auto status = host.map(token, address, bytes);
            if (status) return status;
            if (aliasAddress) *address = aliasAddress;
            else if (unalignedAddress) *address = static_cast<uint8_t *>(*address) + 64;
            return kIOReturnSuccess;
        }
        IOReturn unmap(uint32_t token, void *address) override
        {
            auto &b = host.bo(token);
            if (aliasAddress && address == aliasAddress) {
                CHECK(b.mapped && b.leased);
                b.mapped = false;
                ++host.events.unmaps;
                return kIOReturnSuccess;
            }
            if (unalignedAddress && address == static_cast<uint8_t *>(b.data) + 64) {
                CHECK(b.mapped && b.leased);
                b.mapped = false;
                ++host.events.unmaps;
                return kIOReturnSuccess;
            }
            return host.unmap(token, address);
        }
        IOReturn close() override { return host.close(); }
    };

    Events e;
    auto ch = std::make_unique<FaultChannel>(e);
    auto *fault = ch.get();
    std::shared_ptr<Session> s;
    CHECK(!Session::open(std::move(ch), s));
    std::unique_ptr<Buffer> first, bad, second;
    CHECK(!s->newBuffer(4096, first));
    const auto baseAllocated = s->allocatedSize();
    const auto baseBos = fault->host.bos.size();

    fault->aliasAddress = first->contents();
    Session::AllocDetail detail{};
    CHECK(s->newBuffer(4096, bad, &detail) == kIOReturnBadMessageID && !bad);
    CHECK(detail.error == kIOReturnBadMessageID && !detail.cleanup && detail.stage &&
          !std::strcmp(detail.stage, "index-view"));
    CHECK(s->allocatedSize() == baseAllocated && fault->host.bos.size() == baseBos);
    fault->aliasAddress = nullptr;

    fault->unalignedAddress = true;
    detail = {};
    CHECK(s->newBuffer(4096, bad, &detail) == kIOReturnBadMessageID && !bad);
    CHECK(detail.error == kIOReturnBadMessageID && !detail.cleanup && detail.stage &&
          !std::strcmp(detail.stage, "channel-addr-bad"));
    CHECK(s->allocatedSize() == baseAllocated && fault->host.bos.size() == baseBos);
    fault->unalignedAddress = false;

    fault->badCpuLen = true;
    detail = {};
    CHECK(s->newBuffer(4096, bad, &detail) == kIOReturnBadMessageID && !bad);
    CHECK(detail.error == kIOReturnBadMessageID && !detail.cleanup && detail.stage &&
          !std::strcmp(detail.stage, "cpu-len-mismatch"));
    CHECK(s->allocatedSize() == baseAllocated && fault->host.bos.size() == baseBos);
    fault->badCpuLen = false;

    fault->scribbleOnMapFail = true;
    detail = {};
    CHECK(s->newBuffer(4096, bad, &detail) == kIOReturnNoMemory && !bad);
    CHECK(detail.error == kIOReturnNoMemory && !detail.cleanup && detail.stage &&
          !std::strcmp(detail.stage, "channel-map"));
    CHECK(s->allocatedSize() == baseAllocated && fault->host.bos.size() == baseBos);
    fault->scribbleOnMapFail = false;

    CHECK(!s->newBuffer(4096, second));
    std::memset(first->contents(), 0x5a, 64);
    std::memset(second->contents(), 0, 64);
    Copy copy{first.get(), 0, second.get(), 0, 64};
    Completion done{};
    CHECK(!s->execute(&copy, 1, 1000000000ULL, done) && done.retired && done.fence == 1);
    CHECK(!std::memcmp(first->contents(), second->contents(), 64));
    first.reset();
    second.reset();
    CHECK(!s->close() && e.frees == e.allocations && e.maps == e.unmaps && !e.abandoned);
}

static void submissionHistory()
{
    using Trace=NativeSubmissionTrace<Session::flightLimit, NativeAdrenoAbiMaxBuffers>;
    Trace window;
    NativeIBTrace ib{};
    ib.engine=4; ib.mode=2; ib.count=68; ib.bytes=544; ib.childOffset=0x13c0;
    ib.childBytes=65536; ib.read=1; ib.fetch=0; ib.colors=ib.samples=1;
    auto copy=[&](size_t) { return ib; };
    window.accept(1369,0,1,1,copy);
    window.retire(1369);
    window.accept(1370,0,2,1,copy);
    ib.first=68; ib.count=1; ib.fetch=1;
    window.accept(1371,1,2,128,[&](size_t i) { auto b=ib; b.first+=i; return b; });
    window.accept(0,0,1,1,copy);
    window.accept(1372,0,1,129,copy);
    unsigned active=0;
    window.pending([&](const auto &job) {
        ++active;
        CHECK(job.fence==1370 || job.fence==1371);
        if (job.fence==1370) {
            CHECK(!job.segment && job.segments==2 && job.count==1);
            CHECK(job.ibs[0].count==68 && job.ibs[0].read==1 && !job.ibs[0].fetch);
            CHECK(job.ibs[0].childOffset==0x13c0 && job.ibs[0].childBytes==65536);
        } else {
            CHECK(job.segment==1 && job.count==128 && job.ibs[127].first==195 && job.ibs[127].fetch==1);
        }
    });
    CHECK(active==2);
    window.retire(1371);
    window.retire(1370);
    for (auto fence:{UINT32_MAX,1u,2u}) window.accept(fence,0,1,1,copy);
    window.accept(3,0,1,1,copy); // No live record may be evicted.
    active=0;
    window.pending([&](const auto &job) {
        CHECK(job.fence!=3 && job.count==1 && job.ibs[0].first==68);
        ++active;
    });
    CHECK(active==Session::flightLimit);
}

static void submissionRanges()
{
    using Kind = NativeFaultRanges::Kind;
    NativeSubmissionTrace<2,2> history;
    NativeIBTrace group{};
    group.engine=4; group.first=9; group.count=3; group.colors=3;
    group.flags=NativeIBTrace::Indexed | NativeIBTrace::Vsc;
    group.childOffset=0x2200; group.childBytes=1692; group.bytes=4756;
    auto *prefix=history.accept(3340,0,2,1,[&](size_t){return group;});
    auto *job=history.accept(3341,1,2,2,[&](size_t i){
        NativeIBTrace barrier{};
        barrier.count=0;
        return i ? group : barrier;
    });
    CHECK(prefix && job && !history.accept(3342,0,1,1,[&](size_t){return group;}));
    // The root and FAR are from boot179. BO positions below are synthetic.
    constexpr uint64_t root=0x1012c4000ull, far=0x10510a000ull;
    NativeFaultRanges pass;
    pass.add(root,Kind::Color,2,0,far-8192,8192,8000);
    pass.add(root,Kind::GpuRead,1,2,root-4096,4096,256);
    pass.add(root,Kind::Vsc,0,0,far,0xa2000,0xa1000);
    pass.add(root,Kind::Commands,0,0,root,16384,4700);
    job->attach(9,pass);
    CHECK(!prefix->ranges.count && job->ranges.count==4 && !job->ranges.truncated);
    const auto &r=job->ranges.entries;
    CHECK(r[0].ib==1 && r[0].kind==Kind::Color && r[0].slot==2 && r[0].logical==8000);
    CHECK(int64_t(root)+r[0].delta+int64_t(r[0].mapped)==int64_t(far));
    CHECK(r[1].delta==-4096 && r[1].draw==2 && r[1].logical==256 && r[1].ib==1);
    CHECK(int64_t(root)+r[2].delta==int64_t(far) && r[2].kind==Kind::Vsc);
    CHECK(r[3].delta==0 && r[3].mapped==16384 && r[3].logical==group.bytes && r[3].ib==1);
    prefix->attach(8,pass);
    CHECK(prefix->ranges.truncated && !prefix->ranges.count);
    for (size_t i=0; i<r.size(); ++i) pass.add(root,Kind::Texture,0,1,far,4096,64);
    CHECK(pass.truncated && pass.count==r.size());
    job->attach(9,pass);
    CHECK(job->ranges.truncated && job->ranges.count==r.size() && r[0].kind==Kind::Color);
    history.retire(3341);
    auto *next=history.accept(3342,0,1,1,[&](size_t){return group;});
    CHECK(next && !next->ranges.count && !next->ranges.truncated);
    NativeFaultRanges invalid;
    invalid.add(root,Kind::Vsc,0,0,(1ull<<39)-4096,8192,0);
    CHECK(invalid.truncated && !invalid.count);

    // boot180 fence 4419. The ranges are synthetic, the group boundaries are measured.
    constexpr uint16_t boundaries[]={0,49,50,51,54,55,57,84,85,86,88,110};
    NativeSubmissionTrace<1,11> direct;
    auto *frame=direct.accept(4419,0,1,11,[&](size_t i) {
        NativeIBTrace b{};
        b.first=boundaries[i]; b.count=boundaries[i+1]-b.first;
        b.colors=3; b.flags=NativeIBTrace::Indexed;
        b.childOffset=(i==0 || i==6 || i==10) ? 7360 : 5696;
        return b;
    });
    CHECK(frame);
    unsigned visited=0;
    frame->indexed([&](uint8_t ib,const NativeIBTrace &b,size_t end) {
        CHECK(ib==visited++ && b.first==boundaries[ib] && end>=frame->ranges.count+5);
        const auto base=0x100197000ull+ib*65536;
        for (unsigned slot=0; slot<3; ++slot)
            frame->ranges.add(base,Kind::Color,slot,0,far+slot*8192,8192,8192,ib);
        frame->ranges.add(base,Kind::Index,1,b.count-1,base-4096,4096,256,ib);
        while (frame->ranges.count<end)
            frame->ranges.add(base,Kind::GpuRead,0,b.count-1,base+4096,4096,256,ib);
    });
    CHECK(visited==11 && frame->ranges.count==64 && !frame->ranges.truncated);
    const auto &tail=frame->ranges.entries.back();
    CHECK(tail.ib==10 && tail.draw==21 && frame->ibs[10].childOffset==7360);
    frame->indexed([](uint8_t,const NativeIBTrace &,size_t){ CHECK(false); });
    CHECK(frame->ranges.truncated);
    direct.retire(4419);
    auto *mixed=direct.accept(4420,1,2,3,[&](size_t i){
        auto b=group;
        if (!i) b.count=0;
        if (i==2) { b.first=12; b.flags=NativeIBTrace::Indexed; }
        return b;
    });
    CHECK(mixed && !mixed->ranges.count && !mixed->ranges.truncated);
    NativeFaultRanges vsc;
    vsc.add(root,Kind::Vsc,0,0,far,4096,4096);
    mixed->attach(9,vsc);
    mixed->indexed([&](uint8_t ib,const NativeIBTrace &b,size_t end){
        CHECK(ib==2 && b.first==12 && end==64);
        mixed->ranges.add(root,Kind::Index,0,0,root-4096,4096,1024,ib);
    });
    CHECK(mixed->ranges.count==2 && mixed->ranges.entries[0].ib==1 && mixed->ranges.entries[1].ib==2);
}

static void transientPool()
{
    struct PooledChannel final : Channel {
        HostChannel host;
        bool pool = true;
        explicit PooledChannel(Events &e) : host(e)
        {
            host.allowBatch = true;
            host.device.va_size = 1u << 20;
            host.params.max_bo_bytes = 1u << 20;
        }
        bool poolTransientBOs() const override { return pool; }
        IOReturn call(uint32_t m, const void *i, size_t n, void *o, size_t b) override
        {
            return host.call(m, i, n, o, b);
        }
        IOReturn map(uint32_t t, void **a, uint64_t *b) override { return host.map(t, a, b); }
        IOReturn unmap(uint32_t t, void *a) override { return host.unmap(t, a); }
        IOReturn close() override { return host.close(); }
    };

    // 1. Reuse across 4 KiB / 16 KiB / 64 KiB buckets, zero-fill on reuse, trim & clean close.
    {
        Events e;
        auto ch = std::make_unique<PooledChannel>(e);
        auto *wire = ch.get();
        std::shared_ptr<Session> s;
        CHECK(!Session::open(std::move(ch), s));
        std::unique_ptr<Buffer> src, dst;
        CHECK(!s->newBuffer(4096, src) && !s->newBuffer(4096, dst));
        std::memset(src->contents(), 0x42, 4096);
        std::memset(dst->contents(), 0, 4096);

        // Build copy counts that land in the 4 KiB, 16 KiB, 64 KiB, 256 KiB, and 512 KiB transient buckets.
        // Each Copy encodes blit::wordsPerCopy (7) 32-bit words (28 bytes).
        const struct { size_t copies; uint64_t bucketBytes; } cases[] = {
            {1, 4096}, {200, 16384}, {700, 65536}, {2500, 262144}, {10000, 524288}
        };
        for (const auto &[copies, bucketBytes] : cases) {
            std::vector<Copy> list(copies, Copy{src.get(), 0, dst.get(), 0, 4});
            const auto allocsBefore = e.allocations, freesBefore = e.frees;
            const auto mapsBefore = e.maps, unmapsBefore = e.unmaps;
            Completion done{};
            {
                Session::Batch batch(*s);
                CHECK(!batch.blit(list.data(), list.size()));
                CHECK(!batch.execute(1000000000ULL, done) && done.retired);
            }
            // First run allocates 1 bucketed IB BO and returns it to the pool (0 frees).
            CHECK(e.allocations == allocsBefore + 1 && e.frees == freesBefore);
            CHECK(e.maps == mapsBefore + 1 && e.unmaps == unmapsBefore);

            // Poison the idle pooled IB BO and verify reuse zeroes only requested bytes
            // (not the unused bucket tail) while executing cleanly.
            uint64_t pooledHandle = 0;
            const size_t ibBytes = copies * sm8850gpu::blit::wordsPerCopy * sizeof(uint32_t);
            for (auto &[h, b] : wire->host.bos) {
                if (b.permissions == 1 && b.mapped && b.bytes == bucketBytes) {
                    pooledHandle = h;
                    auto *tail = static_cast<uint8_t *>(b.data) + b.bytes - 64;
                    std::memset(tail, 0xee, 64);
                }
            }
            CHECK(pooledHandle != 0);

            for (unsigned repeat = 0; repeat < 4; ++repeat) {
                Session::Batch batch(*s);
                CHECK(!batch.blit(list.data(), list.size()));
                CHECK(!batch.execute(1000000000ULL, done) && done.retired);
            }
            // Steady-state repeats perform ZERO alloc/free/map/unmap calls.
            CHECK(e.allocations == allocsBefore + 1 && e.frees == freesBefore);
            CHECK(e.maps == mapsBefore + 1 && e.unmaps == unmapsBefore);
            const auto &reused = wire->host.bo(pooledHandle);
            const auto *tail = static_cast<const uint8_t *>(reused.data) + reused.bytes - 64;
            if (ibBytes + 64 <= reused.bytes) {
                for (unsigned j = 0; j < 64; ++j) CHECK(tail[j] == 0xee);
            }
        }
        CHECK(static_cast<const uint8_t *>(dst->contents())[0] == 0x42);

        // trimScanoutPages() immediately drains all idle pooled BOs.
        const auto liveBeforeTrim = s->allocatedSize();
        CHECK(liveBeforeTrim > src->allocatedSize() + dst->allocatedSize());
        s->trimScanoutPages();
        CHECK(s->allocatedSize() == src->allocatedSize() + dst->allocatedSize());

        // Subsequent submits allocate fresh and re-pool cleanly.
        Copy c{src.get(), 0, dst.get(), 0, 4};
        Completion done{};
        const auto afterTrimAllocs = e.allocations, afterTrimFrees = e.frees;
        for (unsigned r = 0; r < 3; ++r) {
            Session::Batch batch(*s);
            CHECK(!batch.blit(&c, 1));
            CHECK(!batch.execute(1000000000ULL, done) && done.retired);
        }
        CHECK(e.allocations == afterTrimAllocs + 1 && e.frees == afterTrimFrees);

        // VA pressure drains the transient pool automatically to satisfy a large allocation.
        const uint64_t avail = wire->host.device.va_size - (src->allocatedSize() + dst->allocatedSize());
        std::unique_ptr<Buffer> big;
        CHECK(!s->newBuffer(avail, big));
        CHECK(big && e.frees == afterTrimFrees + 1);
        big.reset();
        src.reset();
        dst.reset();
        CHECK(!s->close() && !s->allocatedSize());
        CHECK(e.frees == e.allocations && e.maps == e.unmaps && !e.abandoned);
    }

    // 2. Fault quarantine: failed submission never returns its BO to the pool.
    {
        Events e;
        auto ch = std::make_unique<PooledChannel>(e);
        auto *wire = ch.get();
        std::shared_ptr<Session> s;
        CHECK(!Session::open(std::move(ch), s));
        std::unique_ptr<Buffer> src, dst;
        CHECK(!s->newBuffer(4096, src) && !s->newBuffer(4096, dst));
        Copy c{src.get(), 0, dst.get(), 0, 4};
        wire->host.faultOnWait = true;
        Completion done{};
        {
            Session::Batch batch(*s);
            CHECK(!batch.blit(&c, 1));
            CHECK(batch.execute(1000000000ULL, done) == kIOReturnAborted && !done.retired);
        }
        src.reset();
        dst.reset();
        CHECK(s->close() == kIOReturnAborted && !s->allocatedSize() && e.maps == e.unmaps);
    }
    std::puts("PASS: transient BO pool (4K..512K reuse, requested-bytes zero-fill, trim, VA pressure drain, fault quarantine)");
}

static void sharedStatusPageAndBufferPool()
{
    struct FifoStatusChannel final : Channel {
        std::mutex mu;
        std::condition_variable cv;
        Events events;
        HostChannel host{events};
        alignas(4096) uint8_t statusMem[4096]{};
        NativeAdrenoSharedStatus *status = reinterpret_cast<NativeAdrenoSharedStatus *>(statusMem);
        bool statusMapped = false;
        unsigned statusCalls = 0;
        unsigned waitCalls = 0;
        unsigned maxInFlight = 0;
        unsigned activeWaiters = 0;
        unsigned maxConcurrentWaiters = 0;
        bool blockWaits = false;
        unsigned failSubmitCountdown = 0;
        uint64_t abortedFence = 0;
        bool abortOnEarlierFree = false;
        bool poolTransient = true;
        bool faultAfterStatus = false;
        uint32_t retiredUpTo = 0;
        uint32_t curFaultEpoch = 0;
        std::vector<uint64_t> pendingFences;
        std::vector<NativeAdrenoAbiSubmit> pendingSubmits;

        FifoStatusChannel()
        {
            host.allowBatch = true;
            host.allowPrivateBuffers = true;
            host.params.flags |= NativeAdrenoParamsStatusPage;
            host.device.va_size = 64u << 20;
            host.params.max_bo_bytes = 16u << 20;
            status->magic = NativeAdrenoStatusPageMagic;
            status->version = NativeAdrenoStatusPageVer;
        }
        void publish(uint32_t submitted, uint32_t retired, uint32_t flags = NativeAdrenoStatusIrqRetire,
                     uint32_t faultEpoch = UINT32_MAX, uint32_t suspends = 0, uint32_t recEpoch = 0)
        {
            if (faultEpoch != UINT32_MAX) curFaultEpoch = faultEpoch;
            const uint32_t s = __atomic_load_n(&status->seq, __ATOMIC_RELAXED);
            __atomic_store_n(&status->seq, s + 1u, __ATOMIC_RELAXED);
            __atomic_thread_fence(__ATOMIC_RELEASE);
            __atomic_store_n(&status->flags, flags, __ATOMIC_RELAXED);
            __atomic_store_n(&status->submitted, submitted, __ATOMIC_RELAXED);
            __atomic_store_n(&status->global_retired, retired, __ATOMIC_RELAXED);
            __atomic_store_n(&status->ring_retired[0], retired, __ATOMIC_RELAXED);
            __atomic_store_n(&status->ring_retired[1], retired, __ATOMIC_RELAXED);
            __atomic_store_n(&status->fault_epoch, curFaultEpoch, __ATOMIC_RELAXED);
            __atomic_store_n(&status->suspends, suspends, __ATOMIC_RELAXED);
            __atomic_store_n(&status->recovery_epoch, recEpoch, __ATOMIC_RELAXED);
            __atomic_store_n(&status->seq, s + 2u, __ATOMIC_RELEASE);
        }
        void completeUpTo(uint32_t fence)
        {
            std::lock_guard<std::mutex> guard(mu);
            while (!pendingFences.empty() &&
                   int32_t(fence - uint32_t(pendingFences.front())) >= 0) {
                const auto &sub = pendingSubmits.front();
                for (unsigned i = 0; i < sub.buffer_count; ++i)
                    host.replay(sub.buffers[i]);
                retiredUpTo = uint32_t(pendingFences.front());
                pendingFences.erase(pendingFences.begin());
                pendingSubmits.erase(pendingSubmits.begin());
            }
            publish(uint32_t(events.submissions), retiredUpTo);
            cv.notify_all();
        }
        bool concurrentWait() const override { return true; }
        bool poolTransientBOs() const override { return poolTransient; }
        bool hardwareFifo() const override { return true; }
        bool poolOwnedBuffers() const override { return true; }
        size_t flightWindow() const override { return Session::maxFlightLimit; }
        IOReturn map(uint32_t token, void **address, uint64_t *bytes) override
        {
            std::lock_guard<std::mutex> guard(mu);
            if (token == NativeAdrenoStatusPageType) {
                CHECK(!statusMapped);
                statusMapped = true;
                *address = statusMem;
                *bytes = sizeof(statusMem);
                return kIOReturnSuccess;
            }
            return host.map(token, address, bytes);
        }
        IOReturn unmap(uint32_t token, void *address) override
        {
            std::lock_guard<std::mutex> guard(mu);
            if (token == NativeAdrenoStatusPageType) {
                CHECK(statusMapped && address == statusMem);
                statusMapped = false;
                return kIOReturnSuccess;
            }
            return host.unmap(token, address);
        }
        IOReturn close() override
        {
            std::lock_guard<std::mutex> guard(mu);
            CHECK(!statusMapped && !activeWaiters);
            return host.close();
        }
        IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t m) override
        {
            std::unique_lock<std::mutex> guard(mu);
            if (method == NativeAdrenoMethodGetStatus) {
                ++statusCalls;
                const auto error = host.call(method, in, n, out, m);
                if (std::exchange(faultAfterStatus, false)) {
                    ++host.faults;
                    publish(events.submissions, retiredUpTo, NativeAdrenoStatusIrqRetire, curFaultEpoch + 1);
                }
                return error;
            }
            if (method == NativeAdrenoMethodSubmit && failSubmitCountdown && --failSubmitCountdown == 0) {
                CHECK(out && m == sizeof(NativeAdrenoAbiSubmitReply));
                static_cast<NativeAdrenoAbiSubmitReply *>(out)->fence = 0;
                return kIOReturnUnsupported;
            }
            if (method == NativeAdrenoMethodWaitFence) {
                NativeAdrenoAbiWaitFence wf{};
                CHECK(in && n == sizeof(wf) && !out && !m);
                std::memcpy(&wf, in, sizeof(wf));
                ++waitCalls;
                if (wf.fence == abortedFence) {
                    if (abortOnEarlierFree) {
                        ++activeWaiters;
                        cv.notify_all();
                        CHECK(cv.wait_for(guard, std::chrono::seconds(5), [&] {
                            return !abortOnEarlierFree;
                        }));
                        --activeWaiters;
                        return kIOReturnAborted;
                    }
                    CHECK(!pendingFences.empty() && pendingFences.front() == wf.fence);
                    pendingFences.erase(pendingFences.begin());
                    pendingSubmits.erase(pendingSubmits.begin());
                    abortedFence = 0;
                    return kIOReturnAborted;
                }
                ++activeWaiters;
                maxConcurrentWaiters = std::max(maxConcurrentWaiters, activeWaiters);
                cv.notify_all();
                if (blockWaits) {
                    CHECK(cv.wait_for(guard, std::chrono::seconds(5), [&] {
                        return !blockWaits || int32_t(retiredUpTo - uint32_t(wf.fence)) >= 0;
                    }));
                } else {
                    while (!pendingFences.empty() &&
                           int32_t(uint32_t(wf.fence) - uint32_t(pendingFences.front())) >= 0) {
                        const auto &sub = pendingSubmits.front();
                        for (unsigned i = 0; i < sub.buffer_count; ++i)
                            host.replay(sub.buffers[i]);
                        retiredUpTo = uint32_t(pendingFences.front());
                        pendingFences.erase(pendingFences.begin());
                        pendingSubmits.erase(pendingSubmits.begin());
                    }
                    publish(uint32_t(events.submissions), retiredUpTo);
                }
                --activeWaiters;
                return kIOReturnSuccess;
            }
            if (method == NativeAdrenoMethodBoFree && abortOnEarlierFree) {
                // The FIFO reader still holds the session lock after its
                // earlier receipt. Publish progress before the other waiter
                // can report that its own command was aborted.
                CHECK(pendingFences.size() == 1 && pendingFences.front() == abortedFence);
                retiredUpTo = uint32_t(abortedFence);
                pendingFences.clear();
                pendingSubmits.clear();
                publish(uint32_t(events.submissions), retiredUpTo);
                abortedFence = 0;
                abortOnEarlierFree = false;
                cv.notify_all();
            }
            const auto err = host.call(method, in, n, out, m);
            if (!err && method == NativeAdrenoMethodSubmit) {
                host.busy = false;
                const auto fence = static_cast<const NativeAdrenoAbiSubmitReply *>(out)->fence;
                pendingFences.push_back(fence);
                pendingSubmits.push_back(host.batch);
                maxInFlight = std::max(maxInFlight, unsigned(pendingFences.size()));
                publish(uint32_t(fence), retiredUpTo);
                cv.notify_all();
            }
            return err;
        }
    };

    // 1. Owned BO pool (Shared + PrivateBuffer): reuse, zero-init, trim, close.
    {
        auto ch = std::make_unique<FifoStatusChannel>();
        auto *wire = ch.get();
        std::shared_ptr<Session> s;
        CHECK(!Session::open(std::move(ch), s));
        CHECK(wire->statusMapped && wire->statusCalls == 1);

        for (uint64_t len : {100ULL, 8196ULL, 40000ULL, 100000ULL, 600000ULL}) {
            std::unique_ptr<Buffer> b1, b2;
            CHECK(!s->newBuffer(len, b1));
            std::memset(b1->contents(), 0xab, b1->length());
            const auto allocs = wire->events.allocations;
            const auto frees = wire->events.frees;
            b1.reset();
            CHECK(wire->events.frees == frees); // Parked in bufferPool_!
            CHECK(!s->newBuffer(len, b2));
            CHECK(wire->events.allocations == allocs && wire->events.frees == frees);
            CHECK(b2->length() == len);
            const auto *p = static_cast<const uint8_t *>(b2->contents());
            for (uint64_t i = 0; i < std::min<uint64_t>(len, 4096); ++i) CHECK(p[i] == 0);
            CHECK(p[len - 1] == 0);
            b2.reset();
        }
        // PrivateBuffer pooling + close busy check + clean drain.
        {
            std::unique_ptr<Buffer> pb1, pb2;
            CHECK(!s->newPrivateBuffer(12000, pb1));
            const auto allocs = wire->events.allocations, maps = wire->events.maps;
            CHECK(s->close() == kIOReturnBusy);
            pb1.reset();
            CHECK(!s->newPrivateBuffer(10000, pb2));
            CHECK(wire->events.allocations == allocs && wire->events.maps == maps);
            CHECK(s->close() == kIOReturnBusy);
            pb2.reset();
        }
        s->trimScanoutPages();
        CHECK(!s->allocatedSize());

        // 2. Shared status page skips WaitFence & GetStatus traps + 8-slot FIFO + async segments + concurrent per-ticket wait!
        std::unique_ptr<Buffer> a, b, c;
        CHECK(!s->newBuffer(64, a) && !s->newBuffer(64, b) && !s->newBuffer(64, c));
        std::memset(a->contents(), 0x5c, 64);
        wire->blockWaits = true;

        // Submit 8 dependent RAW/WAR/WAW flights without blocking on GPU FIFO!
        Session::Ticket tickets[8];
        for (unsigned i = 0; i < 8; ++i) {
            Session::Batch batch(*s);
            Copy cp{i == 0 ? a.get() : (i & 1) ? b.get() : c.get(), 0,
                    (i & 1) ? c.get() : b.get(), 0, 64};
            CHECK(!batch.blit(&cp, 1));
            CHECK(!batch.submit(1000000000ULL, tickets[i]));
        }
        CHECK(wire->maxInFlight == 8);
        CHECK(wire->statusCalls == 1); // ZERO GetStatus traps across 8 submits!

        // Two threads wait concurrently: t0 waits on ticket[0], t7 waits on ticket[7] (per-ticket unlocked waitFence!).
        std::thread t0([&] {
            Completion d{};
            CHECK(!s->retire(tickets[0], d) && d.retired && d.fence == 1);
        });
        std::thread t7([&] {
            Completion d{};
            CHECK(!s->retire(tickets[7], d) && d.retired && d.fence == 8);
        });
        {
            std::unique_lock<std::mutex> guard(wire->mu);
            CHECK(wire->cv.wait_for(guard, std::chrono::seconds(5), [&] {
                return wire->activeWaiters >= 2;
            }));
        }
        CHECK(wire->maxConcurrentWaiters >= 2);
        CHECK(s->close() == kIOReturnBusy); // activeWaits_ blocks close!

        // Complete all 8 fences -> status page advances -> remaining 6 tickets retire with ZERO WaitFence traps!
        const unsigned waitsBeforeComplete = wire->waitCalls;
        wire->completeUpTo(8);
        t0.join();
        t7.join();
        for (unsigned i = 1; i < 7; ++i) {
            Completion d{};
            CHECK(!s->retire(tickets[i], d) && d.retired);
        }
        CHECK(wire->waitCalls == waitsBeforeComplete);
        CHECK(wire->statusCalls == 1); // STILL zero extra GetStatus traps!
        CHECK(*static_cast<const uint8_t *>(b->contents()) == 0x5c);

        // 3. Multi-segment batch submits all segments asynchronously on hardwareFifo!
        {
            wire->maxInFlight = 0;
            Session::Batch multi(*s);
            Copy c1{a.get(), 0, b.get(), 0, 64};
            Copy c2{b.get(), 0, c.get(), 0, 64};
            Copy c3{c.get(), 0, b.get(), 0, 64};
            CHECK(!multi.blit(&c1, 1));
            multi.encoderBoundary();
            CHECK(!multi.blit(&c2, 1));
            multi.encoderBoundary();
            CHECK(!multi.blit(&c3, 1));
            Session::Ticket tk;
            CHECK(!multi.submit(1000000000ULL, tk));
            CHECK(wire->maxInFlight == 3); // All 3 segments queued asynchronously!
            const unsigned waitsBefore = wire->waitCalls;
            wire->completeUpTo(11);
            Completion d{};
            CHECK(!s->retire(tk, d) && d.retired && d.fence == 11);
            CHECK(wire->waitCalls == waitsBefore); // Retired via 'STAT' page with ZERO WaitFence!
            CHECK(*static_cast<const uint8_t *>(c->contents()) == 0x5c);
        }

        // 4. Other-VM fault_epoch bump falls through once & recovers fast path;
        //    multi-segment failure drains accepted prefix before releasing IBs!
        {
            wire->blockWaits = false;
            wire->publish(11, 11, NativeAdrenoStatusIrqRetire, 1, 0, 0);
            Session::Batch recoverBatch(*s);
            Copy c1{a.get(), 0, b.get(), 0, 64};
            Copy c2{b.get(), 0, c.get(), 0, 64};
            CHECK(!recoverBatch.blit(&c1, 1));
            recoverBatch.encoderBoundary();
            CHECK(!recoverBatch.blit(&c2, 1));
            Session::Ticket ok;
            CHECK(!recoverBatch.submit(1000000000ULL, ok));
            CHECK(wire->statusCalls == 2); // Fell through once on fault_epoch bump, refreshed epoch!
            Completion d{};
            CHECK(!s->retire(ok, d) && d.retired);
            CHECK(wire->statusCalls == 2); // Back on fast path!

            // Segment 0 succeeds asynchronously, segment 1 fails with non-poisoning kIOReturnUnsupported:
            // failPrefix must drain segment 0 before releasing its IB BOs!
            wire->failSubmitCountdown = 2;
            Session::Batch prefixFail(*s);
            CHECK(!prefixFail.blit(&c1, 1));
            prefixFail.encoderBoundary();
            CHECK(!prefixFail.blit(&c2, 1));
            Session::Ticket failed;
            CHECK(prefixFail.submit(1000000000ULL, failed) == kIOReturnUnsupported && !failed);
            CHECK(wire->pendingFences.empty()); // Segment 0 was drained before IB teardown!
        }

        // A recoverable abort of the first receipt fails the entire command
        // even when the final physical receipt retires successfully.
        {
            const uint32_t first = wire->events.submissions + 1;
            wire->abortedFence = first;
            Session::Batch multi(*s);
            const Copy c1{a.get(), 0, b.get(), 0, 64};
            const Copy c2{a.get(), 0, c.get(), 0, 64};
            CHECK(!multi.blit(&c1, 1));
            multi.encoderBoundary();
            CHECK(!multi.blit(&c2, 1));
            Session::Ticket tk;
            CHECK(!multi.submit(1000000000ULL, tk));
            // A CPU reader drives FIFO retirement starting from the prefix.
            Session::Batch read(*s);
            uint32_t value = 0;
            (void)read.readIndirect(b.get(), 0, value);
            Completion done{};
            CHECK(s->retire(tk, done) == kIOReturnAborted && !done.retired && done.fence == first + 1);
            CHECK(wire->pendingFences.empty() && wire->retiredUpTo == first + 1);
            CHECK(wire->statusCalls == 2);

            std::unique_ptr<Buffer> x, y;
            CHECK(!s->newBuffer(64, x) && !s->newBuffer(64, y));
            const Copy unrelated{x.get(), 0, y.get(), 0, 64};
            CHECK(!s->execute(&unrelated, 1, 1000000000ULL, done) && done.retired);
        }

        // 5. Poison bit on status page forces fallback to GetStatus + poisons on real fault!
        {
            ++wire->host.faults;
            wire->publish(uint32_t(wire->events.submissions), wire->retiredUpTo,
                          NativeAdrenoStatusPoisoned, 2, 0, 0);
            Session::Batch bad(*s);
            Copy c1{a.get(), 0, b.get(), 0, 64};
            CHECK(!bad.blit(&c1, 1));
            Session::Ticket tk;
            CHECK(bad.submit(1000000000ULL, tk) == kIOReturnAborted && !tk);
            CHECK(wire->statusCalls == 3);
        }

        a.reset(); b.reset(); c.reset();
        // FifoStatusChannel::close() asserts !statusMapped && !activeWaiters before destruction.
        CHECK(s->close() == kIOReturnAborted && !s->allocatedSize());
    }

    // A later ticket's unlocked wait must keep the right to report its
    // result once that same ticket becomes the head of the FIFO.
    {
        auto ch = std::make_unique<FifoStatusChannel>();
        auto *wire = ch.get();
        wire->poolTransient = false;
        std::shared_ptr<Session> s;
        CHECK(!Session::open(std::move(ch), s));
        std::unique_ptr<Buffer> a, b;
        CHECK(!s->newBuffer(64, a) && !s->newBuffer(64, b));
        const Copy copy{a.get(), 0, b.get(), 0, 64};
        Session::Ticket tickets[2];
        for (auto &ticket : tickets) {
            Session::Batch batch(*s);
            CHECK(!batch.blit(&copy, 1));
            CHECK(!batch.submit(1000000000ULL, ticket));
        }
        wire->abortedFence = 2;
        wire->abortOnEarlierFree = true;
        IOReturn laterError = kIOReturnSuccess;
        Completion later{};
        std::thread waiter([&] { laterError = s->retire(tickets[1], later); });
        {
            std::unique_lock<std::mutex> guard(wire->mu);
            CHECK(wire->cv.wait_for(guard, std::chrono::seconds(5), [&] {
                return wire->activeWaiters == 1;
            }));
        }
        Session::Batch reader(*s);
        uint32_t value = 0;
        (void)reader.readIndirect(b.get(), 0, value);
        waiter.join();
        CHECK(laterError == kIOReturnAborted && !later.retired && later.fence == 2);
        CHECK(wire->waitCalls == 2);
        Completion earlier{};
        CHECK(!s->retire(tickets[0], earlier) && earlier.retired && earlier.fence == 1);
        a.reset(); b.reset();
        CHECK(!s->close());
    }

    // A fault published just after the GetStatus reply must trigger a new
    // status trap on both initialization and recovery-epoch refresh.
    for (bool atOpen : {false, true}) {
        auto ch = std::make_unique<FifoStatusChannel>();
        auto *wire = ch.get();
        wire->faultAfterStatus = atOpen;
        std::shared_ptr<Session> s;
        CHECK(!Session::open(std::move(ch), s));
        if (!atOpen) {
            wire->publish(0, 0, NativeAdrenoStatusIrqRetire, 1);
            wire->faultAfterStatus = true;
        }
        std::unique_ptr<Buffer> a, b;
        CHECK(!s->newBuffer(64, a) && !s->newBuffer(64, b));
        const Copy copy{a.get(), 0, b.get(), 0, 64};
        Session::Batch batch(*s);
        CHECK(!batch.blit(&copy, 1));
        Session::Ticket tk;
        const auto submitted = batch.submit(1000000000ULL, tk);
        if (atOpen) {
            CHECK(submitted == kIOReturnAborted && !tk);
            CHECK(wire->statusCalls == 2);
        } else {
            CHECK(!submitted && tk);
            Completion done{};
            CHECK(s->retire(tk, done) == kIOReturnAborted && !done.retired);
            CHECK(wire->statusCalls == 3);
        }
        a.reset(); b.reset();
        CHECK(s->close() == kIOReturnAborted);
    }
    std::puts("PASS: shared status page ('STAT'), 8-slot FIFO, concurrent per-ticket wait, async segments, owned BO pool");
}

void boot123HotPaths()
{
    struct HotPathChannel final : Channel {
        Events events;
        HostChannel host;
        NativeAdrenoSharedStatus statusPage{};
        bool statusMapped = false;
        bool allowFlex = true;
        bool allowM19 = true;
        unsigned flexCalls = 0, m19Calls = 0, m5Calls = 0, waitCalls = 0, statusCalls = 0, prioCalls = 0;
        NativeAdrenoAbiPriority lastPrio{99, 99};
        uint32_t lastFlexSeq = 0;

        HotPathChannel() : host(events)
        {
            host.params.flags |= NativeAdrenoParamsStatusPage | NativeAdrenoParamsSubmitManifest |
                                 NativeAdrenoParamsSubmitManifestSeed | abi::ParamsSubmitManifestFlex;
            host.params.max_bo_bytes = 16u << 20;
            host.device.va_size = 64u << 20;
            host.allowBatch = true;
            host.allowPrivateBuffers = true;
            statusPage.magic = NativeAdrenoStatusPageMagic;
            statusPage.version = NativeAdrenoStatusPageVer;
            statusPage.flags = NativeAdrenoStatusIrqRetire | NativeAdrenoStatusPreemption;
        }
        bool concurrentWait() const override { return true; }
        bool poolTransientBOs() const override { return true; }
        bool hardwareFifo() const override { return true; }
        bool poolOwnedBuffers() const override { return true; }
        bool useStatusPage() const override { return true; }
        bool submitManifest() const override { return true; }
        bool supportsSetPriority() const override { return true; }
        size_t flightWindow() const override { return Session::maxFlightLimit; }

        void publish(uint32_t submitted, uint32_t globalRetired, uint32_t r0, uint32_t r1)
        {
            const uint32_t s = __atomic_load_n(&statusPage.seq, __ATOMIC_RELAXED);
            __atomic_store_n(&statusPage.seq, s + 1u, __ATOMIC_RELAXED);
            __atomic_thread_fence(__ATOMIC_RELEASE);
            statusPage.submitted = submitted;
            statusPage.global_retired = globalRetired;
            statusPage.ring_retired[0] = r0;
            statusPage.ring_retired[1] = r1;
            __atomic_store_n(&statusPage.seq, s + 2u, __ATOMIC_RELEASE);
        }
        IOReturn map(uint32_t token, void **address, uint64_t *bytes) override
        {
            if (token == NativeAdrenoStatusPageType) {
                CHECK(!statusMapped);
                statusMapped = true;
                *address = &statusPage;
                *bytes = 4096;
                return kIOReturnSuccess;
            }
            return host.map(token, address, bytes);
        }
        IOReturn unmap(uint32_t token, void *address) override
        {
            if (token == NativeAdrenoStatusPageType) {
                CHECK(statusMapped && address == &statusPage);
                statusMapped = false;
                return kIOReturnSuccess;
            }
            return host.unmap(token, address);
        }
        IOReturn close() override
        {
            CHECK(!statusMapped);
            return host.close();
        }
        IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t m) override
        {
            if (method == NativeAdrenoMethodGetStatus) {
                ++statusCalls;
                return host.call(method, in, n, out, m);
            }
            if (method == NativeAdrenoMethodSetPriority) {
                CHECK(in && n == sizeof(NativeAdrenoAbiPriority) && !out && !m);
                std::memcpy(&lastPrio, in, sizeof(lastPrio));
                ++prioCalls;
                return kIOReturnSuccess;
            }
            if (method == abi::MethodSubmitManifestFlex) {
                ++flexCalls;
                if (!allowFlex) return kIOReturnUnsupported;
                CHECK(in && n >= sizeof(abi::SubmitManifestFlexHdr) && n <= abi::MaxManifestFlexWireBytes);
                CHECK(out && m == sizeof(NativeAdrenoAbiSubmitReply));
                abi::SubmitManifestFlexHdr hdr{};
                std::memcpy(&hdr, in, sizeof(hdr));
                CHECK(hdr.buffer_count >= 1 && hdr.buffer_count <= abi::MaxManifestFlexBuffers);
                CHECK(hdr.access_count <= abi::MaxManifestFlexAccesses);
                CHECK(n == sizeof(hdr) + (hdr.buffer_count + hdr.access_count) * sizeof(NativeAdrenoAbiSubmitBuffer));
                CHECK((hdr.manifest_flags & (NativeAdrenoManifestFlagHasManifest | NativeAdrenoManifestFlagComplete)) ==
                      (NativeAdrenoManifestFlagHasManifest | NativeAdrenoManifestFlagComplete));
                CHECK(hdr.manifest_seq > lastFlexSeq);
                lastFlexSeq = uint32_t(hdr.manifest_seq);
                NativeAdrenoAbiSubmit legacy{};
                legacy.buffer_count = hdr.buffer_count;
                legacy.queue = hdr.queue;
                std::memcpy(legacy.buffers, static_cast<const uint8_t *>(in) + sizeof(hdr),
                            hdr.buffer_count * sizeof(NativeAdrenoAbiSubmitBuffer));
                const auto err = host.call(NativeAdrenoMethodSubmit, &legacy, sizeof(legacy), out, m);
                if (!err) {
                    for (uint32_t i = 0; i < legacy.buffer_count; ++i) host.replay(legacy.buffers[i]);
                    host.busy = false;
                    const uint32_t fence = uint32_t(static_cast<const NativeAdrenoAbiSubmitReply *>(out)->fence);
                    // Simulate Ring 0 completing `fence` while idle Ring 1 stays at older fence 1!
                    publish(fence, fence, fence, 1u);
                }
                return err;
            }
            if (method == NativeAdrenoMethodSubmitManifest) {
                ++m19Calls;
                if (!allowM19) return kIOReturnUnsupported;
                CHECK(in && n == sizeof(NativeAdrenoAbiSubmitManifest) && out && m == sizeof(NativeAdrenoAbiSubmitReply));
                NativeAdrenoAbiSubmitManifest req{};
                std::memcpy(&req, in, sizeof(req));
                const auto err = host.call(NativeAdrenoMethodSubmit, &req.base, sizeof(req.base), out, m);
                if (!err) {
                    for (uint32_t i = 0; i < req.base.buffer_count; ++i) host.replay(req.base.buffers[i]);
                    host.busy = false;
                    const uint32_t fence = uint32_t(static_cast<const NativeAdrenoAbiSubmitReply *>(out)->fence);
                    publish(fence, fence, fence, 1u);
                }
                return err;
            }
            if (method == NativeAdrenoMethodSubmit) {
                ++m5Calls;
                const auto err = host.call(method, in, n, out, m);
                if (!err) {
                    for (uint32_t i = 0; i < host.batch.buffer_count; ++i) host.replay(host.batch.buffers[i]);
                    host.busy = false;
                    const uint32_t fence = uint32_t(static_cast<const NativeAdrenoAbiSubmitReply *>(out)->fence);
                    publish(fence, fence, fence, 1u);
                }
                return err;
            }
            if (method == NativeAdrenoMethodWaitFence) {
                ++waitCalls;
                return host.call(method, in, n, out, m);
            }
            return host.call(method, in, n, out, m);
        }
    };

    // 1. Method 21 Flex + dual-ring statusPage fast path + priority band + 256 KiB Slab + PrivateImage pool + O(log N) VA.
    {
        auto ch = std::make_unique<HotPathChannel>();
        auto *wire = ch.get();
        std::shared_ptr<Session> s;
        CHECK(!Session::open(std::move(ch), s));
        CHECK(wire->statusMapped && wire->statusCalls == 1);

        // Priority band validation and KMD forwarding.
        CHECK(s->setPriority(3, 0) == kIOReturnBadArgument && wire->prioCalls == 0);
        CHECK(s->setPriority(6, 0) == kIOReturnBadArgument && wire->prioCalls == 0);
        CHECK(s->setPriority(0, 6) == kIOReturnBadArgument && wire->prioCalls == 0);
        CHECK(!s->setPriority(0, 0) && wire->prioCalls == 1 &&
              wire->lastPrio.foreground == 0 && wire->lastPrio.background == 0);
        CHECK(!s->setPriority(2, 3) && wire->prioCalls == 2 &&
              wire->lastPrio.foreground == 2 && wire->lastPrio.background == 3);

        // 256 KiB Slab: 40 x 4 KiB shared buffers = 1 single 256 KiB kernel BO!
        {
            const auto allocsBefore = wire->events.allocations;
            std::vector<std::unique_ptr<Buffer>> slices;
            for (unsigned i = 0; i < 40; ++i) {
                std::unique_ptr<Buffer> b;
                CHECK(!s->newBuffer(4096, b));
                CHECK((b->gpuAddress() & 4095u) == 0);
                std::memset(b->contents(), int(i + 1), 4096);
                slices.push_back(std::move(b));
            }
            CHECK(wire->events.allocations == allocsBefore + 1);
            CHECK(s->allocatedSize() == 262144);
            CHECK(s->close() == kIOReturnBusy);

            // Free alternating slices, then free the rest -> coalesces into full 256 KiB -> 64 KiB slice reuses same slab!
            for (size_t i = 0; i < slices.size(); i += 2) slices[i].reset();
            for (size_t i = 1; i < slices.size(); i += 2) slices[i].reset();
            std::unique_ptr<Buffer> bigSlice;
            CHECK(!s->newBuffer(65536, bigSlice));
            CHECK(wire->events.allocations == allocsBefore + 1);
            const auto *bytes = static_cast<const uint8_t *>(bigSlice->contents());
            CHECK(bytes[0] == 0 && bytes[65535] == 0);
            bigSlice.reset();
            s->trimScanoutPages();
            CHECK(!s->allocatedSize());
        }

        // PrivateImage pool: both <= 1 MiB bucket reuse and > 1 MiB exact-page-size reuse, zero CPU maps!
        {
            const auto mapsBefore = wire->events.maps;
            std::unique_ptr<Buffer> img1, img2, big1, big2;
            CHECK(!s->newPrivateImage(20000, img1));
            const auto allocs1 = wire->events.allocations;
            CHECK(s->close() == kIOReturnBusy);
            img1.reset();
            CHECK(!s->newPrivateImage(20000, img2));
            CHECK(wire->events.allocations == allocs1 && wire->events.maps == mapsBefore);
            img2.reset();

            constexpr uint64_t exactBig = (2u << 20) + 4096u;
            CHECK(!s->newPrivateImage(exactBig, big1));
            CHECK(big1->allocatedSize() == exactBig);
            const auto allocs2 = wire->events.allocations;
            big1.reset();
            CHECK(!s->newPrivateImage(exactBig, big2));
            CHECK(wire->events.allocations == allocs2 && big2->allocatedSize() == exactBig);
            CHECK(wire->events.maps == mapsBefore);
            big2.reset();
            s->trimScanoutPages();
            CHECK(!s->allocatedSize());
        }

        // O(log N) VA coalescing across fragmented large allocations.
        {
            std::vector<std::unique_ptr<Buffer>> blocks;
            for (unsigned i = 0; i < 8; ++i) {
                std::unique_ptr<Buffer> b;
                CHECK(!s->newPrivateImage(2u << 20, b));
                blocks.push_back(std::move(b));
            }
            for (size_t i = 0; i < blocks.size(); i += 2) blocks[i].reset();
            for (size_t i = 1; i < blocks.size(); i += 2) blocks[i].reset();
            s->trimScanoutPages();
            std::unique_ptr<Buffer> huge;
            CHECK(!s->newPrivateImage(12u << 20, huge));
            huge.reset();
            s->trimScanoutPages();
            CHECK(!s->allocatedSize());
        }

        // Method 21 SubmitManifestFlex + dual-ring statusPage 0-WaitFence fast path!
        std::unique_ptr<Buffer> src, dst;
        CHECK(!s->newBuffer(256, src) && !s->newBuffer(256, dst));
        std::memset(src->contents(), 0x3d, 256);
        for (unsigned i = 0; i < 3; ++i) {
            Session::Batch batch(*s);
            Copy cp{src.get(), 0, dst.get(), 0, 256};
            CHECK(!batch.blit(&cp, 1));
            Session::Ticket tk;
            CHECK(!batch.submit(1000000000ULL, tk));
            Completion done{};
            CHECK(!s->retire(tk, done) && done.retired);
        }
        CHECK(wire->flexCalls == 3 && wire->m19Calls == 0 && wire->m5Calls == 0);
        // ring_retired[1] stayed at 1 while fences reached 3, yet ZERO WaitFence & ZERO extra GetStatus traps!
        CHECK(wire->waitCalls == 0 && wire->statusCalls == 1);
        CHECK(*static_cast<const uint8_t *>(dst->contents()) == 0x3d);

        // Automatic fallback Method 21 -> Method 19 (latches Flex off after 19 succeeds).
        wire->allowFlex = false;
        for (unsigned i = 0; i < 2; ++i) {
            Session::Batch batch(*s);
            Copy cp{src.get(), 0, dst.get(), 0, 256};
            CHECK(!batch.blit(&cp, 1));
            Session::Ticket tk;
            CHECK(!batch.submit(1000000000ULL, tk));
            Completion done{};
            CHECK(!s->retire(tk, done) && done.retired);
        }
        CHECK(wire->flexCalls == 4 && wire->m19Calls == 2 && wire->m5Calls == 0);

        // Automatic fallback Method 19 -> Method 5 (latches M19 off after M5 succeeds).
        wire->allowM19 = false;
        for (unsigned i = 0; i < 2; ++i) {
            Session::Batch batch(*s);
            Copy cp{src.get(), 0, dst.get(), 0, 256};
            CHECK(!batch.blit(&cp, 1));
            Session::Ticket tk;
            CHECK(!batch.submit(1000000000ULL, tk));
            Completion done{};
            CHECK(!s->retire(tk, done) && done.retired);
        }
        CHECK(wire->flexCalls == 4 && wire->m19Calls == 3 && wire->m5Calls == 2);
        CHECK(wire->waitCalls == 0 && wire->statusCalls == 1);

        src.reset();
        dst.reset();
        CHECK(!s->close() && !s->allocatedSize());
    }
    std::puts("PASS: boot123 Method 21->19->5 fallback, dual-ring statusPage, 256 KiB Slab, PrivateImage pool, O(log N) VA, priority band");
}

void mergeHardwareSegmentsTest()
{
    struct MergeChannel final : Channel {
        Events events;
        HostChannel host;
        std::vector<NativeAdrenoAbiSubmit> submits;
        std::vector<NativeAdrenoAbiSubmit> pending;
        std::vector<uint64_t> pendingFences;

        MergeChannel() : host(events)
        {
            host.params.max_bo_bytes = 16u << 20;
            host.device.va_size = 64u << 20;
            host.allowBatch = true;
        }
        bool concurrentWait() const override { return true; }
        bool poolTransientBOs() const override { return true; }
        bool hardwareFifo() const override { return true; }
        bool mergeHardwareSegments() const override { return true; }
        size_t flightWindow() const override { return Session::maxFlightLimit; }
        IOReturn map(uint32_t token, void **address, uint64_t *bytes) override { return host.map(token, address, bytes); }
        IOReturn unmap(uint32_t token, void *address) override { return host.unmap(token, address); }
        IOReturn close() override { return host.close(); }
        size_t inlineBarriers = 0, dedicatedBarriers = 0, ops = 0;
        enum : size_t {barrierBytes = 21 * sizeof(uint32_t)};
        bool endsInBarrier(const NativeAdrenoAbiSubmitBuffer &b)
        {
            using sm8850gpu::pkt7;
            const uint32_t expected[] = {
                pkt7(0x17, 1), 0x08000001u,
                pkt7(0x46, 1), 0x21u,
                pkt7(0x46, 1), 0x20u,
                pkt7(0x46, 1), 0x19u,
                pkt7(0x46, 1), 0x18u,
                pkt7(0x46, 1), 0x1au,
                pkt7(0x46, 1), 0x32u,
                pkt7(0x46, 1), 0x33u,
                pkt7(0x12, 0),
                pkt7(0x26, 0),
                pkt7(0x13, 0),
                pkt7(0x17, 1), 3u,
            };
            static_assert(sizeof(expected) == barrierBytes);
            if (b.bytes < sizeof(expected)) return false;
            const auto &obj = host.bo(b.handle);
            CHECK(b.iova == obj.va && b.bytes <= obj.bytes);
            const auto *tail = static_cast<const uint8_t *>(obj.data) + b.bytes - sizeof(expected);
            return !std::memcmp(tail,expected,sizeof(expected));
        }
        bool isBarrierIB(const NativeAdrenoAbiSubmitBuffer &b)
        {
            return b.bytes == barrierBytes && endsInBarrier(b);
        }
        IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t m) override
        {
            if (method == NativeAdrenoMethodSubmit) {
                NativeAdrenoAbiSubmit a{};
                CHECK(in && n == sizeof(a) && out && m == sizeof(NativeAdrenoAbiSubmitReply));
                std::memcpy(&a, in, sizeof(a));
                CHECK(a.buffer_count && a.buffer_count <= NativeAdrenoAbiMaxBuffers);
                for (unsigned i = 0; i < a.buffer_count; ++i) {
                    const auto &b = a.buffers[i];
                    CHECK(b.bytes && !(b.bytes & 3) && b.iova == host.bo(b.handle).va);
                    CHECK(host.translate(b.iova, b.bytes, 1));
                }
                submits.push_back(a);
                pending.push_back(a);
                ++events.submissions;
                pendingFences.push_back(events.submissions);
                const NativeAdrenoAbiSubmitReply rep{events.submissions};
                std::memcpy(out, &rep, sizeof(rep));
                return kIOReturnSuccess;
            }
            if (method == NativeAdrenoMethodWaitFence) {
                NativeAdrenoAbiWaitFence wf{};
                CHECK(in && n == sizeof(wf) && !out && !m);
                std::memcpy(&wf, in, sizeof(wf));
                ++events.waits;
                while (!pendingFences.empty() && pendingFences.front() <= wf.fence) {
                    const auto &sub = pending.front();
                    for (unsigned i = 0; i < sub.buffer_count; ++i) {
                        auto ib = sub.buffers[i];
                        if (isBarrierIB(ib)) {
                            ++dedicatedBarriers;
                            continue;
                        }
                        if (endsInBarrier(ib)) {
                            ++inlineBarriers;
                            ib.bytes -= barrierBytes;
                        }
                        ++ops;
                        host.replay(ib);
                    }
                    pending.erase(pending.begin());
                    pendingFences.erase(pendingFences.begin());
                }
                return kIOReturnSuccess;
            }
            return host.call(method, in, n, out, m);
        }
    };

    auto ch = std::make_unique<MergeChannel>();
    auto *wire = ch.get();
    std::shared_ptr<Session> s;
    CHECK(!Session::open(std::move(ch), s));

    std::unique_ptr<Buffer> src, mid, dst;
    CHECK(!s->newBuffer(256, src) && !s->newBuffer(256, mid) && !s->newBuffer(256, dst));
    std::memset(src->contents(), 0x73, 256);

    // 1. 15 dependent segments collapse into 1 fence with 14 shared barrier IBs (29 buffers total).
    {
        Session::Batch b15(*s);
        for (unsigned seg = 0; seg < 15; ++seg) {
            const Buffer *from = (seg == 0) ? src.get() : ((seg & 1) ? mid.get() : dst.get());
            const Buffer *to = (seg & 1) ? dst.get() : mid.get();
            Copy cp{from, 0, to, 0, 256};
            CHECK(!b15.blit(&cp, 1));
            if (seg + 1 < 15) b15.encoderBoundary();
        }
        Session::Ticket tk;
        CHECK(!b15.submit(1000000000ULL, tk));
        CHECK(wire->events.submissions == 1 && wire->events.waits == 0);
        CHECK(wire->submits.size() == 1 && wire->submits[0].buffer_count == 29);
        const uint64_t barrierHandle = wire->submits[0].buffers[1].handle;
        for (unsigned i = 0; i < 29; ++i) {
            const bool odd = (i & 1u) != 0;
            CHECK(wire->isBarrierIB(wire->submits[0].buffers[i]) == odd);
            if (odd) CHECK(wire->submits[0].buffers[i].handle == barrierHandle);
        }
        Completion done{};
        CHECK(!s->retire(tk, done) && done.retired && done.fence == 1);
        CHECK(wire->events.waits == 1);
        CHECK(*static_cast<const uint8_t *>(mid->contents()) == 0x73);
    }

    // 65 dependent operations need 129 wire entries with dedicated barriers.
    // Check every packet at retirement, including the barrier at the former cut.
    auto run = [&](unsigned count, std::vector<unsigned> chunks, size_t packed,
                   unsigned large, const Buffer *fromLarge, const Buffer *toLarge) {
        wire->submits.clear();
        wire->dedicatedBarriers = wire->inlineBarriers = wire->ops = 0;
        std::memset(mid->contents(), 0, 256);
        std::memset(dst->contents(), 0, 256);
        Session::Batch batch(*s);
        for (unsigned seg = 0; seg < count; ++seg) {
            const Buffer *from = !seg ? src.get() : ((seg & 1) ? mid.get() : dst.get());
            const Buffer *to = (seg & 1) ? dst.get() : mid.get();
            // 146 x 28 bytes leaves only 8 bytes free on a 4 KiB command page.
            const bool full = large == 1 ? seg == 63 : large == 2 ? seg != 63 :
                              large == 3 || (large == 4 && seg >= 2 && seg <= 63);
            Copy cp = full ? Copy{fromLarge,0,toLarge,0,146 * 4096} : Copy{from,0,to,0,256};
            CHECK(!batch.blit(&cp,1));
            if (seg + 1 < count) batch.encoderBoundary();
        }
        const auto waits = wire->events.waits;
        const auto fences = wire->events.submissions;
        Session::Ticket ticket;
        CHECK(!batch.submit(1000000000ULL,ticket));
        CHECK(wire->events.waits == waits);
        CHECK(wire->submits.size() == chunks.size());
        for (size_t i=0; i<chunks.size(); ++i) {
            const auto &sub = wire->submits[i];
            CHECK(sub.buffer_count == chunks[i]);
            CHECK(!wire->isBarrierIB(sub.buffers[0]));
            CHECK(!wire->endsInBarrier(sub.buffers[sub.buffer_count-1]));
            uint64_t sharedBarrier = 0;
            unsigned roots = 0;
            for (size_t j=0; j+1<sub.buffer_count; ++j) {
                const bool dedicated = wire->isBarrierIB(sub.buffers[j+1]);
                CHECK(wire->endsInBarrier(sub.buffers[j]) != dedicated);
                if (!wire->isBarrierIB(sub.buffers[j])) ++roots;
                if (dedicated) {
                    const auto handle = sub.buffers[j+1].handle;
                    CHECK(!sharedBarrier || sharedBarrier==handle);
                    sharedBarrier = handle;
                }
                if ((large==1 || large==4) && roots==64 && !wire->isBarrierIB(sub.buffers[j])) {
                    CHECK(dedicated && sub.buffers[j].bytes==4088);
                }
            }
        }
        Completion done{};
        CHECK(!s->retire(ticket,done) && done.retired && done.fence==fences+chunks.size());
        CHECK(wire->ops == count && wire->inlineBarriers == packed);
        CHECK(wire->dedicatedBarriers + packed + chunks.size() == count);
        if (!large) {
            const auto *out = static_cast<const uint8_t *>((count & 1 ? mid : dst)->contents());
            for (unsigned i=0; i<256; ++i) CHECK(out[i] == 0x73);
        }
    };
    run(64,{127},0,0,nullptr,nullptr);
    run(65,{128},1,0,nullptr,nullptr);
    run(66,{128},3,0,nullptr,nullptr);
    run(96,{128},63,0,nullptr,nullptr);
    run(128,{128},127,0,nullptr,nullptr);
    run(129,{127,127,1},0,0,nullptr,nullptr);
    std::unique_ptr<Buffer> largeSrc,largeDst;
    CHECK(!s->newBuffer(146*4096,largeSrc) && !s->newBuffer(146*4096,largeDst));
    std::memset(largeSrc->contents(),0x62,largeSrc->length());
    // Move one repeated barrier to a full cut. With only two foldable
    // entries before the cut, use the third one from the suffix as well.
    run(65,{128},1,1,largeSrc.get(),largeDst.get());
    run(66,{128},3,4,largeSrc.get(),largeDst.get());
    // No other tails, respectively no writable tail anywhere.
    run(66,{127,3},0,2,largeSrc.get(),largeDst.get());
    run(65,{127,1},0,3,largeSrc.get(),largeDst.get());
    CHECK(!std::memcmp(largeSrc->contents(),largeDst->contents(),largeSrc->length()));
    largeSrc.reset();
    largeDst.reset();

    src.reset();
    mid.reset();
    dst.reset();
    CHECK(!s->close() && !s->allocatedSize());
    std::puts("PASS: mergeHardwareSegments 15/64 unchanged, 65/66/96/128 one fence with all barriers, full cut reuses barrier, 129 and insufficient tails retain cuts");
}

static void w6OptimizationsTest()
{
    struct PooledChannel final : Channel {
        HostChannel host;
        explicit PooledChannel(Events &events) : host(events) {}
        bool poolOwnedBuffers() const override { return true; }
        IOReturn call(uint32_t m, const void *in, size_t n, void *out, size_t o) override
        {
            return host.call(m, in, n, out, o);
        }
        IOReturn map(uint32_t token, void **address, uint64_t *bytes) override
        {
            return host.map(token, address, bytes);
        }
        IOReturn unmap(uint32_t token, void *address) override
        {
            return host.unmap(token, address);
        }
        IOReturn close() override { return host.close(); }
    };
    Events e;
    auto transport = std::make_unique<PooledChannel>(e);
    std::shared_ptr<Session> s;
    CHECK(!Session::open(std::move(transport), s));

    // 1. newBufferWithBytes skips redundant zero-fill and reuses slab cleanly.
    {
        std::unique_ptr<Buffer> b1, b2;
        CHECK(!s->newBuffer(4096, b1));
        std::memset(b1->contents(), 0x55, 4096);
        const auto allocsBefore = e.allocations;
        b1.reset();
        std::vector<uint8_t> payload(4096);
        for (size_t i = 0; i < payload.size(); ++i) payload[i] = uint8_t((i * 7 + 3) & 0xffu);
        CHECK(!s->newBufferWithBytes(payload.data(), payload.size(), b2));
        CHECK(e.allocations == allocsBefore);
        CHECK(!std::memcmp(b2->contents(), payload.data(), payload.size()));
        b2.reset();
        s->trimScanoutPages();
        CHECK(!s->allocatedSize());
    }

    CHECK(!s->close() && !s->allocatedSize());
    std::puts("PASS: W6 newBufferWithBytes skip-zero reuse");
}

static void cpuPreparedReadHazards()
{
    Allocation source{}, constants{}, unrelated{};
    constants.mapping.bytes = 4096;
    unrelated.mapping.bytes = 4096;
    NativeResourceTracker producer;
    producer.record(&source, false);
    producer.recordRange(&constants, true, 96, 32);
    producer.record(&constants, false); // Keep the write bit after coalescing.
    producer.record(&unrelated, false);
    producer.seal();

    NativeResourceTracker gpuRead;
    gpuRead.record(&constants, false);
    gpuRead.seal();
    CHECK(!gpuRead.conflictsCpuPreparedRead(producer));

    NativeResourceTracker disjoint;
    disjoint.record(&source, false, true);
    disjoint.record(&unrelated, false, true);
    disjoint.seal();
    CHECK(!disjoint.conflictsCpuPreparedRead(producer));

    for (bool preparedFirst : {false, true}) {
        NativeResourceTracker prepared;
        prepared.record(&constants, false, preparedFirst);
        // Multiple draws read one uniform buffer. Sort and merge retain the
        // preparation flag in either record order.
        for (unsigned i = 0; i < 256; ++i)
            prepared.record(&constants, false, !preparedFirst);
        prepared.record(&unrelated, false, true);
        prepared.seal();
        CHECK(prepared.conflictsCpuPreparedRead(producer));
        CHECK(!prepared.conflictsCpuPreparedRead(gpuRead));
        CHECK(!prepared.conflictsCpuPreparedRead(NativeResourceTracker{}));
    }
    std::puts("PASS FIFO preparation waits for an earlier GPU write but permits GPU-only and shared reads");
}

int main()
{
    submissionHistory();
    submissionRanges();
    negotiate();
    resources();
    allocationMismatches();
    transfer();
    batchRecording();
    completionFailures();
    transientPool();
    sharedStatusPageAndBufferPool();
    cpuPreparedReadHazards();
    boot123HotPaths();
    mergeHardwareSegmentsTest();
    w6OptimizationsTest();
    std::puts("PASS: v2 negotiation, BO rollback and reuse, bounds, 514 ordered batches, fault and timeout retirement");
}
