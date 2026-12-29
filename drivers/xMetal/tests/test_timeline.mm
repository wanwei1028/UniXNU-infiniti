// SPDX-License-Identifier: BSD-2-Clause-Patent
// The host transport consumes real native copy IBs only when their fences
// pass. No IOKit connection, runtime GPU or timing-based progress assumption.
#import "../xMetalIOSurface.h"
#import "../RecordedWork.hpp"
#import <QuartzCore/CAMetalLayer.h>
#include "TimelineChannel.hpp"
#include <algorithm>
#include <array>
#include <chrono>
#include <condition_variable>
#include <deque>
#include <thread>

using namespace xmetal::driver;
using namespace xmetal::driver::test;

@interface xMetalDevice (TimelineTesting)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

// Observe the public callback contract only. No timestamps, panel or
// compositor completion are manufactured by this recording drawable.
@interface RecordingDrawable : NSObject <MTLDrawable>
@property(nonatomic,copy) void (^receive)(unsigned, CFTimeInterval);
@end
@implementation RecordingDrawable
- (void)present { _receive(1,0); }
- (void)presentAtTime:(CFTimeInterval)t { _receive(2,t); }
- (void)presentAfterMinimumDuration:(CFTimeInterval)t { _receive(3,t); }
- (void)addPresentedHandler:(MTLDrawablePresentedHandler)handler { (void)handler; CHECK(false); }
- (CFTimeInterval)presentedTime { CHECK(false); return 0; }
- (NSUInteger)drawableID { return uintptr_t((__bridge void *)self); }
@end

@interface RecordingLayerFrame : RecordingDrawable <CAMetalDrawable>
@property(strong) id<MTLTexture> texture;
@end
@implementation RecordingLayerFrame
- (CAMetalLayer *)layer { CHECK(false); return nil; }
@end

namespace {
constexpr uint64_t timeout = 1000000000;
constexpr size_t bytes = 64;

struct Fixture {
    TimelineChannel *wire;
    std::shared_ptr<Session> session;
    explicit Fixture(TimelineChannel::Fault f = TimelineChannel::None)
    {
        auto channel = std::make_unique<TimelineChannel>(f);
        wire = channel.get();
        CHECK(!Session::open(std::move(channel), session) && session->concurrentWait());
    }
    std::unique_ptr<Buffer> buffer(uint8_t pattern)
    {
        std::unique_ptr<Buffer> b;
        CHECK(!session->newBuffer(bytes, b));
        std::memset(b->contents(), pattern, bytes);
        return b;
    }
    IOReturn copy(Buffer *src, Buffer *dst, Session::Ticket &ticket)
    {
        Session::Batch b(*session);
        const Copy c{src, 0, dst, 0, bytes};
        CHECK(!b.blit(&c, 1));
        return b.submit(timeout, ticket);
    }
};

void capability()
{
    Events events;
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::make_unique<HostChannel>(events), session));
    CHECK(!session->concurrentWait());
    std::unique_ptr<Buffer> a, b;
    CHECK(!session->newBuffer(bytes, a) && !session->newBuffer(bytes, b));
    Session::Batch batch(*session);
    const Copy c{a.get(), 0, b.get(), 0, bytes};
    CHECK(!batch.blit(&c, 1));
    Session::Ticket ticket;
    CHECK(batch.submit(timeout, ticket) == kIOReturnUnsupported && !ticket);
    Completion done;
    CHECK(!batch.execute(timeout, done) && done.retired && events.waits == 1);
}

void lifetime()
{
    Fixture f, other;
    f.wire->sequence = {UINT32_MAX - 1u, UINT32_MAX, 1};
    auto src = f.buffer(0x65);
    Session::Ticket held[3];
    for (auto &ticket : held) {
        auto dst = f.buffer(0);
        CHECK(!f.copy(src.get(), dst.get(), ticket));
    }
    src.reset();
    CHECK(!f.wire->snapshot().frees && f.wire->snapshot().allocations == 7);
    CHECK(f.session->close() == kIOReturnBusy);
    Completion done;
    CHECK(other.session->retire(held[1], done) == kIOReturnBadArgument && !done.fence);
    f.wire->allow(3);
    CHECK(!f.session->retire(held[2], done) && done.retired && done.fence == 1);
    CHECK(!f.session->retire(held[0], done) && done.retired && done.fence == UINT32_MAX - 1u);
    CHECK(!f.session->retire(held[1], done) && done.retired && done.fence == UINT32_MAX);
    CHECK(f.wire->snapshot().waits == 3 && f.wire->snapshot().frees == 7);
    CHECK(!f.session->allocatedSize() && !f.session->close());
}

