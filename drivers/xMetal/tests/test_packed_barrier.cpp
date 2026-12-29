// SPDX-License-Identifier: BSD-2-Clause-Patent
// Host peer for real A840 render commands. Never evaluates shader results.
#include "HostChannel.hpp"
#include "IB2Oracle.hpp"
#include "../NativeDraw.hpp"
#include "xMetalAir.hpp"
#include <fstream>
#include <string>
using namespace xmetal::driver;
using namespace xmetal::driver::test;
using namespace xmetal::air;
namespace {
struct Peer final : Channel {
    Events events;
    HostChannel host{events};
    std::vector<NativeAdrenoAbiSubmit> submitted;
    bool merge = true, fifo = true;
    Peer()
    {
        host.params.max_bo_bytes = 16u << 20;
        host.device.va_size = 64u << 20;
        host.allowBatch = true;
    }
    bool concurrentWait() const override { return true; }
    bool poolTransientBOs() const override { return true; }
    bool hardwareFifo() const override { return fifo; }
    bool mergeHardwareSegments() const override { return merge; }
    size_t flightWindow() const override { return Session::maxFlightLimit; }
    IOReturn map(uint32_t token, void **address, uint64_t *bytes) override { return host.map(token, address, bytes); }
    IOReturn unmap(uint32_t token, void *address) override { return host.unmap(token, address); }
    IOReturn close() override { return host.close(); }
    size_t checked = 0, dedicated = 0, roots = 0, draws = 0, inlined = 0;
    size_t continued = 0, rawSyncs = 0, warCleanSyncs = 0, warDirtySyncs = 0, resizes = 0;
    size_t sysmemFlushed = 0, sysmemElided = 0;
    unsigned timestamps = 0, tiled = 0;
    void verifySubmit(const NativeAdrenoAbiSubmit &sub)
    {
        using sm8850gpu::pkt7;
        using sm8850gpu::pm4Parity;
        auto reg4 = [](uint32_t r, uint32_t n) constexpr -> uint32_t {
            return 0x40000000u | (pm4Parity(r) << 27) | (r << 8) | (pm4Parity(n) << 7) | n;
        };
        constexpr uint32_t event = pkt7(0x46,1), idle = pkt7(0x26,0);
        constexpr uint32_t barrier[] = {
            pkt7(0x17,1), 0x08000001u, event,0x21, event,0x20, event,0x19, event,0x18,
            event,0x1a, event,0x32, event,0x33, pkt7(0x12,0), idle, pkt7(0x13,0), pkt7(0x17,1),3
        };
        constexpr uint32_t prologue[] = {
            pkt7(0x17,1), 3, pkt7(0x63,1), 0, pkt7(0x19,1), 0, pkt7(0x1d,1), 0,
            event,0x21, event,0x20, event,0x19, event,0x18, event,0x28, event,0x33, idle
        };
        constexpr uint32_t direct[] = {event,0x21, event,0x31, idle};
        constexpr uint32_t gmem[] = {event,0x1a, event,0x31, idle};
        constexpr uint32_t rawSync[] = {event,0x21, event,0x33, idle};
        constexpr uint32_t warClean[] = {idle, event,0x19};
        constexpr uint32_t warDirty[] = {idle, event,0x21, event,0x19, event,0x33, idle};
        auto matchAt = [](const uint32_t *p, size_t n, const auto &pat) {
            return n >= std::size(pat) && !std::memcmp(p, pat, sizeof(pat));
        };
        auto isFullRender = [&](const NativeAdrenoAbiSubmitBuffer &ib) {
            const auto &bo = host.bo(ib.handle);
            const auto *p = static_cast<const uint32_t *>(bo.data);
            return ib.bytes >= sizeof(prologue) && !std::memcmp(p, prologue, sizeof(prologue));
        };
        auto isGmemIb = [&](const NativeAdrenoAbiSubmitBuffer &ib) {
            const auto &bo = host.bo(ib.handle);
            const auto *p = static_cast<const uint32_t *>(bo.data);
            size_t n = ib.bytes / 4;
            if (n > 21 && !std::memcmp(barrier, p + n - 21, sizeof(barrier))) n -= 21;
            return n >= std::size(gmem) && !std::memcmp(p + n - std::size(gmem), gmem, sizeof(gmem));
        };
        auto isContinuedSysmem = [&](const NativeAdrenoAbiSubmitBuffer &ib) {
            const auto &bo = host.bo(ib.handle);
            const auto *p = static_cast<const uint32_t *>(bo.data);
            const size_t n = ib.bytes / 4;
            return n != NativePassTiming::words && n != 21 && n > 0 && !isFullRender(ib) &&
                   !(n == 7 && p[0] == pkt7(0x75, 5));
        };
        bool prevSysmemHot = false;
        for (uint32_t idx = 0; idx < sub.buffer_count; ++idx) {
            const auto &ib = sub.buffers[idx];
            const auto &bo = host.bo(ib.handle);
            CHECK(ib.iova == bo.va && ib.bytes && !(ib.bytes & 3) && ib.bytes <= bo.bytes);
            const auto *p = static_cast<const uint32_t *>(bo.data);
            size_t n = ib.bytes / 4;
            if (n == NativePassTiming::words) {
                CHECK(p[0] == idle && p[3] == pkt7(0x3e,3) && p[n-1] == pkt7(0x12,0));
                ++timestamps;
                prevSysmemHot = false;
                continue;
            }
            if (n == 21 && !std::memcmp(barrier, p, sizeof(barrier))) {
                ++dedicated;
                prevSysmemHot = false;
                continue;
            }
            // A pure CP blit IB (28 bytes = 7 words) resets continuation state.
            if (n == 7 && p[0] == pkt7(0x75, 5)) {
                prevSysmemHot = false;
                continue;
            }
            CHECK(n > 5);
            const bool hasInlined = n > 21 && !std::memcmp(barrier, p + n - 21, sizeof(barrier));
            if (hasInlined) {
                ++inlined;
                n -= 21;
            }
            const bool full = matchAt(p, n, prologue);
            const bool nextIsContinued = !hasInlined && idx + 1 < sub.buffer_count &&
                                         isContinuedSysmem(sub.buffers[idx + 1]);
            bool isGmem = false;
            if (full) {
                if (isGmemIb(ib)) {
                    CHECK(n >= std::size(gmem) && !std::memcmp(p + n - std::size(gmem), gmem, sizeof(gmem)));
                    isGmem = true;
                    ++tiled;
                    prevSysmemHot = false;
                } else {
                    if (nextIsContinued) {
                        CHECK(!matchAt(p + n - std::size(direct), std::size(direct), direct));
                        ++sysmemElided;
                    } else {
                        CHECK(n >= std::size(direct) && !std::memcmp(p + n - std::size(direct), direct, sizeof(direct)));
                        ++sysmemFlushed;
                    }
                    prevSysmemHot = true;
                }
            } else {
                // Must be a slim SYSMEM continuation immediately following a hot SYSMEM IB.
                CHECK(prevSysmemHot);
                ++continued;
                size_t off = 0;
                if (matchAt(p + off, n - off, warDirty)) {
                    ++warDirtySyncs;
                    off += std::size(warDirty);
                } else if (matchAt(p + off, n - off, rawSync)) {
                    ++rawSyncs;
                    off += std::size(rawSync);
                } else if (matchAt(p + off, n - off, warClean)) {
                    ++warCleanSyncs;
                    off += std::size(warClean);
                }
                if (n - off >= 2 && p[off] == reg4(0x8230, 1) && p[off + 1] == 0u) off += 2;
                if (n - off >= 6 && p[off] == reg4(0x8235, 2) && p[off + 3] == reg4(0x8507, 2)) {
                    ++resizes;
                    off += 6;
                }
                CHECK(n - off >= 1 && p[off] == reg4(0x8870, 8));
                if (nextIsContinued) {
                    CHECK(n - off >= std::size(direct) &&
                          std::memcmp(p + n - std::size(direct), direct, sizeof(direct)) != 0);
                    ++sysmemElided;
                } else {
                    CHECK(n - off >= std::size(direct) &&
                          !std::memcmp(p + n - std::size(direct), direct, sizeof(direct)));
                    ++sysmemFlushed;
                }
                prevSysmemHot = true;
            }
            CHECK(!isGmem || !prevSysmemHot);
            ++roots;
            size_t children = 0;
            CHECK(ib2_test::walk(p, n, [&](size_t, bool reg, uint32_t key, const uint32_t *v, uint32_t count) {
                if (reg) return true;
                CHECK(key != 0x38);
                if (key != 0x3f) return true;
                ++children;
                CHECK(count == 3 && v[2] && v[2] <= 0xfffff);
                const auto child = ib2_test::address(v);
                CHECK(child >= ib.iova + ib.bytes && !(child & 3));
                const uint64_t offset = child - ib.iova;
                CHECK(offset < bo.bytes && v[2] <= (bo.bytes - offset) / 4);
                size_t ops = 0;
                CHECK(ib2_test::walk(p + offset/4, v[2], [&](size_t, bool childReg, uint32_t childKey, const uint32_t *params, uint32_t length) {
                    if (childReg) return true;
                    CHECK(childKey == 0x38 && length == 3 && params[2] == 3);
                    ++ops;
                    return true;
                }));
                CHECK(ops == 2);
                draws += ops;
                return true;
            }));
            CHECK(children == 1);
            if (hasInlined) prevSysmemHot = false;
        }
    }
    IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t m) override
    {
        if (method == NativeAdrenoMethodSubmit) {
            NativeAdrenoAbiSubmit sub{};
            CHECK(in && n == sizeof(sub) && out && m == sizeof(NativeAdrenoAbiSubmitReply));
            std::memcpy(&sub,in,n);
            CHECK(sub.buffer_count && sub.buffer_count <= NativeAdrenoAbiMaxBuffers);
            submitted.push_back(sub);
            const NativeAdrenoAbiSubmitReply reply{++events.submissions};
            std::memcpy(out,&reply,sizeof(reply));
            return kIOReturnSuccess;
        }
        if (method == NativeAdrenoMethodWaitFence) {
            NativeAdrenoAbiWaitFence wf{};
            CHECK(in && n == sizeof(wf) && !out && !m);
            std::memcpy(&wf,in,n);
            CHECK(wf.fence <= submitted.size());
            ++events.waits;
            while (checked < wf.fence) {
                verifySubmit(submitted[checked++]);
            }
            return kIOReturnSuccess;
        }
        return host.call(method,in,n,out,m);
    }
};
}
int main(int argc,char **argv)
{
    CHECK(argc == 2);
    std::ifstream f(argv[1],std::ios::binary);
    std::vector<uint8_t> code((std::istreambuf_iterator<char>(f)),{});
    std::string why;
    auto lib = Library::open(code.data(),code.size(),why);
    CHECK(lib);
    auto vs = lib->compile(0x44050a31,"passVertex",Stage::Vertex,0,why);
    auto fs = lib->compile(0x44050a31,"passFragment",Stage::Fragment,0,why);
    CHECK(vs && fs);
    for (unsigned variant : {0u,1u,2u}) {
        const bool merge = variant == 0, fifo = variant != 2;
        auto ch = std::make_unique<Peer>();
        Peer *peer = ch.get();
        peer->merge = merge;
        peer->fifo = fifo;
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(ch),session));
        std::unique_ptr<Buffer> verts,color;
        CHECK(!session->newBuffer(256,verts) && !session->newBuffer(64*256,color));
        auto pair = [&](Session::Batch &batch, bool tiled) {
            namespace a = xmetal::a8xx;
            auto scope = std::make_shared<RenderScope>();
            scope->pass.size = {64,64};
            scope->pass.mode = tiled ? a::RenderMode::Gmem : a::RenderMode::Sysmem;
            scope->pass.count = 1;
            scope->pass.attachments[0] = {
                {a::Format::BGRA8Unorm,a::Placement::Linear,64,64,a::Color,1,256},
                a::LoadOp::Load,a::StoreOp::Store};
            NativeDraw::Pass pass{verts.get(),0,0,*color,64,64,256,TextureFormat::BGRA8Unorm};
            pass.scope = scope;
            CHECK(!NativeDraw::append(batch,*vs,*fs,pass));
            CHECK(!NativeDraw::append(batch,*vs,*fs,pass));
        };
        for (unsigned groups : {64u,65u,96u,128u,129u}) {
            if (!merge && groups != 65) continue;
            Session::Batch batch(*session,Session::Programs::OneShot);
            for (unsigned i = 0; i < groups; ++i) {
                pair(batch, (i/2)%2);
                if (i+1 < groups) batch.encoderBoundary();
            }
            const size_t start = peer->submitted.size(), waits = peer->events.waits;
            peer->dedicated = peer->inlined = peer->roots = peer->draws = peer->tiled = 0;
            peer->continued = peer->rawSyncs = peer->warCleanSyncs = peer->warDirtySyncs = peer->resizes = 0;
            peer->sysmemFlushed = peer->sysmemElided = 0;
            Session::Ticket ticket;
            CHECK(!batch.submit(1000000000ULL,ticket));
            const auto partial = peer->events.waits - waits;
            Completion done{};
            CHECK(!session->retire(ticket,done) && done.retired);
            size_t wires = 0;
            for (size_t i = start; i < peer->submitted.size(); ++i) wires += peer->submitted[i].buffer_count;
            const auto jobs = peer->submitted.size()-start;
            std::printf("merge=%u fifo=%u groups=%u jobs=%zu sync_before_final=%llu ibs=%zu dedicated=%zu inlined=%zu roots=%zu draws=%zu continued=%zu flushed=%zu elided=%zu\n",
                unsigned(merge),unsigned(fifo),groups,jobs,(unsigned long long)partial,wires,peer->dedicated,peer->inlined,peer->roots,peer->draws,
                peer->continued,peer->sysmemFlushed,peer->sysmemElided);
            std::fflush(stdout);
            CHECK(peer->roots == groups && peer->draws == groups*2);
            CHECK(peer->tiled == 2*(groups/4));
            const size_t expectedJobs = merge ? (groups + 127)/128 : groups;
            CHECK(jobs == expectedJobs);
            CHECK(partial == (merge ? 0 : jobs - (fifo ? Session::maxFlightLimit : 1)));
            CHECK(wires == groups && !peer->inlined && !peer->dedicated);
            if (merge) {
                CHECK(peer->continued == groups / 4);
                CHECK(peer->sysmemElided == peer->continued);
                CHECK(peer->sysmemFlushed == (groups - peer->tiled) - peer->sysmemElided);
            } else {
                CHECK(!peer->continued && !peer->sysmemElided);
            }
        }
        if (merge) {
            // A CP writer before the last render of one segment, and
            // after the first render of another, protects both edges.
            std::unique_ptr<Buffer> stamp;
            CHECK(!session->newBuffer(32,stamp));
            Session::Batch batch(*session,Session::Programs::OneShot);
            CHECK(!batch.timestamp(stamp.get(),0,true));
            pair(batch,true);
            batch.encoderBoundary();
            pair(batch,false);
            batch.encoderBoundary();
            pair(batch,true);
            CHECK(!batch.timestamp(stamp.get(),8,true));
            Session::Ticket ticket;
            CHECK(!batch.submit(1000000000ULL,ticket));
            Completion done{};
            CHECK(!session->retire(ticket,done) && done.retired);
            CHECK(peer->timestamps==2 && peer->dedicated==2 && !peer->inlined);
            const auto &mixed = peer->submitted.back();
            CHECK(mixed.buffer_count==7 && mixed.buffers[2].bytes==84 && mixed.buffers[4].bytes==84);
            // Cross-IB SYSMEM continuation regressions:
            // (a) 129 consecutive independent SYSMEM IBs across a physical cut.
            // (b) RAW (RT write -> GPU read) injects 0x21 + 0x33 + WFI.
            // (c) WAR (GPU read -> RT write) injects WFI + 0x19 (or WFI+0x21+0x19+0x33+WFI when dirty).
            // (d) Size change re-emits 0x8235 + 0x8507.
            // (e) Final IB before batch end, physical cut, GMEM, and blit ALWAYS flushes.
            // (f) >32 distinct dirty color BOs cleanly flush on overflow.
            auto pairCustom = [&](Session::Batch &b, Buffer &rt, Buffer *vb, uint32_t w, uint32_t h, uint32_t pitch, bool tiled) {
                namespace a = xmetal::a8xx;
                auto scope = std::make_shared<RenderScope>();
                scope->pass.size = {w, h};
                scope->pass.mode = tiled ? a::RenderMode::Gmem : a::RenderMode::Sysmem;
                scope->pass.count = 1;
                scope->pass.attachments[0] = {
                    {a::Format::BGRA8Unorm,a::Placement::Linear,w,h,a::Color,1,pitch},
                    a::LoadOp::Load,a::StoreOp::Store};
                NativeDraw::Pass pass{vb,0,0,rt,w,h,pitch,TextureFormat::BGRA8Unorm};
                pass.scope = scope;
                CHECK(!NativeDraw::append(b,*vs,*fs,pass));
                CHECK(!NativeDraw::append(b,*vs,*fs,pass));
            };
            {
                Session::Batch b(*session, Session::Programs::OneShot);
                for (unsigned i = 0; i < 129; ++i) {
                    pairCustom(b, *color, verts.get(), 64, 64, 256, false);
                    if (i + 1 < 129) b.encoderBoundary();
                }
                const size_t start = peer->submitted.size();
                peer->continued = peer->rawSyncs = peer->warCleanSyncs = peer->warDirtySyncs = 0;
                peer->resizes = peer->sysmemFlushed = peer->sysmemElided = 0;
                Session::Ticket ticket;
                CHECK(!b.submit(1000000000ULL, ticket));
                Completion done{};
                CHECK(!session->retire(ticket, done) && done.retired);
                CHECK(peer->submitted.size() - start == 2);
                // First submit: 128 IBs (1 full prefix + 127 continuations; 127 elided epilogues + 1 mandatory cut flush).
                // Second submit: 1 IB (full prefix + 1 mandatory end-of-batch flush).
                CHECK(peer->continued == 127 && peer->sysmemElided == 127 && peer->sysmemFlushed == 2);
                CHECK(!peer->rawSyncs && !peer->warCleanSyncs && !peer->warDirtySyncs && !peer->resizes);
            }
            {
                std::unique_ptr<Buffer> rtA, rtB, rtC;
                CHECK(!session->newBuffer(128*512, rtA) && !session->newBuffer(128*512, rtB) &&
                      !session->newBuffer(128*512, rtC));
                Session::Batch b(*session, Session::Programs::OneShot);
                // 0: write rtA (64x64), read verts
                pairCustom(b, *rtA, verts.get(), 64, 64, 256, false);
                b.encoderBoundary();
                // 1: resize to 128x64, read rtA as GPU buffer -> RAW sync (0x21+0x33+WFI) + resize
                pairCustom(b, *rtB, rtA.get(), 128, 64, 512, false);
                b.encoderBoundary();
                // 2: read rtC (clean), write rtB -> same target WAW, no sync
                pairCustom(b, *rtB, rtC.get(), 128, 64, 512, false);
                b.encoderBoundary();
                // 3: write rtC (was read by 2 while rtB is dirty) -> dirty WAR sync (WFI+0x21+0x19+0x33+WFI)
                pairCustom(b, *rtC, verts.get(), 128, 64, 512, false);
                b.encoderBoundary();
                // 4: GMEM pass forces mandatory flush on 3
                pairCustom(b, *color, verts.get(), 64, 64, 256, true);
                b.encoderBoundary();
                // 5: SYSMEM pass followed by blit forces mandatory flush on 5
                pairCustom(b, *rtA, verts.get(), 64, 64, 256, false);
                b.encoderBoundary();
                const Copy cp{rtA.get(), 0, rtB.get(), 0, 256};
                CHECK(!b.blit(&cp, 1));
                peer->continued = peer->rawSyncs = peer->warCleanSyncs = peer->warDirtySyncs = 0;
                peer->resizes = peer->sysmemFlushed = peer->sysmemElided = 0;
                Session::Ticket ticket;
                CHECK(!b.submit(1000000000ULL, ticket));
                Completion done{};
                CHECK(!session->retire(ticket, done) && done.retired);
                CHECK(peer->continued == 3 && peer->rawSyncs == 1 && peer->warDirtySyncs == 1 &&
                      peer->resizes == 1 && peer->sysmemElided == 3 && peer->sysmemFlushed == 2);
            }
            {
                // Overflow test: 36 distinct color RT BOs (>32 cap) must cleanly keep epilogue & reset.
                std::vector<std::unique_ptr<Buffer>> rts(36);
                for (auto &rt : rts) CHECK(!session->newBuffer(64*256, rt));
                Session::Batch b(*session, Session::Programs::OneShot);
                for (size_t i = 0; i < rts.size(); ++i) {
                    pairCustom(b, *rts[i], verts.get(), 64, 64, 256, false);
                    if (i + 1 < rts.size()) b.encoderBoundary();
                }
                peer->continued = peer->sysmemFlushed = peer->sysmemElided = 0;
                Session::Ticket ticket;
                CHECK(!b.submit(1000000000ULL, ticket));
                Completion done{};
                CHECK(!session->retire(ticket, done) && done.retired);
                // 0..32 continue onto prior (32 continuations), 32 overflows on add so keeps epilogue & resets;
                // 33 starts fresh, 34..35 continue (+2 => 34 continuations, 34 elided, 2 flushed: 32 and 35).
                CHECK(peer->continued == 34 && peer->sysmemElided == 34 && peer->sysmemFlushed == 2);
            }
        }
        verts.reset();
        color.reset();
        CHECK(!session->close());
    }
    std::puts("PASS grouped A840 PM4 root, nested draw bounds and hardware barriers on host");
}
