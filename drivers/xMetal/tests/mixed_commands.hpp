// SPDX-License-Identifier: BSD-2-Clause-Patent
// Included by test_render.mm to exercise the same Objective-C encoders and
// compiler products in every optimization/sanitizer configuration.
#pragma once

namespace mixed {
enum class Failure { None, Submit, Zero, Stale, Older, Wide, Timeout, Fault, Suspend, Release };

struct Peer final : Channel {
    HostChannel host;
    Failure failure = Failure::None;
    unsigned failAllocation = 0;
    bool wrapFirst = false;
    bool multiChunk = false;
    std::vector<uint32_t> chunkCounts;
    std::vector<char> order;
    std::vector<unsigned> transfers;
    std::set<uint64_t> programs, tables, commands;
    std::vector<std::pair<uint64_t, std::vector<uint8_t>>> snapshots;
    std::vector<uint64_t> computeSources;
    explicit Peer(Events &events) : host(events)
    {
        host.allowBatch = true;
        host.device.va_size = 32u << 20;
        host.params.max_bo_bytes = 16u << 20;
    }
    IOReturn map(uint32_t t, void **a, uint64_t *n) override { return host.map(t,a,n); }
    IOReturn unmap(uint32_t t, void *a) override { return host.unmap(t,a); }
    IOReturn close() override { return host.close(); }

    void draws(const NativeAdrenoAbiSubmitBuffer &ib, const uint32_t *jump)
    {
        const uint64_t base = jump[1] | (uint64_t(jump[2]) << 32);
        CHECK(base == ib.iova + 4096 && ib.bytes <= 4096 && jump[3] && jump[3] <= 0xfffff);
        CHECK(4096 + jump[3] * 4ull <= host.bo(ib.handle).bytes);
        const auto *p = reinterpret_cast<const uint32_t *>(host.translate(base, jump[3] * 4, 1));
        const auto *end = p + jump[3];
        unsigned stages = 0, count = 0;
        while (p < end) {
            const uint32_t type = *p >> 28;
            CHECK(type == 4 || type == 7);
            const auto words = *p & (type == 4 ? 0x7fu : 0x3fffu);
            CHECK(end - p > words);
            if (type == 4) {
                const auto reg = (*p >> 8) & 0x3ffff;
                if (reg == 0xa81b || reg == 0xa982) {
                    CHECK(words == 3);
                    const uint64_t va = p[2] | uint64_t(p[3]) << 32;
                    bool found = false;
                    for (const auto &[key, b] : host.bos) if (b.va == va) {
                        CHECK(key != ib.handle && b.permissions == 1 && b.data && !b.mapped && !b.leased);
                        found = true;
                        programs.insert(va);
                    }
                    CHECK(found);
                    stages |= reg == 0xa81b ? 1 : 2;
                }
                if (reg == 0xa00e) CHECK(words == 2 && p[1] == count % 8);
            } else {
                const auto op = (*p >> 16) & 0x7f;
                CHECK(op != 0x3f && op != 0x26 && op != 0x46);
                if (op == 0x38) {
                    CHECK(stages == 3 && words == 3 && p[2] == 1 && p[3] == 3);
                    order.push_back('D');
                    ++count;
                }
            }
            p += 1 + words;
        }
        CHECK(count > 1 && stages == 3);
    }