void dependencies()
{
    for (int kind = 0; kind < 3; ++kind) {
        Fixture f;
        auto a = f.buffer(0x12), b = f.buffer(0x34), c = f.buffer(0x56);
        Session::Ticket producer, consumer;
        CHECK(!f.copy(a.get(), b.get(), producer));
        std::thread submit([&] {
            // RAW, WAR, WAW. The submitter is the ONLY possible waiter.
            CHECK(!f.copy(kind == 0 ? b.get() : c.get(),
                          kind == 0 ? c.get() : kind == 1 ? a.get() : b.get(), consumer));
        });
        f.wire->await(1, 1);
        CHECK(f.wire->snapshot().submissions == 1 && !f.wire->snapshot().frees);
        // Unrelated allocation must finish while the dependency is blocked.
        CHECK(f.buffer(0x99));
        f.wire->allow(2);
        submit.join();
        Completion done;
        CHECK(!f.session->retire(consumer, done) && done.retired && done.fence == 2);
        CHECK(!f.session->retire(producer, done) && done.retired && done.fence == 1);
        CHECK(*static_cast<uint8_t *>(a->contents()) == (kind == 1 ? 0x56 : 0x12));
        CHECK(*static_cast<uint8_t *>(b->contents()) == (kind == 2 ? 0x56 : 0x12));
        CHECK(*static_cast<uint8_t *>(c->contents()) == (kind == 0 ? 0x12 : 0x56));
    }
}

void sharedArgumentReads()
{
    Fixture f;
    auto src = f.buffer(0x25), a = f.buffer(0), b = f.buffer(0), c = f.buffer(0), tmp = f.buffer(0);
    Session::Ticket one, two, three;
    f.wire->allow(3);
    CHECK(!f.copy(src.get(),a.get(),one) && !f.copy(src.get(),b.get(),two));
    CHECK(!f.copy(src.get(),c.get(),three));
    Session::Batch read(*f.session);
    uint32_t arg = 0;
    CHECK(read.readIndirect(src.get(),4,arg) && arg == 0x25252525);
    CHECK(read.readBuildInput(src.get(),16,&arg,4) && arg == 0x25252525);
    CHECK(!read.readIndirect(src.get(),bytes,arg) && !read.readIndirect(src.get(),1,arg));
    CHECK(!read.readBuildInput(src.get(),0,nullptr,4) && !read.readBuildInput(src.get(),0,&arg,0));
    CHECK(!read.readBuildInput(src.get(),0,reinterpret_cast<void *>(UINTPTR_MAX-1),4));
    const Copy upload{src.get(),0,tmp.get(),0,bytes};
    CHECK(!read.blit(&upload,1) && !read.readIndirect(tmp.get(),0,arg));
    CHECK(read.readBuildInput(tmp.get(),0,&arg,4) && arg == 0x25252525);
    CHECK(!f.wire->snapshot().waits && !f.wire->snapshot().frees);
    Completion done;
    CHECK(!f.session->retire(three,done) && done.retired && f.wire->snapshot().waits == 3);
    CHECK(!f.session->retire(one,done) && !f.session->retire(two,done));
    CHECK(f.wire->snapshot().waits == 3);
    std::memset(src->contents(),0x46,bytes);
    CHECK(read.readIndirect(src.get(),4,arg) && arg == 0x46464646);
    Session::Ticket write;
    Session::Batch batch(*f.session);
    // Seal must merge both uses. The writer wins even when listed second.
    const Copy copies[] = {{a.get(),0,b.get(),0,bytes}, {src.get(),0,a.get(),0,bytes}};
    CHECK(!batch.blit(copies,2) && !batch.submit(timeout,write));
    f.wire->allow(1);
    CHECK(read.readIndirect(a.get(),0,arg) && arg == 0x46464646);
    CHECK(f.wire->snapshot().waits == 4 && !f.session->retire(write,done) && done.retired);
    CHECK(!std::memcmp(a->contents(),src->contents(),bytes));
    std::puts("PASS ordinary read/read snapshots, fresh data, same-batch and merged writes");
}

void hostSnapshotOutputs()
{
    for (bool second : {false,true}) {
        Fixture f;
        auto src = f.buffer(0x36), a = f.buffer(0), out = f.buffer(0x54), b = f.buffer(0);
        Session::Ticket one, two;
        CHECK(!f.copy(src.get(),a.get(),one));
        if (second) CHECK(!f.copy(out.get(),b.get(),two));
        f.wire->allow(2);
        // The later flight still reads the output after the first one
        // releases src. Its copy must see the original bytes.
        auto *dest = static_cast<uint8_t *>((second ? out : src)->contents()) + 16;
        Session::Batch read(*f.session);
        CHECK(read.readBuildInput(src.get(),0,dest,4) && *dest == 0x36);
        CHECK(f.wire->snapshot().waits == (second ? 2u : 1u));
        Completion done;
        CHECK(!f.session->retire(one,done) && done.retired);
        if (second) {
            CHECK(!f.session->retire(two,done) && done.retired);
            CHECK(static_cast<uint8_t *>(b->contents())[16] == 0x54);
        }
    }
    for (bool writer : {false,true}) {
        Fixture f(TimelineChannel::Transport);
        auto src = f.buffer(0x15), dst = f.buffer(0);
        Session::Ticket ticket;
        CHECK(!f.copy(src.get(),dst.get(),ticket));
        f.wire->allow(1);
        Session::Batch read(*f.session);
        uint32_t value = 0;
        CHECK(read.readIndirect((writer ? dst : src).get(),0,value) == !writer);
        CHECK(f.wire->snapshot().waits == unsigned(writer));
        Completion done;
        CHECK(f.session->retire(ticket,done) == kIOReturnIOError && !done.retired);
        value = 0xfeed;
        CHECK(!read.readIndirect(src.get(),0,value) && value == 0xfeed);
        CHECK(f.wire->snapshot().waits == 1 && !f.wire->snapshot().frees);
    }
    std::puts("PASS CPU output overlap across flights, writer failure and late isolation");
}

