// SPDX-License-Identifier: BSD-2-Clause-Patent
#import <Metal/Metal.h>
#include <cassert>
#include <initializer_list>
#include <cstdio>

static void membership(id<MTLDevice> d)
{
    auto descriptor = [MTLResidencySetDescriptor new];
    descriptor.initialCapacity = 4;
    descriptor.label = @"CA";
    NSError *error = nil;
    auto set = [d newResidencySetWithDescriptor:descriptor error:&error];
    descriptor.label = @"changed";
#if defined(XMETAL_APPLE_REFERENCE)
    std::fprintf(stderr, "%s set %s label %s device match=%d error %s\n",
                 d.name.UTF8String, set ? NSStringFromClass([set class]).UTF8String : "nil",
                 set.label.UTF8String, set.device == d, error ? error.localizedDescription.UTF8String : "nil");
    assert(set && !error);
#else
    assert(set && !error && set.device == d && [set.label isEqual:@"CA"]);
#endif
    auto a = [d newBufferWithLength:128*1024 options:MTLResourceStorageModeShared];
    auto b = [d newBufferWithLength:128*1024 options:MTLResourceStorageModeShared];
    assert(a && b && set.allocationCount == 0);
    uint64_t start = set.allocatedSize;
    id<MTLAllocation> items[] = {a,b,a};
    [set addAllocations:items count:3];
    assert(set.allocationCount == 2 && set.allAllocations.count == 2 && [set containsAllocation:a]);
    [set commit];
    uint64_t full = set.allocatedSize;
    [set requestResidency];
    [set removeAllocation:b];
    assert(set.allAllocations.count == 1 && ![set containsAllocation:b] && set.allocatedSize == full);
    [set commit];
    assert(set.allocationCount == 1 && ![set containsAllocation:b]);
    uint64_t one = set.allocatedSize;
    [set endResidency];
    std::fprintf(stderr,"Committed bytes %llu -> %llu -> %llu\n", start, full, one);
    assert(full > one && one > start);
    [set removeAllAllocations];
    [set commit];
    assert(set.allocationCount == 0);
    __weak id<MTLBuffer> weak;
    @autoreleasepool {
        auto held = [d newBufferWithLength:4096 options:MTLResourceStorageModeShared];
        weak = held;
        [set addAllocation:held];
        [set commit];
    }
    assert(weak && set.allocationCount == 1);
    [set removeAllAllocations];
    [set commit];
    assert(!weak);
}

