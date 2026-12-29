// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetal4.h"
#import "../RecordedWork.hpp"
#include "TimelineChannel.hpp"
#include <atomic>
#include <chrono>
#include <unistd.h>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (EventTesting)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalCommandBuffer (EventsFailureStageTest)
- (const char *)failureStage;
@end
@protocol EventSubmission
- (BOOL)commitAndWaitUntilSubmitted;
- (void)setProtectionOptions:(NSUInteger)options;
@end
@protocol EventQueue
- (void)setSubmissionQueue:(dispatch_queue_t)queue;
- (void)setCompletionQueue:(dispatch_queue_t)queue;
@end

// Exercise the recorded-operation cursor as well as the linear copy cursor.
@interface EventCopy : NSObject <xMetalRecordedWork>
@property(nonatomic,strong) xMetalBuffer *source, *destination;
@end
@implementation EventCopy
- (IOReturn)appendToBatch:(Session::Batch &)batch
{
    Copy copy{_source.backing,0,_destination.backing,0,64};
    return batch.blit(&copy,1);
}
@end

namespace {
struct Fixture {
    TimelineChannel *wire;
    std::shared_ptr<Session> session;
    id<MTLDevice> d;
    explicit Fixture(TimelineChannel::Fault fault = TimelineChannel::None)
    {
        auto ch = std::make_unique<TimelineChannel>(fault);
        wire = ch.get();
        CHECK(!Session::open(std::move(ch),session));
        d = (id)[[xMetalDevice alloc] initWithSession:session];
        CHECK(d);
    }
};

void take(dispatch_semaphore_t s)
{
    CHECK(!dispatch_semaphore_wait(s, dispatch_time(DISPATCH_TIME_NOW, 4*NSEC_PER_SEC)));
}

void fill(id<MTLCommandBuffer> c, id<MTLBuffer> b, NSUInteger offset, uint8_t value)
{
    auto e = [c blitCommandEncoder];
    CHECK(e);
    [e fillBuffer:b range:NSMakeRange(offset,64) value:value];
    [e endEncoding];
}

IOReturn cause(NSError *error)
{
    NSError *underlying = error.userInfo[NSUnderlyingErrorKey];
    CHECK([error.domain isEqual:MTLCommandBufferErrorDomain] && [underlying.domain isEqual:NSMachErrorDomain]);
    return IOReturn(underlying.code);
}

void immutable(id<MTLCommandBuffer> cmd)
{
    auto rejects = [](dispatch_block_t block) {
        @try { block(); return false; }
        @catch (NSException *e) { return [e.name isEqual:NSInternalInconsistencyException]; }
    };
    CHECK(rejects(^{ [cmd commit]; }));
    CHECK(rejects(^{ [(id<EventSubmission>)cmd commitAndWaitUntilSubmitted]; }));
    CHECK(rejects(^{ [cmd addScheduledHandler:^(id<MTLCommandBuffer>) { CHECK(false); }]; }));
    CHECK(rejects(^{ [cmd addCompletedHandler:^(id<MTLCommandBuffer>) { CHECK(false); }]; }));
}

void rejectionPublication()
{
    Fixture f;
    auto q = [f.d newCommandQueue];
    auto first = [q commandBuffer];
    auto held = dispatch_semaphore_create(0), release = dispatch_semaphore_create(0);
    [first addScheduledHandler:^(id<MTLCommandBuffer>) {
        dispatch_semaphore_signal(held);
        take(release);
    }];
    [first commit];
    take(held);
    auto destination = [f.d newBufferWithLength:64 options:0];
    __block unsigned completions = 0;
    id<MTLCommandBuffer> last;
    for (bool transport : {false,true}) {
        auto bad = [q commandBuffer];
        auto submission = (id<EventSubmission>)bad;
        if (transport) {
            fill(bad, destination, 0, 0x55);
            f.wire->rejectSubmission(kIOReturnUnsupported);
        } else [submission setProtectionOptions:1];
        [bad addScheduledHandler:^(id<MTLCommandBuffer>) { CHECK(false); }];
        [bad addCompletedHandler:^(id<MTLCommandBuffer> cmd) {
            CHECK(cause(cmd.error) == kIOReturnUnsupported);
            ++completions;
        }];
        BOOL drained = [submission commitAndWaitUntilSubmitted];
        if (!drained) [bad addScheduledHandler:^(id<MTLCommandBuffer>) { CHECK(false); }];
        CHECK(drained);
        immutable(bad);
        printf("rejected %s returned status=%ld error=%ld\n",transport ? "submit" : "encode",
               (long)bad.status,(long)bad.error.code);
        CHECK(bad.status == MTLCommandBufferStatusError && bad.error.code == MTLCommandBufferErrorInvalidResource);
        CHECK(cause(bad.error) == kIOReturnUnsupported && !completions && ![(xMetalCommandBuffer *)bad submittedFence]);
        last = bad;
    }
    dispatch_semaphore_signal(release);
    [last waitUntilCompleted];
    CHECK(completions == 2 && f.wire->snapshot().submissions == 0);
    puts("PASS rejection state published before return with scheduled callbacks held");
}

void compositorReservations()
{
    Fixture f;
    auto q = [f.d newCommandQueue];
    auto b = [f.d newBufferWithLength:64 options:0];
    unsigned submitted = 0;
    for (unsigned mask : {0u,1u,2u,3u,6u,7u}) @autoreleasepool {
        auto first = [q commandBuffer], cmd = [q commandBuffer], last = [q commandBuffer];
        if (mask & 1) [first enqueue];
        [cmd enqueue];
        if (mask & 2) [last enqueue];
        if (mask & 4) [last commit];
        fill(cmd,b,0,0x60+mask);
        auto callbacks = std::make_shared<std::atomic<unsigned>>(0);
        [cmd addScheduledHandler:^(id<MTLCommandBuffer>) { CHECK(++*callbacks == 1); }];
        BOOL drained = [(id<EventSubmission>)cmd commitAndWaitUntilSubmitted];
        CHECK(drained == (mask == 0 || mask == 6));
        if (mask & 1) CHECK(cmd.status == MTLCommandBufferStatusCommitted && !*callbacks);
        else f.wire->await(submitted+1,submitted+1);
        if (!drained) {
            for (unsigned n = 2; n <= 4; ++n) [cmd addScheduledHandler:^(id<MTLCommandBuffer> cb) {
                CHECK(!cb.error && ++*callbacks == n);
                [cb waitUntilScheduled];
            }];
        }
        if (mask & 1) [first commit];
        if ((mask & 2) && !(mask & 4)) [last commit];
        [cmd waitUntilScheduled];
        CHECK(*callbacks == (drained ? 1u : 4u));
        immutable(cmd);
        f.wire->allow(1);
        [cmd waitUntilCompleted];
        if (mask & 2) [last waitUntilCompleted];
        ++submitted;
        CHECK(!cmd.error && [(xMetalCommandBuffer *)cmd submittedFence] == submitted);
        for (unsigned i=0; i<64; ++i) CHECK(static_cast<uint8_t *>(b.contents)[i] == 0x60+mask);
    }
    auto wait = [q commandBuffer];
    auto ready = [f.d newSharedEvent];
    [wait encodeWaitForEvent:ready value:5];
    fill(wait,b,0,0xac);
    CHECK([(id<EventSubmission>)wait commitAndWaitUntilSubmitted]);
    CHECK(![(xMetalCommandBuffer *)wait submittedFence] && f.wire->snapshot().submissions == submitted);
    ready.signaledValue = 5;
    f.wire->allow(1);
    [wait waitUntilCompleted];
    CHECK(!wait.error && [(xMetalCommandBuffer *)wait submittedFence] == submitted+1);
    CHECK(static_cast<uint8_t *>(b.contents)[63] == 0xac);
    puts("PASS compositor queue drain for six reservation orders, callback delivery and deferred event");
}

void compositorTargets()
{
    Fixture f;
    auto q = [f.d newCommandQueue];
    auto shared = dispatch_queue_create("test.events.shared", DISPATCH_QUEUE_SERIAL);
    auto other = dispatch_queue_create("test.events.other", DISPATCH_QUEUE_SERIAL);
    static int key;
    dispatch_queue_set_specific(shared,&key,&key,nullptr);
    auto b = [f.d newBufferWithLength:64 options:0];
    unsigned submitted = 0;
    auto nested = [&](id<MTLCommandQueue> queue, bool onShared) {
        f.wire->onSubmit = [onShared] { CHECK(bool(dispatch_get_specific(&key)) == onShared); };
        auto cmd = [queue commandBuffer];
        auto returned = dispatch_semaphore_create(0);
        fill(cmd,b,0,0x40 + ++submitted);
        dispatch_async(shared, ^{
            @autoreleasepool {
                CHECK([(id<EventSubmission>)cmd commitAndWaitUntilSubmitted]);
                CHECK([(xMetalCommandBuffer *)cmd submittedFence] == submitted);
                dispatch_semaphore_signal(returned);
            }
        });
        take(returned);
        f.wire->allow(1);
        [cmd waitUntilCompleted];
        CHECK(!cmd.error && static_cast<uint8_t *>(b.contents)[63] == 0x40 + submitted);
    };
    [(id<EventQueue>)q setSubmissionQueue:shared];
    @autoreleasepool {
        auto peer = [f.d newCommandQueue];
        [(id<EventQueue>)peer setSubmissionQueue:shared];
        nested(q,true);
        nested(peer,true);
        [(id<EventQueue>)q setSubmissionQueue:other];
        nested(peer,true);
        nested(q,false);
        [(id<EventQueue>)q setSubmissionQueue:shared];
    }
    nested(q,true);
    [(id<EventQueue>)q setSubmissionQueue:nil];
    nested(q,false);
    CHECK(f.wire->snapshot().submissions == 6);
    __weak id<MTLCommandQueue> expired;
    @autoreleasepool {
        auto owner = [f.d newCommandQueue];
        [(id<EventQueue>)owner setSubmissionQueue:shared];
        expired = owner;
    }
    CHECK(!expired);
    [(id<EventQueue>)q setSubmissionQueue:shared];
    f.wire->onSubmit = [] { CHECK(dispatch_get_specific(&key) == &key); };
    auto first = [q commandBuffer], next = [q commandBuffer];
    fill(first,b,0,1);
    fill(next,b,0,2);
    auto returned = dispatch_semaphore_create(0);
    __block unsigned calls = 0;
    dispatch_async(shared, ^{
        [first commit];
        CHECK(![(id<EventSubmission>)next commitAndWaitUntilSubmitted]);
        [next addScheduledHandler:^(id<MTLCommandBuffer> cb) {
            CHECK([(xMetalCommandBuffer *)cb submittedFence] == 8);
            ++calls;
        }];
        CHECK(![(xMetalCommandBuffer *)next submittedFence]);
        dispatch_semaphore_signal(returned);
    });
    take(returned);
    f.wire->allow(2);
    [next waitUntilCompleted];
    CHECK(!next.error && [(xMetalCommandBuffer *)first submittedFence] == 7 && calls == 1);
    CHECK(static_cast<uint8_t *>(b.contents)[63] == 2);
    [(id<EventQueue>)q setCompletionQueue:shared];
    auto trigger = [q commandBuffer], child = [q commandBuffer];
    fill(child,b,0,3);
    [trigger addCompletedHandler:^(id<MTLCommandBuffer> cb) {
        CHECK(!cb.error && [(id<EventSubmission>)child commitAndWaitUntilSubmitted]);
        [child waitUntilScheduled];
        CHECK([(xMetalCommandBuffer *)child submittedFence] == 9);
        dispatch_semaphore_signal(returned);
    }];
    [trigger commit];
    take(returned);
    f.wire->allow(1);
    [child waitUntilCompleted];
    CHECK(!child.error && static_cast<uint8_t *>(b.contents)[63] == 3);
    puts("PASS nested submission, shared target ownership, retargeting and queue release");
}

void deferredHandlers()
{
    Fixture f;
    auto q = [f.d newCommandQueue];
    auto registered = dispatch_semaphore_create(0), release = dispatch_semaphore_create(0);
    auto cmd = [q commandBuffer], hole = [q commandBuffer];
    [cmd enqueue];
    [hole enqueue];
    __weak id<MTLBuffer> held;
    @autoreleasepool {
        auto buffer = [f.d newBufferWithLength:64 options:0];
        fill(cmd,buffer,0,0xa9);
        held = buffer;
    }
    std::atomic<uint32_t> bits{0};
    auto seen = &bits;
    [cmd addScheduledHandler:^(id<MTLCommandBuffer>) {
        dispatch_semaphore_signal(registered);
        take(release);
    }];
    [cmd addCompletedHandler:^(id<MTLCommandBuffer> cb) {
        CHECK(!cb.error && held && seen->load() == UINT32_MAX);
    }];
    CHECK(![(id<EventSubmission>)cmd commitAndWaitUntilSubmitted]);
    take(registered);
    dispatch_apply(32,dispatch_get_global_queue(QOS_CLASS_DEFAULT,0),^(size_t index) {
        [cmd addScheduledHandler:^(id<MTLCommandBuffer> cb) {
            [cb waitUntilScheduled];
            uint32_t bit = 1u << index;
            CHECK(held && !(seen->fetch_or(bit) & bit));
        }];
    });
    [hole commit];
    f.wire->allow(1);
    dispatch_semaphore_signal(release);
    [cmd waitUntilCompleted];
    [hole waitUntilCompleted];
    CHECK(!held && !hole.error);
    immutable(cmd);

    auto failed = [q commandBuffer], barrier = [q commandBuffer];
    [failed enqueue];
    [barrier enqueue];
    [(id<EventSubmission>)failed setProtectionOptions:1];
    [failed addCompletedHandler:^(id<MTLCommandBuffer> cb) {
        CHECK(cause(cb.error) == kIOReturnUnsupported);
        dispatch_semaphore_signal(registered);
    }];
    CHECK(![(id<EventSubmission>)failed commitAndWaitUntilSubmitted]);
    take(registered);
    [failed addScheduledHandler:^(id<MTLCommandBuffer>) { CHECK(false); }];
    [barrier commit];
    [failed waitUntilScheduled];
    [barrier waitUntilCompleted];
    CHECK(cause(failed.error) == kIOReturnUnsupported && ![(xMetalCommandBuffer *)failed submittedFence]);
    CHECK(f.wire->snapshot().submissions == 1);
    puts("PASS 32 concurrent callbacks, retained resources, late rejection and zero failed receipts");
}

void exchange()
{
    Fixture f;
    auto a = [f.d newCommandQueue], b = [f.d newCommandQueue];
    auto target = dispatch_queue_create("test.events.serial", DISPATCH_QUEUE_SERIAL);
    [(id<EventQueue>)a setSubmissionQueue:target];
    [(id<EventQueue>)b setSubmissionQueue:target];
    auto prefix = [f.d newSharedEvent], done = [f.d newSharedEvent];
    auto reply = [f.d newEvent];
    auto src = [f.d newBufferWithLength:64 options:0];
    auto mid = [f.d newBufferWithLength:64 options:0];
    auto dst = [f.d newBufferWithLength:128 options:0];
    memset(dst.contents,0,128);
    auto bytes = (uint8_t *)dst.contents;
    auto first = [a commandBuffer], follow = [a commandBuffer], peer = [b commandBuffer];
    auto copy = [EventCopy new];
    copy.source = (id)mid;
    copy.destination = (id)dst;
    fill(first,src,0,0x31);
    [first encodeSignalEvent:prefix value:1];
    [first encodeWaitForEvent:reply value:3];
    auto command = (xMetalCommandBuffer *)first;
    [command beginNativeEncoding];
    [command recordWork:copy error:0];
    [command endNativeEncoding];
    [first encodeSignalEvent:done value:4];
    [first encodeWaitForEvent:done value:4];
    fill(first,dst,64,0x72);
    [first encodeSignalEvent:done value:5];
    [follow encodeSignalEvent:done value:6];
    [peer encodeWaitForEvent:prefix value:1];
    auto e = [peer blitCommandEncoder];
    [e copyFromBuffer:src sourceOffset:0 toBuffer:mid destinationOffset:0 size:64];
    [e endEncoding];
    [peer encodeSignalEvent:reply value:3];
    // A later scheduled callback can run concurrently with this completion.
    auto scheduled = std::make_shared<std::atomic<unsigned>>(0);
    __block unsigned completed = 0;
    [first addScheduledHandler:^(id<MTLCommandBuffer> c) {
        CHECK(++*scheduled == 1 && c.status == MTLCommandBufferStatusScheduled);
    }];
    [first addCompletedHandler:^(id<MTLCommandBuffer> c) {
        CHECK(++completed == 1 && scheduled->load() >= 1 && !c.error);
    }];
    [follow addScheduledHandler:^(id<MTLCommandBuffer>) { CHECK(++*scheduled == 2); }];
    [follow addCompletedHandler:^(id<MTLCommandBuffer> c) { CHECK(++completed == 2 && !c.error); }];
    [peer commit];
    [first enqueue];
    [follow commit];
    CHECK([(id<EventSubmission>)first commitAndWaitUntilSubmitted]);
    f.wire->await(1,1);
    [first waitUntilScheduled];
    CHECK(scheduled->load() == 1 && !completed && !prefix.signaledValue && command.submittedFence == 1);
    f.wire->allow(1);
    f.wire->await(2,2);
    CHECK(prefix.signaledValue == 1 && !done.signaledValue && !bytes[0] && !bytes[64]);
    CHECK(f.wire->snapshot().submissions == 2 && follow.status == MTLCommandBufferStatusCommitted);
    f.wire->allow(1);
    f.wire->await(3,3);
    CHECK(!done.signaledValue && !bytes[0] && !bytes[64]);
    f.wire->allow(1);
    f.wire->await(4,4);
    CHECK(done.signaledValue == 4 && bytes[0] == 0x31 && !bytes[64]);
    CHECK(command.submittedFence == 4 && scheduled->load() == 1 && !completed);
    f.wire->allow(1);
    [follow waitUntilCompleted];
    [peer waitUntilCompleted];
    CHECK(!peer.error && !first.error && completed == 2 && scheduled->load() == 2);
    CHECK(done.signaledValue == 6 && command.submittedFence == 4 && bytes[64] == 0x72);
    CHECK(f.wire->snapshot().submissions == 4 && f.wire->highWater == 1);
    puts("PASS shared serial target, private reply, mixed operations, FIFO callbacks and four real receipts");
}

void failedTail()
{
    Fixture f;
    auto q = [f.d newCommandQueue];
    auto p = [q commandBuffer], consumer = [[f.d newCommandQueue] commandBuffer];
    auto first = [f.d newSharedEvent], resume = [f.d newSharedEvent], end = [f.d newSharedEvent];
    auto b = [f.d newBufferWithLength:128 options:0];
    memset(b.contents,0,128);
    fill(p,b,0,0x31);
    [p encodeSignalEvent:first value:1];
    [p encodeWaitForEvent:resume value:2];
    fill(p,b,64,0x72);
    [p encodeSignalEvent:end value:3];
    [consumer encodeWaitForEvent:end value:3];
    fill(consumer,b,64,0x40);
    [consumer addScheduledHandler:^(id<MTLCommandBuffer>) { CHECK(false); }];
    __block unsigned callbacks = 0;
    [p addScheduledHandler:^(id<MTLCommandBuffer>) { CHECK(++callbacks == 1); }];
    [p addCompletedHandler:^(id<MTLCommandBuffer> c) { CHECK(++callbacks == 2 && c.error); }];
    [consumer commit];
    [p commit];
    f.wire->allow(1);
    CHECK([first waitUntilSignaledValue:1 timeoutMS:2000]);
    f.wire->rejectSubmission(kIOReturnUnsupported);
    resume.signaledValue = 2;
    [p waitUntilCompleted];
    [consumer waitUntilCompleted];
    CHECK(cause(p.error) == kIOReturnUnsupported && cause(consumer.error) == kIOReturnUnsupported);
    CHECK([(xMetalCommandBuffer *)p failureStage] && !std::strcmp([(xMetalCommandBuffer *)p failureStage], "submit"));
    CHECK([(xMetalCommandBuffer *)p submittedFence] == 1 && callbacks == 2 && !consumer.kernelStartTime);
    CHECK(!end.signaledValue && first.signaledValue == 1 && f.wire->snapshot().submissions == 1);
    CHECK(((uint8_t *)b.contents)[0] == 0x31 && !((uint8_t *)b.contents)[64]);
    auto retry = [q commandBuffer];
    [retry encodeWaitForEvent:end value:3];
    fill(retry,b,64,0x62);
    [retry commit];
    end.signaledValue = 3;
    f.wire->allow(1);
    [retry waitUntilCompleted];
    CHECK(!retry.error && ((uint8_t *)b.contents)[64] == 0x62 && f.wire->snapshot().submissions == 2);
    puts("PASS rejected suffix preserves prefix, fails pending consumer and allows event reuse");
}

void failureBehindReservation()
{
    Fixture f;
    auto queue = [f.d newCommandQueue], peer = [f.d newCommandQueue];
    for (id<MTLEvent> event in @[[f.d newEvent], [f.d newSharedEvent]]) {
        auto reserved = [queue commandBuffer];
        [reserved enqueue];
        auto consumer = [queue commandBuffer];
        auto finished = dispatch_semaphore_create(0);
        [consumer encodeWaitForEvent:event value:2];
        [consumer addCompletedHandler:^(id<MTLCommandBuffer>) { dispatch_semaphore_signal(finished); }];
        [consumer commit];

        // This failure occurs after commit but before the consumer can issue.
        auto producer = [peer commandBuffer];
        [(id<EventSubmission>)producer setProtectionOptions:1];
        [producer encodeSignalEvent:event value:3];
        [producer commit];
        [producer waitUntilCompleted];
        CHECK(cause(producer.error) == kIOReturnUnsupported);
        CHECK(consumer.status == MTLCommandBufferStatusCommitted);
        [reserved commit];
        take(finished);
        [consumer waitUntilCompleted];
        CHECK(!reserved.error && cause(consumer.error) == kIOReturnUnsupported);

        // A new wait is independent of the failed producer.
        auto retry = [queue commandBuffer], signal = [peer commandBuffer];
        [retry encodeWaitForEvent:event value:2];
        [retry commit];
        [signal encodeSignalEvent:event value:2];
        [signal commit];
        [signal waitUntilCompleted];
        [retry waitUntilCompleted];
        CHECK(!retry.error && !signal.error && !f.wire->snapshot().submissions);
    }
    puts("PASS private and shared event failures reach committed waits behind reserved slots");
}
void fastPathOrdering()
{
    Fixture f;
    auto q = [f.d newCommandQueue];
    auto b = [f.d newBufferWithLength:64 options:0];
    std::memset(b.contents, 0, 64);

    // 1. Burst of handler-less commands takes the fast path and finishes cleanly in order.
    NSMutableArray<id<MTLCommandBuffer>> *burst = [NSMutableArray array];
    for (unsigned i = 0; i < 16; ++i) {
        auto cmd = [q commandBuffer];
        fill(cmd, b, 0, uint8_t(0x10 + i));
        [cmd commit];
        [burst addObject:cmd];
    }
    f.wire->allow(16);
    [burst.lastObject waitUntilCompleted];
    for (unsigned i = 0; i < 16; ++i) {
        auto cmd = (xMetalCommandBuffer *)burst[i];
        CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence == i + 1);
    }
    CHECK(((uint8_t *)b.contents)[0] == 0x1f);

