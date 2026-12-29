// SPDX-License-Identifier: BSD-2-Clause-Patent
#import <Metal/Metal.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <initializer_list>
#include <algorithm>

#if defined(XMETAL_APPLE_REFERENCE)
#define CHECK(x) do { if (!(x)) { std::fprintf(stderr,"%d: %s\n",__LINE__,#x); std::abort(); } } while (0)
#else
#import "../xMetal4.h"
#import "../xMetalLibrary.h"
#import "../xMetalRender.h"
#include "HostChannel.hpp"
#include "A840Context.hpp"
#include "IB2Oracle.hpp"
using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (Metal4Test)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

struct Capture final : Channel {
    HostChannel host;
    uint64_t address[3]{};
    unsigned dispatches=0;
    bool compute=false;
    bool render=false;
    bool split=false;
    bool rawWork=false;
    uint64_t target=0;
    explicit Capture(Events &e):host(e) { host.allowBatch=true; }
    IOReturn map(uint32_t token,void **p,uint64_t *n) override { return host.map(token,p,n); }
    IOReturn unmap(uint32_t token,void *p) override { return host.unmap(token,p); }
    IOReturn close() override { return host.close(); }
    IOReturn call(uint32_t m,const void *in,size_t n,void *out,size_t len) override
    {
        if (split && m==NativeAdrenoMethodWaitFence) {
            CHECK(host.busy && host.batch.buffer_count==1);
            const auto &ib=host.ib;
            const auto &bo=host.bo(ib.handle);
            const auto *root=static_cast<const uint32_t *>(bo.data);
            constexpr auto start=sm8850gpu::context::commonWords;
            a8xx_test::PassTrace pass{};
            CHECK(ib.bytes>start*4 && ib.bytes<=bo.bytes && pass.decode(root+start,ib.bytes/4-start));
            CHECK(pass.clears==1 && pass.stores==1 && !pass.loads && pass.jumps==1);
            // One native render scope, one IB2. Decode the three distinct
            // vertex addresses and scissor rectangles in submission order.
            unsigned draws=0;
            CHECK(ib2_test::walk(root,ib.bytes/4,[&](size_t,bool reg,uint32_t key,const uint32_t *v,uint32_t n) {
                if (reg || key!=0x3f) return true;
                if (n!=3 || !v[2]) return false;
                const auto *p=reinterpret_cast<const uint32_t *>(host.translate(ib2_test::address(v),4ull*v[2],1));
                unsigned seen=0;
                return ib2_test::walk(p,v[2],[&](size_t,bool isReg,uint32_t k,const uint32_t *u,uint32_t len) {
                    if (draws>=3) return false;
                    if (isReg && k==0xa010) {
                        if (len!=3 || ib2_test::address(u)!=address[draws]+16 || u[2]!=96) return false;
                        seen|=1;
                    }
                    if (isReg && k==0x8240) {
                        if (len!=2 || u[0]!=16*draws || u[1]!=((16*draws+15)|(63u<<16))) return false;
                        seen|=2;
                    }
                    if (!isReg && k==0x38) {
                        if (len!=3 || u[0]!=0x184 || u[1]!=1 || u[2]!=3 || seen!=3) return false;
                        ++draws;
                        seen=0;
                    }
                    return true;
                });
            }));
            CHECK(draws==3);
            ++host.events.waits;
            host.busy=false;
            return kIOReturnSuccess;
        }
        if (render && m==NativeAdrenoMethodWaitFence) {
            CHECK(host.busy && host.batch.buffer_count==1);
            auto &ib=host.ib;
            auto first=static_cast<const uint32_t *>(host.bo(ib.handle).data),last=first+ib.bytes/4;
            auto has=[&](std::initializer_list<uint32_t> words) {
                return std::search(first,last,words.begin(),words.end())!=last;
            };
            auto base=address[0]+16;
            CHECK(has({0x184,1,3}) && has({uint32_t(base),uint32_t(base>>32),96}));
            CHECK(has({0x30,4,256,uint32_t(target),uint32_t(target>>32),0}));
            ++host.events.waits;
            host.busy=false;
            return kIOReturnSuccess;
        }
        if (rawWork && m==NativeAdrenoMethodWaitFence) {
            CHECK(host.busy && host.batch.buffer_count>=1);
            ++host.events.waits;
            host.busy=false;
            return kIOReturnSuccess;
        }
        if (!compute || m!=NativeAdrenoMethodWaitFence) return host.call(m,in,n,out,len);
        CHECK(host.busy && host.batch.buffer_count==2);
        for (unsigned i=0;i<2;++i) {
            auto *d=static_cast<const uint32_t *>(host.bo(host.batch.buffers[i].handle-1).data);
            auto va=[](const uint32_t *p) { CHECK(p[2]==64); return p[0]|(uint64_t(p[1]&0x1ffffu)<<32); };
            CHECK(va(d)==address[0]+16 && va(d+16)==address[i+1]+16);
            ++dispatches;
        }
        ++host.events.waits;
        host.busy=false;
        return kIOReturnSuccess;
    }
};
template<class F> static void expectInvalid(F operation)
{
    bool caught=false;
    @try { operation(); }
    @catch (NSException *e) { caught=[e.name isEqualToString:NSInvalidArgumentException]; }
    CHECK(caught);
}
#endif

