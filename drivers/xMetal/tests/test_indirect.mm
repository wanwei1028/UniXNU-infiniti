// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalRender.h"
#import "../System/LibraryFiles.h"
#import "../xMetalResourceID.h"
#import "../xMetalIOSurface.h"
#import "../RecordedWork.hpp"
#include <sys/mman.h>
#include <unistd.h>
#include "HostChannel.hpp"
#include "IB2Oracle.hpp"
#include "A840Context.hpp"
#include <xMetal/tests/A8xxRenderOracle.hpp>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (IndirectTests)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

namespace {
struct Capture final : Channel {
    HostChannel host;
    uint64_t src=0,dst=0,indices=0;
    bool render=false,clearsOnly=false,blit=false;
    bool concurrent;
    Capture(Events &e,bool async):host(e),concurrent(async) {
        host.device.va_size=64u<<20;
        host.params.max_bo_bytes=16u<<20;
    }
    bool concurrentWait() const override { return concurrent; }
    IOReturn map(uint32_t t,void **p,uint64_t *n) override { return host.map(t,p,n); }
    IOReturn unmap(uint32_t t,void *p) override { return host.unmap(t,p); }
    IOReturn close() override { return host.close(); }
    IOReturn call(uint32_t m,const void *in,size_t n,void *out,size_t size) override {
        if (m!=NativeAdrenoMethodWaitFence) return host.call(m,in,n,out,size);
        if (blit) { blit=false; return host.call(m,in,n,out,size); }
        CHECK(host.busy && host.batch.buffer_count==1);
        const auto &ib=host.ib;
        if (render) {
            const auto *words=static_cast<const uint32_t *>(host.bo(ib.handle).data);
            constexpr auto start=sm8850gpu::context::commonWords;
            a8xx_test::PassTrace p{};
            CHECK(ib.bytes>start*4 && p.decode(words+start,ib.bytes/4-start));
            if (indices) {
                const auto &bo=host.bo(ib.handle);
                CHECK(p.child>=bo.va+ib.bytes && p.child-bo.va+4ull*p.childWords<=bo.bytes);
                unsigned draws=0;
                CHECK(ib2_test::walk(words+(p.child-bo.va)/4,p.childWords,
                        [&](size_t,bool reg,uint32_t op,const uint32_t *a,uint32_t n) {
                    if (!reg && op==0x38) {
                        CHECK(n==7 && a[1]==3 && a[2]==6 && ib2_test::address(a+4)==indices+2);
                        ++draws;
                    }
                    return true;
                }));
                CHECK(draws==1);
            } else CHECK(p.starts && p.clears==p.starts && p.stores==p.starts && p.jumps==(clearsOnly ? 0 : p.starts));
        } else {
            const auto *desc=static_cast<const uint32_t *>(host.bo(ib.handle-1).data);
            auto address=[](const uint32_t *d) {
                CHECK(d[2]==64);
                return d[0]|uint64_t(d[1]&0x1ffffu)<<32;
            };
            CHECK(address(desc)==src && address(desc+16)==dst);
        }
        ++host.events.waits;
        host.busy=false;
        return kIOReturnSuccess;
    }
};
void run(NSString *dir,Events &events,bool async)
{
    auto transport=std::make_unique<Capture>(events,async);
    auto &trace=*transport;
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(transport),session));
    auto device=[[xMetalDevice alloc] initWithSession:session];
    auto queue=[device newCommandQueue];
    auto d=[MTLIndirectCommandBufferDescriptor new];
    auto make=[&](NSUInteger n) {
        return [(id<MTLDevice>)device newIndirectCommandBufferWithDescriptor:d maxCommandCount:n options:MTLResourceStorageModeShared];
    };
    d.commandTypes=MTLIndirectCommandTypeDraw|MTLIndirectCommandTypeConcurrentDispatch;
    CHECK(!make(1));
    d.commandTypes=MTLIndirectCommandTypeConcurrentDispatch|MTLIndirectCommandTypeConcurrentDispatchThreads;
    d.maxKernelBufferBindCount=2;
    CHECK(!make(0) && !make(NSUIntegerMax));
    auto src=make(4),dst=make(6);
    CHECK(src && dst && src.size==4 && dst.size==6 && xMetalResolveResourceID(device,src.gpuResourceID)==src);
    NSError *error=nil;
    auto lib=[device newLibraryWithFile:[dir stringByAppendingPathComponent:@"matrix.metallib"] error:&error];
    auto state=[device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"increment"] error:&error];
    if (error) NSLog(@"%@",error);
    CHECK(state && !error);
    auto alloc=[&] { return [device newBufferWithLength:288 options:MTLResourceStorageModeShared]; };
    auto a=alloc(), b=alloc(), args=alloc();
    CHECK(a && b && args);
    trace.src=a.gpuAddress+16; trace.dst=b.gpuAddress+16;
    auto finish=[&](xMetalCommandBuffer *cmd,int expected) {
        auto count=events.submissions;
        [cmd commit]; [cmd waitUntilCompleted];
        if (expected<0) CHECK(cmd.error && !cmd.submittedFence);
        else CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted && bool(cmd.submittedFence)==bool(expected));
        CHECK(events.submissions==count+unsigned(expected>0) && events.waits==events.submissions);
    };
    const auto grid=MTLSizeMake(1,1,1),threads=MTLSizeMake(64,1,1);
    // A compositor can own coherent BOs without permission to import the
    // caller's pages directly. Write the argument *after* recording, so the
    // original staged copy (all zeros) must not determine the dispatch.
    const size_t page=getpagesize();
    auto *host=static_cast<uint8_t *>(mmap(nullptr,page,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANON,-1,0));
    CHECK(host!=MAP_FAILED && !(trace.host.params.flags&NativeAdrenoParamsImportRwCoherent));
    auto released=dispatch_semaphore_create(0);
    @autoreleasepool {
        auto staged=[device newBufferWithBytesNoCopy:host length:page options:0 deallocator:^(void *p,NSUInteger n) {
            CHECK(p==host && n==page && !munmap(p,n));
            dispatch_semaphore_signal(released);
        }];
        CHECK(staged && staged.contents==host && staged.backing->contents()!=host);
        constexpr size_t offset=28;
        auto *values=reinterpret_cast<MTLDispatchThreadgroupsIndirectArguments *>(host+offset);
        for (unsigned step=0;step<3;++step) {
            auto cb=[queue commandBuffer];
            id<MTLComputeCommandEncoder> encoder=(id)[cb computeCommandEncoder];
            [encoder setComputePipelineState:(id)state];
            [encoder setBuffer:(id)a offset:16 atIndex:0];
            [encoder setBuffer:(id)b offset:16 atIndex:1];
            [encoder dispatchThreadgroupsWithIndirectBuffer:(id)staged indirectBufferOffset:offset threadsPerThreadgroup:threads];
            [encoder endEncoding];
            *values={{step==1 ? 0u : 1u,1,1}};
            if (step==2) CHECK(!mprotect(host,page,PROT_NONE));
            finish(cb,step==0 ? 1 : step==1 ? 0 : -1);
            if (step==2) CHECK(!mprotect(host,page,PROT_READ|PROT_WRITE));
        }
        Session::Batch batch(*session);
        uint32_t read=0;
        *values={{7,1,1}};
        CHECK(batch.readBuildInput(staged.backing,offset,&read,sizeof(read)) && read==7);
        const Copy copy{staged.backing,offset,args.backing,12,12};
        CHECK(!batch.blit(&copy,1));
        *values={{9,1,1}};
        CHECK(batch.readBuildInput(args.backing,12,&read,sizeof(read)) && read==9);
        CHECK(!batch.readIndirect(args.backing,12,read));
        CHECK(!batch.readIndirect(staged.backing,page,read) && !batch.readIndirect(staged.backing,1,read));
        CHECK(!mprotect(host,page,PROT_NONE));
        CHECK(!batch.readBuildInput(staged.backing,offset,&read,sizeof(read)) && read==9);
        CHECK(!mprotect(host,page,PROT_READ|PROT_WRITE));
    }
    CHECK(!dispatch_semaphore_wait(released,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC)));
    auto command=[src indirectComputeCommandAtIndex:1];
    auto cmd=[queue commandBuffer];
    id<MTLBlitCommandEncoder> blit=(id)[cmd blitCommandEncoder];
    [blit copyIndirectCommandBuffer:src sourceRange:NSMakeRange(0,4) destination:dst destinationIndex:2];
    [blit optimizeIndirectCommandBuffer:dst withRange:NSMakeRange(2,4)];
    [blit resetCommandsInBuffer:src withRange:NSMakeRange(1,1)];
    [blit endEncoding];
    id<MTLComputeCommandEncoder> compute=(id)[cmd computeCommandEncoder];
    [compute executeCommandsInBuffer:dst withRange:NSMakeRange(0,6)];
    [compute endEncoding];
    [command setComputePipelineState:(id)state];
    [command setKernelBuffer:(id)a offset:16 atIndex:0];
    [command setKernelBuffer:(id)b offset:16 atIndex:1];
    [command concurrentDispatchThreadgroups:grid threadsPerThreadgroup:threads];
    finish(cmd,1);
    cmd=[queue commandBuffer];
    compute=(id)[cmd computeCommandEncoder];
    [compute executeCommandsInBuffer:src withRange:NSMakeRange(0,4)];
    [compute endEncoding];
    finish(cmd,0);
    cmd=[queue commandBuffer];
    compute=(id)[cmd computeCommandEncoder];
    [compute executeCommandsInBuffer:dst indirectBuffer:(id)args indirectBufferOffset:4];
    [compute endEncoding];
    *reinterpret_cast<MTLIndirectCommandBufferExecutionRange *>(static_cast<uint8_t *>(args.contents)+4)={3,1};
    finish(cmd,1);
    cmd=[queue commandBuffer];
    blit=(id)[cmd blitCommandEncoder];
    [blit resetCommandsInBuffer:dst withRange:NSMakeRange(0,6)];
    [blit endEncoding];
    finish(cmd,0);
    d.inheritBuffers=YES; d.inheritPipelineState=YES;
    auto inherited=make(1);
    auto indirect=[inherited indirectComputeCommandAtIndex:0];
    [indirect concurrentDispatchThreads:threads threadsPerThreadgroup:threads];
    [indirect setBarrier];
    for (unsigned i=0;i<6;++i) {
        cmd=[queue commandBuffer];
        if (i==4) {
            blit=(id)[cmd blitCommandEncoder];
            [blit copyFromBuffer:(id)a sourceOffset:0 toBuffer:(id)args destinationOffset:0 size:16];
            [blit endEncoding];
        }
        compute=(id)[cmd computeCommandEncoder];
        [compute setComputePipelineState:(id)state];
        [compute setBuffer:(id)a offset:16 atIndex:0];
        [compute setBuffer:(id)b offset:16 atIndex:1];
        if (!i) [compute executeCommandsInBuffer:inherited withRange:NSMakeRange(0,1)];
        else if (i==5) [compute executeCommandsInBuffer:inherited withRange:NSMakeRange(1,NSUIntegerMax)];
        else [compute dispatchThreadgroupsWithIndirectBuffer:(id)args indirectBufferOffset:i==2 ? 1 : i==3 ? 284 : 4
                                      threadsPerThreadgroup:threads];
        [compute setBuffer:nil offset:0 atIndex:1];
        [compute endEncoding];
        *reinterpret_cast<MTLDispatchThreadgroupsIndirectArguments *>(static_cast<uint8_t *>(args.contents)+4)={{1,1,1}};
        finish(cmd,i<2 ? 1 : -1);
    }
    auto source=alloc();
    *static_cast<MTLDispatchThreadgroupsIndirectArguments *>(source.contents)={{1,1,1}};
    std::memset(args.contents,0,16);
    auto producer=[queue commandBuffer];
    blit=(id)[producer blitCommandEncoder];
    [blit copyFromBuffer:(id)source sourceOffset:0 toBuffer:(id)args destinationOffset:0 size:16];
    [blit endEncoding];
    cmd=[queue commandBuffer];
    compute=(id)[cmd computeCommandEncoder];
    [compute setComputePipelineState:(id)state];
    [compute setBuffer:(id)a offset:16 atIndex:0];
    [compute setBuffer:(id)b offset:16 atIndex:1];
    [compute dispatchThreadgroupsWithIndirectBuffer:(id)args indirectBufferOffset:0 threadsPerThreadgroup:threads];
    [compute endEncoding];
    trace.blit=true;
    [producer commit]; [cmd commit];
    [producer waitUntilCompleted]; [cmd waitUntilCompleted];
    CHECK(!producer.error && !cmd.error && producer.submittedFence && cmd.submittedFence==producer.submittedFence+1);
    lib=[device newLibraryWithFile:[dir stringByAppendingPathComponent:@"args.metallib"] error:&error];
    auto fn=[lib newFunctionWithName:@"addIndirect"];
    auto indirectState=[device newComputePipelineStateWithFunction:fn error:&error];
    if (error) NSLog(@"%@",error);
    auto enc=[fn newArgumentEncoderWithBufferIndex:0];
    CHECK(indirectState && !error && enc && enc.encodedLength==16);
    [enc setArgumentBuffer:(id)args offset:16];
    for (unsigned i=0;i<5;++i) {
        [enc setBuffer:nil offset:0 atIndex:4];
        cmd=[queue commandBuffer];
        if (i==4) {
            blit=(id)[cmd blitCommandEncoder];
            [blit copyFromBuffer:(id)a sourceOffset:0 toBuffer:(id)args destinationOffset:24 size:8];
            [blit endEncoding];
        }
        compute=(id)[cmd computeCommandEncoder];
        [compute setComputePipelineState:(id)indirectState];
        [compute setBuffer:(id)args offset:16 atIndex:0];
        [compute setBuffer:(id)b offset:16 atIndex:1];
        if (i!=1) [compute useResource:(id)a usage:MTLResourceUsageRead];
        [compute dispatchThreadgroups:grid threadsPerThreadgroup:threads];
        [compute endEncoding];
        if (i!=2) [enc setBuffer:(id)a offset:i==3 ? 48 : 16 atIndex:4];
        finish(cmd,i ? -1 : 1);
    }
    trace.render=true;
    lib=[device newLibraryWithFile:[dir stringByAppendingPathComponent:@"screen.metallib"] error:&error];
    auto sdk=[MTLRenderPipelineDescriptor new];
    sdk.colorAttachments[0].pixelFormat=MTLPixelFormatBGRA8Unorm;
    sdk.supportIndirectCommandBuffers=YES;
    auto pipeline=[device newRenderPipelineStateWithDescriptor:sdk vertexFunction:[lib newFunctionWithName:@"canvas"]
                    fragmentFunction:[lib newFunctionWithName:@"resetColor"] error:&error];
    CHECK(pipeline && !error && [(id<MTLRenderPipelineState>)pipeline supportIndirectCommandBuffers]);
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:sdk.colorAttachments[0].pixelFormat
                                                             width:256 height:128 mipmapped:NO];
    td.usage=MTLTextureUsageRenderTarget; td.storageMode=MTLStorageModePrivate;
    auto pass=[xMetalRenderPassDescriptor new];
    pass.colorTexture=[device newTextureWithDescriptor:td];
    pass.loadAction=MTLLoadActionClear; pass.storeAction=MTLStoreActionStore;
    d.commandTypes=MTLIndirectCommandTypeDraw;
    d.inheritDepthStencilState=NO;
    d.inheritDepthClipMode=NO;
    d.inheritDepthBias=NO;
    d.inheritCullMode=NO;
    d.inheritFrontFacingWinding=NO;
    d.inheritTriangleFillMode=NO;
    auto draws=make(4);
    auto draw=[draws indirectRenderCommandAtIndex:2];
    [draw setDepthStencilState:nil];
    [draw setDepthBias:0 slopeScale:0 clamp:0];
    [draw setDepthClipMode:MTLDepthClipModeClip];
    [draw setCullMode:MTLCullModeNone];
    [draw setFrontFacingWinding:MTLWindingClockwise];
    [draw setTriangleFillMode:MTLTriangleFillModeFill];
    [draw setBarrier];
    for (unsigned i=0;i<5;++i) {
        trace.clearsOnly=i==2;
        cmd=[queue commandBuffer];
        id<MTLRenderCommandEncoder> e=(id)[cmd renderCommandEncoderWithDescriptor:pass];
        CHECK(e);
        [e setRenderPipelineState:(id)pipeline];
        if (!i || i==2) [e executeCommandsInBuffer:draws withRange:NSMakeRange(0,4)];
        if (i==1 || i==3) [e drawPrimitives:MTLPrimitiveTypeTriangleStrip indirectBuffer:(id)args indirectBufferOffset:i==1 ? 4 : 1];
        if (i==4) [e executeCommandsInBuffer:src withRange:NSMakeRange(0,1)];
        [e endEncoding];
        if (i==0) [draw drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:1 baseInstance:0];
        if (i==1) *reinterpret_cast<MTLDrawPrimitivesIndirectArguments *>(static_cast<uint8_t *>(args.contents)+4)={4,1,0,0};
        if (i==2) [draw reset];
        finish(cmd,i<3 ? 1 : -1);
    }
    lib=[device newLibraryWithFile:[dir stringByAppendingPathComponent:@"render-checks.metallib"] error:&error];
    auto pd=[xMetalRenderPipelineDescriptor new];
    pd.vertexFunction=[lib newFunctionWithName:@"panel32"];
    pd.fragmentFunction=[lib newFunctionWithName:@"border32"];
    pd.colorPixelFormat=MTLPixelFormatRGBA8Unorm;
    pd.secondaryColorPixelFormat=MTLPixelFormatBGRA8Unorm;
    auto vd=[MTLVertexDescriptor vertexDescriptor];
    vd.attributes[0].format=vd.attributes[3].format=MTLVertexFormatFloat4;
    vd.attributes[1].format=MTLVertexFormatFloat2;
    vd.attributes[1].offset=16;
    vd.attributes[3].offset=24;
    vd.layouts[0].stride=40;
    pd.vertexDescriptor=vd;
    pipeline=[device newRenderPipelineStateWithDescriptor:pd error:&error];
    td.storageMode=MTLStorageModeShared;
    pass.secondaryColorTexture=[device newTextureWithDescriptor:td];
    td.pixelFormat=pd.colorPixelFormat;
    pass.colorTexture=[device newTextureWithDescriptor:td];
    td.usage=MTLTextureUsageShaderRead;
    auto texture=[device newTextureWithDescriptor:td];
    auto sampler=[device newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
    uint16_t data[]{0,1,2,3,3,2,4};
    auto indices=[device newBufferWithBytes:data length:sizeof(data) options:MTLResourceStorageModeShared];
    CHECK(pipeline && sampler && texture && indices);
    trace.indices=indices.gpuAddress;
    d.commandTypes=MTLIndirectCommandTypeDrawIndexed;
    d.inheritPipelineState=NO;
    draws=make(1);
    draw=[draws indirectRenderCommandAtIndex:0];
    [draw setRenderPipelineState:(id)pipeline];
    [draw drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:6 indexType:MTLIndexTypeUInt16
                    indexBuffer:(id)indices indexBufferOffset:2 instanceCount:3 baseVertex:-1 baseInstance:9];
    for (unsigned i=0;i<2;++i) {
        cmd=[queue commandBuffer];
        auto e=[cmd renderCommandEncoderWithDescriptor:pass];
        alignas(16) float data[50]{};
        [e setVertexBytes:data length:sizeof(data) atIndex:0];
        [e setVertexBytes:data length:64 atIndex:2];
        [e setVertexBytes:data length:16 atIndex:3];
        [e setFragmentTexture:texture atIndex:3];
        [e setFragmentSamplerState:sampler atIndex:0];
        [e setFragmentBytes:data length:32 atIndex:1];
        id<MTLRenderCommandEncoder> api=(id)e;
        if (i==0) [api executeCommandsInBuffer:draws withRange:NSMakeRange(0,1)];
        else {
            [e setRenderPipelineState:pipeline];
            [api drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexType:MTLIndexTypeUInt16 indexBuffer:(id)indices
                     indexBufferOffset:0 indirectBuffer:(id)args indirectBufferOffset:4];
        }
        [e endEncoding];
        *reinterpret_cast<MTLDrawIndexedPrimitivesIndirectArguments *>(static_cast<uint8_t *>(args.contents)+4)={6,3,1,-1,9};
        finish(cmd,1);
    }
    CHECK(events.submissions==13);
}
}
int main(int argc,char **argv)
{
    CHECK(argc==2);
    for (bool async:{false,true}) {
        Events events;
        @autoreleasepool { run([NSString stringWithUTF8String:argv[1]],events,async); }
        CHECK(events.allocations==events.frees && events.maps==events.unmaps);
    }
    std::puts("PASS serial and asynchronous ICB copy, reset, replay, indexed draw, indirect argument buffers and staged updates, 26 IBs, 6 empty batches, 22 rejections");
}
