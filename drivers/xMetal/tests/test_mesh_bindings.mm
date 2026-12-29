// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetal4.h"
#import "../xMetalRender.h"
#import "../xMetalTile.h"
#include "HostChannel.hpp"
#include "A840Texture.hpp"
#include "A840Context.hpp"
#include <xMetal/tests/A8xxRenderOracle.hpp>
#import "../RecordedWork.hpp"

using namespace xmetal::driver;
using namespace xmetal::driver::test;

@interface xMetalDevice (BindingTests)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

namespace {
constexpr MTLPixelFormat format=MTLPixelFormatBGRA8Unorm;

struct Capture final : Channel {
    HostChannel host;
    uint64_t src=0,dst=0;
    const char *expected="";
    explicit Capture(Events &events):host(events) { host.allowPrivateBuffers=true; }
    IOReturn map(uint32_t token,void **p,uint64_t *n) override { return host.map(token,p,n); }
    IOReturn unmap(uint32_t token,void *p) override { return host.unmap(token,p); }
    IOReturn close() override { return host.close(); }
    IOReturn call(uint32_t m,const void *in,size_t n,void *out,size_t len) override
    {
        if (m!=NativeAdrenoMethodWaitFence) return host.call(m,in,n,out,len);
        CHECK(host.busy && host.batch.buffer_count==1 && *expected);
        const char operation=*expected++;
        if (operation!='T') {
            const auto *first=static_cast<const uint32_t *>(host.bo(host.ib.handle).data);
            constexpr auto start=sm8850gpu::context::commonWords;
            a8xx_test::PassTrace root{};
            CHECK(host.ib.bytes>start*4 && root.decode(first+start,host.ib.bytes/4-start));
            CHECK(root.starts && root.stores==root.starts && root.jumps==(operation=='C' ? 0 : root.starts));
            CHECK(root.clears==(operation=='L' ? 0 : root.starts) && root.loads==(operation=='L' ? root.starts : 0));
            for (auto t:root.transfers) if ((t.operation&3)!=2) CHECK(t.base==src);
            ++host.events.waits;
            host.busy=false;
            return kIOReturnSuccess;
        }
        CHECK(host.ib.bytes==sm8850gpu::compute::tileIBWords*4);
        auto p=static_cast<const uint32_t *>(host.bo(host.ib.handle-1).data);
        auto va=[](const uint32_t *a){ return a[0]|(uint64_t(a[1]&0x1ffff)<<32); };
        CHECK(va(p)==src && va(p+32)==dst && p[60]==3 && p[61]==2 && p[62]==0x3800);
        auto end=static_cast<const uint32_t *>(host.bo(host.ib.handle).data)+host.ib.bytes/4;
        CHECK(end[-7]==2 && end[-6]==2 && end[-5]==1);
        ++host.events.waits;
        host.busy=false;
        return kIOReturnSuccess;
    }
};

xMetalDevice *makeDevice(Events &events,Capture *&trace)
{
    auto transport=std::make_unique<Capture>(events);
    trace=transport.get();
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(transport),session));
    return [[xMetalDevice alloc] initWithSession:session];
}

xMetalTexture *texture(xMetalDevice *device,MTLTextureUsage usage)
{
    auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:32 height:32 mipmapped:NO];
    desc.usage=usage;
    desc.storageMode=MTLStorageModeShared;
    auto t=[device newTextureWithDescriptor:desc];
    CHECK(t);
    return t;
}