void rejectedFrame()
{
    Fixture f;
    f.wire->sequence = {8,12};
    auto src = f.buffer(0x71), dst = f.buffer(0), untouched = f.buffer(0);
    Session::Ticket first, rejected, next;
    CHECK(!f.copy(src.get(),dst.get(),first));
    f.wire->rejectSubmission(kIOReturnUnsupported);
    CHECK(f.copy(src.get(),untouched.get(),rejected) == kIOReturnUnsupported && !rejected);
    CHECK(f.wire->snapshot().submissions == 1 && !f.wire->snapshot().waits);
    auto fresh = f.buffer(0x14);
    f.wire->allow(2);
    CHECK(!f.copy(fresh.get(),dst.get(),next));
    Completion done{};
    CHECK(!f.session->retire(first,done) && done.retired && done.fence == 8);
    CHECK(!f.session->retire(next,done) && done.retired && done.fence == 12);
    CHECK(!std::memcmp(dst->contents(),fresh->contents(),bytes));
    CHECK(!*static_cast<uint8_t *>(untouched->contents()));
    CHECK(f.wire->snapshot().submissions == 2 && f.wire->snapshot().waits == 2);
    for (bool ambiguous : {false,true}) {
        Fixture bad;
        auto a = bad.buffer(0x73), b = bad.buffer(0);
        bad.wire->rejectSubmission(ambiguous ? kIOReturnUnsupported : kIOReturnIOError, ambiguous ? 7 : 0);
        auto expected = ambiguous ? kIOReturnBadMessageID : kIOReturnIOError;
        CHECK(bad.copy(a.get(),b.get(),rejected) == expected && !rejected);
        std::unique_ptr<Buffer> allocation;
        CHECK(bad.session->newBuffer(bytes,allocation) == expected && !allocation);
    }
    std::puts("PASS rejected frame has no fence, prior and next frames retire, ambiguous replies stay isolated");
}

void isolation()
{
    for (auto fault : {TimelineChannel::Timeout, TimelineChannel::Faulted,
                       TimelineChannel::Suspended, TimelineChannel::Transport}) {
        Fixture f(fault);
        auto src = f.buffer(0xef);
        Session::Ticket held[3];
        for (auto &ticket : held) {
            auto dst = f.buffer(0);
            CHECK(!f.copy(src.get(), dst.get(), ticket));
        }
        src.reset();
        f.wire->allow(1);
        Completion done;
        const auto expected = fault == TimelineChannel::Timeout ? kIOReturnTimeout :
                              fault == TimelineChannel::Transport ? kIOReturnIOError : kIOReturnAborted;
        CHECK(f.session->retire(held[2], done) == expected && !done.retired && done.fence == 3);
        for (const auto &ticket : held)
            CHECK(f.session->retire(ticket, done) == expected && !done.retired);
        CHECK(f.wire->snapshot().waits == 1 && !f.wire->snapshot().frees);
        CHECK(f.session->newBuffer(bytes, src) == expected);
        CHECK(f.session->close() == expected && !f.session->allocatedSize());
    }
    for (auto sequence : {std::vector<uint64_t>{7, 7}, {7, 6}, {7, 0},
                          {7, UINT64_C(0x100000001)}, {7, 0x40000007, 0x80000007}}) {
        Fixture f;
        f.wire->sequence = sequence;
        auto src = f.buffer(0x31);
        Session::Ticket first;
        for (size_t i = 0; i < sequence.size(); ++i) {
            auto dst = f.buffer(0);
            Session::Ticket ticket;
            const auto result = f.copy(src.get(), dst.get(), ticket);
            if (i + 1 == sequence.size()) CHECK(result == kIOReturnBadMessageID && !ticket);
            else CHECK(!result && ticket);
            if (!i) first = ticket;
        }
        src.reset();
        Completion done;
        CHECK(f.session->retire(first, done) == kIOReturnBadMessageID && !done.retired);
        CHECK(!f.wire->snapshot().waits && !f.wire->snapshot().frees);
        // The final receipt was discarded. Session teardown drains the rest.
    }
}

void record(xMetalCommandBuffer *cmd, xMetalBuffer *src, xMetalBuffer *dst, size_t n = bytes)
{
    auto blit = [cmd blitCommandEncoder];
    [blit copyFromBuffer:src sourceOffset:0 toBuffer:dst destinationOffset:0 size:n];
    [blit endEncoding];
}

