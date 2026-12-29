// SPDX-License-Identifier: BSD-2-Clause-Patent
#import <Metal/Metal.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#ifdef XMETAL_APPLE_REFERENCE
#define CHECK(x) do { if (!(x)) { std::fprintf(stderr,"%d: %s\n",__LINE__,#x); std::abort(); } } while (0)
#else
#import "../xMetalLibrary.h"
#include "HostChannel.hpp"
#include "A840Compute.hpp"
using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (StageInputTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

struct Capture final : Channel {
    Events events;
    HostChannel host{events};
    uint64_t source=0,destination=0;
    unsigned words=0;
    IOReturn map(uint32_t t,void **p,uint64_t *n) override { return host.map(t,p,n); }
    IOReturn unmap(uint32_t t,void *p) override { return host.unmap(t,p); }
    IOReturn close() override { return host.close(); }
    IOReturn call(uint32_t m,const void *in,size_t n,void *out,size_t bytes) override
    {
        if (m!=NativeAdrenoMethodWaitFence) return host.call(m,in,n,out,bytes);
        CHECK(host.busy && host.batch.buffer_count==1 && host.ib.bytes==sm8850gpu::compute::ibWords*4);
        CHECK(host.program(host.ib,0xa9b3).permissions==1);
        auto *table=static_cast<const uint32_t *>(host.bo(host.ib.handle-1).data);
        auto address=[&](auto p) {
            CHECK(p[2]==words);
            return p[0]|uint64_t(p[1]&0x1ffff)<<32;
        };
        CHECK(address(table)==source && address(table+16)==destination);
        ++events.waits;
        host.busy=false;
        return kIOReturnSuccess;
    }
};
#endif
int main(int argc,char **argv)
{
    if (argc!=2) return 2;
    @autoreleasepool {
#ifdef XMETAL_APPLE_REFERENCE
        auto d=MTLCreateSystemDefaultDevice();
#else
        auto transport=std::make_unique<Capture>();
        auto &trace=*transport;
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(transport),session));
        id<MTLDevice> d=(id)[[xMetalDevice alloc] initWithSession:session];
#endif
        NSError *error=nil;
        auto data=[NSData dataWithContentsOfFile:[NSString stringWithUTF8String:argv[1]]];
        auto bytes=dispatch_data_create(data.bytes,data.length,nil,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        auto lib=[d newLibraryWithData:bytes error:&error];
        auto queue=[d newCommandQueue];
        CHECK(lib && queue);
        for (unsigned lanes=1;lanes<=4;lanes*=4) {
            auto fn=[lib newFunctionWithName:lanes==1?@"scalarIn":@"vectorIn"];
            CHECK(fn && !fn.vertexAttributes && fn.stageInputAttributes.count==1);
            auto input=fn.stageInputAttributes.firstObject;
            CHECK(input.active && input.attributeIndex==0 && [input.name isEqual:@"value"]);
            auto desc=[MTLComputePipelineDescriptor new];
            desc.computeFunction=fn;
            desc.supportIndirectCommandBuffers=YES;
            auto stage=[MTLStageInputOutputDescriptor stageInputOutputDescriptor];
            stage.attributes[0].format=lanes==1?MTLAttributeFormatFloat:MTLAttributeFormatFloat4;
            stage.attributes[0].bufferIndex=0;
            stage.layouts[0].stepFunction=MTLStepFunctionThreadPositionInGridX;
            stage.layouts[0].stepRate=1;
            stage.layouts[0].stride=4*lanes;
            desc.stageInputDescriptor=stage;
            auto pso=[d newComputePipelineStateWithDescriptor:desc options:0 reflection:nil error:&error];
            if (!pso) NSLog(@"%@",error);
            CHECK(pso && pso.supportIndirectCommandBuffers);
            id<MTLComputePipelineState> direct=nil;
#ifndef XMETAL_APPLE_REFERENCE
            desc.supportIndirectCommandBuffers=NO;
            direct=[d newComputePipelineStateWithDescriptor:desc options:0 reflection:nil error:&error];
            CHECK(direct && !direct.supportIndirectCommandBuffers);
            CHECK(![d newComputePipelineStateWithFunction:fn error:&error]);
            stage.layouts[0].stepFunction=MTLStepFunctionThreadPositionInGridY;
            desc.stageInputDescriptor=stage;
            CHECK(![d newComputePipelineStateWithDescriptor:desc options:0 reflection:nil error:&error]);
            error=nil;
#endif
            auto src=[d newBufferWithLength:128*lanes*4+16 options:0];
            auto dst=[d newBufferWithLength:64*lanes*4+32 options:0];
            auto indirect=[d newBufferWithLength:64 options:0];
            CHECK(src && dst && indirect);
            for (unsigned i=0;i<128*lanes;++i) ((float *)src.contents)[4+i]=i+1;
            auto threads=MTLSizeMake(64,1,1);
            for (unsigned mode=0;mode<8;++mode) {
#ifdef XMETAL_APPLE_REFERENCE
                if (mode>=3) break;
#endif
                auto cmd=[queue commandBuffer];
                if (mode==6) {
                    auto blit=[cmd blitCommandEncoder];
                    [blit copyFromBuffer:src sourceOffset:0 toBuffer:indirect destinationOffset:4 size:24];
                    [blit endEncoding];
                }
                auto e=[cmd computeCommandEncoder];
                auto origin=mode==4?65u:17u-mode;
                auto region=MTLRegionMake1D(origin,mode==3?63:64);
                std::memset(dst.contents,0, dst.length);
                if (mode==2 || mode==7) {
                    auto icd=[MTLIndirectCommandBufferDescriptor new];
                    icd.commandTypes=MTLIndirectCommandTypeConcurrentDispatch;
                    icd.maxKernelBufferBindCount=2;
                    icd.inheritPipelineState=NO;
                    auto icb=[d newIndirectCommandBufferWithDescriptor:icd maxCommandCount:1 options:0];
                    auto c=[icb indirectComputeCommandAtIndex:0];
                    [c setComputePipelineState:mode==2?pso:direct];
                    [c setKernelBuffer:src offset:16 atIndex:0];
                    [c setKernelBuffer:dst offset:16 atIndex:1];
                    [c setStageInRegion:region];
                    [c concurrentDispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:threads];
                    [e useResource:src usage:MTLResourceUsageRead];
                    [e useResource:dst usage:MTLResourceUsageWrite];
                    [e executeCommandsInBuffer:icb withRange:NSMakeRange(0,1)];
                } else {
                    [e setComputePipelineState:pso];
                    [e setBuffer:src offset:16 atIndex:0];
                    [e setBuffer:dst offset:16 atIndex:1];
                    if (mode==1 || mode>=5) {
                        auto raw=(uint32_t *)indirect.contents;
                        std::memset(raw,0,64);
                        [e setStageInRegionWithIndirectBuffer:indirect indirectBufferOffset:mode==5?2:4];
                        [e dispatchThreadgroupsWithIndirectBuffer:indirect indirectBufferOffset:32 threadsPerThreadgroup:threads];
                        raw[1]=origin; raw[4]=64; raw[5]=raw[6]=1;
                        raw[8]=raw[9]=raw[10]=1;
                    } else {
                        [e setStageInRegion:region];
                        [e dispatchThreads:threads threadsPerThreadgroup:threads];
                        [e setStageInRegion:MTLRegionMake1D(0,64)];
                    }
                }
                [e endEncoding];
#ifndef XMETAL_APPLE_REFERENCE
                trace.source=src.gpuAddress+16+4*lanes*origin;
                trace.destination=dst.gpuAddress+16;
                trace.words=64*lanes;
                auto before=trace.events.submissions;
#endif
                [cmd commit];
                [cmd waitUntilCompleted];
                if (mode<3 && cmd.error) NSLog(@"%@",cmd.error);
                CHECK(cmd.status==(mode<3?MTLCommandBufferStatusCompleted:MTLCommandBufferStatusError));
#ifdef XMETAL_APPLE_REFERENCE
                auto out=(float *)dst.contents;
                for (unsigned i=0;i<64*lanes+8;++i)
                    CHECK(out[i]==(i<4 || i>=64*lanes+4?0.f:2.f*(origin*lanes+i-3)));
#else
                CHECK(trace.events.submissions==before+(mode<3));
#endif
            }
            std::printf("PASS float%u stage input direct, indirect and ICB\n",lanes);
        }
    }
}
