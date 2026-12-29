// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetal4.h"
#import "../xMetalLibrary.h"
#import "../xMetalRender.h"
#include "TimelineChannel.hpp"
#include "IB2Oracle.hpp"

using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (CountersTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

int main()
{
    @autoreleasepool {
        auto channel=std::make_unique<TimelineChannel>();
        auto trace=channel.get();
        trace->allow(12);
        uint64_t ticks=0x100000000;
        trace->inspect=[&](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
            auto p=(const uint32_t *)host.translate(ib.iova,ib.bytes,1);
            if (((p[0]>>16)&127)==0x75) return host.replay(ib);
            CHECK(ib.bytes==20 || ib.bytes==32);
            unsigned step=ib.bytes==20 ? 2 : 0;
            CHECK(ib2_test::walk(p,ib.bytes/4,[&](size_t,bool reg,unsigned op,const uint32_t *a,unsigned n) {
                CHECK(!reg);
                switch (step++) {
                    case 0: return op==0x26 && !n;
                    case 1: return op==0x59 && n==1 && a[0]==1;
                    case 2: {
                        CHECK(op==0x3e && n==3 && a[0]==0x400808e7);
                        const auto address=ib2_test::address(a+1);
                        CHECK(!(address&7));
                        ++ticks;
                        memcpy(host.translate(address,8,3),&ticks,8);
                        return true;
                    }
                    case 3: return op==0x12 && !n;
                    default: return false;
                }
            }) && step==4);
        };
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto device=[[xMetalDevice alloc] initWithSession:session];
        id<MTLDevice> d=(id)device;
        NSError *error=nil;
        auto desc=[MTLCounterSampleBufferDescriptor new];
        desc.storageMode=MTLStorageModeShared;
        desc.counterSet=d.counterSets.firstObject;
        CHECK([desc.counterSet.name isEqual:MTLCommonCounterSetTimestamp] &&
              [desc.counterSet.counters.firstObject.name isEqual:MTLCommonCounterTimestamp]);
        desc.sampleCount=NSUIntegerMax;
        CHECK(![d newCounterSampleBufferWithDescriptor:desc error:&error] && error);
        desc.sampleCount=3;
        auto samples=[d newCounterSampleBufferWithDescriptor:desc error:&error];
        auto dest=[d newBufferWithLength:512 options:MTLResourceStorageModeShared];
        CHECK(samples && dest && !error && ![samples resolveCounterRange:NSMakeRange(2,2)]);
        auto queue=[d newCommandQueue];
        auto cmd=[queue commandBuffer];
        auto compute=[cmd computeCommandEncoder];
        [compute sampleCountersInBuffer:samples atSampleIndex:0 withBarrier:NO];
        [compute endEncoding];
        auto blit=[cmd blitCommandEncoder];
        [blit sampleCountersInBuffer:samples atSampleIndex:1 withBarrier:YES];
        [blit resolveCounters:samples inRange:NSMakeRange(0,3) destinationBuffer:dest destinationOffset:256];
        [blit endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        auto data=[samples resolveCounterRange:NSMakeRange(0,3)];
        CHECK(!cmd.error && data.length==24 && !memcmp(data.bytes,(uint8_t *)dest.contents+256,24));
        auto result=(const uint64_t *)data.bytes;
        CHECK(result[0]==0x100000001 && result[1]==0x100000002 && result[2]==MTLCounterErrorValue);
        cmd=[queue commandBuffer];
        blit=[cmd blitCommandEncoder];
        [blit sampleCountersInBuffer:samples atSampleIndex:3 withBarrier:YES];
        [blit endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(cmd.error && ticks==0x100000002);
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                   width:64 height:64 mipmapped:NO];
        td.usage=MTLTextureUsageRenderTarget;
        td.storageMode=MTLStorageModeShared;
        auto target=[d newTextureWithDescriptor:td];
        auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].loadAction=MTLLoadActionLoad;
        pass.colorAttachments[0].storeAction=MTLStoreActionStore;
        cmd=[queue commandBuffer];
        id<MTLRenderCommandEncoder> re=(id)[(xMetalCommandBuffer *)cmd renderCommandEncoderWithDescriptor:pass
                                                                                          colorTexture:(id)target];
        CHECK(re);
        [re sampleCountersInBuffer:samples atSampleIndex:2 withBarrier:YES];
        [re endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        data=[samples resolveCounterRange:NSMakeRange(2,1)];
        CHECK(!cmd.error && data.length==8 && *(const uint64_t *)data.bytes==0x100000003);
        auto h=[MTL4CounterHeapDescriptor new];
        h.type=MTL4CounterHeapTypeTimestamp;
        h.count=3;
        auto heap=[d newCounterHeapWithDescriptor:h error:&error];
        CHECK(heap.count==3 && !error && [d sizeOfCounterHeapEntry:h.type]==8);
        auto allocator=[device newCommandAllocator];
        auto submission=[device newCommandBuffer];
        auto q=[device newMTL4CommandQueue];
        auto set=[d newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
        [set addAllocation:dest];
        [set addAllocation:target];
        [set commit];
        [submission beginCommandBufferWithAllocator:allocator];
        [submission useResidencySet:set];
        [submission writeTimestampIntoHeap:heap atIndex:0];
        auto enc=[submission computeCommandEncoder];
        [enc writeTimestampWithGranularity:MTL4TimestampGranularityRelaxed intoHeap:heap atIndex:1];
        [enc endEncoding];
        auto pass4=[MTL4RenderPassDescriptor new];
        pass4.colorAttachments[0]=pass.colorAttachments[0];
        pass4.colorAttachments[0].texture=target;
        auto re4=[submission renderCommandEncoderWithDescriptor:pass4];
        [re4 writeTimestampWithGranularity:MTL4TimestampGranularityPrecise afterStage:MTLRenderStageFragment
                                  intoHeap:heap atIndex:2];
        [re4 endEncoding];
        [submission resolveCounterHeap:heap withRange:NSMakeRange(0,2)
             intoBuffer:MTL4BufferRange{dest.gpuAddress,16} waitFence:nil updateFence:nil];
        [submission endCommandBuffer];
        auto ready=dispatch_semaphore_create(0);
        auto options=[MTL4CommitOptions new];
        [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
            CHECK(!feedback.error);
            dispatch_semaphore_signal(ready);
        }];
        __unsafe_unretained id<MTL4CommandBuffer> bufs[]={submission};
        [q commit:bufs count:1 options:options];
        CHECK(!dispatch_semaphore_wait(ready,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC)));
        [heap invalidateCounterRange:NSMakeRange(0,1)];
        data=[heap resolveCounterRange:NSMakeRange(0,3)];
        result=(const uint64_t *)data.bytes;
        auto copy=(const uint64_t *)dest.contents;
        CHECK(data.length==24 && !result[0] && result[1]==0x100000005 && result[2]==0x100000006 &&
              copy[0]==0x100000004 && copy[1]==result[1]);
        puts("PASS A840 timestamp packets, Metal and Metal 4 resolves, invalidation and bounds");
    }
}