void presentRequests()
{
    for (auto fault : {TimelineChannel::None,TimelineChannel::Faulted,TimelineChannel::Timeout,
                       TimelineChannel::Transport,TimelineChannel::Suspended}) {
        Fixture f(fault);
        auto d = [[xMetalDevice alloc] initWithSession:f.session];
        auto queue = [d newCommandQueue];
        auto src = [d newBufferWithLength:bytes options:0];
        auto dst = [d newBufferWithLength:bytes options:0];
        std::memset(src.contents,0x53,bytes);
        auto cmd = [queue commandBuffer];
        record(cmd,src,dst);
        __block unsigned calls = 0;
        __weak RecordingDrawable *weak = nil;
        @autoreleasepool {
            for (unsigned kind=1;kind<=3;kind++) {
                auto draw = [RecordingDrawable new];
                weak = draw;
                draw.receive = ^(unsigned op,CFTimeInterval time) {
                    CHECK(fault == TimelineChannel::None && ++calls == kind && op == kind);
                    CHECK(time == (kind == 2 ? 198.25 : kind == 3 ? 1.0/120 : 0));
                    CHECK(!std::memcmp(dst.contents,src.contents,bytes));
                };
                if (kind == 1) [cmd presentDrawable:draw];
                if (kind == 2) [cmd presentDrawable:draw atTime:198.25];
                if (kind == 3) [cmd presentDrawable:draw afterMinimumDuration:1.0/120];
            }
        }
        [cmd addScheduledHandler:^(xMetalCommandBuffer *) { CHECK(!calls && weak); }];
        [cmd addCompletedHandler:^(xMetalCommandBuffer *) { CHECK(calls == (fault ? 0u : 3u)); }];
        [cmd commit];
        f.wire->await(1,1);
        @autoreleasepool { [cmd waitUntilScheduled]; CHECK(weak && !calls); }
        f.wire->allow(1);
        [cmd waitUntilCompleted];
        CHECK(!weak && (cmd.error != nil) == (fault != TimelineChannel::None));
        CHECK(f.wire->snapshot().waits == 1);
    }
    Fixture f;
    auto device = [[xMetalDevice alloc] initWithSession:f.session];
    auto queue = [device newCommandQueue];
    auto draw = [RecordingDrawable new];
    __block unsigned calls = 0;
    draw.receive = ^(unsigned,CFTimeInterval) {
        if (++calls == 1) [NSException raise:NSInvalidArgumentException format:@"presentation refused"];
    };
    for (unsigned i=0;i<6;i++) {
        auto cmd = [queue commandBuffer];
        if (i == 0) [cmd presentDrawable:draw atTime:NAN];
        if (i == 1) [cmd presentDrawable:draw afterMinimumDuration:-1];
        if (i == 2) [cmd presentDrawable:draw atTime:INFINITY];
        if (i == 3) { [cmd presentDrawable:draw]; [cmd presentDrawable:draw]; }
        if (i >= 4) [cmd presentDrawable:draw];
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK((cmd.error != nil) == (i != 5) && !cmd.submittedFence);
        CHECK(calls == (i < 4 ? 0u : i - 3));
    }
    CHECK(!f.wire->snapshot().waits && !f.wire->snapshot().submissions);
    Fixture foreign;
    auto other = [[xMetalDevice alloc] initWithSession:foreign.session];
    auto description = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                        width:16 height:16 mipmapped:NO];
    description.storageMode = MTLStorageModeShared;
    description.usage = MTLTextureUsageRenderTarget;
    calls = 0;
    for (xMetalDevice *origin in @[other,device]) {
        auto frame = [RecordingLayerFrame new];
        frame.texture = (id)[origin newTextureWithDescriptor:description];
        CHECK(frame.texture);
        frame.receive = ^(unsigned op,CFTimeInterval t) { CHECK(op == 1 && !t); ++calls; };
        auto cmd = [queue commandBuffer];
        [cmd presentDrawable:frame];
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK((cmd.error == nil) == (origin == device) && calls == unsigned(origin == device));
    }
    std::puts("PASS 3 drawable modes, retirement, faults, invalid requests and queue reuse");
}

void sharedEvents()
{
    Fixture first, second;
    auto d=[[xMetalDevice alloc] initWithSession:first.session];
    auto peer=[[xMetalDevice alloc] initWithSession:second.session];
    auto event=[d newSharedEvent];
    CHECK(event && !event.device && event.signaledValue==0);
    event.label=@"cross-device";
    auto handle=[event newSharedEventHandle];
    auto imported=[peer newSharedEventWithHandle:handle];
    CHECK(imported && !imported.device && imported!=event && [imported.label isEqual:event.label]);
    CHECK(![peer newSharedEventWithHandle:(id)[NSObject new]]);
    CHECK(![imported waitUntilSignaledValue:5 timeoutMS:1]);
    auto ready=dispatch_semaphore_create(0);
    [imported notifyListener:[MTLSharedEventListener new] atValue:5 block:^(id<MTLSharedEvent> source,uint64_t value) {
        CHECK(source==imported && value>=5);
        dispatch_semaphore_signal(ready);
    }];
    id<MTLCommandBuffer> wait=(id)[[peer newCommandQueue] commandBuffer];
    [wait encodeWaitForEvent:imported value:5];
    [wait encodeSignalEvent:imported value:9];
    [wait commit];
    id<MTLCommandBuffer> signal=(id)[[d newCommandQueue] commandBuffer];
    [signal encodeSignalEvent:event value:5];
    [signal commit];
    [signal waitUntilCompleted];
    [wait waitUntilCompleted];
    CHECK(!wait.error && !signal.error && [event waitUntilSignaledValue:9 timeoutMS:100]);
    CHECK(!dispatch_semaphore_wait(ready,dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC)));
    CHECK(event.signaledValue==9 && imported.signaledValue==9);
    std::puts("PASS native shared handle, listener, timeout and two xMetal device timelines");
}

