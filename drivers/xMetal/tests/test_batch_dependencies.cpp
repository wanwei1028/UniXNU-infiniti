// SPDX-License-Identifier: BSD-2-Clause-Patent
// Standalone host fixture. Only exercise recording, never submit synthetic IBs.
#include "HostChannel.hpp"
#include "../NativeAllocation.hpp"
#include <algorithm>
#include <array>
#include <cinttypes>
#if !defined(XMETAL_BATCH_INDEX_TEST)
#error Compile both this file and NativeSession.cpp with -DXMETAL_BATCH_INDEX_TEST=1
#endif

namespace xmetal::driver {
using namespace test;
struct BatchIndexTest {
    using Batch = Session::Batch;
    using Item = Batch::Item;
    using Engine = Batch::Engine;
    struct Surface final : SurfaceHold {
        using SurfaceHold::SurfaceHold;
        bool stale = false;
        void isolate() noexcept override {}
        bool valid() const noexcept override { return true; }
        bool detached() const noexcept override { return stale; }
    };
    Events events;
    std::shared_ptr<Session> session;
    std::vector<std::unique_ptr<Buffer>> buffers;
    // These tokens are compared by identity, never dereferenced.
    std::array<uint64_t, 2048> tokens{};
    BatchIndexTest() {
        auto channel = std::make_unique<HostChannel>(events);
        channel->device.va_size = 64u << 20;
        CHECK(!Session::open(std::move(channel), session));
        buffers.resize(1056);
        for (auto &b : buffers) CHECK(!session->newBuffer(4096, b));
        // Overlapping direct and staged imports, including a later bridge
        // between two disjoint components and a detached predecessor.
        for (unsigned i=0; i<16; ++i) {
            auto s = std::make_unique<Surface>(0x100000 + i * 2048);
            if (i % 3 == 0) s->stagedBytes = 3072;
            if (i == 14) s->stale = true;
            buffers[i]->storage_->surface = std::move(s);
        }
    }
    ~BatchIndexTest() {
        for (auto &b : buffers) b->storage_->surface.reset();
        buffers.clear();
        CHECK(!session->close() && !events.submissions);
    }
    const Buffer *buf(unsigned i) const { return buffers[i].get(); }
    Item draw(unsigned scope, unsigned target, unsigned program=0) const {
        Item i;
        i.access.engine = Engine::Draw;
        i.access.write = buf(target);
        i.access.program = reinterpret_cast<const air::Shader *>(&tokens[program]);
        i.access.fragment = reinterpret_cast<const air::Shader *>(&tokens[program+8]);
        i.scope = std::shared_ptr<const RenderScope>(std::shared_ptr<void>{},
            reinterpret_cast<const RenderScope *>(&tokens[scope]));
        i.access.storedColorMask = 1;
        return i;
    }
    void bulkBlitSplits() {
        // Independent all-pairs oracle for RAW, WAR and WAW on distinct
        // overlapping imports. The same allocation can legally repeat.
        const auto pair = [](const Buffer *a, const Buffer *b) {
            const auto *x = a->storage_, *y = b->storage_;
            uintptr_t loX, hiX, loY, hiY;
            return x != y && x->surface && y->surface &&
                (x->surface->stagedBytes || y->surface->stagedBytes) &&
                x->surface->liveHostRange(loX, hiX, x->mapping.bytes) &&
                y->surface->liveHostRange(loY, hiY, y->mapping.bytes) &&
                loX < hiY && loY < hiX;
        };
        uint32_t seed = 0x3855b17;
        const auto next = [&] {
            seed = 1664525u * seed + 1013904223u;
            return (seed >> 16) % 24u;
        };
        for (unsigned round = 0; round < 128; ++round) {
            std::vector<Copy> copies;
            for (unsigned i = 0; i < 65; ++i) {
                const unsigned src = next();
                unsigned dst = next();
                if (dst == src) dst = (dst + 1) % 24;
                copies.push_back({buf(src), 0, buf(dst), 0, 4});
            }
            std::vector<size_t> lengths;
            size_t start = 0;
            for (size_t i = 1; i < copies.size(); ++i) {
                const auto &c = copies[i];
                for (size_t j = start; j < i; ++j) {
                    const auto &p = copies[j];
                    if (pair(p.destination, c.source) || pair(p.destination, c.destination) ||
                        pair(p.source, c.destination)) {
                        lengths.push_back(i - start);
                        start = i;
                        break;
                    }
                }
            }
            lengths.push_back(copies.size() - start);
            Batch b(*session);
            CHECK(!b.blit(copies.data(), copies.size()) && b.items_.size() == lengths.size());
            for (size_t i = 0; i < lengths.size(); ++i) {
                CHECK(b.items_[i].copies.size() == lengths[i]);
                CHECK(b.items_[i].beginsSegment == bool(i));
            }
        }
        // Every copy following the first has a repeated staged destination.
        // The last source aliases that destination through a different BO.
        Batch b(*session);
        std::vector<Copy> copies(10000, Copy{buf(20), 0, buf(0), 0, 4});
        copies.push_back({buf(1), 0, buf(22), 0, 4});
        CHECK(!b.blit(copies.data(), copies.size()) && b.items_.size() == 2);
        CHECK(b.items_[0].copies.size() == 10000 && b.items_[1].beginsSegment);
        std::puts("PASS 128 staged/direct copy lists vs all-pairs oracle and late alias after 10000 copies");
    }
    void edges() const {
        // Start every case beyond the small-list threshold.
        auto warm = [&](Batch &b) {
            for (unsigned k=0; k<8; ++k) CHECK(!b.add(draw(100+k, 100+k)));
        };
        {
            Batch b(*session);
            warm(b);
            CHECK(!b.add(draw(1, 0)) && !b.add(draw(2, 2)));
            auto bridge = draw(3, 12);
            bridge.access.read = buf(1);
            CHECK(!b.add(std::move(bridge)) && b.segmentStart_ == 10);
            auto late = draw(4, 8);
            late.access.constant = buf(1);
            CHECK(b.add(std::move(late)) == kIOReturnUnsupported);
            CHECK(b.items_.size() == 11 && b.segmentStart_ == 10);
            CHECK(b.add(draw(5, 10)) == kIOReturnUnsupported);
        }
        {
            Batch b(*session);
            warm(b);
            auto first = draw(1, 14);
            first.access.read = buf(20);
            first.access.other = buf(22);
            CHECK(!b.add(std::move(first)));
            auto next = draw(2, 15);
            next.access.read = buf(20);
            CHECK(!b.add(std::move(next)) && !b.segmentStart_);
            CHECK(!b.add(draw(2, 22)) && b.segmentStart_ == 9);
            CHECK(b.items_[9].beginsSegment && !b.items_[10].beginsSegment);
        }
        {
            Batch b(*session);
            warm(b);
            Copy x{buf(30), 0, buf(31), 32, 32}, y{buf(30), 0, buf(31), 96, 32};
            CHECK(!b.blit(&x, 1) && !b.blit(&y, 1));
            b.encoderBoundary();
            auto ok = draw(1, 35);
            ok.access.constant = buf(31);
            ok.access.constantRange = {64,32};
            CHECK(!b.add(std::move(ok)) && b.items_[10].beginsSegment);
            auto bad = draw(1, 35);
            bad.access.constant = buf(31);
            bad.access.constantRange = {63,1};
            CHECK(b.add(std::move(bad)) == kIOReturnUnsupported);
        }
        {
            Batch b(*session);
            warm(b);
            auto a = draw(1, 20);
            a.access.read = buf(21);
            CHECK(!b.add(std::move(a)) && !b.add(draw(1,20)));
            CHECK(!b.add(draw(2,21)));
            CHECK(b.segmentStart_ == 10);
            auto c = draw(2,21);
            c.access.read = buf(21);
            CHECK(b.add(std::move(c)) == kIOReturnUnsupported);
        }
        {
            Batch b(*session);
            warm(b);
            auto x = draw(1, 24);
            x.access.engine = Engine::Buffers;
            x.access.writeRange = {32,16};
            CHECK(!b.add(std::move(x)));
            b.encoderBoundary();
            CHECK(b.hasPendingComputeWrite(buf(24), 47, 1));
            CHECK(!b.hasPendingComputeWrite(buf(24), 48, 8));
            CHECK(!b.hasPendingComputeWrite(buf(24), 0, 32));
            CHECK(!b.hasPendingComputeWrite(buf(20), 32, 16));
        }
        {
            Batch b(*session);
            // Exhaust the two-level candidate mask, including the high
            // bit of each level and both sides of a 64-item boundary.
            for (size_t i=0; i<maxCommandOperations-1; ++i) {
                auto item = draw(1, 20);
                if (i==63 || i==64 || i==maxCommandOperations-2) item.access.read=buf(21);
                CHECK(!b.add(std::move(item)));
            }
            CHECK(!b.add(draw(2,21)) && b.segmentStart_ == maxCommandOperations-1);
            CHECK(b.add(draw(3,22)) == kIOReturnNoSpace && b.items_.size() == maxCommandOperations);
        }
        {
            Batch b(*session);
            warm(b);
            auto x = draw(5, 23);
            x.access.read = buf(20);
            CHECK(!b.add(std::move(x)));
            for (unsigned i=0; i<256; ++i) CHECK(!b.add(draw(5,23)));
            auto y = draw(5, 23);
            y.access.other = buf(23);
            CHECK(b.add(std::move(y)) == kIOReturnUnsupported);
            CHECK(b.items_.size() == 265 && !b.segmentStart_);
        }
        {
            Batch b(*session);
            warm(b);
            // Older incomplete stores must still fail, even if a later
            // compatible writer appears to store the same texture.
            auto x = draw(1, 24);
            x.access.storedColorMask = 0;
            CHECK(!b.add(std::move(x)) && !b.add(draw(1,24)));
            Item op;
            op.access.engine = Engine::TextureToBuffer;
            op.access.read = buf(24);
            op.access.write = buf(27);
            CHECK(b.add(std::move(op)) == kIOReturnUnsupported);
        }
    }