#if defined(XMETAL_APPLE_REFERENCE)
int main()
{
    @autoreleasepool {
        auto d=MTLCreateSystemDefaultDevice();
        membership(d);
        for (auto type:{MTLHeapTypeAutomatic,MTLHeapTypePlacement}) {
            auto desc=[MTLHeapDescriptor new];
            desc.size=4u<<20;
            desc.type=type;
            desc.storageMode=MTLStorageModePrivate;
            auto heap=[d newHeapWithDescriptor:desc];
            assert(heap);
            const bool placed=type==MTLHeapTypePlacement;
            auto buffer=placed ? [heap newBufferWithLength:65536 options:MTLResourceStorageModePrivate offset:0] :
                                 [heap newBufferWithLength:65536 options:MTLResourceStorageModePrivate];
            auto verify=[&](id<MTLResource> member) {
                assert(member && member.allocatedSize<heap.allocatedSize);
                auto set=[d newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nullptr];
                [set addAllocation:member];
                [set commit];
                assert(set.allocatedSize==heap.allocatedSize && set.allocationCount==1);
                [set addAllocation:heap];
                [set commit];
                assert(set.allocatedSize==heap.allocatedSize && set.allocationCount==2);
            };
            verify(buffer);
            if (d.supportsRaytracing)
                verify(placed ? [heap newAccelerationStructureWithSize:65536 offset:65536] :
                                [heap newAccelerationStructureWithSize:65536]);
        }
        std::puts("PASS Apple heap member residency for automatic and placement heaps");
    }
}
#else
#import "../xMetal.h"
#include "TimelineChannel.hpp"
using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (ResidencyTesting)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@protocol CompositorQueue
- (void)setSubmissionQueue:(dispatch_queue_t)queue;
- (void)setCompletionQueue:(dispatch_queue_t)queue;
- (NSUInteger)getGPUPriority;
- (NSUInteger)getBackgroundGPUPriority;
- (BOOL)setGPUPriority:(NSUInteger)priority;
- (BOOL)setBackgroundGPUPriority:(NSUInteger)priority;
- (BOOL)setGPUPriority:(NSUInteger)priority offset:(unsigned short)offset;
- (BOOL)setBackgroundGPUPriority:(NSUInteger)priority offset:(unsigned short)offset;
- (BOOL)_setGPUPriority:(NSUInteger)priority backgroundPriority:(NSUInteger)background;
@end
@protocol CompositorCommand
- (void)setResponsibleTaskIDs:(const uint32_t *)ids count:(uint32_t)count;
- (void)setProtectionOptions:(NSUInteger)options;
- (BOOL)commitAndWaitUntilSubmitted;
@end
@protocol CompositorResource
@property(atomic) int responsibleProcess;
@property(readonly) unsigned long long protectionOptions;
@end
@protocol SPIQueueCheck
- (id)availableCounters;
- (int)requestCounters:(id)counters;
- (id)availableCountersAndDict;
- (id)counterInfo;
- (id)getRequestedCounters;
- (id)getSPIStats;
- (id)subdivideCounterList:(id)list;
@end
@protocol SPISharedEventCheck
- (id)IOSurfaceSharedEvent;
- (BOOL)supportsRollback;
@end
@protocol SPIEventCheck
- (BOOL)enableBarrier;
- (void)setEnableBarrier:(BOOL)v;
- (BOOL)supportsRollback;
@end
@protocol SPIBufferCheck
- (NSUInteger)resourceSize;
- (uint64_t)parentGPUAddress;
- (uint64_t)parentGPUSize;
@end
@protocol SPITextureCheck
- (uint64_t)gpuAddress;
- (NSUInteger)resourceSize;
@end
@protocol SPIDeviceCheck
- (id<MTLBuffer>)newBufferWithDescriptor:(id)desc;
- (id)newResourceGroupFromResources:(const id<MTLResource> *)resources count:(NSUInteger)count;
@end
@protocol SPIHeapCheck
- (unsigned long long)protectionOptions;
- (uint64_t)gpuAddress;
- (uint64_t)globalTraceObjectID;
- (BOOL)detachBacking;
- (BOOL)replaceBackingWithRanges:(id)ranges readOnly:(BOOL)readOnly;
- (id<MTLBuffer>)newBufferWithDescriptor:(id)desc;
@end

static void spiChecks(id<MTLDevice> d)
{
    auto q = (id<SPIQueueCheck>)[d newCommandQueue];
    assert([q availableCounters] == nil);
    assert([q requestCounters:nil] == -1);
    assert([q availableCountersAndDict] == nil);
    assert([q counterInfo] == nil);
    assert([q getRequestedCounters] == nil);
    assert([q getSPIStats] == nil);
    assert([q subdivideCounterList:nil] == nil);

    auto qEvent = (id<SPIEventCheck>)[d newEvent];
    assert(qEvent && ![qEvent enableBarrier] && ![qEvent supportsRollback]);
    [qEvent setEnableBarrier:YES];
    assert(![qEvent enableBarrier]);

    auto sharedEvent = (id<SPISharedEventCheck>)[d newSharedEvent];
    assert(sharedEvent && [sharedEvent IOSurfaceSharedEvent] == nil && ![sharedEvent supportsRollback]);

    auto buf = [d newBufferWithLength:4096 options:MTLResourceStorageModeShared];
    auto spiBuf = (id<SPIBufferCheck>)buf;
    assert(buf && [spiBuf resourceSize] == buf.allocatedSize);
    assert([spiBuf parentGPUAddress] == 0 && [spiBuf parentGPUSize] == 0);

    auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                 width:64 height:16 mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageUnknown;
    auto tex = (id<SPITextureCheck>)[buf newTextureWithDescriptor:td offset:0 bytesPerRow:256];
    assert(tex && [tex gpuAddress] == buf.gpuAddress && [tex resourceSize] == [(id<MTLTexture>)tex allocatedSize]);

    auto spiDev = (id<SPIDeviceCheck>)d;
    assert([spiDev newBufferWithDescriptor:nil] == nil);
    id<MTLResource> res[] = {buf};
    assert([spiDev newResourceGroupFromResources:res count:1] == nil);

    if ([d respondsToSelector:@selector(newHeapWithDescriptor:)]) {
        auto hd = [MTLHeapDescriptor new];
        hd.size = 4u << 20;
        hd.type = MTLHeapTypeAutomatic;
        hd.storageMode = MTLStorageModeShared;
        auto heap = (id<SPIHeapCheck>)[d newHeapWithDescriptor:hd];
        if (heap) {
            assert([heap protectionOptions] == 0);
            assert([(id)heap respondsToSelector:@selector(gpuAddress)] && [heap gpuAddress] == 0);
            assert([heap globalTraceObjectID] != 0);
            assert(![heap detachBacking]);
            assert(![heap replaceBackingWithRanges:nil readOnly:NO]);
            assert([heap newBufferWithDescriptor:nil] == nil);
        }
    }
}