void compositionDependencies()
{
    Fixture f, other;
    auto d = [[xMetalDevice alloc] initWithSession:f.session];
    auto q = [d newCommandQueue];
    auto src = [d newBufferWithLength:bytes options:0];
    auto mid = [d newBufferWithLength:bytes options:0];
    auto dst = [d newBufferWithLength:bytes options:0];
    auto tmp = [d newBufferWithLength:bytes options:0];
    std::memset(src.contents,0x63,bytes);
    auto event = [d newEvent];
    CHECK(event && (id)event.device == d && ![event conformsToProtocol:@protocol(MTLSharedEvent)]);
    auto consumer = [q commandBuffer];
    [(id<MTLCommandBuffer>)consumer encodeWaitForEvent:event value:5];
    record(consumer,mid,dst);
    auto blit = [consumer blitCommandEncoder];
    [blit copyFromBuffer:dst sourceOffset:0 toBuffer:tmp destinationOffset:0 size:bytes];
    [blit barrierAfterQueueStages:MTLStageBlit beforeStages:MTLStageBlit];
    [blit barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageAll];
    [blit endEncoding];
    [consumer commit];
    auto producer = [[d newCommandQueue] commandBuffer];
    record(producer,src,mid);
    [(id<MTLCommandBuffer>)producer encodeSignalEvent:event value:7];
    [producer commit];
    f.wire->await(1,1);
    CHECK(!consumer.submittedFence && producer.submittedFence == 1);
    f.wire->allow(1);
    f.wire->await(2,2);
    CHECK(!consumer.submittedFence && !std::memcmp(src.contents,mid.contents,bytes));
    f.wire->allow(1);
    f.wire->await(3,3);
    CHECK(consumer.submittedFence == 3 && !std::memcmp(src.contents,dst.contents,bytes));
    auto later = [q commandBuffer];
    auto independent = [d newBufferWithLength:bytes options:0];
    auto next = [later blitCommandEncoder];
    [next barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageBlit];
    [next copyFromBuffer:src sourceOffset:0 toBuffer:independent destinationOffset:0 size:bytes];
    [next endEncoding];
    [later commit];
    f.wire->allow(2);
    [later waitUntilCompleted];
    CHECK(!later.error && !producer.error && !consumer.error && later.submittedFence == 4);
    CHECK(!std::memcmp(src.contents,tmp.contents,bytes) && !std::memcmp(src.contents,independent.contents,bytes));
    CHECK(f.wire->highWater == 1);
    auto otherDevice = [[xMetalDevice alloc] initWithSession:other.session];
    id<MTLCommandBuffer> foreign = (id)[[otherDevice newCommandQueue] commandBuffer];
    [foreign encodeWaitForEvent:event value:1];
    [foreign commit];
    [foreign waitUntilCompleted];
    CHECK(foreign.error && !other.wire->snapshot().submissions);
    auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                width:16 height:16 mipmapped:NO];
    desc.storageMode = MTLStorageModeShared;
    auto image = [d newTextureWithDescriptor:desc];
    CHECK(image);
    for (NSUInteger level : {0u,1u}) {
        auto cmd = [q commandBuffer];
        auto encoder = [cmd blitCommandEncoder];
        [encoder optimizeContentsForGPUAccess:image];
        [encoder optimizeContentsForCPUAccess:image slice:0 level:level];
        [encoder endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(bool(cmd.error) == (level != 0) && !cmd.submittedFence);
    }
    MTLSamplePosition positions[4]{};
    [d getDefaultSamplePositions:positions count:1];
    CHECK(positions[0].x == 0.5f && positions[0].y == 0.5f);
    if ([d supportsTextureSampleCount:4]) {
        [d getDefaultSamplePositions:positions count:4];
        CHECK(positions[0].x==0.375f && positions[3].y==0.875f);
    }
    std::puts("PASS private device events, inter-pass and queue barriers, 4 physical receipts, foreign event rejection");
}

