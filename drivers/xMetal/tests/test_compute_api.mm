// SPDX-License-Identifier: BSD-2-Clause-Patent
#import <Metal/Metal.h>
#include <cstdio>
#include <cstdlib>
#include <initializer_list>
#if defined(XMETAL_APPLE_REFERENCE)
#define CHECK(x) do { if (!(x)) { std::fprintf(stderr,"%d: %s\n",__LINE__,#x); std::abort(); } } while (0)
using State = id<MTLComputePipelineState>;
#else
#import "../xMetalLibrary.h"
#import "../xMetalSampler.h"
#include "HostChannel.hpp"
using namespace xmetal::driver;
using namespace xmetal::driver::test;
using State = xMetalComputePipelineState *;
@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

struct Capture final : Channel {
    HostChannel host;
    uint64_t addresses[4]{};
    unsigned next=0;
    explicit Capture(Events &e) : host(e)
    {
        host.allowBatch=true;
        host.params.flags |= NativeAdrenoParamsImportRwCoherent;
    }
    IOReturn map(uint32_t t,void **p,uint64_t *len) override { return host.map(t,p,len); }
    IOReturn unmap(uint32_t t,void *p) override { return host.unmap(t,p); }
    IOReturn close() override { return host.close(); }
    IOReturn call(uint32_t m,const void *in,size_t n,void *out,size_t len) override
    {
        if (m!=NativeAdrenoMethodWaitFence) return host.call(m,in,n,out,len);
        NativeAdrenoAbiWaitFence w{};
        CHECK(n==sizeof(w) && host.busy && in && !out && !len);
        std::memcpy(&w,in,n);
        CHECK(w.fence==host.events.submissions && w.timeout_ns);
        CHECK(host.batch.buffer_count==(next%3==0 ? 2u : 1u));
        for (unsigned i=0;i<host.batch.buffer_count;++i) {
            const auto &ib=host.batch.buffers[i];
            auto *desc=static_cast<const uint32_t *>(host.bo(ib.handle-1).data);
            auto address=[&](unsigned index) {
                const auto *d=desc+16*index;
                CHECK(d[2]==64);
                return d[0]|uint64_t(d[1]&0x1ffffu)<<32;
            };
            CHECK(address(0)==addresses[next%3==2]+16 && address(1)==addresses[1+next%3]+16);
            ++next;
        }
        ++host.events.waits;
        host.busy=false;
        return kIOReturnSuccess;
    }
};
#endif

