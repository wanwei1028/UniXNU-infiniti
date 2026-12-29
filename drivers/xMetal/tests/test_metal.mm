// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetal.h"
#import "HostChannel.hpp"
#include <atomic>
#include <thread>
#include <array>

using namespace xmetal::driver;
using namespace xmetal::driver::test;

@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

static xMetalDevice *device(Events &events, HostChannel **transport)
{
    auto channel = std::make_unique<HostChannel>(events);
    *transport = channel.get();
    std::shared_ptr<Session> core;
    CHECK(Session::open(std::move(channel), core) == kIOReturnSuccess);
    return [[xMetalDevice alloc] initWithSession:std::move(core)];
}

static void encode(xMetalCommandBuffer *cmd, xMetalBuffer *src, xMetalBuffer *dst, NSUInteger n)
{
    xMetalBlitCommandEncoder *e = [cmd blitCommandEncoder];
    [e copyFromBuffer:src sourceOffset:0 toBuffer:dst destinationOffset:0 size:n];
    [e endEncoding];
}

static void transfer()
{
    Events e;
    HostChannel *wire = nullptr;
    @autoreleasepool {
        xMetalDevice *d = device(e, &wire);
        CHECK(d.chipID == 0x44050a31 && d.maxBufferLength == (1 << 20));
        xMetalCommandQueue *q = [d newCommandQueue];
        CHECK(q.device == d);
        CHECK(![d newBufferWithLength:0 options:MTLResourceStorageModeShared]);
        CHECK(![d newBufferWithBytes:"data" length:4 options:MTLResourceStorageModePrivate]);
        constexpr size_t n = 2049;
        std::array<uint32_t, n> source{};
        for (size_t i = 0; i < n; ++i) source[i] = uint32_t(i * 69691) ^ 0xd23d930u;
        xMetalBuffer *a = [d newBufferWithBytes:source.data() length:sizeof(source) options:0];
        xMetalBuffer *b = [d newBufferWithLength:sizeof(source) options:MTLResourceStorageModeShared];
        xMetalBuffer *c = [d newBufferWithLength:sizeof(source) options:MTLResourceHazardTrackingModeTracked];
        CHECK(a.device == d && b.device == d && c.device == d);
        CHECK(a.length == sizeof(source) && b.storageMode == MTLStorageModeShared);
        CHECK(a.cpuCacheMode == MTLCPUCacheModeDefaultCache);
        const MTLResourceOptions sharedTracked = MTLResourceStorageModeShared | MTLResourceHazardTrackingModeTracked;
        for (xMetalBuffer *buffer in @[a, b, c]) {
            CHECK(buffer.resourceOptions == sharedTracked);
            CHECK(buffer.hazardTrackingMode == MTLHazardTrackingModeTracked);
            CHECK(buffer.storageMode == MTLStorageModeShared && buffer.cpuCacheMode == MTLCPUCacheModeDefaultCache);
        }
        xMetalBuffer *untracked = [d newBufferWithLength:257 options:MTLResourceHazardTrackingModeUntracked];
        CHECK(untracked && untracked.length == 257 &&
              untracked.resourceOptions == (MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked) &&
              untracked.hazardTrackingMode == MTLHazardTrackingModeUntracked &&
              untracked.storageMode == MTLStorageModeShared &&
              untracked.cpuCacheMode == MTLCPUCacheModeDefaultCache);
        xMetalBuffer *wcUntracked = [d newBufferWithLength:257
            options:MTLResourceCPUCacheModeWriteCombined | MTLResourceHazardTrackingModeUntracked];
        CHECK(wcUntracked && wcUntracked.length == 257 &&
              wcUntracked.cpuCacheMode == MTLCPUCacheModeWriteCombined &&
              wcUntracked.hazardTrackingMode == MTLHazardTrackingModeUntracked &&
              wcUntracked.resourceOptions == (MTLResourceStorageModeShared |
                                              MTLResourceCPUCacheModeWriteCombined |
                                              MTLResourceHazardTrackingModeUntracked));
        xMetalCommandBuffer *first = q.commandBuffer;
        xMetalCommandBuffer *second = q.commandBuffer;
        CHECK(first.device == d && first.commandQueue == q && first.retainedReferences);
        CHECK(first.status == MTLCommandBufferStatusNotEnqueued);
        [first enqueue];
        CHECK(first.status == MTLCommandBufferStatusEnqueued);
        encode(second, b, c, sizeof(source));
        [second commit];
        CHECK(second.status == MTLCommandBufferStatusCommitted && !second.submittedFence);
        encode(first, a, b, sizeof(source));
        __block int count = 0;
        [first addScheduledHandler:^(xMetalCommandBuffer *cmd) {
            CHECK(cmd.submittedFence == 1 && cmd.status == MTLCommandBufferStatusScheduled);
            [cmd waitUntilScheduled];
            CHECK(++count == 1);
        }];
        [first addCompletedHandler:^(xMetalCommandBuffer *cmd) {
            CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted);
            [cmd waitUntilCompleted];
            CHECK(++count == 2);
        }];
        [first commit];
        [first waitUntilScheduled];
        [second waitUntilCompleted];
        [first waitUntilCompleted];
        CHECK(count == 2 && first.submittedFence == 1 && second.submittedFence == 2);
        CHECK(second.status == MTLCommandBufferStatusCompleted && !second.error);
        CHECK(!std::memcmp(c.contents, source.data(), sizeof(source)));
        CHECK(e.submissions == 2 && e.waits == 2);
        // A copy with two encoders is a single validated submission.
        xMetalCommandBuffer *batch = q.commandBuffer;
        encode(batch, c, b, 128);
        xMetalBlitCommandEncoder *encoder = [batch blitCommandEncoder];
        [encoder copyFromBuffer:b sourceOffset:0 toBuffer:b destinationOffset:1024 size:128];
        [encoder endEncoding];
        [batch commit];
        [batch waitUntilCompleted];
        CHECK(e.submissions == 3 && !batch.error && batch.submittedFence == 3);
        CHECK(!std::memcmp(static_cast<uint8_t *>(b.contents) + 1024, source.data(), 128));
        // Reject the entire batch before submission even if its prefix is valid.
        xMetalCommandBuffer *invalid = q.commandBuffer;
        encode(invalid, a, b, 4);
        encode(invalid, b, c, c.length + 4);
        [invalid commit];
        [invalid waitUntilScheduled];
        [invalid waitUntilCompleted];
        CHECK(invalid.status == MTLCommandBufferStatusError && !invalid.submittedFence);
        CHECK([invalid.error.domain isEqualToString:MTLCommandBufferErrorDomain]);
        CHECK(invalid.error.code == MTLCommandBufferErrorInvalidResource && e.submissions == 3);
        xMetalCommandBuffer *empty = q.commandBuffer;
        [empty commit];
        [empty waitUntilCompleted];
        CHECK(empty.status == MTLCommandBufferStatusCompleted && !empty.submittedFence && e.submissions == 3);
        bool caught = false;
        @try { [batch commit]; } @catch (NSException *exc) { caught = exc != nil; }
        CHECK(caught && e.submissions == 3);
        xMetalCommandBuffer *unblocked = q.commandBuffer;
        @autoreleasepool {
            xMetalCommandBuffer *abandoned = q.commandBuffer;
            [abandoned enqueue];
            encode(unblocked, a, b, 4);
            [unblocked commit];
            CHECK(unblocked.status == MTLCommandBufferStatusCommitted);
        }
        [unblocked waitUntilCompleted];
        CHECK(unblocked.submittedFence == 4 && !unblocked.error);
    }
}