void queueWindow()
{
    Fixture f;
    auto device = [[xMetalDevice alloc] initWithSession:f.session];
    auto queue = [device newCommandQueueWithMaxCommandBufferCount:8];
    auto source = [device newBufferWithLength:bytes options:0];
    std::memset(source.contents, 0x73, bytes);
    xMetalBuffer *targets[4];
    xMetalCommandBuffer *cmds[4];
    __weak xMetalBuffer *wrapper = nil;
    __block unsigned scheduled = 0, completed = 0;
    for (unsigned i = 0; i < 4; ++i) {
        targets[i] = [device newBufferWithLength:bytes options:0];
        auto cmd = cmds[i] = i ? queue.commandBuffer : queue.commandBufferWithUnretainedReferences;
        [cmd addScheduledHandler:^(xMetalCommandBuffer *c) {
            CHECK(c.status == MTLCommandBufferStatusScheduled && scheduled++ == i);
        }];
        [cmd addCompletedHandler:^(xMetalCommandBuffer *c) {
            CHECK(c.status == MTLCommandBufferStatusCompleted && completed++ == i);
        }];
        if (!i) {
            @autoreleasepool {
                auto first = [device newBufferWithLength:bytes options:0];
                wrapper = first;
                std::memset(first.contents, 0x61, bytes);
                record(cmd, first, targets[i]);
                [cmd commit];
                f.wire->await(1, 1);
                [cmd waitUntilScheduled];
                first = nil;
            }
        } else {
            record(cmd, source, targets[i]);
            [cmd commit];
        }
    }
    f.wire->await(3, 1);
    [cmds[2] waitUntilScheduled];
    CHECK(!wrapper && !f.wire->snapshot().frees && !completed);
    CHECK(scheduled == 3 && cmds[3].status == MTLCommandBufferStatusCommitted);
    CHECK(f.wire->snapshot().submissions == 3 && f.wire->snapshot().waits == 1);
    CHECK([device newBufferWithLength:bytes options:0]);
    f.wire->allow(1);
    f.wire->await(4, 2);
    [cmds[0] waitUntilCompleted];
    CHECK(completed == 1 && *static_cast<uint8_t *>(targets[0].contents) == 0x61);
    f.wire->allow(3);
    [cmds[3] waitUntilCompleted];
    CHECK(completed == 4 && scheduled == 4 && f.wire->snapshot().waits == 4);
    for (unsigned i = 0; i < 4; ++i) {
        CHECK(!cmds[i].error && cmds[i].submittedFence == i + 1);
        for (unsigned j = 0; j < bytes; ++j)
            CHECK(static_cast<uint8_t *>(targets[i].contents)[j] == (i ? 0x73 : 0x61));
    }
}

void parallelRetirement()
{
    for (auto fault : {TimelineChannel::None, TimelineChannel::Timeout}) {
        Fixture f(fault);
        Session::Ticket held[3];
        auto a = f.buffer(0x5d);
        for (auto &ticket : held) {
            auto b = f.buffer(0);
            CHECK(!f.copy(a.get(), b.get(), ticket));
        }
        std::vector<std::thread> readers;
        for (size_t i = 0; i < 18; ++i) {
            readers.emplace_back([&, index = (i + 2) % 3] {
                Completion done;
                const auto expected = fault == TimelineChannel::None ? kIOReturnSuccess : kIOReturnTimeout;
                CHECK(f.session->retire(held[index], done) == expected);
                CHECK(done.fence == index + 1 && done.retired == !expected);
            });
        }
        f.wire->await(3, 1);
        CHECK(f.session->close() == kIOReturnBusy);
        CHECK(f.wire->snapshot().waits == 1);
        f.wire->allow(3);
        for (auto &reader : readers) reader.join();
        CHECK(f.wire->snapshot().waits == (fault == TimelineChannel::None ? 3 : 1));
    }
}

void concurrentPoison()
{
    Fixture f;
    f.wire->sequence = {97, 97};
    auto a = f.buffer(0x5d), b = f.buffer(0), c = f.buffer(0);
    Session::Ticket first, invalid;
    CHECK(!f.copy(a.get(), b.get(), first));
    std::thread waiter([&] {
        Completion done;
        CHECK(f.session->retire(first, done) == kIOReturnBadMessageID);
        CHECK(!done.retired && done.fence == 97);
    });
    f.wire->await(1, 1);
    CHECK(f.copy(a.get(), c.get(), invalid) == kIOReturnBadMessageID && !invalid);
    a.reset(); b.reset(); c.reset();
    CHECK(!f.wire->snapshot().frees && f.session->close() == kIOReturnBusy);
    f.wire->allow(1);
    waiter.join();
    CHECK(!f.wire->snapshot().frees && f.session->close() == kIOReturnBadMessageID);
}