static NSError *submitList(id<MTL4CommandQueue> queue,const id<MTL4CommandBuffer> __unsafe_unretained *commands,
                           NSUInteger count)
{
    auto ready=dispatch_semaphore_create(0);
    auto options=[MTL4CommitOptions new];
    __block NSError *error=nil;
    [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
        error=feedback.error;
        dispatch_semaphore_signal(ready);
    }];
    [queue commit:commands count:count options:options];
    CHECK(!dispatch_semaphore_wait(ready,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC)));
    return error;
}

static NSError *submit(id<MTL4CommandQueue> queue,id<MTL4CommandBuffer> cmd)
{
    __unsafe_unretained id<MTL4CommandBuffer> commands[]={cmd};
    return submitList(queue,commands,1);
}

static void testSplitRender(id<MTL4CommandQueue> queue,id<MTLRenderPipelineState> graphics,
                            id<MTLTexture> target,id<MTLBuffer> a,id<MTLBuffer> b,id<MTLBuffer> c)
{
    auto device=queue.device;
    auto desc=[MTL4ArgumentTableDescriptor new];
    desc.maxBufferBindCount=1;
    id<MTLBuffer> buffers[]={a,b,c};
    id<MTL4CommandBuffer> commands[3];
    id<MTL4CommandAllocator> allocators[3];
    id<MTL4ArgumentTable> tables[3];
    id<MTLResidencySet> sets[3];
    auto pass=[MTL4RenderPassDescriptor new];
    pass.colorAttachments[0].texture=target;
    pass.colorAttachments[0].loadAction=MTLLoadActionClear;
    pass.colorAttachments[0].clearColor=MTLClearColorMake(0,0,0,1);
    pass.colorAttachments[0].storeAction=MTLStoreActionStore;
    for (unsigned i=0;i<3;++i) {
        commands[i]=[device newCommandBuffer];
        allocators[i]=[device newCommandAllocator];
        tables[i]=[device newArgumentTableWithDescriptor:desc error:nullptr];
        sets[i]=[device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nullptr];
        CHECK(commands[i] && allocators[i] && tables[i] && sets[i]);
        [sets[i] addAllocation:target];
        [sets[i] addAllocation:buffers[i]];
        [sets[i] commit];
        float vertices[]={-1,-1,0,1,0,0,0,1, 3,-1,0,1,0,0,0,1, -1,3,0,1,0,0,0,1};
        for (unsigned j=0;j<3;++j) vertices[8*j+4+i]=1;
        std::memcpy(static_cast<uint8_t *>(buffers[i].contents)+16,vertices,sizeof(vertices));
    }
    constexpr auto first=MTL4RenderEncoderOptionSuspending,last=MTL4RenderEncoderOptionResuming;
    auto record=[&](unsigned i) {
        auto cmd=commands[i];
        [cmd beginCommandBufferWithAllocator:allocators[i]];
        [cmd useResidencySet:sets[i]];
        [cmd pushDebugGroup:@"segment"];
        auto r=[cmd renderCommandEncoderWithDescriptor:pass options:i==0 ? first : i==2 ? last : first|last];
        CHECK(r && r.commandBuffer==cmd);
        [r setRenderPipelineState:graphics];
        [tables[i] setAddress:buffers[i].gpuAddress+16 atIndex:0];
        [r setArgumentTable:tables[i] atStages:MTLRenderStageVertex];
        [r setScissorRect:MTLScissorRect{16*i,0,16,64}];
        [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [r endEncoding];
        [cmd popDebugGroup];
        [cmd endCommandBuffer];
    };
    dispatch_apply(3,DISPATCH_APPLY_AUTO,^(size_t i) { @autoreleasepool { record(unsigned(2-i)); } });
    pass.colorAttachments[0].texture=nil;
    __unsafe_unretained id<MTL4CommandBuffer> list[]={commands[0],commands[1],commands[2]};
    CHECK(!submitList(queue,list,3));
#if defined(XMETAL_APPLE_REFERENCE)
    uint32_t pixels[64*64]{};
    [target getBytes:pixels bytesPerRow:256 fromRegion:MTLRegionMake2D(0,0,64,64) mipmapLevel:0];
    constexpr uint32_t colors[]={0xff0000ffu,0xff00ff00u,0xffff0000u,0xff000000u};
    for (unsigned i=0;i<4096;++i) CHECK(pixels[i]==colors[(i%64)/16]);
    std::puts("PASS Apple Metal 4 parallel render, three encoders and 4096 color and clear pixels");
#else
    CHECK(!submitList(queue,list,3));
    std::puts("PASS Metal 4 parallel render and replay, each with one GMEM clear, three ordered IB2 draws and one store");
    // No recording may borrow a missing segment from a previous commit.
    expectInvalid([&]{ [queue commit:list count:1]; });
    expectInvalid([&]{ [queue commit:list+2 count:1]; });
    expectInvalid([&]{ [queue commit:list count:2]; });
    expectInvalid([&]{ [queue commit:list+1 count:2]; });
    auto extra=[device newCommandBuffer];
    auto scratch=[device newCommandAllocator];
    CHECK(extra && scratch);
    pass.colorAttachments[0].texture=target;
    [extra beginCommandBufferWithAllocator:scratch];
    CHECK(![extra renderCommandEncoderWithDescriptor:pass options:MTL4RenderEncoderOptions(4)]);
    [[extra computeCommandEncoder] endEncoding];
    expectInvalid([&]{ [extra renderCommandEncoderWithDescriptor:pass options:last]; });
    [extra endCommandBuffer];
    __unsafe_unretained id<MTL4CommandBuffer> bad[]={commands[0],extra,commands[2]};
    expectInvalid([&]{ [queue commit:bad count:3]; });
    expectInvalid([&]{ [queue commit:bad+1 count:2]; });
    [scratch reset];
    [extra beginCommandBufferWithAllocator:scratch];
    [[extra renderCommandEncoderWithDescriptor:pass options:first] endEncoding];
    expectInvalid([&]{ [extra computeCommandEncoder]; });
    expectInvalid([&]{ [extra machineLearningCommandEncoder]; });
    expectInvalid([&]{ [extra renderCommandEncoderWithDescriptor:pass options:last]; });
    [extra endCommandBuffer];
    expectInvalid([&]{ [queue commit:bad count:3]; });
    [scratch reset];
    auto d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:target.pixelFormat width:64 height:64 mipmapped:NO];
    d.usage=MTLTextureUsageRenderTarget;
    d.storageMode=MTLStorageModeShared;
    auto other=[device newTextureWithDescriptor:d];
    CHECK(other);
    for (unsigned i=0;i<8;++i) @autoreleasepool {
        MTL4RenderPassDescriptor *p=[pass copy];
        auto attachment=p.colorAttachments[0];
        if (i==0) attachment.texture=other;
        if (i==1) attachment.clearColor=MTLClearColorMake(0,0,1,1);
        if (i==2) attachment.loadAction=MTLLoadActionLoad;
        if (i==3) attachment.storeAction=MTLStoreActionDontCare;
        if (i==4) attachment.level=1;
        if (i==5) attachment.resolveTexture=other;
        if (i==6) p.renderTargetWidth=32;
        if (i==7) p.supportColorAttachmentMapping=YES;
        [extra beginCommandBufferWithAllocator:scratch];
        auto r=[extra renderCommandEncoderWithDescriptor:p options:first|last];
        CHECK(r);
        [r endEncoding];
        [extra endCommandBuffer];
        expectInvalid([&]{ [queue commit:bad count:3]; });
        [scratch reset];
    }
    // Each segment must bind its own state. Do not inherit the preceding
    // encoder's PSO, vertex buffer, or its command-buffer residency set.
    for (unsigned i=0;i<3;++i) {
        [extra beginCommandBufferWithAllocator:scratch];
        [extra useResidencySet:sets[1]];
        auto r=[extra renderCommandEncoderWithDescriptor:pass options:first|last];
        if (i!=0) [r setRenderPipelineState:graphics];
        if (i!=1) [r setArgumentTable:tables[i==2 ? 0 : 1] atStages:MTLRenderStageVertex];
        [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [r endEncoding];
        [extra endCommandBuffer];
        CHECK(submitList(queue,bad,3));
        [scratch reset];
    }
    [allocators[1] reset];
    expectInvalid([&]{ [queue commit:list count:3]; });
    std::puts("PASS Metal 4 invalid continuation order, intervening work, descriptor mismatches, isolated state and stale allocator");
#endif
    for (auto allocator:allocators) [allocator reset];
}

#if !defined(XMETAL_APPLE_REFERENCE)
static void testSynchronization(id<MTL4CommandQueue> queue,id<MTL4CommandBuffer> cmd,
                                id<MTL4CommandAllocator> allocator,Events &events,
                                id<MTLBuffer> a,id<MTLBuffer> b,id<MTLBuffer> c)
{
    auto fence=[cmd.device newFence],next=[cmd.device newFence];
    CHECK(fence && next && fence!=next);
    const auto start=events.submissions;
    [cmd beginCommandBufferWithAllocator:allocator];
    auto ml=[cmd machineLearningCommandEncoder];
    CHECK(ml && ml.commandBuffer==cmd);
    CHECK([ml conformsToProtocol:@protocol(MTL4MachineLearningCommandEncoder)]);
    [ml waitForFence:fence beforeEncoderStages:MTLStageMachineLearning];
    [ml endEncoding];
    auto e=[cmd computeCommandEncoder];
    [e copyFromBuffer:a sourceOffset:0 toBuffer:b destinationOffset:0 size:64];
    [e endEncoding];
    [cmd endCommandBuffer];
    CHECK(submit(queue,cmd) && events.submissions==start);
    [allocator reset];

    std::memset(a.contents,0x51,64);
    std::memset(b.contents,0,64);
    std::memset(c.contents,0,64);
    [cmd beginCommandBufferWithAllocator:allocator];
    e=[cmd computeCommandEncoder];
    CHECK([e conformsToProtocol:@protocol(MTL4ComputeCommandEncoder)]);
    CHECK(e.stages==0);
    [e insertDebugSignpost:@"before copy"];
    [e barrierAfterQueueStages:MTLStageFragment beforeStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
    CHECK(e.stages==0);
    [e copyFromBuffer:a sourceOffset:0 toBuffer:b destinationOffset:0 size:64];
    CHECK(e.stages==MTLStageBlit);
    [e updateFence:fence afterEncoderStages:MTLStageBlit];
    [e endEncoding];
    ml=[cmd machineLearningCommandEncoder];
    expectInvalid([&]{ [ml popDebugGroup]; });
    expectInvalid([&]{ [ml updateFence:fence afterEncoderStages:MTLStageDispatch]; });
    expectInvalid([&]{ [ml barrierAfterEncoderStages:MTLStageMachineLearning beforeEncoderStages:MTLStageVertex
                                  visibilityOptions:MTL4VisibilityOptionDevice]; });
    [ml pushDebugGroup:@"handoff"];
    expectInvalid([&]{ [cmd popDebugGroup]; });
    [ml insertDebugSignpost:@"receive"];
    [ml waitForFence:fence beforeEncoderStages:MTLStageMachineLearning];
    [ml barrierAfterEncoderStages:MTLStageMachineLearning beforeEncoderStages:MTLStageMachineLearning
                visibilityOptions:MTL4VisibilityOptionDevice];
    [ml updateFence:next afterEncoderStages:MTLStageMachineLearning];
    expectInvalid([&]{ [ml endEncoding]; });
    [ml popDebugGroup];
    [ml endEncoding];
    expectInvalid([&]{ [ml endEncoding]; });
    expectInvalid([&]{ [ml pushDebugGroup:@"closed"]; });
    e=[cmd computeCommandEncoder];
    expectInvalid([&]{ [e barrierAfterEncoderStages:MTLStageVertex beforeEncoderStages:MTLStageDispatch
                                visibilityOptions:MTL4VisibilityOptionNone]; });
    [e waitForFence:next beforeEncoderStages:MTLStageBlit|MTLStageAccelerationStructure];
    CHECK(e.stages==0);
    [e copyFromBuffer:b sourceOffset:0 toBuffer:c destinationOffset:0 size:64];
    [e endEncoding];
    [cmd endCommandBuffer];
    CHECK(!submit(queue,cmd) && events.submissions==start+2 && !std::memcmp(a.contents,c.contents,64));
    [allocator reset];
    std::puts("PASS Metal 4 unsignaled fence, two-fence compute/ML handoff, dynamic stages and debug lifetime");

    for (bool barrier:{false,true}) {
        std::memset(c.contents,0,64);
        const auto prior=events.submissions;
        [cmd beginCommandBufferWithAllocator:allocator];
        e=[cmd computeCommandEncoder];
        [e copyFromBuffer:a sourceOffset:0 toBuffer:b destinationOffset:0 size:64];
        [e endEncoding];
        ml=[cmd machineLearningCommandEncoder];
        if (barrier) [ml barrierAfterStages:MTLStageBlit beforeQueueStages:MTLStageBlit
                         visibilityOptions:MTL4VisibilityOptionResourceAlias];
        [ml endEncoding];
        e=[cmd computeCommandEncoder];
        [e copyFromBuffer:b sourceOffset:0 toBuffer:c destinationOffset:0 size:64];
        [e endEncoding];
        [cmd endCommandBuffer];
        CHECK(!submit(queue,cmd) && events.submissions==prior+1+barrier && !std::memcmp(a.contents,c.contents,64));
        [allocator reset];
    }
    std::puts("PASS Metal 4 ML producer barrier splits two copies into two native submissions");

    auto published=[cmd.device newFence];
    [cmd beginCommandBufferWithAllocator:allocator];
    ml=[cmd machineLearningCommandEncoder];
    [ml updateFence:published afterEncoderStages:MTLStageMachineLearning];
    [ml endEncoding];
    [cmd endCommandBuffer];
    CHECK(!submit(queue,cmd));
    [allocator reset];
    std::memset(c.contents,0,64);
    [cmd beginCommandBufferWithAllocator:allocator];
    e=[cmd computeCommandEncoder];
    [e waitForFence:published beforeEncoderStages:MTLStageBlit];
    [e copyFromBuffer:a sourceOffset:0 toBuffer:c destinationOffset:0 size:64];
    [e endEncoding];
    [cmd endCommandBuffer];
    CHECK(!submit(queue,cmd) && !std::memcmp(a.contents,c.contents,64));
    [allocator reset];
    std::puts("PASS Metal 4 fence published across command buffer and allocator reuse");
}
#endif

int main(int argc,char **argv)
{
    CHECK(argc==2);
#if !defined(XMETAL_APPLE_REFERENCE)
    Events events;
#endif
    @autoreleasepool {
#if defined(XMETAL_APPLE_REFERENCE)
        auto device=MTLCreateSystemDefaultDevice();
#else
        auto transport=std::make_unique<Capture>(events);
        auto *trace=transport.get();
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(transport),session));
        auto device=[[xMetalDevice alloc] initWithSession:session];
#endif
        NSError *error=nil;
        auto arg=[MTL4ArgumentTableDescriptor new];
        arg.maxBufferBindCount=2;
        arg.maxTextureBindCount=1;
        arg.maxSamplerStateBindCount=1;
        arg.initializeBindings=YES;
        arg.supportAttributeStrides=YES;
        arg.label=@"resources";
        auto table=[device newArgumentTableWithDescriptor:arg error:&error];
        CHECK(table && !error && table.device==(id)device && [table.label isEqual:@"resources"]);
        auto desc=[MTL4CommandAllocatorDescriptor new];
        desc.label=@"scratch";
        auto allocator=[device newCommandAllocatorWithDescriptor:desc error:&error];
        CHECK(allocator && !error && allocator.device==(id)device);
#if !defined(XMETAL_APPLE_REFERENCE)
        CHECK([allocator.label isEqual:@"scratch"]);
#endif
        auto qd=[MTL4CommandQueueDescriptor new];
        qd.label=@"copies";
        auto queue=[device newMTL4CommandQueueWithDescriptor:qd error:&error];
        auto cmd=[device newCommandBuffer];
        CHECK(queue && [queue.label isEqual:@"copies"] && !error && cmd.device==(id)device);
        auto make=[&] { return [device newBufferWithLength:288 options:0]; };
        auto a=make(),b=make(),c=make();
        auto set=[(id<MTLDevice>)device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
        CHECK(set && !error && a && b && c);
        for (auto buffer:{a,b,c}) [set addAllocation:(id)buffer];
        [set commit];
        [queue addResidencySet:set];
        std::memset(a.contents,0x61,288);
        std::memset(b.contents,0x43,288);
        [cmd beginCommandBufferWithAllocator:allocator];
        auto e=[cmd computeCommandEncoder];
        CHECK(e && e.commandBuffer==cmd);
        [e copyFromBuffer:(id)a sourceOffset:16 toBuffer:(id)b destinationOffset:32 size:64];
        [e fillBuffer:(id)b range:NSMakeRange(128,64) value:0x37];
        [e endEncoding];
        [cmd endCommandBuffer];
        CHECK(!submit(queue,cmd) && allocator.allocatedSize);
        for (unsigned i=0;i<288;++i)
            CHECK(static_cast<uint8_t *>(b.contents)[i]==(i>=32 && i<96 ? 0x61 : i>=128 && i<192 ? 0x37 : 0x43));
        [allocator reset];
        [queue removeResidencySet:set];
        std::puts("PASS Metal 4 native copy, fill, guard bytes and commit feedback");
        auto path=[[NSString stringWithUTF8String:argv[1]] stringByAppendingPathComponent:@"matrix.metallib"];
        auto data=[NSData dataWithContentsOfFile:path];
        CHECK(data.length);
        auto bytes=dispatch_data_create(data.bytes,data.length,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        auto lib=[device newLibraryWithData:bytes error:&error];
        CHECK(lib && !error);
        auto pd=[MTLComputePipelineDescriptor new];
        pd.computeFunction=(id)[lib newFunctionWithName:@"increment"];
        pd.requiredThreadsPerThreadgroup=MTLSizeMake(64,1,1);
        pd.maxTotalThreadsPerThreadgroup=64;
        auto pipeline=[device newComputePipelineStateWithDescriptor:pd options:MTLPipelineOptionNone
                                                        reflection:nullptr error:&error];
        CHECK(pipeline && !error);
        for (unsigned i=0;i<72;++i) {
            static_cast<uint32_t *>(a.contents)[i]=3*i;
            for (auto v:{b,c}) static_cast<uint32_t *>(v.contents)[i]=0xdeafbeef;
        }
#if !defined(XMETAL_APPLE_REFERENCE)
        trace->compute=true;
        trace->address[0]=a.gpuAddress;
        trace->address[1]=b.gpuAddress;
        trace->address[2]=c.gpuAddress;
#endif
        [cmd beginCommandBufferWithAllocator:allocator options:[MTL4CommandBufferOptions new]];
        [cmd useResidencySet:set];
        e=[cmd computeCommandEncoder];
        [e setComputePipelineState:(id)pipeline];
        [e setArgumentTable:table];
        [table setAddress:a.gpuAddress+16 attributeStride:4 atIndex:0];
        [table setAddress:b.gpuAddress+16 atIndex:1];
        [e dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
        CHECK(e.stages==MTLStageDispatch);
        [table setAddress:c.gpuAddress+16 atIndex:1];
        [e dispatchThreads:MTLSizeMake(64,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
        [table setAddress:0 atIndex:1];
        [e endEncoding];
        [cmd endCommandBuffer];
        CHECK(!submit(queue,cmd));
#if defined(XMETAL_APPLE_REFERENCE)
        for (auto v:{b,c}) for (unsigned i=0;i<72;++i)
            CHECK(static_cast<uint32_t *>(v.contents)[i]==(i>=4 && i<68 ? i*3+7 : 0xdeafbeefu));
#else
        CHECK(trace->dispatches==2 && events.submissions==2);
#endif
        std::puts("PASS Metal 4 dispatch snapshots, two 64-thread grids and +16 byte offsets");
        auto indirect=make();
        [set addAllocation:(id)indirect];
        [set commit];
        [allocator reset];
        [cmd beginCommandBufferWithAllocator:allocator];
        [cmd useResidencySet:set];
        e=[cmd computeCommandEncoder];
        [e setComputePipelineState:(id)pipeline];
        [e setArgumentTable:table];
        [table setAddress:b.gpuAddress+16 atIndex:1];
        [e dispatchThreadgroupsWithIndirectBuffer:indirect.gpuAddress+4 threadsPerThreadgroup:MTLSizeMake(64,1,1)];
        [table setAddress:c.gpuAddress+16 atIndex:1];
        [e dispatchThreadsWithIndirectBuffer:indirect.gpuAddress+32];
        [e endEncoding];
        [cmd endCommandBuffer];
        auto args=static_cast<uint8_t *>(indirect.contents);
        *reinterpret_cast<MTLDispatchThreadgroupsIndirectArguments *>(args+4)={{1,1,1}};
        *reinterpret_cast<MTLDispatchThreadsIndirectArguments *>(args+32)={{64,1,1},{64,1,1}};
        std::memset(b.contents,0,288);
        std::memset(c.contents,0,288);
        CHECK(!submit(queue,cmd));
#if defined(XMETAL_APPLE_REFERENCE)
        for (auto v:{b,c}) for (unsigned i=0;i<72;++i)
            CHECK(static_cast<uint32_t *>(v.contents)[i]==(i>=4 && i<68 ? i*3+7 : 0));
#else
        CHECK(trace->dispatches==4 && events.submissions==3);
#endif
        std::puts("PASS Metal 4 indirect threadgroups and thread grids with post-encoding arguments");
#if !defined(XMETAL_APPLE_REFERENCE)
        [allocator reset];
        expectInvalid([&] { submit(queue,cmd); });
        auto other=[device newCommandBuffer];
        [cmd beginCommandBufferWithAllocator:allocator];
        expectInvalid([&] { [other beginCommandBufferWithAllocator:allocator]; });
        expectInvalid([&] { [allocator reset]; });
        expectInvalid([&] { [table setTexture:{} atIndex:1]; });
        expectInvalid([&] { [table setSamplerState:{} atIndex:1]; });
        expectInvalid([&] { [table setAddress:0 atIndex:2]; });
        e=[cmd computeCommandEncoder];
        [e setComputePipelineState:(id)pipeline];
        [e setArgumentTable:table];
        [table setAddress:b.gpuAddress+16 atIndex:1];
        [e dispatchThreads:MTLSizeMake(64,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
        expectInvalid([&] { [cmd endCommandBuffer]; });
        [e endEncoding];
        [cmd endCommandBuffer];
        CHECK(submit(queue,cmd) && events.submissions==3);
        [allocator reset];
        for (unsigned i=0;i<3;++i) {
            arg.maxBufferBindCount=i==0?32:31;
            arg.maxTextureBindCount=i==1?129:128;
            arg.maxSamplerStateBindCount=i==2?17:16;
            CHECK(![device newArgumentTableWithDescriptor:arg error:&error] && error);
        }
        std::puts("PASS Metal 4 reset lifetime, slot bounds and missing residency rejected");
        auto icd=[MTLIndirectCommandBufferDescriptor new];
        icd.commandTypes=MTLIndirectCommandTypeConcurrentDispatch;
        icd.inheritBuffers=YES;
        icd.inheritPipelineState=YES;
        auto icb=[(id<MTLDevice>)device newIndirectCommandBufferWithDescriptor:icd maxCommandCount:2 options:0];
        CHECK(icb);
        [set addAllocation:icb];
        [set commit];
        auto dispatch=[icb indirectComputeCommandAtIndex:0];
        [dispatch concurrentDispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
        [allocator reset];
        [cmd beginCommandBufferWithAllocator:allocator];
        [cmd useResidencySet:set];
        e=[cmd computeCommandEncoder];
        [e copyIndirectCommandBuffer:icb sourceRange:NSMakeRange(0,1) destination:icb destinationIndex:1];
        [e resetCommandsInBuffer:icb withRange:NSMakeRange(0,1)];
        [e optimizeIndirectCommandBuffer:icb withRange:NSMakeRange(0,2)];
        [e setComputePipelineState:(id)pipeline];
        [e setArgumentTable:table];
        [table setAddress:b.gpuAddress+16 atIndex:1];
        [e executeCommandsInBuffer:icb withRange:NSMakeRange(0,2)];
        [table setAddress:c.gpuAddress+16 atIndex:1];
        [e executeCommandsInBuffer:icb indirectBuffer:indirect.gpuAddress+64];
        [e endEncoding];
        [cmd endCommandBuffer];
        *reinterpret_cast<MTLIndirectCommandBufferExecutionRange *>(args+64)={1,1};
        CHECK(!submit(queue,cmd) && trace->dispatches==6 && events.submissions==4);
        std::puts("PASS Metal 4 indirect command copy, reset, optimize, explicit and indirect execution ranges");
#endif
        [allocator reset];
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                   width:64 height:64 mipmapped:NO];
        td.storageMode=MTLStorageModeShared;
        td.usage=MTLTextureUsageRenderTarget;
        auto target=[device newTextureWithDescriptor:td];
        CHECK(target);
#if defined(XMETAL_APPLE_REFERENCE)
        auto rp=[MTLRenderPipelineDescriptor new];
        rp.colorAttachments[0].pixelFormat=td.pixelFormat;
#else
        trace->render=true;
        trace->target=trace->host.bo(events.allocations).va;
        auto rp=[xMetalRenderPipelineDescriptor new];
        rp.colorPixelFormat=td.pixelFormat;
#endif
        rp.vertexFunction=[lib newFunctionWithName:@"passVertex"];
        rp.fragmentFunction=[lib newFunctionWithName:@"passFragment"];
        auto vd=[MTLVertexDescriptor vertexDescriptor];
        for (unsigned i=0;i<2;++i) {
            vd.attributes[i].format=MTLVertexFormatFloat4;
            vd.attributes[i].offset=16*i;
            vd.attributes[i].bufferIndex=0;
        }
        vd.layouts[0].stride=32;
        rp.vertexDescriptor=vd;
        auto graphics=[device newRenderPipelineStateWithDescriptor:rp error:&error];
        CHECK(graphics && !error);
        const float vertices[]={-1,-1,0,1,1,0,0,1, 3,-1,0,1,1,0,0,1, -1,3,0,1,1,0,0,1};
        std::memcpy(static_cast<uint8_t *>(a.contents)+16,vertices,sizeof(vertices));
        auto pass=[MTL4RenderPassDescriptor new];
        pass.colorAttachments[0].texture=(id)target;
        pass.colorAttachments[0].loadAction=MTLLoadActionLoad;
        pass.colorAttachments[0].storeAction=MTLStoreActionUnknown;
        [set addAllocation:(id)target];
        [set commit];
        [cmd beginCommandBufferWithAllocator:allocator];
        [cmd useResidencySet:set];
        auto re=[cmd renderCommandEncoderWithDescriptor:pass];
        CHECK(re);
        CHECK([re conformsToProtocol:@protocol(MTL4RenderCommandEncoder)]);
        [re pushDebugGroup:@"triangle"];
#if !defined(XMETAL_APPLE_REFERENCE)
        expectInvalid([&]{ [re endEncoding]; });
#endif
        pass.colorAttachments[0].texture=nil;
        [re setRenderPipelineState:(id)graphics];
        [table setAddress:0 atIndex:1];
        [table setAddress:a.gpuAddress+16 atIndex:0];
        [re setArgumentTable:table atStages:MTLRenderStageVertex];
        [re setViewport:MTLViewport{0,0,64,64,0,1}];
        [re setScissorRect:MTLScissorRect{0,0,64,64}];
        [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [re setColorStoreAction:MTLStoreActionStore atIndex:0];
        [re popDebugGroup];
#if !defined(XMETAL_APPLE_REFERENCE)
        expectInvalid([&]{ [re popDebugGroup]; });
#endif
        [table setAddress:0 atIndex:0];
        [re endEncoding];
        [cmd endCommandBuffer];
        error=submit(queue,cmd);
        if (error) NSLog(@"%@",error);
        CHECK(!error);
#if defined(XMETAL_APPLE_REFERENCE)
        uint32_t pixels[64*64]{};
        [target getBytes:pixels bytesPerRow:256 fromRegion:MTLRegionMake2D(0,0,64,64) mipmapLevel:0];
        for (auto pixel:pixels) CHECK(pixel==0xff0000ffu);
        td.pixelFormat=MTLPixelFormatDepth32Float_Stencil8;
        td.storageMode=MTLStorageModePrivate;
        auto ds=[device newTextureWithDescriptor:td];
        CHECK(ds);
        [set addAllocation:ds];
        [set commit];
        auto dp=[MTL4RenderPassDescriptor new];
        dp.depthAttachment.texture=ds;
        dp.stencilAttachment.texture=ds;
        dp.depthAttachment.loadAction=dp.stencilAttachment.loadAction=MTLLoadActionClear;
        dp.depthAttachment.clearDepth=0.25;
        dp.stencilAttachment.clearStencil=73;
        dp.depthAttachment.storeAction=dp.stencilAttachment.storeAction=MTLStoreActionUnknown;
        [allocator reset];
        [cmd beginCommandBufferWithAllocator:allocator];
        [cmd useResidencySet:set];
        re=[cmd renderCommandEncoderWithDescriptor:dp];
        CHECK(re);
        [re setDepthStoreAction:MTLStoreActionStore];
        [re setStencilStoreAction:MTLStoreActionStore];
        [re endEncoding];
        [cmd endCommandBuffer];
        CHECK(!submit(queue,cmd));
        auto planes=[device newBufferWithLength:32768 options:MTLResourceStorageModeShared];
        auto copy=[[device newCommandQueue] commandBuffer];
        auto blit=[copy blitCommandEncoder];
        for (NSUInteger i=0;i<2;++i)
            [blit copyFromTexture:ds sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
                       sourceSize:MTLSizeMake(64,64,1) toBuffer:planes destinationOffset:i*16384
              destinationBytesPerRow:256 destinationBytesPerImage:16384
                           options:i ? MTLBlitOptionStencilFromDepthStencil : MTLBlitOptionDepthFromDepthStencil];
        [blit endEncoding];
        [copy commit];
        [copy waitUntilCompleted];
        CHECK(!copy.error);
        for (unsigned i=0;i<4096;++i) {
            CHECK(static_cast<const float *>(planes.contents)[i]==0.25f);
            CHECK(static_cast<const uint8_t *>(planes.contents)[16384+i/64*256+i%64]==73);
        }
        std::puts("PASS Apple Metal 4 deferred 4096 depth and stencil stores");
#else
        CHECK(events.submissions==5);
#endif
        std::puts("PASS Metal 4 deferred color store and triangle vertex table");
#if !defined(XMETAL_APPLE_REFERENCE)
        expectInvalid([&]{ [re setColorStoreAction:MTLStoreActionStore atIndex:0]; });
        expectInvalid([&]{ [re setDepthStoreAction:MTLStoreActionStore]; });
        expectInvalid([&]{ [re setStencilStoreAction:MTLStoreActionStore]; });
        pass.colorAttachments[0].texture=(id)target;
        for (unsigned i=0;i<7;++i) {
            [allocator reset];
            pass.colorAttachments[0].storeAction=i ? MTLStoreActionStore : MTLStoreActionUnknown;
            [cmd beginCommandBufferWithAllocator:allocator];
            [cmd useResidencySet:set];
            re=[cmd renderCommandEncoderWithDescriptor:pass];
            CHECK(re);
            if (i==1) [re setColorStoreAction:MTLStoreActionUnknown atIndex:0];
            if (i==2) [re setColorStoreAction:MTLStoreActionStore atIndex:1];
            if (i==3) [re setColorStoreAction:MTLStoreActionStore atIndex:NSUIntegerMax];
            if (i==4) [re setDepthStoreAction:MTLStoreActionDontCare];
            if (i==5) [re setStencilStoreAction:MTLStoreActionDontCare];
            if (i==6) [re setColorStoreAction:MTLStoreActionMultisampleResolve atIndex:0];
            [re endEncoding];
            [cmd endCommandBuffer];
            CHECK(submit(queue,cmd) && events.submissions==5);
        }
        std::puts("PASS Metal 4 store lifetime, unresolved, unknown, unbound and invalid resolve rejected");
        [allocator reset];
        [cmd beginCommandBufferWithAllocator:allocator];
        [cmd useResidencySet:set];
        re=[cmd renderCommandEncoderWithDescriptor:pass];
        [re setRenderPipelineState:(id)graphics];
        [table setAddress:a.gpuAddress+16 atIndex:0];
        [re setArgumentTable:table atStages:MTLRenderStageVertex];
        [re drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:3 indexType:MTLIndexTypeUInt16
                      indexBuffer:b.gpuAddress indexBufferLength:2];
        [re endEncoding];
        [cmd endCommandBuffer];
        CHECK(submit(queue,cmd) && events.submissions==5);
        trace->render=trace->compute=false;
        trace->rawWork=true;
        {
            MTLTextureDescriptor *dsd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8
                                                                                           width:64 height:64 mipmapped:NO];
            dsd.storageMode = MTLStorageModePrivate;
            dsd.usage = MTLTextureUsageRenderTarget;
            auto ds = [device newTextureWithDescriptor:dsd];
            CHECK(ds);
            [set addAllocation:(id)ds];
            [set commit];
            auto dp = [MTL4RenderPassDescriptor new];
            dp.colorAttachments[0].texture = (id)target;
            dp.colorAttachments[0].loadAction = MTLLoadActionClear;
            dp.colorAttachments[0].storeAction = MTLStoreActionStore;
            dp.depthAttachment.texture = (id)ds;
            dp.stencilAttachment.texture = (id)ds;
            dp.depthAttachment.loadAction = dp.stencilAttachment.loadAction = MTLLoadActionClear;
            dp.depthAttachment.clearDepth = 0.25;
            dp.stencilAttachment.clearStencil = 73;
            dp.depthAttachment.storeAction = dp.stencilAttachment.storeAction = MTLStoreActionUnknown;
            [allocator reset];
            [cmd beginCommandBufferWithAllocator:allocator];
            [cmd useResidencySet:set];
            re = [cmd renderCommandEncoderWithDescriptor:dp];
            CHECK(re);
            [re setDepthStoreAction:MTLStoreActionStore];
            [re setStencilStoreAction:MTLStoreActionStore];
            [re endEncoding];
            [cmd endCommandBuffer];
            CHECK(!submit(queue, cmd) && events.submissions == 6);
            auto planes = [device newBufferWithLength:32768 options:MTLResourceStorageModeShared];
            auto copy = [[device newCommandQueue] commandBuffer];
            auto blit = [copy blitCommandEncoder];
            for (NSUInteger i = 0; i < 2; ++i)
                [blit copyFromTexture:(id)ds sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
                           sourceSize:MTLSizeMake(64,64,1) toBuffer:(id)planes destinationOffset:i*16384
                  destinationBytesPerRow:256 destinationBytesPerImage:16384
                               options:i ? MTLBlitOptionStencilFromDepthStencil : MTLBlitOptionDepthFromDepthStencil];
            [blit endEncoding];
            [copy commit];
            [copy waitUntilCompleted];
            CHECK(!copy.error && copy.status == MTLCommandBufferStatusCompleted && copy.submittedFence);
            std::puts("PASS xMetal Metal 4 deferred Depth32Float_Stencil8 store and depth/stencil plane blits");
        }
        trace->rawWork=false;
#endif
        auto src=[device newBufferWithLength:16384 options:0];
        auto dst=[device newBufferWithLength:16384 options:0];
        CHECK(src && dst);
        for (unsigned i=0;i<16384;++i) static_cast<uint8_t *>(src.contents)[i]=uint8_t(9*i+3);
        [set addAllocation:(id)src];
        [set addAllocation:(id)dst];
        [set commit];
        [queue addResidencySet:set];
        auto ready=[device newEvent];
        [queue signalEvent:ready value:3];
        [queue waitForEvent:ready value:3];
        [allocator reset];
        [cmd beginCommandBufferWithAllocator:allocator];
        e=[cmd computeCommandEncoder];
        auto zero=MTLOriginMake(0,0,0);
        auto size=MTLSizeMake(64,64,1);
        [e copyFromBuffer:(id)src sourceOffset:0 sourceBytesPerRow:256 sourceBytesPerImage:0 sourceSize:size
                toTexture:(id)target destinationSlice:0 destinationLevel:0 destinationOrigin:zero];
        [e barrierAfterEncoderStages:MTLStageBlit beforeEncoderStages:MTLStageBlit
                  visibilityOptions:MTL4VisibilityOptionDevice];
        [e copyFromTexture:(id)target sourceSlice:0 sourceLevel:0 sourceOrigin:zero sourceSize:size
                  toBuffer:(id)dst destinationOffset:0 destinationBytesPerRow:256 destinationBytesPerImage:0];
        [e endEncoding];
        [cmd endCommandBuffer];
        CHECK(!submit(queue,cmd) && !std::memcmp(src.contents,dst.contents,16384));
        [allocator reset];
        std::puts("PASS Metal 4 event, barrier and 16384-byte texture round trip");
#if !defined(XMETAL_APPLE_REFERENCE)
        testSynchronization(queue,cmd,allocator,events,(id)a,(id)b,(id)c);
        trace->split=true;
        auto before=events.submissions;
#endif
        [queue removeResidencySet:set];
        testSplitRender(queue,(id)graphics,(id)target,(id)a,(id)b,(id)c);
#if !defined(XMETAL_APPLE_REFERENCE)
        CHECK(events.submissions==before+2);
#endif
    }
}