void bindings(xMetalDevice *device,xMetalDevice *other)
{
    auto pass=[xMetalRenderPassDescriptor new];
    pass.colorTexture=texture(device,MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead);
    pass.loadAction=MTLLoadActionLoad;
    pass.storeAction=MTLStoreActionStore;
    auto queue=[device newCommandQueue];
    const float lo[]={0,1},hi[]={1,2};
    for (unsigned bad=0;bad<14;++bad) @autoreleasepool {
        auto cmd=[queue commandBuffer];
        id<MTLRenderCommandEncoder> enc=(id)[cmd renderCommandEncoderWithDescriptor:pass];
        CHECK(enc);
        __weak id buf=nil,sample=nil,sampler=nil;
        @autoreleasepool {
            auto b=[device newBufferWithLength:128 options:0];
            auto t=texture(device,MTLTextureUsageShaderRead);
            auto s=[device newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
            CHECK(s && b);
            buf=b;sample=t;sampler=s;
            id<MTLBuffer> __unsafe_unretained buffers[]={nil,(id)b};
            id<MTLTexture> __unsafe_unretained textures[]={nil,(id)t};
            id<MTLSamplerState> __unsafe_unretained samplers[]={nil,(id)s};
            const NSUInteger offsets[]={0,4};
            [enc setObjectBuffers:buffers offsets:offsets withRange:NSMakeRange(29,2)];
            [enc setMeshBuffers:buffers offsets:offsets withRange:NSMakeRange(29,2)];
            [enc setMeshBufferOffset:124 atIndex:30];
            [enc setObjectBufferOffset:8 atIndex:30];
            [enc setMeshTextures:textures withRange:NSMakeRange(30,2)];
            [enc setObjectTextures:textures withRange:NSMakeRange(30,2)];
            [enc setVertexTextures:textures withRange:NSMakeRange(30,2)];
            [enc setObjectSamplerStates:samplers withRange:NSMakeRange(14,2)];
            [enc setMeshSamplerStates:samplers lodMinClamps:lo lodMaxClamps:hi withRange:NSMakeRange(14,2)];
            [enc setVertexSamplerStates:samplers lodMinClamps:lo lodMaxClamps:hi withRange:NSMakeRange(14,2)];
            [enc setObjectThreadgroupMemoryLength:device.maxThreadgroupMemoryLength atIndex:30];
            [enc setObjectThreadgroupMemoryLength:16 atIndex:30];
            [enc setObjectThreadgroupMemoryLength:device.maxThreadgroupMemoryLength-16 atIndex:0];
            [enc useResource:(id)pass.colorTexture usage:MTLResourceUsageRead stages:MTLRenderStageMesh|MTLRenderStageObject];
            uint32_t value=123;
            [enc setMeshBytes:&value length:sizeof(value) atIndex:30];
            [enc setObjectBytes:&value length:sizeof(value) atIndex:2];
            [enc setMeshTexture:nil atIndex:31];
            [enc setMeshSamplerState:nil atIndex:15];
            [enc setObjectTexture:nil atIndex:31];
            [enc setObjectSamplerState:nil atIndex:15];
            switch (bad) {
                case 1: [enc setMeshBufferOffset:0 atIndex:30]; break;
                case 2: [enc setObjectBufferOffset:128 atIndex:30]; break;
                case 3: [enc setMeshBuffers:buffers offsets:offsets withRange:NSMakeRange(NSUIntegerMax,2)]; break;
                case 4: [enc setObjectTextures:textures withRange:NSMakeRange(31,2)]; break;
                case 5: [enc setVertexSamplerState:(id)s lodMinClamp:1 lodMaxClamp:0 atIndex:15]; break;
                case 6: [enc setMeshSamplerStates:samplers withRange:NSMakeRange(15,2)]; break;
                case 7: [enc setObjectThreadgroupMemoryLength:16 atIndex:1]; break;
                case 8: [enc setObjectThreadgroupMemoryLength:1 atIndex:30]; break;
                case 9: [enc setMeshBuffer:(id)[other newBufferWithLength:32 options:0] offset:0 atIndex:1]; break;
                case 10: [enc setObjectBytes:&value length:4097 atIndex:0]; break;
                case 11: [enc setVertexTexture:(id)texture(other,MTLTextureUsageShaderRead) atIndex:2]; break;
                case 12: [enc setObjectSamplerState:(id)[other newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]]
                                            atIndex:1]; break;
                case 13: [enc setMeshBuffer:(id)b offset:128 atIndex:0]; break;
            }
        }
        @autoreleasepool { CHECK(buf && sampler && sample); }
        [enc setObjectBuffer:nil offset:0 atIndex:30];
        CHECK(!buf);
        [enc endEncoding];
        CHECK(!sample && !sampler);
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(!cmd.submittedFence && bool(cmd.error)==bool(bad));
        BOOL ended=NO;
        @try { [enc setMeshBuffer:nil offset:0 atIndex:0]; }
        @catch (NSException *ex) { ended=[ex.name isEqual:NSInternalInconsistencyException]; }
        CHECK(ended);
    }
    std::puts("PASS separate vertex, mesh, object slots, snapshots, replacement, lifetime and 13 rejection cases");
}