static void pin(id<MTLDevice> d, TimelineChannel &wire, unsigned turn)
{
    const NSUInteger alignment = [d minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatRGBA16Float];
    assert(alignment == 64 && ((1272 * 8 + alignment - 1) & ~(alignment - 1)) == 10176);
    id<MTLResidencySet> set = [d newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nil];
    auto q = [d newCommandQueue];
    static int submit, completed;
    auto worker = dispatch_queue_create("test.CA.submit",DISPATCH_QUEUE_SERIAL);
    auto callbacks = dispatch_queue_create("test.CA.complete",DISPATCH_QUEUE_SERIAL);
    dispatch_queue_set_specific(worker,&submit,&submit,nullptr);
    dispatch_queue_set_specific(callbacks,&completed,&completed,nullptr);
    auto compositor = (id<CompositorQueue>)q;
    @autoreleasepool { [[q commandBuffer] enqueue]; }
    [compositor setSubmissionQueue:nil];
    [compositor setCompletionQueue:nil];
    [compositor setSubmissionQueue:worker];
    [compositor setCompletionQueue:callbacks];
    if (turn == 2) {
        auto empty = [q commandBuffer];
        [empty commit];
        [empty waitUntilCompleted];
        assert(!empty.error);
        for (int i = 0; i < 2; ++i) {
            [compositor setSubmissionQueue:nil];
            [compositor setCompletionQueue:nil];
        }
    }
    wire.onSubmit = [turn] { assert(dispatch_get_specific(&submit) == (turn == 1 ? &submit : nullptr)); };
    assert([compositor getGPUPriority] == 1 && [compositor getBackgroundGPUPriority] == 2);
    assert([compositor setGPUPriority:0]);
    assert([compositor setBackgroundGPUPriority:3]);
    assert(![compositor setGPUPriority:3]);
    assert([compositor setGPUPriority:0 offset:0]);
    assert(![compositor setGPUPriority:0 offset:1]);
    assert([compositor setBackgroundGPUPriority:3 offset:0]);
    assert(![compositor setBackgroundGPUPriority:3 offset:1]);
    assert(![compositor _setGPUPriority:3 backgroundPriority:4]);
    assert([compositor getGPUPriority] == 0 && [compositor getBackgroundGPUPriority] == 3);
    assert([compositor _setGPUPriority:1 backgroundPriority:2]);
    assert([compositor getGPUPriority] == 1 && [compositor getBackgroundGPUPriority] == 2);
    auto cmd = [q commandBuffer];
    auto ca = (id<CompositorCommand>)cmd;
    [ca setProtectionOptions:0];
    uint32_t own = uint32_t(getpid());
    [ca setResponsibleTaskIDs:&own count:1];
    [cmd addCompletedHandler:^(id<MTLCommandBuffer>) {
        assert(dispatch_get_specific(&completed) == (turn == 1 ? &completed : nullptr));
    }];
    __weak id<MTLBuffer> weak;
    @autoreleasepool {
        auto source = [d newBufferWithLength:4096 options:0];
        auto target = [d newBufferWithLength:4096 options:0];
        auto aux = [d newBufferWithLength:4096 options:0];
        auto descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                            width:64 height:16 mipmapped:NO];
        descriptor.storageMode = MTLStorageModeShared;
        descriptor.usage = MTLTextureUsageUnknown;
        id<CompositorResource> view = (id)[source newTextureWithDescriptor:descriptor offset:0 bytesPerRow:256];
        id<CompositorResource> backing = (id)source;
        view.responsibleProcess = int(own);
        assert(view && !view.protectionOptions && backing.responsibleProcess == int(own));
        backing.responsibleProcess = 0;
        assert(!view.responsibleProcess && !backing.protectionOptions);
        weak = aux;
        [set addAllocation:aux];
        [set commit];
        assert(set.allocatedSize == 4096);
        if (turn == 1) [q addResidencySet:set];
        else [cmd useResidencySet:set];
        auto copy = [cmd blitCommandEncoder];
        [copy copyFromBuffer:source sourceOffset:0 toBuffer:target destinationOffset:0 size:4096];
        [copy endEncoding];
        assert([ca commitAndWaitUntilSubmitted]);
        wire.await(turn,turn);
        @try { [compositor setSubmissionQueue:nil]; assert(false); }
        @catch (NSException *e) { assert([e.name isEqual:NSInternalInconsistencyException]); }
        @try { [compositor setCompletionQueue:nil]; assert(false); }
        @catch (NSException *e) { assert([e.name isEqual:NSInternalInconsistencyException]); }
        [q removeResidencySet:set];
        [set removeAllAllocations];
        [set commit];
    }
    assert(set.allocatedSize == 0);
    @autoreleasepool { assert(weak); }
    wire.allow(1);
    [cmd waitUntilCompleted];
    assert(!weak && !cmd.error && cmd.status == MTLCommandBufferStatusCompleted);
    assert(cmd.kernelStartTime > 0 && cmd.kernelEndTime >= cmd.kernelStartTime);
    assert(cmd.GPUStartTime > 0 && cmd.GPUEndTime >= cmd.GPUStartTime);
    auto protectedCommand = [q commandBuffer];
    [(id<CompositorCommand>)protectedCommand setProtectionOptions:1];
    assert([(id<CompositorCommand>)protectedCommand commitAndWaitUntilSubmitted]);
    [protectedCommand waitUntilCompleted];
    assert(protectedCommand.status == MTLCommandBufferStatusError && protectedCommand.error &&
           ![(xMetalCommandBuffer *)protectedCommand submittedFence] && wire.snapshot().submissions == turn);
    [compositor setSubmissionQueue:nil];
    [compositor setCompletionQueue:nil];
}