    // 2. Handler-less command behind a blocked scheduled handler still waits on FIFO schedule.
    auto holdSched = dispatch_semaphore_create(0), releaseSched = dispatch_semaphore_create(0);
    auto first = [q commandBuffer], plain = [q commandBuffer], after = [q commandBuffer];
    fill(first, b, 0, 0x31);
    fill(plain, b, 0, 0x32);
    fill(after, b, 0, 0x33);
    __block unsigned order = 0;
    [first addScheduledHandler:^(id<MTLCommandBuffer>) {
        dispatch_semaphore_signal(holdSched);
        take(releaseSched);
        CHECK(++order == 1);
    }];
    [after addCompletedHandler:^(id<MTLCommandBuffer> c) {
        CHECK(!c.error && ++order == 2);
    }];
    [first commit];
    [plain commit];
    [after commit];
    f.wire->allow(3);
    take(holdSched);
    // plain must NOT finish before first's scheduled handler completes.
    CHECK(plain.status != MTLCommandBufferStatusCompleted);
    dispatch_semaphore_signal(releaseSched);
    [after waitUntilCompleted];
    CHECK(order == 2 && plain.status == MTLCommandBufferStatusCompleted && !plain.error);
    CHECK(((uint8_t *)b.contents)[0] == 0x33);