static void rollback()
{
    Events e, otherEvents;
    HostChannel *wire = nullptr, *other = nullptr;
    @autoreleasepool {
        xMetalDevice *d = device(e, &wire);
        xMetalDevice *otherDevice = device(otherEvents, &other);
        xMetalCommandQueue *q = [d newCommandQueue];
        xMetalBuffer *a = [d newBufferWithLength:64 options:0];
        xMetalBuffer *b = [d newBufferWithLength:64 options:0];
        xMetalBuffer *foreign = [otherDevice newBufferWithLength:64 options:0];
        auto *bad = q.commandBuffer;
        encode(bad, foreign, b, 4);
        [bad commit]; [bad waitUntilCompleted];
        CHECK(bad.status == MTLCommandBufferStatusError && e.submissions == 0);
        auto *unaligned = q.commandBuffer;
        encode(unaligned, a, b, 3);
        [unaligned commit]; [unaligned waitUntilCompleted];
        CHECK(unaligned.error.code == MTLCommandBufferErrorInvalidResource && e.submissions == 0);
        wire->failMethod = NativeAdrenoMethodWaitFence;
        auto *failed = q.commandBuffer;
        encode(failed, a, b, 64);
        [failed commit]; [failed waitUntilCompleted];
        CHECK(failed.submittedFence && failed.status == MTLCommandBufferStatusError);
        CHECK([failed.error.userInfo[NSUnderlyingErrorKey] code] == kIOReturnIOError);
        CHECK(![d newBufferWithLength:4 options:0] && !e.frees);
    }
}