static void events(TimelineChannel::Fault fault)
{
    auto system = MTLCreateSystemDefaultDevice();
    auto event = [system newSharedEvent], next = [system newSharedEvent], done = [system newSharedEvent];
    assert(event && next && done);
    auto channel = std::make_unique<TimelineChannel>(fault);
    auto &wire = *channel;
    std::shared_ptr<Session> native;
    assert(!Session::open(std::move(channel),native));
    id<MTLDevice> d = (id)[[xMetalDevice alloc] initWithSession:native];
    auto q = [d newCommandQueue];
    __weak id<MTLBuffer> observed;
    auto command = [&](id<MTLCommandQueue> queue, bool waits) -> id<MTLCommandBuffer> {
        auto cmd = [queue commandBuffer];
        if (waits) {
            [cmd encodeWaitForEvent:event value:3];
            [cmd encodeWaitForEvent:next value:4];
        }
        auto copy = [cmd blitCommandEncoder];
        auto source = [d newBufferWithLength:4096 options:0];
        if (waits) observed = source;
        [copy copyFromBuffer:source sourceOffset:0
                    toBuffer:[d newBufferWithLength:4096 options:0] destinationOffset:0 size:4096];
        [copy endEncoding];
        [cmd encodeSignalEvent:waits ? done : event value:waits ? 5 : 3];
        return cmd;
    };
    id<MTLCommandBuffer> consumer;
    @autoreleasepool {
        consumer = command(q,true);
        assert(observed);
    }
    [consumer commit];
    auto producer = command([d newCommandQueue],false);
    [producer commit];
    wire.await(1,1);
    assert(!event.signaledValue && !done.signaledValue && wire.snapshot().submissions == 1);
    wire.allow(1);
    [producer waitUntilCompleted];
    assert(!next.signaledValue && !done.signaledValue && wire.snapshot().submissions == 1);
    if (!fault) {
        assert(!producer.error && event.signaledValue == 3);
        next.signaledValue = 4;
        wire.await(2,2);
        assert(!done.signaledValue);
        wire.allow(1);
        [consumer waitUntilCompleted];
        assert(!consumer.error && done.signaledValue == 5);
        auto old = [q commandBuffer];
        [old encodeSignalEvent:done value:2];
        [old commit];
        [old waitUntilCompleted];
        assert(!old.error && done.signaledValue == 5);
        auto early = [q commandBuffer];
        [early encodeSignalEvent:done value:7];
        auto copy = [early blitCommandEncoder];
        [copy copyFromBuffer:[d newBufferWithLength:4096 options:0] sourceOffset:0
                    toBuffer:[d newBufferWithLength:4096 options:0] destinationOffset:0 size:4096];
        [copy endEncoding];
        [early commit];
        wire.await(3,3);
        assert(done.signaledValue == 7 && early.status == MTLCommandBufferStatusScheduled);
        wire.allow(1);
        [early waitUntilCompleted];
        assert(!early.error && done.signaledValue == 7 && wire.snapshot().submissions == 3);
    } else {
        assert(producer.error && !event.signaledValue);
        [consumer waitUntilCompleted];
        assert(consumer.error && !done.signaledValue && !consumer.kernelStartTime);
        NSError *cause = consumer.error.userInfo[NSUnderlyingErrorKey];
        assert(cause && cause.code == kIOReturnAborted && [consumer.error isEqual:producer.error]);
        auto queue = (id<CompositorQueue>)q;
        const auto foreground = [queue getGPUPriority];
        const auto background = [queue getBackgroundGPUPriority];
        assert(![queue setGPUPriority:4] && [queue getGPUPriority] == foreground);
        assert(![queue setBackgroundGPUPriority:5] && [queue getBackgroundGPUPriority] == background);
        assert(![queue _setGPUPriority:4 backgroundPriority:5]);
        assert([queue getGPUPriority] == foreground && [queue getBackgroundGPUPriority] == background);
        event.signaledValue = 3;
        next.signaledValue = 4;
        assert(wire.snapshot().submissions == 1);
    }
    assert(!observed);
}