    // Compare an exact transcript (first error, operation count and every
    // segment marker) to the original exhaustive implementation. No hashes
    // depend on buffer addresses, clocks or unordered container iteration.
    uint64_t transcript() const {
        uint32_t seed = 0x51a2ef93;
        auto rand = [&](unsigned n) {
            seed ^= seed << 13; seed ^= seed >> 17; seed ^= seed << 5;
            return seed % n;
        };
        uint64_t hash = 0xcbf29ce484222325ull;
        auto emit = [&](uint64_t x) { hash = (hash ^ x) * UINT64_C(0x100000001b3); };
        for (unsigned round=0; round<1024; ++round) {
            std::array<PassAttachments,96> attachments{};
            Batch b(*session);
            unsigned scope=0, encoder=1;
            for (unsigned j=0; j<96; ++j) {
                auto resource = [&] { return rand(96); };
                if (!rand(4)) ++encoder;
                b.setEncoderIndex(encoder);
                if (!rand(9)) b.encoderBoundary();
                const auto engine = Engine(rand(10));
                if (!scope || rand(2)) ++scope;
                const unsigned target = resource(), program = rand(3);
                Item i = draw(scope, target, program);
                auto &a = i.access;
                a.engine = engine;
                if (engine != Engine::Draw) i.scope.reset();
                if (engine == Engine::Blit) {
                    a = {};
                    i.copies.push_back({buf(resource()),0,buf(target),rand(4)*16u,16});
                } else if (engine != Engine::Timestamp) {
                    a.read = buf(resource());
                    if (!rand(2)) a.other = buf(resource());
                    if (!rand(5)) {
                        a.constant = buf(resource());
                        a.constantRange = {rand(4)*16u,16};
                    }
                    a.writeRange = {rand(4)*16u,16};
                    if (engine == Engine::Draw) {
                        auto extra = std::make_shared<Batch::DrawAccess>();
                        extra->textures.push_back(buf(resource()));
                        extra->gpuReads[extra->gpuCount++] = buf(resource());
                        if (!rand(3)) {
                            extra->reads[extra->count++] = buf(resource());
                            extra->readRanges[0] = {rand(4)*16u,16};
                        }
                        if (!rand(3)) extra->secondary = buf(resource());
                        if (!rand(4)) extra->storage = buf(resource());
                        if (!rand(5)) extra->packedStorage = buf(resource());
                        a.additional = std::move(extra);
                        if (!rand(4)) {
                            auto q = std::make_shared<VisibilityQuery>();
                            q->buffer = buf(resource());
                            a.query = std::move(q);
                        }
                        if (!rand(3)) {
                            attachments[j].set(3, buf(resource()));
                            attachments[j].set(6, buf(resource()));
                            a.attachments = &attachments[j];
                        }
                        a.privateColorStore = rand(2);
                        a.storedColorMask = rand(4);
                    } else if (engine == Engine::IndirectCompute || engine == Engine::GeneralCompute) {
                        auto extra = std::make_shared<Batch::ComputeAccess>();
                        extra->buffers.push_back(buf(resource()));
                        extra->textures.push_back(buf(resource()));
                        extra->outputs.push_back(buf(resource()));
                        extra->bufferCount = extra->textureCount = extra->outputCount = 1;
                        a.compute = std::move(extra);
                    }
                }
                const auto result = b.add(std::move(i));
                emit(uint32_t(result));
                emit(b.items_.size());
                emit(b.segmentStart_);
                if (result) break;
            }
            for (const auto &i : b.items_) emit(i.beginsSegment);
        }
        return hash;
    }