void cpuUploads()
{
    // Hold one real copy IB without a completion thread. CPU writes to an
    // independent texture must finish without retiring it. A write to the
    // destination or a read of its contents must drive the pending fence.
    for (const bool asSource : {false, true}) @autoreleasepool {
        Fixture f;
        auto d = [[xMetalDevice alloc] initWithSession:f.session];
        auto from = [d newBufferWithLength:bytes options:0];
        auto to = [d newBufferWithLength:bytes options:0];
        auto freeBuffer = [d newBufferWithLength:bytes options:0];
        auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                       width:4 height:4 mipmapped:NO];
        desc.storageMode = MTLStorageModeShared;
        desc.usage = MTLTextureUsageUnknown;
        desc.allowGPUOptimizedContents = NO;
        auto busy = [to newTextureWithDescriptor:desc offset:0 bytesPerRow:16];
        auto idle = [freeBuffer newTextureWithDescriptor:desc offset:0 bytesPerRow:16];
        CHECK(busy && idle);
        std::memset(from.contents, 0x61, bytes);
        std::memset(to.contents, 0x22, bytes);
        const auto area = MTLRegionMake2D(0,0,4,4);
        std::array<uint8_t,64> patch;
        patch.fill(0xee);
        Session::Ticket ticket;
        CHECK(!f.copy(from.backing,to.backing,ticket));
        [idle replaceRegion:area mipmapLevel:0 withBytes:patch.data() bytesPerRow:16];
        CHECK(f.wire->snapshot().waits == 0 && !std::memcmp(freeBuffer.contents,patch.data(),64));
        std::thread worker([&,busy,idle,to] {
            @autoreleasepool {
                if (asSource) [idle replaceRegion:area mipmapLevel:0 withBytes:to.contents bytesPerRow:16];
                else [busy replaceRegion:area mipmapLevel:0 withBytes:patch.data() bytesPerRow:16];
            }
        });
        f.wire->await(1,1);
        f.wire->allow(1);
        worker.join();
        Completion done;
        CHECK(!f.session->retire(ticket,done) && done.retired && f.wire->snapshot().waits == 1);
        CHECK(!std::memcmp(to.contents, asSource ? from.contents : patch.data(),64));
        CHECK(!std::memcmp(freeBuffer.contents, asSource ? from.contents : patch.data(),64));
    }
    std::puts("PASS independent CPU texture upload, in-flight destination and source waits");
}

void cpuReaders()
{
    Fixture f;
    auto device = [[xMetalDevice alloc] initWithSession:f.session];
    auto src = [device newBufferWithLength:bytes options:0];
    auto dst = [device newBufferWithLength:bytes options:0];
    auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                   width:4 height:4 mipmapped:NO];
    desc.storageMode = MTLStorageModeShared;
    desc.usage = MTLTextureUsageUnknown;
    desc.allowGPUOptimizedContents = NO;
    auto view = [dst newTextureWithDescriptor:desc offset:0 bytesPerRow:16];
    CHECK(view && view.buffer == dst);
    std::memset(src.contents, 0x4b, bytes);
    std::memset(dst.contents, 0x5a, bytes);
    Session::Ticket ticket;
    CHECK(!f.copy(src.backing, dst.backing, ticket));
    std::vector<std::thread> readers;
    for (size_t i = 0; i < 8; ++i) {
        readers.emplace_back([view] {
            @autoreleasepool {
                std::array<uint8_t, bytes> data{};
                [view getBytes:data.data() bytesPerRow:16 fromRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0];
                for (auto b : data) CHECK(b == 0x4b);
            }
        });
    }
    // No worker owns the ticket. A CPU reader must drive the first wait.
    f.wire->await(1, 1);
    CHECK(f.buffer(0x19));
    f.wire->allow(1);
    for (auto &reader : readers) reader.join();
    Completion done;
    CHECK(!f.session->retire(ticket, done) && done.retired && f.wire->snapshot().waits == 1);
}

void independentQueues()
{
    Fixture f;
    auto device = [[xMetalDevice alloc] initWithSession:f.session];
    auto src = [device newBufferWithLength:bytes options:0];
    std::memset(src.contents, 0xac, bytes);
    xMetalCommandBuffer *commands[6];
    xMetalBuffer *outputs[6];
    for (unsigned i = 0; i < 6; ++i) {
        auto queue = [device newCommandQueue];
        commands[i] = queue.commandBuffer;
        outputs[i] = [device newBufferWithLength:bytes options:0];
        record(commands[i], src, outputs[i]);
        [commands[i] commit];
        if (i < 3) [commands[i] waitUntilScheduled];
    }
    f.wire->await(3, 1);
    CHECK(f.wire->snapshot().submissions == 3 && f.wire->snapshot().waits == 1);
    f.wire->allow(6);
    bool seen[6]{};
    for (unsigned i = 0; i < 6; ++i) {
        [commands[i] waitUntilCompleted];
        CHECK(!commands[i].error && !std::memcmp(src.contents, outputs[i].contents, bytes));
        auto fence = commands[i].submittedFence;
        CHECK(fence && fence <= 6 && !seen[fence-1]);
        seen[fence-1] = true;
    }
    CHECK(f.wire->snapshot().submissions == 6 && f.wire->snapshot().waits == 6);
}