    // 3. Handler-less command behind a blocked completion handler preserves completion FIFO.
    auto holdComp = dispatch_semaphore_create(0), releaseComp = dispatch_semaphore_create(0);
    auto c1 = [q commandBuffer], c2 = [q commandBuffer], c3 = [q commandBuffer];
    fill(c1, b, 0, 0x41);
    fill(c2, b, 0, 0x42);
    fill(c3, b, 0, 0x43);
    __block unsigned compOrder = 0;
    [c1 addCompletedHandler:^(id<MTLCommandBuffer> c) {
        CHECK(!c.error);
        dispatch_semaphore_signal(holdComp);
        take(releaseComp);
        CHECK(++compOrder == 1);
    }];
    [c3 addCompletedHandler:^(id<MTLCommandBuffer> c) {
        CHECK(!c.error && c2.status == MTLCommandBufferStatusCompleted && ++compOrder == 2);
    }];
    [c1 commit];
    [c2 commit];
    [c3 commit];
    f.wire->allow(3);
    take(holdComp);
    CHECK(c2.status != MTLCommandBufferStatusCompleted);
    dispatch_semaphore_signal(releaseComp);
    [c3 waitUntilCompleted];
    CHECK(compOrder == 2 && c2.status == MTLCommandBufferStatusCompleted && !c2.error);
    CHECK(((uint8_t *)b.contents)[0] == 0x43);
    puts("PASS handler-less fast path preserves scheduled and completion FIFO ordering");
}
} // namespace

int main()
{
    alarm(30);
    setbuf(stdout,nullptr);
    @autoreleasepool { rejectionPublication(); }
    @autoreleasepool { compositorReservations(); }
    @autoreleasepool { compositorTargets(); }
    @autoreleasepool { deferredHandlers(); }
    @autoreleasepool { exchange(); }
    @autoreleasepool { failedTail(); }
    @autoreleasepool { failureBehindReservation(); }
    @autoreleasepool { fastPathOrdering(); }
}