int main(int argc,char **argv)
{
    if (argc!=2) return 2;
#if !defined(XMETAL_APPLE_REFERENCE)
    Events events;
#endif
    @autoreleasepool {
#if defined(XMETAL_APPLE_REFERENCE)
        auto device=MTLCreateSystemDefaultDevice();
#else
        auto channel=std::make_unique<Capture>(events);
        auto *capture=channel.get();
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto device=[[xMetalDevice alloc] initWithSession:session];
#endif
        auto data=[NSData dataWithContentsOfFile:[NSString stringWithUTF8String:argv[1]]];
        CHECK(data.length);
        auto bytes=dispatch_data_create(data.bytes,data.length,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        NSError *error=nil;
        auto lib=[device newLibraryWithData:bytes error:&error];
        CHECK(lib && !error);
        auto desc=[MTLComputePipelineDescriptor new];
        desc.computeFunction=(id)[lib newFunctionWithName:@"increment"];
        desc.label=@"increment";
        desc.maxTotalThreadsPerThreadgroup=64;
        desc.requiredThreadsPerThreadgroup=MTLSizeMake(64,1,1);
        desc.threadGroupSizeIsMultipleOfThreadExecutionWidth=YES;
        auto state=[device newComputePipelineStateWithDescriptor:desc options:MTLPipelineOptionNone
                                                     reflection:nullptr error:&error];
        if (!state) NSLog(@"%@",error);
        CHECK(!error && state && [state.label isEqual:@"increment"] && state.requiredThreadsPerThreadgroup.width==64);
#if !defined(XMETAL_APPLE_REFERENCE)
        MTLComputePipelineDescriptor *scheduling=[desc copy];
        if ([scheduling respondsToSelector:@selector(setForwardProgressUsage:)] &&
            [scheduling respondsToSelector:@selector(setOptimizeForPersistentKernel:)]) {
            scheduling.forwardProgressUsage=MTLForwardProgressUsageSIMDGroupParallel;
            CHECK(![device newComputePipelineStateWithDescriptor:scheduling error:&error] &&
                  [error.domain isEqual:MTLLibraryErrorDomain] && error.code==MTLLibraryErrorUnsupported);
            scheduling.forwardProgressUsage=MTLForwardProgressUsageAutomatic;
            scheduling.optimizeForPersistentKernel=YES;
            CHECK(![device newComputePipelineStateWithDescriptor:scheduling error:&error] &&
                  [error.domain isEqual:MTLLibraryErrorDomain] && error.code==MTLLibraryErrorUnsupported);
            scheduling.optimizeForPersistentKernel=NO;
            scheduling.forwardProgressUsage=MTLForwardProgressUsageWeak;
            auto weak=[device newComputePipelineStateWithDescriptor:scheduling error:&error];
            CHECK(weak && !error && weak.forwardProgressUsage==MTLForwardProgressUsageWeak);
            std::puts("PASS unsupported compute scheduling and explicit weak mode");
        }
        auto groups=[state recommendedPersistentThreadgroupsPerGridForThreadsPerThreadgroup:MTLSizeMake(64,1,1)];
        CHECK(groups && groups%6==0);
        CHECK(![state recommendedPersistentThreadgroupsPerGridForThreadsPerThreadgroup:MTLSizeMake(32,2,1)]);
#endif
        auto ready=dispatch_semaphore_create(0);
        desc.label=@"async";
        [device newComputePipelineStateWithDescriptor:desc options:MTLPipelineOptionNone
            completionHandler:^(State result,MTLComputePipelineReflection *,NSError *issue) {
                CHECK(!issue && result && [result.label isEqual:@"async"]);
                dispatch_semaphore_signal(ready);
            }];
        [desc reset];
        CHECK(!dispatch_semaphore_wait(ready,dispatch_time(DISPATCH_TIME_NOW,10*NSEC_PER_SEC)));
        CHECK([state.label isEqual:@"increment"]);
        auto queue=[device newCommandQueue];
        auto make=[&]{ return [device newBufferWithLength:288 options:MTLResourceStorageModeShared]; };
        auto a=make(),b=make(),c=make(),d=make();
        CHECK(a && b && c && d);
        auto hd=[MTLHeapDescriptor new];
        hd.size=65536;
        hd.storageMode=MTLStorageModeShared;
        hd.hazardTrackingMode=MTLHazardTrackingModeTracked;
        auto heap=[device newHeapWithDescriptor:hd];
        CHECK(heap);
#if !defined(XMETAL_APPLE_REFERENCE)
        unsigned n=0;
        for (auto v:{a,b,c,d}) capture->addresses[n++]=v.gpuAddress;
#endif
        for (unsigned mode=0;mode<3;++mode) @autoreleasepool {
            for (unsigned i=0;i<72;++i) {
                static_cast<uint32_t *>(a.contents)[i]=i*3;
                for (auto v:{b,c,d}) static_cast<uint32_t *>(v.contents)[i]=0xdeafbeef;
            }
            auto cmd=mode==1?[queue commandBufferWithUnretainedReferences]:[queue commandBuffer];
            auto e=[cmd computeCommandEncoder];
            [e setComputePipelineState:state];
            __unsafe_unretained id<MTLHeap> heaps[]={(id)heap};
            [e useHeaps:heaps count:1];
            __unsafe_unretained id<MTLResource> uses[]={(id)b,(id)c};
            [e useResources:uses count:2 usage:MTLResourceUsageRead|MTLResourceUsageWrite];
            auto dispatch=[&] {
                [e dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
            };
#if defined(XMETAL_APPLE_REFERENCE)
            [e setBuffer:a offset:16 atIndex:0];
            [e setBuffer:b offset:16 atIndex:1];
#else
            const NSUInteger offsets[]={0,16},strides[]={MTLAttributeStrideStatic,MTLAttributeStrideStatic};
            __unsafe_unretained id<MTLBuffer> buffers[]={(id)a,(id)b};
            [e setBuffers:buffers offsets:offsets attributeStrides:strides withRange:NSMakeRange(0,2)];
            [e setBufferOffset:16 attributeStride:MTLAttributeStrideStatic atIndex:0];
#endif
            dispatch();
            [e setBuffer:c offset:16 atIndex:1];
            dispatch();
            if (mode==1) [e memoryBarrierWithScope:MTLBarrierScopeBuffers];
            if (mode==2) [e memoryBarrierWithResources:uses count:2];
            [e setBuffer:b offset:16 atIndex:0];
            [e setBuffer:d offset:16 atIndex:1];
            dispatch();
            [e endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted);
#if defined(XMETAL_APPLE_REFERENCE)
            for (auto v:{b,c,d}) for (unsigned i=0;i<72;++i) {
                const auto expected=(i>=4 && i<68)?i*3+(v==d?14u:7u):0xdeafbeefu;
                CHECK(static_cast<uint32_t *>(v.contents)[i]==expected);
            }
#else
            CHECK(capture->next==3*(mode+1) && cmd.submittedFence==2*(mode+1));
#endif
        }
#if !defined(XMETAL_APPLE_REFERENCE)
        for (unsigned i=0;i<6;++i) @autoreleasepool {
            [desc reset];
            desc.computeFunction=(id)[lib newFunctionWithName:i==0?@"passVertex":@"increment"];
            if (i==1) desc.supportIndirectCommandBuffers=YES;
            if (i==2) desc.maxTotalThreadsPerThreadgroup=32;
            if (i==3) desc.requiredThreadsPerThreadgroup=MTLSizeMake(8,8,1);
            if (i==4) desc.shaderValidation=MTLShaderValidationEnabled;
            if (i==5) {
                auto input=[MTLStageInputOutputDescriptor stageInputOutputDescriptor];
                input.attributes[0].format=MTLAttributeFormatUInt;
                desc.stageInputDescriptor=input;
            }
            CHECK(![device newComputePipelineStateWithDescriptor:desc options:MTLPipelineOptionNone
                                                      reflection:nullptr error:&error] && error);
        }
        for (unsigned i=0;i<6;++i) @autoreleasepool {
            auto cmd=[queue commandBuffer];
            auto e=[cmd computeCommandEncoder];
            [e setComputePipelineState:state];
            [e setBuffer:a offset:16 atIndex:0];
            [e setBuffer:b offset:16 atIndex:1];
            [e dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
            if (i==0) [e useResource:(id)heap usage:MTLResourceUsageRead];
            if (i==1) [e useHeap:(id)b];
            if (i==2) [e memoryBarrierWithScope:MTLBarrierScope(0)];
            if (i==3) [e setBuffer:a offset:0 attributeStride:8 atIndex:0];
            auto sampler=[device newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
            CHECK(sampler);
            __unsafe_unretained id<MTLSamplerState> s[]={(id)sampler};
            if (i==4) [e setSamplerStates:s withRange:NSMakeRange(16,1)];
            if (i==5) [e setSamplerState:sampler lodMinClamp:4 lodMaxClamp:1 atIndex:0];
            [e endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.error && !cmd.submittedFence);
        }
        CHECK(events.submissions==6 && events.waits==6);
#endif
    }
#if !defined(XMETAL_APPLE_REFERENCE)
    CHECK(events.allocations==events.frees && !events.abandoned);
    std::puts("PASS compute descriptor snapshots, 9 dispatches in 6 submissions, 12 rejections");
#else
    std::puts("PASS Apple Metal serial compute chains, 576 results and 72 guards");
#endif
}