void orderedCallbacks()
{
    Fixture f;
    auto device = [[xMetalDevice alloc] initWithSession:f.session];
    auto queue = [device newCommandQueue];
    auto src = [device newBufferWithLength:bytes options:0];
    auto a = [device newBufferWithLength:bytes options:0];
    auto b = [device newBufferWithLength:bytes options:0];
    auto first = queue.commandBuffer, empty = queue.commandBuffer;
    auto bad = queue.commandBuffer, last = queue.commandBuffer;
    __block unsigned completed = 0;
    unsigned index = 0;
    for (xMetalCommandBuffer *c in @[first, empty, bad, last]) {
        [c enqueue];
        [c addCompletedHandler:^(xMetalCommandBuffer *done) {
            CHECK(completed++ == index && bool(done.error) == (index == 2));
        }];
        ++index;
    }
    [bad addScheduledHandler:^(xMetalCommandBuffer *) { CHECK(false); }];
    [last addScheduledHandler:^(xMetalCommandBuffer *) {
        // Waiting for an earlier completion cannot block its publication.
        [first waitUntilCompleted];
    }];
    record(first, src, a);
    record(bad, src, a, 3);
    record(last, src, b);
    [last commit]; [bad commit]; [empty commit]; [first commit];
    f.wire->await(2, 1);
    [bad waitUntilScheduled];
    CHECK(bad.status == MTLCommandBufferStatusError && !bad.submittedFence);
    CHECK(!completed && empty.status == MTLCommandBufferStatusScheduled);
    f.wire->allow(2);
    [last waitUntilCompleted];
    CHECK(completed == 4 && first.submittedFence == 1 && last.submittedFence == 2);
    CHECK(!empty.submittedFence && !empty.error);
}
void transientPoolConcurrent()
{
    struct PooledTimelineChannel final : Channel {
        TimelineChannel inner;
        bool concurrentWait() const override { return inner.concurrentWait(); }
        bool poolTransientBOs() const override { return true; }
        IOReturn call(uint32_t m, const void *i, size_t n, void *o, size_t b) override
        {
            return inner.call(m, i, n, o, b);
        }
        IOReturn map(uint32_t t, void **a, uint64_t *b) override { return inner.map(t, a, b); }
        IOReturn unmap(uint32_t t, void *a) override { return inner.unmap(t, a); }
        IOReturn close() override { return inner.close(); }
    };
    auto ch = std::make_unique<PooledTimelineChannel>();
    auto *wire = &ch->inner;
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(ch), session) && session->concurrentWait());
    std::unique_ptr<Buffer> src, dst[3];
    CHECK(!session->newBuffer(bytes, src));
    std::memset(src->contents(), 0x7b, bytes);
    for (auto &b : dst) CHECK(!session->newBuffer(bytes, b));

    // Warm 3 concurrent in-flight slots so 3 transient 4 KiB IB BOs enter the pool.
    Session::Ticket tickets[3];
    for (unsigned i = 0; i < 3; ++i) {
        Session::Batch batch(*session);
        const Copy c{src.get(), 0, dst[i].get(), 0, bytes};
        CHECK(!batch.blit(&c, 1) && !batch.submit(timeout, tickets[i]));
    }
    wire->allow(3);
    Completion done{};
    for (unsigned i = 0; i < 3; ++i)
        CHECK(!session->retire(tickets[i], done) && done.retired);

    const auto warm = wire->snapshot();
    // 10 subsequent concurrent rounds (30 submits) must perform ZERO alloc/free/map/unmap.
    for (unsigned round = 0; round < 10; ++round) {
        std::memset(src->contents(), uint8_t(0x20 + round), bytes);
        Session::Ticket batchTickets[3];
        for (unsigned i = 0; i < 3; ++i) {
            Session::Batch batch(*session);
            const Copy c{src.get(), 0, dst[i].get(), 0, bytes};
            CHECK(!batch.blit(&c, 1) && !batch.submit(timeout, batchTickets[i]));
        }
        wire->allow(3);
        for (unsigned i = 0; i < 3; ++i) {
            CHECK(!session->retire(batchTickets[i], done) && done.retired);
            CHECK(*static_cast<const uint8_t *>(dst[i]->contents()) == uint8_t(0x20 + round));
        }
    }
    const auto steady = wire->snapshot();
    CHECK(steady.allocations == warm.allocations && steady.frees == warm.frees &&
          steady.maps == warm.maps && steady.unmaps == warm.unmaps);
    CHECK(steady.submissions == warm.submissions + 30 && steady.waits == warm.waits + 30);

    session->trimScanoutPages();
    src.reset();
    for (auto &b : dst) b.reset();
    const auto end = wire->snapshot();
    CHECK(end.allocations == end.frees && end.maps == end.unmaps);
    CHECK(!session->allocatedSize() && !session->close());
}
} // namespace

int main()
{
    @autoreleasepool {
        capability();
        lifetime();
        dependencies();
        sharedArgumentReads();
        hostSnapshotOutputs();
        rejectedFrame();
        isolation();
        presentRequests();
        sharedEvents();
        compositionDependencies();
        queueWindow();
        orderedCallbacks();
        parallelRetirement();
        concurrentPoison();
        cpuUploads();
        cpuReaders();
        independentQueues();
        transientPoolConcurrent();
    }
    std::puts("PASS xMetal 3 in flight, FIFO callbacks, BO lifetime, hazards, modular fences, fault isolation");
}