int main()
{
    @autoreleasepool { events(TimelineChannel::None); }
    @autoreleasepool { events(TimelineChannel::Faulted); }
    puts("PASS system shared events across queues, dual wait, ordered signals and producer fault propagation");
    @autoreleasepool {
        auto channel = std::make_unique<TimelineChannel>();
        auto &wire = *channel;
        std::shared_ptr<Session> native;
        assert(!Session::open(std::move(channel),native));
        id<MTLDevice> d = (id)[[xMetalDevice alloc] initWithSession:native];
        @autoreleasepool { membership(d); }
        @autoreleasepool { spiChecks(d); }
        @autoreleasepool { pin(d,wire,1); }
        @autoreleasepool { pin(d,wire,2); }
        auto desc = [MTLResidencySetDescriptor new];
        auto set = [d newResidencySetWithDescriptor:desc error:nil];
        auto buffer = [d newBufferWithLength:4096 options:0];
        dispatch_apply(64,dispatch_get_global_queue(QOS_CLASS_DEFAULT,0),^(size_t) {
            @autoreleasepool { [set addAllocation:buffer]; [set commit]; }
        });
        assert(set.allocatedSize == 4096 && set.allocationCount == 1);
        std::shared_ptr<Session> peer;
        assert(!Session::open(std::make_unique<TimelineChannel>(),peer));
        id<MTLDevice> other = (id)[[xMetalDevice alloc] initWithSession:peer];
        auto foreign = [other newResidencySetWithDescriptor:desc error:nil];
        id<MTLAllocation> values[] = {buffer,[other newBufferWithLength:4096 options:0]};
        [set removeAllAllocations];
        @try { [set addAllocations:values count:2]; assert(false); }
        @catch (NSException *e) { assert([e.name isEqual:NSInvalidArgumentException] && !set.allocationCount); }
        @try { [[d newCommandQueue] addResidencySet:foreign]; assert(false); }
        @catch (NSException *e) { assert([e.name isEqual:NSInvalidArgumentException]); }
        [set commit];
        assert(!set.allocatedSize && d.currentAllocatedSize == 4096);
        puts("PASS committed membership, queue and command fence pins, 64 concurrent commits, device isolation");
    }
}
#endif