    void snapshot()
    {
        snapshots.clear();
        order.clear();
        transfers.clear();
        programs.clear();
        tables.clear();
        commands.clear();
        computeSources.clear();
        const auto &batch = host.batch;
        chunkCounts.push_back(batch.buffer_count);
        for (unsigned i = 0; i < batch.buffer_count; ++i) {
            const auto &ib = batch.buffers[i];
            CHECK(commands.insert(ib.iova).second);
            const auto *w = reinterpret_cast<uint32_t *>(host.translate(ib.iova, ib.bytes, 1));
            if (w[0] == 0x70758005) {
                CHECK(!(ib.bytes % 28));
                transfers.push_back(i);
                order.push_back('B');
                continue;
            }
            const auto &prefix = sm8850gpu::context::prefix;
            const bool hasPrefix = ib.bytes > prefix.size()*4 && std::equal(prefix.begin(), prefix.end(), w);
            // Decode the actual SP program bases. A previous instruction
            // allocation may be used by several command buffers in the IB list.
            auto resource = [&](uint32_t reg, uint32_t words, unsigned offset) -> HostChannel::Object & {
                const auto *body = w + (hasPrefix ? prefix.size() : 0);
                const auto *end = w + ib.bytes/4;
                const uint32_t header = 0x40000000u | (uint32_t(!__builtin_parity(reg)) << 27) |
                    (reg << 8) | (uint32_t(!__builtin_parity(words)) << 7) | words;
                auto *p = std::find(body, end, header);
                CHECK(p != end && end - p > words && offset + 1 <= words);
                const auto va = p[offset] | (uint64_t(p[offset+1]) << 32);
                for (auto &[key, object] : host.bos) {
                    if (object.va != va) continue;
                    CHECK(key != ib.handle && object.mapped && object.leased && object.permissions == 1);
                    return object;
                }
                CHECK(false);
            };
            const uint32_t *jump = nullptr;
            if (ib.bytes >= 36 && *(w + ib.bytes/4 - 9) == 0x70bf8003) jump = w + ib.bytes/4 - 9;
            else if (ib.bytes >= 16 && *(w + ib.bytes/4 - 4) == 0x70bf8003) jump = w + ib.bytes/4 - 4;
            if (!hasPrefix) {
                CHECK(i > 0 && !order.empty() && order.back() == 'D');
                if (jump) {
                    draws(ib, jump);
                } else {
                    auto &v = host.program(ib,0xa81b), &f = host.program(ib,0xa982);
                    CHECK(v.va != f.va);
                    programs.insert(v.va);
                    programs.insert(f.va);
                    order.push_back('D');
                }
            } else if (jump) {
                draws(ib, jump);
            } else if (ib.bytes == (prefix.size()+455)*4 || ib.bytes == (prefix.size()+450)*4) {
                auto &v = host.program(ib,0xa81b), &f = host.program(ib,0xa982);
                CHECK(v.va != f.va);
                programs.insert(v.va);
                programs.insert(f.va);
                order.push_back('D');
            } else {
                auto &c = host.program(ib,0xa9b3);
                auto &table = resource(ib.bytes == (prefix.size()+84)*4 ? 0xa9e6 : 0xa9f8,2,1);
                CHECK(tables.insert(table.va).second && table.va != c.va);
                programs.insert(c.va);
                if (ib.bytes == (prefix.size()+84)*4) order.push_back('T');
                else {
                    CHECK(ib.bytes == (prefix.size()+68)*4);
                    const auto *d = static_cast<const uint32_t *>(table.data);
                    computeSources.push_back(d[0] | (uint64_t(d[1] & 0x1ffff) << 32));
                    order.push_back('C');
                }
            }
        }
        for (const auto &[id, object] : host.bos) {
            if (object.permissions != 1) continue;
            // Other live pipelines are also resident. This submission must
            // keep every referenced BO stable until retirement.
            if (!object.mapped && !programs.count(object.va)) {
                CHECK(!object.leased && !tables.count(object.va) && !commands.count(object.va));
                continue;
            }
            auto *start = static_cast<const uint8_t *>(object.data);
            snapshots.emplace_back(id, std::vector<uint8_t>(start, start + object.bytes));
        }
        if (multiChunk) CHECK(snapshots.size() >= commands.size() + programs.size() + tables.size());
        else CHECK(snapshots.size() == commands.size() + programs.size() + tables.size());
        for (auto addr : commands) CHECK(!tables.count(addr) && !programs.count(addr));
        for (auto addr : tables) CHECK(!programs.count(addr));
    }
    IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t bytes) override
    {
        if (method == NativeAdrenoMethodBoAlloc && host.events.allocations+1 == failAllocation)
            return kIOReturnNoMemory;
        if (method == NativeAdrenoMethodBoFree && failure == Failure::Release) return kIOReturnIOError;
        if (method == NativeAdrenoMethodSubmit) {
            if (failure == Failure::Submit) return kIOReturnIOError;
            host.zeroFence = failure == Failure::Zero;
            CHECK(!host.call(method,in,n,out,bytes));
            snapshot();
            if (wrapFirst && host.events.submissions == 1) {
                const NativeAdrenoAbiSubmitReply last{UINT32_MAX};
                std::memcpy(out, &last, sizeof(last));
            }
            if (failure == Failure::Stale || failure == Failure::Older || failure == Failure::Wide) {
                const NativeAdrenoAbiSubmitReply malformed{failure == Failure::Wide ?
                    (UINT64_C(1) << 32) + 1 : host.events.submissions - (failure == Failure::Older ? 2 : 1)};
                std::memcpy(out, &malformed, sizeof(malformed));
            }
            return kIOReturnSuccess;
        }
        if (method != NativeAdrenoMethodWaitFence) return host.call(method,in,n,out,bytes);
        NativeAdrenoAbiWaitFence wait{};
        CHECK(in && n == sizeof(wait) && !out && !bytes && host.busy);
        std::memcpy(&wait,in,n);
        const auto issued = wrapFirst && host.events.submissions == 1 ? UINT32_MAX : host.events.submissions;
        CHECK(wait.fence == issued && wait.timeout_ns == 1000000000ULL);
        for (const auto &[id, data] : snapshots) {
            const auto &b = host.bo(id);
            const bool mapped = !programs.count(b.va);
            CHECK(b.mapped == mapped && b.leased == mapped &&
                  b.bytes == data.size() && !std::memcmp(b.data, data.data(), b.bytes));
        }
        ++host.events.waits;
        if (failure == Failure::Timeout) return kIOReturnTimeout;
        // Only explicit CP_MEMCPY is replayed. No shader is evaluated by the peer.
        for (const auto i : transfers) host.replay(host.batch.buffers[i]);
        host.busy = false;
        host.faults += failure == Failure::Fault;
        host.suspends += failure == Failure::Suspend;
        return kIOReturnSuccess;
    }
};