static void fillValidation()
{
    Events e, otherEvents;
    HostChannel *wire = nullptr, *other = nullptr;
    @autoreleasepool {
        xMetalDevice *d = device(e, &wire);
        xMetalDevice *otherDevice = device(otherEvents, &other);
        xMetalCommandQueue *q = [d newCommandQueue];
        xMetalBuffer *foreign = [otherDevice newBufferWithLength:64 options:0];
        std::array<uint8_t, 68> sentinel;
        sentinel.fill(0x96);
        xMetalBuffer *dst = [d newBufferWithBytes:sentinel.data() length:sentinel.size() options:0];
        CHECK(dst && foreign);
        auto reject = [&](xMetalBuffer *target, NSRange range, IOReturn expected) {
            auto *cmd = q.commandBuffer;
            auto *blit = cmd.blitCommandEncoder;
            [blit fillBuffer:dst range:NSMakeRange(0, 4) value:0];
            [blit fillBuffer:target range:range value:0xff];
            [blit fillBuffer:dst range:NSMakeRange(4, 4) value:1];
            [blit endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusError && !cmd.submittedFence);
            CHECK(cmd.error.code == MTLCommandBufferErrorInvalidResource);
            CHECK([cmd.error.userInfo[NSUnderlyingErrorKey] code] == expected);
            CHECK(!e.submissions && !e.waits && e.allocations == 1);
            CHECK(!std::memcmp(sentinel.data(), dst.contents, sentinel.size()));
        };
        reject(nil, NSMakeRange(0, 4), kIOReturnBadArgument);
        reject(foreign, NSMakeRange(0, 4), kIOReturnBadArgument);
        reject(dst, NSMakeRange(0, 0), kIOReturnBadArgument);
        reject(dst, NSMakeRange(64, 8), kIOReturnBadArgument);
        reject(dst, NSMakeRange(NSUIntegerMax - 3, 4), kIOReturnBadArgument);
        reject(dst, NSMakeRange(4, NSUIntegerMax - 3), kIOReturnBadArgument);
        reject(dst, NSMakeRange(1, 4), kIOReturnUnsupported);
        reject(dst, NSMakeRange(4, 5), kIOReturnUnsupported);
        @autoreleasepool {
            auto *abandoned = q.commandBuffer;
            [abandoned enqueue];
            auto *blit = abandoned.blitCommandEncoder;
            [blit fillBuffer:dst range:NSMakeRange(0, 4) value:7];
            [blit endEncoding];
            bool caught = false;
            @try { [blit fillBuffer:dst range:NSMakeRange(0, 4) value:8]; }
            @catch (NSException *exc) { caught = exc != nil; }
            CHECK(caught);
        }
        CHECK(e.allocations == 1 && !e.submissions);
        auto fill = [&] {
            auto *cmd = q.commandBuffer;
            auto *blit = cmd.blitCommandEncoder;
            [blit fillBuffer:dst range:NSMakeRange(0, 64) value:0x1a];
            [blit fillBuffer:dst range:NSMakeRange(64, 4) value:0x1a];
            [blit fillBuffer:dst range:NSMakeRange(8, 4) value:0xb3];
            [blit endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            return cmd;
        };
        wire->failMap = true;
        auto *failed = fill();
        CHECK(failed.error.code == MTLCommandBufferErrorOutOfMemory && !failed.submittedFence);
        CHECK(e.allocations == 2 && e.frees == 1 && !e.submissions);
        CHECK(!std::memcmp(sentinel.data(), dst.contents, sentinel.size()));
        wire->failMap = false;
        auto *good = fill();
        CHECK(!good.error && good.submittedFence && e.waits == 1 && e.submissions == 1);
        // 2 distinct patterns + command IB, only the IB and destination survive.
        CHECK(e.allocations == 5 && e.frees == 3 && wire->bos.size() == 2);
        sentinel.fill(0x1a);
        std::memset(sentinel.data() + 8, 0xb3, 4);
        CHECK(!std::memcmp(sentinel.data(), dst.contents, sentinel.size()));
        wire->failMethod = NativeAdrenoMethodWaitFence;
        auto *uncertain = fill();
        CHECK(uncertain.submittedFence && uncertain.status == MTLCommandBufferStatusError);
        CHECK([uncertain.error.userInfo[NSUnderlyingErrorKey] code] == kIOReturnIOError);
        CHECK(e.submissions == 2 && e.frees == 3 && wire->busy && wire->bos.size() == 4);
        CHECK(![d newBufferWithLength:4 options:0]);
    }
}

static void fillCapacity()
{
    Events e;
    HostChannel *wire = nullptr;
    @autoreleasepool {
        xMetalDevice *d = device(e, &wire);
        xMetalCommandQueue *q = [d newCommandQueue];
        xMetalBuffer *dst = [d newBufferWithLength:d.maxBufferLength options:0];
        CHECK(dst && dst.length == 1 << 20);
        auto *cmd = q.commandBuffer;
        auto *blit = cmd.blitCommandEncoder;
        constexpr size_t limit = sm8850gpu::blit::maxIBWords / sm8850gpu::blit::wordsPerCopy;
        const size_t pages = dst.length / sm8850gpu::blit::pageBytes;
        for (size_t i = 0; i <= limit / pages; ++i)
            [blit fillBuffer:dst range:NSMakeRange(0, dst.length) value:255];
        [blit endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(cmd.error.code == MTLCommandBufferErrorOutOfMemory);
        CHECK([cmd.error.userInfo[NSUnderlyingErrorKey] code] == kIOReturnNoSpace);
        CHECK(!cmd.submittedFence && !e.submissions && e.allocations == 1);
    }
}

static void lifetime()
{
    Events e;
    HostChannel *wire = nullptr;
    @autoreleasepool {
        xMetalDevice *d = device(e, &wire);
        xMetalCommandQueue *queue = [d newCommandQueue];
        xMetalCommandBuffer *cmd = queue.commandBuffer;
        xMetalBuffer *dst = [d newBufferWithLength:4 options:0];
        __weak xMetalBuffer *weak;
        @autoreleasepool {
            uint32_t value = 0x7c193e1;
            xMetalBuffer *src = [d newBufferWithBytes:&value length:sizeof(value) options:0];
            weak = src;
            encode(cmd, src, dst, 4);
        }
        CHECK(weak != nil);
        dispatch_semaphore_t entered = dispatch_semaphore_create(0);
        dispatch_semaphore_t gate = dispatch_semaphore_create(0);
        [cmd addCompletedHandler:^(xMetalCommandBuffer *c) {
            CHECK(c.submittedFence != 0 && weak != nil);
            dispatch_semaphore_signal(entered);
            CHECK(!dispatch_semaphore_wait(gate, dispatch_time(DISPATCH_TIME_NOW, 3*NSEC_PER_SEC)));
        }];
        [cmd commit];
        CHECK(!dispatch_semaphore_wait(entered, dispatch_time(DISPATCH_TIME_NOW, 3*NSEC_PER_SEC)));
        std::atomic<bool> finished{false};
        std::thread waiter([&] { @autoreleasepool { [cmd waitUntilCompleted]; finished = true; } });
        CHECK(!finished);
        dispatch_semaphore_signal(gate);
        waiter.join();
        CHECK(finished && weak == nil && *static_cast<uint32_t *>(dst.contents) == 0x7c193e1u);
    }
}

static void privateRoundTrip()
{
    Events e;
    HostChannel *wire=nullptr;
    @autoreleasepool {
        auto d=device(e,&wire);
        wire->allowPrivateBuffers=true;
        auto p=[d newBufferWithLength:8196 options:MTLResourceStorageModePrivate];
        CHECK(p && !p.contents && p.gpuAddress && p.allocatedSize==12288 && !e.maps);
        CHECK(p.storageMode==MTLStorageModePrivate && p.hazardTrackingMode==MTLHazardTrackingModeTracked);
        auto src=[d newBufferWithLength:p.length options:0];
        auto dst=[d newBufferWithLength:p.length options:0];
        std::memset(src.contents,0x23,p.length);
        auto q=[d newCommandQueue];
        auto cmd=q.commandBuffer;
        auto blit=cmd.blitCommandEncoder;
        [blit copyFromBuffer:src sourceOffset:0 toBuffer:p destinationOffset:0 size:p.length];
        [blit fillBuffer:p range:NSMakeRange(4092,12) value:0x91];
        [blit copyFromBuffer:p sourceOffset:0 toBuffer:dst destinationOffset:0 size:p.length];
        [blit endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence && !p.contents);
        for (NSUInteger i=0;i<dst.length;++i)
            CHECK(static_cast<uint8_t *>(dst.contents)[i]==(i>=4092 && i<4104 ? 0x91 : 0x23));
    }
    CHECK(e.frees==e.allocations && e.maps==e.unmaps && !e.abandoned);
    puts("PASS private buffer GPU-only allocation, 8196-byte copy/fill round trip");
}

int main()
{
    @autoreleasepool {
        transfer();
        privateRoundTrip();
        rollback();
        fillValidation();
        fillCapacity();
        lifetime();
        std::puts("PASS: Metal copy/fill, range and IB limits, FIFO, lifetime, mapping recovery and fence isolation");
    }
}