    void bench() const {
        using Clock = std::chrono::steady_clock;
        for (const char *kind : {"independent", "chain", "one-pass"}) {
            for (unsigned n : {128u, 215u, 512u, 1024u}) {
                std::vector<Item> in;
                for (unsigned j=0; j<n; ++j) {
                    const bool same = kind[0]=='o';
                    Item i = draw(same ? 1 : j/2+1, same ? 32 : 32+j/2);
                    auto d = std::make_shared<Batch::DrawAccess>();
                    d->gpuReads[d->gpuCount++] = buf(16);
                    d->reads[d->count++] = buf(17);
                    d->readRanges[0] = {16, 16};
                    d->textures.push_back(buf(kind[0]=='c' && j/2 ? 31+j/2 : 18));
                    i.access.additional = std::move(d);
                    in.push_back(std::move(i));
                }
                std::vector<double> us;
                for (int retry=-5; retry<51; ++retry) {
                    const auto start = Clock::now();
                    {
                        Batch b(*session);
                        for (const auto &it : in) {
                            CHECK(!b.hasPendingComputeWrite(buf(17),16,16));
                            CHECK(!b.add(Item(it)));
                        }
                        CHECK(b.items_.size() == n);
                        CHECK(b.segmentStart_ == (kind[0]=='c' ? ((n-1)/2)*2 : 0));
                    }
                    if (retry>=0) us.push_back(std::chrono::duration<double,std::micro>(Clock::now()-start).count());
                }
                std::sort(us.begin(),us.end());
                std::printf("%-12s n=%4u median_us=%9.2f p90_us=%9.2f\n",kind,n,us[25],us[45]);
            }
        }
    }