NSError *submit(id<MTL4CommandQueue> q,id<MTL4CommandBuffer> cmd)
{
    auto done=dispatch_semaphore_create(0);
    auto options=[MTL4CommitOptions new];
    __block NSError *error=nil;
    [options addFeedbackHandler:^(id<MTL4CommitFeedback> f){
        error=f.error;
        dispatch_semaphore_signal(done);
    }];
    __unsafe_unretained id<MTL4CommandBuffer> commands[]={cmd};
    [q commit:commands count:1 options:options];
    CHECK(!dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC)));
    return error;
}

void tile(xMetalDevice *device,Capture &trace,NSString *file)
{
    NSError *error=nil;
    auto data=[NSData dataWithContentsOfFile:file];
    CHECK(data.length);
    auto bytes=dispatch_data_create(data.bytes,data.length,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    auto lib=[device newLibraryWithData:bytes error:&error];
    CHECK(lib && !error);
    auto desc=[MTLTileRenderPipelineDescriptor new];
    desc.colorAttachments[0].pixelFormat=format;
    auto state=[device newRenderPipelineStateWithTileDescriptor:desc tileFunction:[lib newFunctionWithName:@"averageQuad"]
                                                          error:&error];
    CHECK(state && !error);
    auto src=texture(device,MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead);
    auto dst=texture(device,MTLTextureUsageShaderWrite);
    trace.src=src.backing->gpuAddress();
    trace.dst=dst.backing->gpuAddress();
    auto buf=[device newBufferWithLength:64 options:0];
    auto values=static_cast<uint16_t *>(buf.contents);
    values[2]=3; values[3]=2; values[4]=0x3800;
    auto sampler=[device newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
    auto acceleration=[(id<MTLDevice>)device newAccelerationStructureWithSize:4096];
    CHECK(acceleration && acceleration.gpuResourceID._impl);
    auto q=[device newCommandQueue];
    trace.expected="T";
    for (unsigned bad=0;bad<7;++bad) @autoreleasepool {
        auto cmd=[q commandBuffer];
        auto p=[MTLRenderPassDescriptor renderPassDescriptor];
        p.tileWidth=p.tileHeight=16;
        p.colorAttachments[0].loadAction=MTLLoadActionLoad;
        p.colorAttachments[0].storeAction=MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc=(id)[cmd tileRenderCommandEncoderWithDescriptor:p colorTexture:src];
        CHECK(enc);
        [enc setRenderPipelineState:(id)state];
        id<MTLTexture> __unsafe_unretained textures[]={nil,(id)dst};
        [enc setTileTextures:textures withRange:NSMakeRange(bad==1?NSUIntegerMax:2,2)];
        id<MTLSamplerState> __unsafe_unretained samplers[]={(id)sampler,nil};
        float low[]={1,0},high[]={bad==2?0.f:2.f,1};
        [enc setTileSamplerStates:samplers lodMinClamps:low lodMaxClamps:high withRange:NSMakeRange(14,2)];
        [enc setTileBuffer:(id)buf offset:4 atIndex:1];
        [enc setTileBuffer:(id)buf offset:8 atIndex:5];
        [enc setTileAccelerationStructure:acceleration atBufferIndex:bad==6?5:15];
        [enc useResource:acceleration usage:MTLResourceUsageRead stages:MTLRenderStageTile];
        if (bad==3) [enc setTileVisibleFunctionTable:(id)buf atBufferIndex:7];
        if (bad==4) [enc setTileIntersectionFunctionTable:nil atBufferIndex:5];
        if (bad==5) [enc setTileAccelerationStructure:(id)buf atBufferIndex:8];
        [enc dispatchThreadsPerTile:MTLSizeMake(8,8,1)];
        [enc endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(bool(cmd.error)==bool(bad) && bool(cmd.submittedFence)!=bool(bad));
    }
    CHECK(!*trace.expected);
    auto raster=[xMetalRenderPipelineDescriptor new];
    raster.vertexFunction=[lib newFunctionWithName:@"canvas"];
    raster.fragmentFunction=[lib newFunctionWithName:@"resetColor"];
    raster.colorPixelFormat=format;
    auto draw=[device newRenderPipelineStateWithDescriptor:raster error:&error];
    CHECK(draw && !error);
    for (unsigned mode=0;mode<12;++mode) @autoreleasepool {
        auto p=[xMetalRenderPassDescriptor new];
        p.colorTexture=src;
        p.loadAction=mode==4 ? MTLLoadActionDontCare : mode==0 || mode==3 ? MTLLoadActionLoad : MTLLoadActionClear;
        p.storeAction=mode==2 || mode==5 ? MTLStoreActionUnknown : MTLStoreActionStore;
        p.clearColor=MTLClearColorMake(0,1,0,1);
        p.executionMode=xMetalRenderModeGmem;
        if (mode==6) p.secondaryColorTexture=texture(device,MTLTextureUsageRenderTarget);
        if (mode==7) p.colorTexture=texture(device,MTLTextureUsageRenderTarget);
        if (mode==8) p.renderArea=MTLRegionMake2D(0,0,16,16);
        auto cmd=[q commandBuffer];
        id<MTLRenderCommandEncoder> enc=(id)[cmd renderCommandEncoderWithDescriptor:p];
        CHECK(enc);
        trace.expected=mode==0 ? "T" : mode==1 ? "CT" : mode==2 ? "DTL" : mode==3 ? "TT" : "";
        if (mode<4) CHECK(enc.tileWidth==16 && enc.tileHeight==16);
        id<MTLBuffer> __unsafe_unretained buffers[]={(id)buf,nil};
        NSUInteger offsets[]={0,0};
        [enc setTileBuffers:buffers offsets:offsets withRange:NSMakeRange(1,2)];
        [enc setTileBufferOffset:4 atIndex:1];
        [enc setTileTexture:(id)(mode==9 ? src : dst) atIndex:3];
        [enc setTileBytes:values+4 length:2 atIndex:5];
        [enc setTileSamplerState:(id)sampler lodMinClamp:0 lodMaxClamp:1 atIndex:0];
        [enc setThreadgroupMemoryLength:mode==10 ? 16 : 0 offset:0 atIndex:0];
        [enc useResource:acceleration usage:MTLResourceUsageRead stages:MTLRenderStageTile];
        [enc setTileAccelerationStructure:acceleration atBufferIndex:2];
        if (mode==2) {
            [enc setRenderPipelineState:(id)draw];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [enc memoryBarrierWithScope:MTLBarrierScopeTextures afterStages:MTLRenderStageFragment
                           beforeStages:MTLRenderStageTile];
        }
        [enc setRenderPipelineState:(id)state];
        if (mode==11) [enc setRenderPipelineState:(id)draw];
        [enc dispatchThreadsPerTile:MTLSizeMake(8,8,1)];
        if (mode==2) {
            [enc setRenderPipelineState:(id)draw];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [enc setColorStoreAction:MTLStoreActionStore atIndex:0];
        }
        if (mode==3) [enc dispatchThreadsPerTile:MTLSizeMake(8,8,1)];
        [enc endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        if (mode<4 && cmd.error) NSLog(@"mode %u %@",mode,cmd.error);
        CHECK(!*trace.expected && bool(cmd.error)==(mode>=4) && bool(cmd.submittedFence)==(mode<4));
    }
    auto args=[MTL4ArgumentTableDescriptor new];
    args.maxBufferBindCount=6;
    args.maxTextureBindCount=4;
    args.maxSamplerStateBindCount=1;
    auto table=[device newArgumentTableWithDescriptor:args error:&error];
    auto allocator=[device newCommandAllocatorWithDescriptor:[MTL4CommandAllocatorDescriptor new] error:&error];
    auto queue=[device newMTL4CommandQueueWithDescriptor:[MTL4CommandQueueDescriptor new] error:&error];
    CHECK(allocator && queue && table && !error);
    for (unsigned bad=0;bad<11;++bad) @autoreleasepool {
        bool rejected=(bad>0 && bad<8) || bad==10;
        trace.expected=rejected ? "" : bad==9 ? "DT" : "T";
        auto set=[(id<MTLDevice>)device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
        [set addAllocation:(id)src];
        if (bad!=1) [set addAllocation:(id)dst];
        if (bad!=2) [set addAllocation:(id)buf];
        if (bad!=5) [set addAllocation:acceleration];
        [set commit];
        auto cmd=[device newCommandBuffer];
        [cmd beginCommandBufferWithAllocator:allocator];
        [cmd useResidencySet:set];
        auto p=[MTL4RenderPassDescriptor new];
        if (bad!=8 && bad!=10) p.tileWidth=p.tileHeight=16;
        p.colorAttachments[0].texture=(id)src;
        p.colorAttachments[0].loadAction=bad==9 ? MTLLoadActionClear : MTLLoadActionLoad;
        p.colorAttachments[0].storeAction=bad==9 ? MTLStoreActionUnknown : MTLStoreActionStore;
        auto enc=[cmd renderCommandEncoderWithDescriptor:p];
        CHECK(enc && enc.tileWidth==16 && enc.tileHeight==16);
        [enc pushDebugGroup:@"tile"];
        if (bad==9) {
            [enc setRenderPipelineState:(id)draw];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        }
        [enc setRenderPipelineState:(id)state];
        [enc setArgumentTable:table atStages:MTLRenderStageTile];
        [table setAddress:buf.gpuAddress+4 atIndex:1];
        [table setAddress:buf.gpuAddress+8 atIndex:5];
        [table setResource:bad==6 ? [(id<MTLTexture>)dst gpuResourceID] : acceleration.gpuResourceID
             atBufferIndex:bad==7 ? 5 : 2];
        [table setTexture:[(id<MTLTexture>)dst gpuResourceID] atIndex:3];
        [table setSamplerState:sampler.gpuResourceID atIndex:0];
        [enc dispatchThreadsPerTile:MTLSizeMake(bad==3?7:8,8,1)];
        if (bad==4) [enc dispatchThreadsPerTile:MTLSizeMake(8,8,1)];
        [table setTexture:MTLResourceID{} atIndex:3];
        [table setAddress:0 atIndex:1];
        if (bad==9) [enc setColorStoreAction:MTLStoreActionStore atIndex:0];
        if (bad==10) [enc dispatchThreadsPerTile:MTLSizeMake(8,8,1)];
        [enc popDebugGroup];
        [enc endEncoding];
        [cmd endCommandBuffer];
        auto result=submit(queue,cmd);
        if (result && !rejected) NSLog(@"%@",result);
        CHECK(!*trace.expected && bool(result)==rejected);
        [allocator reset];
    }
    CHECK(trace.host.events.waits==13 && trace.host.events.submissions==13);
    std::puts("PASS tile and Metal 4 raster/clear to tile to reload, 13 submissions, table and AS residency, 22 rejection cases");
}
}

int main(int argc,char **argv)
{
    CHECK(argc==2);
    Events a,b;
    @autoreleasepool {
        Capture *trace=nullptr,*other=nullptr;
        auto device=makeDevice(a,trace);
        bindings(device,makeDevice(b,other));
        tile(device,*trace,[NSString stringWithUTF8String:argv[1]]);
    }
    CHECK(a.allocations==a.frees && b.allocations==b.frees);
}
