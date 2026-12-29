// SPDX-License-Identifier: BSD-2-Clause-Patent
#import <Metal/Metal.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#if defined(XMETAL_APPLE_REFERENCE)
#import <QuartzCore/CAMetalLayer.h>
#define CHECK(x) do { if (!(x)) { std::fprintf(stderr,"%d: %s\n",__LINE__,#x); std::abort(); } } while (0)
#else
#import "../RecordedWork.hpp"
#include "TimelineChannel.hpp"
using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (StateTests)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface QueueFrame : NSObject <MTLDrawable>
@property id<MTLSharedEvent> acquire,releaseEvent;
@property NSUInteger waits,signals;
@property BOOL presented;
@end
@implementation QueueFrame
- (void)waitOnCommandQueue:(id<MTL4CommandQueue>)queue
{
    ++_waits;
    [queue waitForEvent:_acquire value:3];
}
- (void)signalOnCommandQueue:(id<MTL4CommandQueue>)queue
{
    ++_signals;
    [queue signalEvent:_releaseEvent value:7];
}
- (void)present { _presented=YES; }
- (void)presentAfterMinimumDuration:(CFTimeInterval)d { CHECK(false); }
- (void)presentAtTime:(CFTimeInterval)t { CHECK(false); }
- (void)addPresentedHandler:(MTLDrawablePresentedHandler)h { CHECK(false); }
- (CFTimeInterval)presentedTime { return 0; }
- (NSUInteger)drawableID { return 17; }
@end
#endif

static void drawable(id<MTLDevice> d)
{
    auto first=[d newMTL4CommandQueue],other=[d newMTL4CommandQueue];
#ifdef XMETAL_APPLE_REFERENCE
    auto layer=[CAMetalLayer layer];
    layer.device=d;
    layer.drawableSize=CGSizeMake(16,16);
    auto frame=[layer nextDrawable];
#else
    auto frame=[QueueFrame new];
    frame.acquire=[d newSharedEvent];
    frame.releaseEvent=[d newSharedEvent];
#endif
    auto ready=[d newSharedEvent];
    CHECK(first && other && ready && frame);
    [first waitForDrawable:frame];
    [other waitForDrawable:frame];
    [first signalEvent:ready value:1];
    [other waitForEvent:ready value:1];
    [other signalDrawable:frame];
#ifdef XMETAL_APPLE_REFERENCE
    CHECK([ready waitUntilSignaledValue:1 timeoutMS:1000] && !frame.presentedTime);
    [frame present];
#else
    CHECK(frame.waits==2 && frame.signals==1 && !frame.presented);
    CHECK(![frame.releaseEvent waitUntilSignaledValue:7 timeoutMS:5]);
    CHECK(!ready.signaledValue);
    frame.acquire.signaledValue=3;
    CHECK([frame.releaseEvent waitUntilSignaledValue:7 timeoutMS:1000]);
    CHECK(ready.signaledValue==1 && !frame.presented);
    @try { [first signalDrawable:frame]; CHECK(false); }
    @catch (NSException *e) { CHECK([e.name isEqual:NSInvalidArgumentException]); }
    CHECK(frame.signals==1);
    [frame present];
    CHECK(frame.presented);
#endif
    std::puts("PASS drawable acquire on two Metal 4 queues, deferred signal without presentation");
}

static void chain(id<MTLDevice> d,bool barrier)
{
    auto queued=[d newCommandQueue];
    auto cmd=[queued commandBuffer];
    auto src=[d newBufferWithLength:64 options:0],tmp=[d newBufferWithLength:64 options:0];
    auto dst=[d newBufferWithLength:64 options:0];
    CHECK(src && tmp && dst);
    std::memset(src.contents,0x63,64);
    std::memset(tmp.contents,0xa2,64);
    std::memset(dst.contents,0xfe,64);
    auto before=[d newFence],after=[d newFence];
    auto b=[cmd blitCommandEncoder];
    [b copyFromBuffer:src sourceOffset:0 toBuffer:tmp destinationOffset:0 size:64];
    if (!barrier) [b updateFence:before];
    [b endEncoding];
    auto desc=[MTLResourceStatePassDescriptor resourceStatePassDescriptor];
    auto e=barrier?[cmd resourceStateCommandEncoder]:[cmd resourceStateCommandEncoderWithDescriptor:desc];
    CHECK(e && e.device==d);
    e.label=@"transfer";
    [e pushDebugGroup:@"consumer"];
    if (barrier) [e barrierAfterQueueStages:MTLStageBlit beforeStages:MTLStageResourceState];
    else [e waitForFence:before];
    [e insertDebugSignpost:@"ready"];
    if (!barrier) [e updateFence:after];
    [e popDebugGroup];
    [e endEncoding];
    b=[cmd blitCommandEncoder];
    if (!barrier) [b waitForFence:after];
    [b copyFromBuffer:tmp sourceOffset:0 toBuffer:dst destinationOffset:0 size:64];
    [b endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(cmd.status==MTLCommandBufferStatusCompleted && !std::memcmp(dst.contents,src.contents,64));
}

#ifndef XMETAL_APPLE_REFERENCE
static void invalid(id<MTLDevice> d)
{
    auto q=[d newCommandQueue];
    auto spec=[MTLCommandBufferDescriptor new];
    spec.errorOptions=MTLCommandBufferErrorOptionEncoderExecutionStatus;
    auto cmd=[q commandBufferWithDescriptor:spec];
    auto pass=[MTLResourceStatePassDescriptor resourceStatePassDescriptor];
    pass.sampleBufferAttachments[0].startOfEncoderSampleIndex=1;
    CHECK(![cmd resourceStateCommandEncoderWithDescriptor:pass]);
    auto e=[cmd resourceStateCommandEncoder];
    CHECK(e && !d.supportsPlacementSparse);
    e.label=@"order";
    [e insertDebugSignpost:@"late"];
    auto fence=[d newFence];
    [e updateFence:fence];
    [e waitForFence:fence];
    [e endEncoding];
    @try { [e endEncoding]; CHECK(false); }
    @catch (NSException *ex) { CHECK([ex.name isEqual:NSInternalInconsistencyException]); }
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(cmd.status==MTLCommandBufferStatusError && ![(xMetalCommandBuffer *)cmd submittedFence]);
    NSArray *errors=cmd.error.userInfo[MTLCommandBufferEncoderInfoErrorKey];
    id<MTLCommandBufferEncoderInfo> state=errors.firstObject;
    CHECK(errors.count==1 && state.errorState==MTLCommandEncoderErrorStateFaulted &&
          [state.label isEqual:@"order"] && [state.debugSignposts isEqual:@[@"late"]]);
}
#endif

int main()
{
    @autoreleasepool {
#if defined(XMETAL_APPLE_REFERENCE)
        auto d=MTLCreateSystemDefaultDevice();
#else
        auto channel=std::make_unique<TimelineChannel>();
        auto trace=channel.get();
        trace->allow(4);
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        id<MTLDevice> d=(id)[[xMetalDevice alloc] initWithSession:session];
#endif
        CHECK(d);
        chain(d,false);
        chain(d,true);
#ifndef XMETAL_APPLE_REFERENCE
        invalid(d);
        CHECK(trace->snapshot().submissions==4 && trace->snapshot().waits==4);
#endif
        std::puts("PASS resource-state fences, queue barrier, blit ordering");
        drawable(d);
    }
}