    void drawAccessPoolAndUbwc() const {
        // 1. Pooled DrawAccess keeps distinct stable addresses across deque growth.
        {
            Batch b(*session);
            std::vector<const Batch::DrawAccess *> ptrs;
            for (unsigned k = 0; k < 96; ++k) {
                auto &slot = b.allocateDrawAccess();
                slot.secondary = buf(k % 32);
                ptrs.push_back(&slot);
                Item item = draw(k + 1, k % 32);
                item.access.additional = std::shared_ptr<const Batch::DrawAccess>(std::shared_ptr<void>{}, &slot);
                CHECK(!b.add(std::move(item)));
            }
            for (unsigned k = 0; k < 96; ++k) {
                CHECK(ptrs[k]->secondary == buf(k % 32));
                for (unsigned j = k + 1; j < 96; ++j) CHECK(ptrs[k] != ptrs[j]);
            }
        }
        // 2. ubwcCompanion keeps Allocation::disjoint() valid with surface != nullptr.
        {
            Allocation a{};
            a.mapping = {77, 0x100000000ull, 4096};
            a.external = true;
            a.ubwcCompanion = true;
            a.surface = std::make_unique<Surface>(0x200000);
            CHECK(a.disjoint(0x300000, 4096));
            CHECK(!a.disjoint(0x200000, 4096));
            a.surface.reset();
        }
        // 3. DPUQ, UBWC metadata wire format, and WC rebind re-pairing on Session::issue().
        struct MetaChannel final : Channel {
            HostChannel host;
            uint64_t nextHandle = 9000;
            uint64_t dpuqHandle = 0;
            struct UbwcCall { uint64_t anchor = 0, comp = 0; uint32_t meta[4]{}; };
            std::vector<UbwcCall> ubwcCalls;
            unsigned submits = 0;
            bool concurrentWait() const override { return true; }
            explicit MetaChannel(Events &e) : host(e) {
                host.device.va_size = 64u << 20;
            }
            IOReturn map(uint32_t t, void **a, uint64_t *n) override { return host.map(t, a, n); }
            IOReturn unmap(uint32_t t, void *a) override { return host.unmap(t, a); }
            IOReturn close() override { return host.close(); }
            IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t m) override {
                if (method == NativeAdrenoMethodSetMetadata) {
                    NativeAdrenoAbiMetadata req{};
                    CHECK(in && n == sizeof(req) && !out && !m);
                    std::memcpy(&req, in, sizeof(req));
                    if (req.bytes == 4 && !std::memcmp(req.text, "DPUQ", 4)) {
                        dpuqHandle = req.handle;
                        return req.handle == 5001 ? kIOReturnSuccess : kIOReturnNotFound;
                    }
                    if (req.bytes == 28 && !std::memcmp(req.text, "UBW5", 4)) {
                        UbwcCall c{};
                        c.anchor = req.handle;
                        std::memcpy(&c.comp, req.text + 4, 8);
                        std::memcpy(c.meta, req.text + 12, 16);
                        ubwcCalls.push_back(c);
                        return kIOReturnSuccess;
                    }
                    return kIOReturnBadArgument;
                }
                if (method == NativeAdrenoMethodBoImport) {
                    NativeAdrenoAbiBoImport req{};
                    CHECK(in && n == sizeof(req) && out && m == sizeof(NativeAdrenoAbiBoAllocReply));
                    std::memcpy(&req, in, sizeof(req));
                    const uint64_t h = ++nextHandle;
                    auto &b = host.bos[uint32_t(h)];
                    b.bytes = req.bytes;
                    CHECK(posix_memalign(&b.data, 4096, b.bytes) == 0);
                    std::memset(b.data, 0, b.bytes);
                    const NativeAdrenoAbiBoAllocReply rep{h};
                    std::memcpy(out, &rep, sizeof(rep));
                    return kIOReturnSuccess;
                }
                if (method == NativeAdrenoMethodBoMap && in && n == sizeof(NativeAdrenoAbiBoMap)) {
                    NativeAdrenoAbiBoMap req{};
                    std::memcpy(&req, in, sizeof(req));
                    if (req.handle >= 9000) {
                        auto &b = host.bo(req.handle);
                        b.va = req.iova;
                        b.permissions = req.permissions;
                        const NativeAdrenoAbiBoMapReply rep{req.iova};
                        std::memcpy(out, &rep, sizeof(rep));
                        return kIOReturnSuccess;
                    }
                }
                if (method == NativeAdrenoMethodBoFree && in && n == sizeof(NativeAdrenoAbiBoFree)) {
                    NativeAdrenoAbiBoFree req{};
                    std::memcpy(&req, in, sizeof(req));
                    if (req.handle >= 9000) {
                        host.bos.erase(uint32_t(req.handle));
                        return kIOReturnSuccess;
                    }
                }
                if (method == NativeAdrenoMethodSubmit) {
                    if (++submits == 1) {
                        const NativeAdrenoAbiSubmitReply rep{0};
                        std::memcpy(out, &rep, sizeof(rep));
                        return kIOReturnUnsupported;
                    }
                }
                return host.call(method, in, n, out, m);
            }
        };
        Events ev;
        {
            auto ch = std::make_unique<MetaChannel>(ev);
            auto *wire = ch.get();
            std::shared_ptr<Session> s;
            CHECK(!Session::open(std::move(ch), s));
            CHECK(s->queryDpuScanout(5001) && wire->dpuqHandle == 5001);
            CHECK(!s->queryDpuScanout(5002) && wire->dpuqHandle == 5002);
            std::unique_ptr<Buffer> anchorBuf, compBuf;
            CHECK(!s->newBuffer(4096, anchorBuf) && !s->newBuffer(4096, compBuf));
            auto *anchor = anchorBuf->storage_;
            auto *comp = compBuf->storage_;
            const uint64_t anchorOrig = anchor->mapping.handle, compOrig = comp->mapping.handle;
            anchor->surface = std::make_unique<Surface>(0x400000);
            anchor->surface->wcHandle = 9001;
            wire->host.bos[9001].bytes = 4096;
            wire->host.bos[9001].va = anchor->mapping.gpuAddr;
            CHECK(posix_memalign(&wire->host.bos[9001].data, 4096, 4096) == 0);
            comp->surface = std::make_unique<Surface>(0x500000);
            comp->surface->wcHandle = 9002;
            wire->host.bos[9002].bytes = 4096;
            wire->host.bos[9002].va = comp->mapping.gpuAddr;
            CHECK(posix_memalign(&wire->host.bos[9002].data, 4096, 4096) == 0);
            wire->nextHandle = 9002;
            {
                std::lock_guard<std::mutex> guard(s->lock_);
                s->surfaces_.push_back(anchor);
                s->surfaces_.push_back(comp);
                s->surfaceCount_ = 2;
                s->liveHandles_.insert(9001);
                s->liveHandles_.insert(9002);
            }
            CHECK(s->pairUbwcCompanion(9001, 9002, 16, 256, 64, 4096));
            CHECK(comp->ubwcCompanion && comp->ubwcAnchorHandle == 9001);
            CHECK(wire->ubwcCalls.size() == 1 && wire->ubwcCalls[0].anchor == 9001 &&
                  wire->ubwcCalls[0].comp == 9002 && wire->ubwcCalls[0].meta[0] == 16 &&
                  wire->ubwcCalls[0].meta[1] == 256 && wire->ubwcCalls[0].meta[2] == 64 &&
                  wire->ubwcCalls[0].meta[3] == 4096);
            {
                Batch b(*s, Session::Programs::OneShot);
                const Copy cp{anchorBuf.get(), 0, compBuf.get(), 0, 64};
                CHECK(!b.blit(&cp, 1));
                Session::Ticket ticket;
                CHECK(!b.submit(1000000000ULL, ticket));
                Completion done{};
                CHECK(!s->retire(ticket, done) && done.retired);
                CHECK(comp->ubwcCompanion);
                CHECK(wire->ubwcCalls.size() == 2);
                CHECK(wire->ubwcCalls[1].anchor == anchor->liveHandle());
                CHECK(wire->ubwcCalls[1].comp == comp->liveHandle());
                CHECK(anchor->liveHandle() != 9001 && comp->liveHandle() != 9002);
                CHECK(comp->ubwcAnchorHandle == anchor->liveHandle());
            }
            {
                std::lock_guard<std::mutex> guard(s->lock_);
                s->surfaces_.clear();
                s->surfaceCount_ = 0;
                s->liveHandles_.erase(anchor->liveHandle());
                s->liveHandles_.erase(comp->liveHandle());
                s->liveHandles_.insert(anchorOrig);
                s->liveHandles_.insert(compOrig);
                wire->host.bos.erase(uint32_t(anchor->liveHandle()));
                wire->host.bos.erase(uint32_t(comp->liveHandle()));
            }
            anchor->surface.reset();
            comp->surface.reset();
            anchorBuf.reset();
            compBuf.reset();
            CHECK(!s->close());
        }
        std::puts("PASS DrawAccess pooling, ubwcCompanion disjoint, DPUQ/UBWC wire format, and WC rebind re-pair");
    }
};
} // namespace xmetal::driver

int main(int argc, char **argv) {
    xmetal::driver::BatchIndexTest fixture;
    fixture.edges();
    fixture.bulkBlitSplits();
    const auto hash = fixture.transcript();
    std::printf("batch dependency transcript %016" PRIx64 "\n", hash);
    CHECK(hash == UINT64_C(0x1069012bfe9b0f76));
    fixture.drawAccessPoolAndUbwc();
    if (argc>1 && !std::strcmp(argv[1],"--bench")) fixture.bench();
}