void complete(xMetalCommandBuffer *cmd, bool accepted, bool success)
{
    __block unsigned scheduled = 0, completed = 0;
    [cmd addScheduledHandler:^(xMetalCommandBuffer *c) {
        CHECK(c.submittedFence && !scheduled && !completed && c.status == MTLCommandBufferStatusScheduled);
        ++scheduled;
    }];
    [cmd addCompletedHandler:^(xMetalCommandBuffer *c) {
        CHECK(scheduled == unsigned(accepted) && !completed && bool(c.submittedFence) == accepted);
        CHECK(c.status == (success ? MTLCommandBufferStatusCompleted : MTLCommandBufferStatusError));
        CHECK(bool(c.error) != success);
        ++completed;
    }];
    [cmd commit];
    [cmd waitUntilScheduled];
    [cmd waitUntilCompleted];
    CHECK(scheduled == unsigned(accepted) && completed == 1);
}

struct Commands {
    xMetalDevice *device;
    xMetalCommandQueue *q;
    xMetalComputePipelineState *cs, *tx, *alternate;
    xMetalRenderPipelineState *rs;
    xMetalBuffer *a, *b, *c;
    xMetalTexture *color, *sample, *store;
    Commands(NSString *dir, const std::shared_ptr<Session> &session)
    {
        device = [[xMetalDevice alloc] initWithSession:session];
        q = [device newCommandQueue];
        auto lib = library(device,dir);
        auto compute = [&](NSString *name) {
            return [device newComputePipelineStateWithFunction:[lib newFunctionWithName:name] error:nullptr];
        };
        cs = compute(@"increment");
        tx = compute(@"copyPixels");
        alternate = compute(@"blendBits");
        const auto fmt = MTLPixelFormatBGRA8Unorm;
        rs = [device newRenderPipelineStateWithDescriptor:pipeline(lib,fmt,@"passVertex",@"passFragment")
                                                   error:nullptr];
        a = [device newBufferWithLength:512 options:0];
        b = [device newBufferWithLength:512 options:0];
        c = [device newBufferWithLength:512 options:0];
        color = texture(device,fmt,64,64);
        sample = texture(device,fmt,64,64,MTLTextureUsageShaderRead|MTLTextureUsageRenderTarget);
        store = texture(device,fmt,64,64,MTLTextureUsageShaderWrite|MTLTextureUsageRenderTarget);
        CHECK(cs && tx && alternate && rs && a && b && c && color && sample && store);
        std::memset(a.contents,0x37,512);
    }
    void copy(xMetalCommandBuffer *cmd, xMetalBuffer *src, xMetalBuffer *dst, NSUInteger at = 0,
              NSUInteger bytes = 4)
    {
        auto e = [cmd blitCommandEncoder];
        [e copyFromBuffer:src sourceOffset:0 toBuffer:dst destinationOffset:at size:bytes];
        [e endEncoding];
    }
    void dispatch(xMetalCommandBuffer *cmd, unsigned count = 1)
    {
        auto e = [cmd computeCommandEncoder];
        [e setComputePipelineState:cs];
        for (unsigned i = 0; i < count; ++i) {
            [e setBuffer:a offset:(i%2)*256 atIndex:0];
            [e setBuffer:b offset:(i%2)*256 atIndex:1];
            [e dispatchThreads:MTLSizeMake(64,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
        }
        [e setBuffer:nil offset:0 atIndex:0];
        [e endEncoding];
    }
    void pixels(xMetalCommandBuffer *cmd)
    {
        auto e = [cmd computeCommandEncoder];
        [e setComputePipelineState:tx];
        [e setTexture:sample atIndex:0];
        [e setTexture:store atIndex:1];
        [e dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
        [e setTexture:nil atIndex:1];
        [e endEncoding];
    }
    void draw(xMetalCommandBuffer *cmd, xMetalTexture *target, unsigned count = 1)
    {
        auto e = [cmd renderCommandEncoderWithDescriptor:pass(target)];
        [e setRenderPipelineState:rs];
        [e setVertexBuffer:a offset:0 atIndex:0];
        for (unsigned i = 0; i < count; ++i)
            [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:i%8 vertexCount:3];
        [e endEncoding];
    }
    xMetalCommandBuffer *four()
    {
        auto cmd = [q commandBuffer];
        copy(cmd,a,c);
        dispatch(cmd);
        copy(cmd,a,c,4);
        draw(cmd,color);
        return cmd;
    }
};

void exercise(Commands &w, Peer &wire)
{
    const auto &events = wire.host.events;
    wire.wrapFirst = true;
    auto cmd = [w.q commandBuffer];
    auto fill = [cmd blitCommandEncoder];
    [fill fillBuffer:w.c range:NSMakeRange(0,4) value:0xa7];
    [fill endEncoding];
    w.copy(cmd,w.a,w.c,4);
    w.dispatch(cmd,2);
    w.copy(cmd,w.a,w.c,8);
    w.pixels(cmd);
    w.draw(cmd,w.color,2);
    w.copy(cmd,w.a,w.c,12);
    w.draw(cmd,w.color);
    complete(cmd,true,true);
    const char order[] = "BCCBTDDBD";
    CHECK(events.submissions == 1 && events.waits == 1 && cmd.submittedFence == UINT32_MAX);
    CHECK(wire.order.size() == sizeof(order)-1);
    CHECK(wire.programs.size() == 4 && wire.tables.size() == 3 && wire.snapshots.size() == 15);
    CHECK(std::equal(wire.order.begin(),wire.order.end(),order));
    CHECK(wire.computeSources.size() == 2 && wire.computeSources[0] == w.a.gpuAddress &&
          wire.computeSources[1] == w.a.gpuAddress + 256);
    auto *result = static_cast<const uint32_t *>(w.c.contents);
    CHECK(result[0] == 0xa7a7a7a7 && result[1] == 0x37373737 && result[2] == result[1] && result[3] == result[1]);

    // Cross-engine RAW, WAR and WAW automatically split across segment barriers
    // (cases 0..4, 9..10); malformed alignment and overflow boundaries (cases 5..8)
    // must still reject with zero allocations or submissions.
    unsigned expectedSubmits = 1;
    for (unsigned i = 0; i < 11; ++i) @autoreleasepool {
        const unsigned before = events.allocations;
        const bool splits = i <= 4 || i >= 9;
        wire.multiChunk = splits;
        wire.chunkCounts.clear();
        auto cmdCase = [w.q commandBuffer];
        switch (i) {
        case 0: w.dispatch(cmdCase); w.draw(cmdCase,w.color); w.copy(cmdCase,w.b,w.c); break;
        case 1: w.copy(cmdCase,w.c,w.a); w.dispatch(cmdCase); break;
        case 2: w.draw(cmdCase,w.color); w.copy(cmdCase,w.c,w.a); break;
        case 3: w.draw(cmdCase,w.sample); w.pixels(cmdCase); break;
        case 4: w.pixels(cmdCase); w.draw(cmdCase,w.store); break;
        case 5: w.dispatch(cmdCase); w.draw(cmdCase,w.color); w.copy(cmdCase,w.a,w.c,0,3); break;
        case 6: w.dispatch(cmdCase,maxCommandOperations+1); break;
        case 7: w.dispatch(cmdCase,maxCommandOperations); w.copy(cmdCase,w.a,w.c); break;
        case 8: w.copy(cmdCase,w.a,w.c); w.dispatch(cmdCase,maxCommandOperations); break;
        case 9: {
            w.dispatch(cmdCase);
            auto previous = w.cs;
            w.cs = w.alternate;
            w.dispatch(cmdCase);
            w.cs = previous;
            break;
        }
        case 10: {
            w.dispatch(cmdCase);
            auto previous = w.a;
            w.a = w.b;
            w.b = previous;
            w.dispatch(cmdCase);
            w.b = w.a;
            w.a = previous;
            break;
        }
        }
        complete(cmdCase, splits, splits);
        if (splits) {
            expectedSubmits += 2;
            CHECK(events.submissions == expectedSubmits && events.waits == expectedSubmits &&
                  wire.chunkCounts.size() == 2);
        } else {
            CHECK(events.submissions == expectedSubmits && events.allocations == before);
        }
    }
    wire.multiChunk = false;
    wire.chunkCounts.clear();
    // case 0 copied zeroed w.b into w.c and case 1/2 copied w.c into w.a; restore 0x37 for later tests.
    CHECK(static_cast<const uint32_t *>(w.a.contents)[0] == 0);
    std::memset(w.a.contents, 0x37, 512);
    for (unsigned i = 1; i <= 5; ++i) @autoreleasepool {
        const auto bytes = w.device.currentAllocatedSize;
        const auto old = events.allocations - events.frees;
        wire.failAllocation = events.allocations + i;
        complete(w.four(),false,false);
        CHECK(events.submissions == expectedSubmits && events.waits == expectedSubmits && !wire.host.busy);
        CHECK(events.allocations - events.frees == old && w.device.currentAllocatedSize == bytes);
    }
    wire.failAllocation = 0;
    complete(w.four(),true,true);
    ++expectedSubmits;
    CHECK(events.submissions == expectedSubmits && events.waits == expectedSubmits && wire.order.size() == 4);
    for (unsigned tail = 0; tail <= 1; ++tail) {
        auto full = [w.q commandBuffer];
        w.dispatch(full,NativeAdrenoAbiMaxBuffers-tail);
        if (tail) w.copy(full,w.a,w.c);
        complete(full,true,true);
        ++expectedSubmits;
        CHECK(wire.order.size() == NativeAdrenoAbiMaxBuffers && wire.order.back() == (tail?'B':'C'));
        CHECK(events.submissions == expectedSubmits && events.waits == events.submissions);
        CHECK(wire.programs.size() == 1 && wire.tables.size() == NativeAdrenoAbiMaxBuffers-tail &&
              wire.snapshots.size() == 2 * NativeAdrenoAbiMaxBuffers + 1 - tail);
    }

    // Distinct encoders still allocate separate streams. Faulting the
    // second must roll back the first, including the nested draw stream.
    const auto bytes = w.device.currentAllocatedSize;
    const unsigned prior = events.allocations;
    wire.failAllocation = prior + 2;
    auto partial = [w.q commandBuffer];
    w.draw(partial,w.color,2);
    w.draw(partial,w.color,2);
    complete(partial,false,false);
    CHECK(events.submissions == expectedSubmits && events.allocations == prior + 1 &&
          w.device.currentAllocatedSize == bytes && !wire.host.busy);
    wire.failAllocation = 0;
    std::set<uint64_t> firstCode;
    for (unsigned pass = 0; pass < 2; ++pass) {
        auto many = [w.q commandBuffer];
        for (unsigned i = 0; i < NativeAdrenoAbiMaxBuffers; ++i) w.draw(many,w.color);
        auto before = events.allocations, maps = events.maps;
        complete(many,true,true);
        ++expectedSubmits;
        if (!pass) firstCode = wire.programs;
        CHECK(wire.programs == firstCode && events.maps - maps == NativeAdrenoAbiMaxBuffers);
        CHECK(wire.programs.size() == 2 && wire.tables.empty() &&
              wire.commands.size() == NativeAdrenoAbiMaxBuffers);
        CHECK(events.allocations - before == NativeAdrenoAbiMaxBuffers &&
              wire.snapshots.size() == 2 + NativeAdrenoAbiMaxBuffers &&
              events.submissions == expectedSubmits && events.waits == events.submissions &&
              w.device.currentAllocatedSize == bytes);
    }
    std::puts("PASS two batches of 128 draws, 2 resident pages, 0 repeated code uploads, 128 private IBs each");
    for (unsigned pass = 0; pass < 2; ++pass) {
        auto many = [w.q commandBuffer];
        w.draw(many,w.color,NativeAdrenoAbiMaxBuffers);
        auto before = events.allocations, maps = events.maps;
        complete(many,true,true);
        ++expectedSubmits;
        CHECK(wire.programs == firstCode && events.maps == maps + 1 && events.allocations == before + 1);
        CHECK(wire.commands.size() == 1 && wire.order == std::vector<char>(NativeAdrenoAbiMaxBuffers,'D'));
        CHECK(wire.snapshots.size() == 3 && events.submissions == expectedSubmits &&
              events.waits == events.submissions && w.device.currentAllocatedSize == bytes);
    }
    std::puts("PASS two 128-draw encoders, 1 command allocation each, 1 IB2, 0 inter-draw waits and 0 code reuploads");
    // >128 draws inside one render pass still merge into 1 IB2 and 1 kernel submission.
    {
        auto many = [w.q commandBuffer];
        w.draw(many, w.color, 200);
        auto before = events.allocations, maps = events.maps;
        complete(many, true, true);
        ++expectedSubmits;
        CHECK(wire.programs == firstCode && events.maps == maps + 1 && events.allocations == before + 1);
        CHECK(wire.commands.size() == 1 && wire.order == std::vector<char>(200, 'D'));
        CHECK(wire.snapshots.size() == 3 && events.submissions == expectedSubmits &&
              events.waits == events.submissions && w.device.currentAllocatedSize == bytes);
    }
    // >128 independent operations automatically chunk into <=128-IB submissions.
    {
        wire.multiChunk = true;
        wire.chunkCounts.clear();
        auto chunked = [w.q commandBuffer];
        w.dispatch(chunked, NativeAdrenoAbiMaxBuffers + 2);
        complete(chunked, true, true);
        expectedSubmits += 2;
        CHECK(wire.chunkCounts == (std::vector<uint32_t>{NativeAdrenoAbiMaxBuffers, 2}));
        CHECK(events.submissions == expectedSubmits && events.waits == expectedSubmits && w.device.currentAllocatedSize == bytes);

        wire.chunkCounts.clear();
        auto chunkedTail = [w.q commandBuffer];
        w.dispatch(chunkedTail, NativeAdrenoAbiMaxBuffers);
        w.copy(chunkedTail, w.a, w.c, 16);
        complete(chunkedTail, true, true);
        expectedSubmits += 2;
        CHECK(wire.chunkCounts == (std::vector<uint32_t>{NativeAdrenoAbiMaxBuffers, 1}));
        CHECK(wire.order == std::vector<char>{'B'} &&
              static_cast<const uint32_t *>(w.c.contents)[4] == 0x37373737);
        CHECK(events.submissions == expectedSubmits && events.waits == expectedSubmits && w.device.currentAllocatedSize == bytes);
        wire.multiChunk = false;
    }
    std::puts("PASS 200-draw single IB2 merge + >128 independent operation 128-IB auto-chunking");
    // A Metal operation count does not determine the number of root IBs.
    // Exercise both sides of the observed 68-op workload, varying only the
    // grouping of draws. This is a synthetic ordering and lifetime check.
    unsigned expected = events.submissions;
    for (unsigned ops : {67u,68u,69u,68u}) for (unsigned group : {1u,2u,8u,64u}) @autoreleasepool {
        auto mixed = [w.q commandBuffer];
        w.copy(mixed,w.a,w.c);
        w.dispatch(mixed,2);
        w.pixels(mixed);
        for (unsigned op = 4; op < ops; op += group)
            w.draw(mixed,w.color,std::min(ops-op,group));
        complete(mixed,true,true);
        ++expected;
        const unsigned roots = 4 + (ops-4+group-1)/group;
        CHECK(mixed.submittedFence && events.submissions == expected && events.waits == expected);
        CHECK(wire.commands.size() == roots && wire.chunkCounts.back() == roots);
        CHECK(std::string(wire.order.begin(),wire.order.end()) == "BCCT" + std::string(ops-4,'D'));
        CHECK(wire.programs.size() == 4 && wire.tables.size() == 3 && w.device.currentAllocatedSize == bytes);
    }
    std::puts("PASS 16 mixed 67/68/69-op batches, root counts, order and release");

    // No caller reference to the bound source or render target survives
    // encoding. Handler callbacks still see the original objects.
    auto retained = [w.q commandBuffer];
    __weak xMetalBuffer *weakSrc = w.a;
    __weak xMetalTexture *weakTarget = w.color;
    w.dispatch(retained);
    w.draw(retained,w.color);
    w.a = nil;
    w.color = nil;
    [retained addCompletedHandler:^(xMetalCommandBuffer *) {
        @autoreleasepool { CHECK(weakSrc && weakTarget); }
    }];
    complete(retained,true,true);
    CHECK(events.submissions == expected + 1 && events.waits == expected + 1);
}

void run(NSString *dir)
{
    for (auto mode : {Failure::None, Failure::Submit, Failure::Zero, Failure::Stale,
                      Failure::Older, Failure::Wide, Failure::Timeout, Failure::Fault, Failure::Suspend, Failure::Release}) {
        Events events{};
        auto channel = std::make_unique<Peer>(events);
        auto &wire = *channel;
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        @autoreleasepool {
            Commands work(dir,session);
            if (mode == Failure::None) {
                exercise(work,wire);
            } else {
                if (mode == Failure::Stale || mode == Failure::Older) complete(work.four(),true,true);
                if (mode == Failure::Older) complete(work.four(),true,true);
                const auto count = events.submissions;
                const auto free = events.frees;
                wire.failure = mode;
                const bool accepted = mode == Failure::Timeout || mode == Failure::Fault ||
                                      mode == Failure::Suspend || mode == Failure::Release;
                auto cmd = work.four();
                complete(cmd,accepted,false);
                if (mode == Failure::Timeout) CHECK(cmd.error.code == MTLCommandBufferErrorTimeout);
                CHECK(events.submissions == count + (mode != Failure::Submit) && events.waits == count+accepted);
                const auto committed = events.submissions;
                complete(work.four(),false,false);
                CHECK(events.submissions == committed && events.frees == free);
                CHECK(![work.device newBufferWithLength:4 options:0]);
            }
        }
        auto error = session->close();
        CHECK(events.closes == 1 && events.maps == events.unmaps);
        CHECK(events.allocations == events.frees + events.abandoned);
        if (mode == Failure::None) CHECK(!error && !events.abandoned && events.queueCloses == 1);
        else CHECK(error && events.abandoned && !events.queueCloses);
    }
    std::puts("PASS mixed IB order, 128-IB boundary, cross-engine rejection, rollback, single notice, lifetimes and isolation");
}
} // namespace mixed
