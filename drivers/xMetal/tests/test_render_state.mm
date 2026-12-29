// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetal4.h"
#import "../xMetalRender.h"
#import "../RecordedWork.hpp"
#include "TimelineChannel.hpp"
#include "A840Depth.hpp"
#include <map>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (RenderState)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

namespace {
constexpr MTLPixelFormat color=MTLPixelFormatBGRA8Unorm;
struct Trace {
    std::map<unsigned,uint32_t> reg;
    unsigned draws=0;
    bool depth=false,fetch=false;
    uint64_t sampled[2]{},roots[2]{};
    unsigned submissions=0;
    void inspect(HostChannel &host,uint64_t address,unsigned words,unsigned level=0)
    {
        CHECK(level<3 && words && words<=0xfffff);
        auto p=reinterpret_cast<const uint32_t *>(host.translate(address,words*4,1));
        for (unsigned i=0;i<words;) {
            uint32_t h=p[i++],kind=h>>28,n=h&(kind==4 ? 127 : 16383);
            CHECK((kind==4 || kind==7) && n<=words-i);
            if (kind==4) {
                for (unsigned j=0;j<n;++j) reg[((h>>8)&0x3ffff)+j]=p[i+j];
            } else if (((h>>16)&127)==0x3f) {
                CHECK(n==3);
                inspect(host,p[i]|(uint64_t(p[i+1])<<32),p[i+2],level+1);
            } else if (((h>>16)&127)==0x38) {
                CHECK(draws<3);
                if (sampled[0]) {
                    CHECK(draws<2 && sampled[draws]);
                    const auto texture=reg.at(0xa9e4)|(uint64_t(reg.at(0xa9e5))<<32);
                    const auto sampler=reg.at(0xa9e0)|(uint64_t(reg.at(0xa9e1))<<32);
                    auto image=reinterpret_cast<const uint32_t *>(host.translate(texture,64,1));
                    auto state=reinterpret_cast<const uint32_t *>(host.translate(sampler,16,1));
                    CHECK((image[0]|(uint64_t(image[1]&0x1ffff)<<32))==sampled[draws]);
                    // The first image uses nearest filtering, the last linear.
                    CHECK((state[0]&0x3c)==(!draws && sampled[1] ? 0u : 0x14u));
                    roots[draws]=submissions;
                } else if (depth) {
                    CHECK(bool(reg.at(0x8871)&0x80)==(draws!=1));
                    if (draws!=1) {
                        CHECK(reg.at(0x8871)&0x40);
                        CHECK(reg.at(0x8878)==(draws ? 0x3f000000u : 0x3e800000u));
                        CHECK(reg.at(0x8879)==(draws ? 0x3f000000u : 0x3f400000u));
                    }
                } else if (fetch) {
                    CHECK(reg.at(0xa98b)==1 && reg.at(0x880d)==1 && reg.at(0xa9a7)==1);
                    CHECK(reg.at(0xa98e)!=0xfc && reg.at(0xa98f)==0xfc);
                    const auto table=reg.at(0xa9e4)|(uint64_t(reg.at(0xa9e5))<<32);
                    const auto *view=reinterpret_cast<const uint32_t *>(host.translate(table,80,1));
                    const bool tiled=(reg.at(0x8800)&0x3ff)!=0;
                    uint64_t src=tiled ? reg.at(0x882f) : reg.at(0x882d)|(uint64_t(reg.at(0x882e))<<32);
                    CHECK((view[0]|(uint64_t(view[1]&0x1ffff)<<32))==src && (view[3]&255)==69);
                } else {
                    unsigned active=draws ? 0 : 1;
                    CHECK(reg.at(0xa98b)==(15u<<(4*active)) && reg.at(0x880d)==reg.at(0xa98b));
                    for (unsigned slot=0;slot<2;++slot) {
                        CHECK((reg.at(0xa98e + slot)!=0xfc)==(slot==active));
                        CHECK(((reg.at(0x8820+slot*8)>>7)&15)==(slot==active ? 15u : 0u));
                        CHECK(((reg.at(0xaa04+slot)>>7)&15)==(slot==active ? 15u : 0u));
                    }
                }
                ++draws;
            }
            i+=n;
        }
    }
};

xMetalTexture *target(xMetalDevice *device,MTLPixelFormat f)
{
    auto d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:128 height:64 mipmapped:NO];
    d.storageMode=(f==MTLPixelFormatDepth32Float || f==MTLPixelFormatDepth16Unorm)
                      ? MTLStorageModeMemoryless : MTLStorageModeShared;
    d.usage=MTLTextureUsageRenderTarget;
    auto t=[device newTextureWithDescriptor:d];
    CHECK(t);
    return t;
}

NSError *submit(id<MTL4CommandQueue> q,id<MTL4CommandBuffer> command)
{
    auto done=dispatch_semaphore_create(0);
    __block NSError *error=nil;
    auto options=[MTL4CommitOptions new];
    [options addFeedbackHandler:^(id<MTL4CommitFeedback> f) {
        error=f.error;
        dispatch_semaphore_signal(done);
    }];
    __unsafe_unretained id<MTL4CommandBuffer> commands[]={command};
    [q commit:commands count:1 options:options];
    CHECK(!dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC)));
    return error;
}

void sampledIndirect(xMetalDevice *d,Trace &t,id<MTL4CommandQueue> q,id<MTL4CommandAllocator> allocator,
                     id<MTLRenderPipelineState> state,xMetalTexture *target)
{
    auto device=(id<MTLDevice>)d;
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                             width:64 height:64 mipmapped:NO];
    td.storageMode=MTLStorageModeShared;
    td.usage=MTLTextureUsageShaderRead;
    auto first=[d newTextureWithDescriptor:td],second=[d newTextureWithDescriptor:td];
    auto sd=[MTLSamplerDescriptor new];
    sd.supportArgumentBuffers=YES;
    auto nearest=[device newSamplerStateWithDescriptor:sd];
    sd.minFilter=sd.magFilter=MTLSamplerMinMagFilterLinear;
    auto linear=[device newSamplerStateWithDescriptor:sd];
    auto bias=[device newBufferWithLength:64 options:0],stale=[device newBufferWithLength:64 options:0];
    auto args=[device newBufferWithLength:64 options:0];
    CHECK(first && second && nearest && linear && bias && stale && args);
    std::memset(bias.contents,0,bias.length);
    auto bytes=static_cast<uint8_t *>(args.contents);
    *reinterpret_cast<MTLDrawPrimitivesIndirectArguments *>(bytes)={3,1,0,0};
    *reinterpret_cast<MTLDrawIndexedPrimitivesIndirectArguments *>(bytes+16)={3,1,0,0,0};
    *reinterpret_cast<MTLIndirectCommandBufferExecutionRange *>(bytes+40)={0,1};
    const uint16_t indices[]={0,1,2};
    std::memcpy(bytes+48,indices,sizeof(indices));
    auto desc=[MTLIndirectCommandBufferDescriptor new];
    desc.commandTypes=MTLIndirectCommandTypeDraw;
    desc.inheritPipelineState=YES;
    desc.inheritBuffers=NO;
    desc.maxFragmentBufferBindCount=4;
    auto icb=[device newIndirectCommandBufferWithDescriptor:desc maxCommandCount:1 options:0];
    auto draw=[icb indirectRenderCommandAtIndex:0];
    CHECK(draw);
    [draw setFragmentBuffer:bias offset:16 atIndex:3];
    [draw drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3 instanceCount:1 baseInstance:0];
    auto bindings=[MTL4ArgumentTableDescriptor new];
    bindings.maxBufferBindCount=4;
    bindings.maxTextureBindCount=7;
    bindings.maxSamplerStateBindCount=5;
    bindings.initializeBindings=YES;
    auto table=[device newArgumentTableWithDescriptor:bindings error:nil];
    CHECK(table);
    auto pass=[MTL4RenderPassDescriptor new];
    pass.colorAttachments[0].texture=(id)target;
    pass.colorAttachments[0].loadAction=MTLLoadActionClear;
    pass.colorAttachments[0].storeAction=MTLStoreActionStore;
    for (unsigned mode=0;mode<11;++mode) @autoreleasepool {
        auto set=[device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nil];
        CHECK(set);
        [set addAllocation:icb];
        [set addAllocation:(id)target];
        [set addAllocation:(id)first];
        if (mode!=6) [set addAllocation:(id)second];
        [set addAllocation:bias];
        [set addAllocation:args];
        [set commit];
        auto cmd=[device newCommandBuffer];
        [cmd beginCommandBufferWithAllocator:allocator];
        [cmd useResidencySet:set];
        auto r=[cmd renderCommandEncoderWithDescriptor:pass];
        [r setRenderPipelineState:state];
        [r setArgumentTable:table atStages:MTLRenderStageFragment];
        if (mode) {
            [table setAddress:bias.gpuAddress+16 atIndex:3];
            [table setTexture:[(id<MTLTexture>)first gpuResourceID] atIndex:6];
            [table setSamplerState:nearest.gpuResourceID atIndex:4];
            if (mode==9) [r executeCommandsInBuffer:icb withRange:NSMakeRange(0,1)];
            else [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            if (mode>=2) [r barrierAfterEncoderStages:MTLStageFragment beforeEncoderStages:MTLStageFragment
                                   visibilityOptions:MTL4VisibilityOptionDevice];
        }
        // Explicit ICB buffers replace stale table slots. Its texture and
        // sampler still come from this table at execute time.
        [table setAddress:(mode==3 || mode==4 ? bias : stale).gpuAddress+16 atIndex:3];
        [table setTexture:[(id<MTLTexture>)second gpuResourceID] atIndex:6];
        [table setSamplerState:mode==7 ? MTLResourceID{} : linear.gpuResourceID atIndex:4];
        if (mode==3) [r drawPrimitives:MTLPrimitiveTypeTriangle indirectBuffer:args.gpuAddress];
        else if (mode==4) [r drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexType:MTLIndexTypeUInt16
                                       indexBuffer:args.gpuAddress+48 indexBufferLength:sizeof(indices)
                                    indirectBuffer:args.gpuAddress+16];
        else if (mode==5 || mode==8) [r executeCommandsInBuffer:icb indirectBuffer:args.gpuAddress+(mode==8 ? 60 : 40)];
        else [r executeCommandsInBuffer:icb withRange:NSMakeRange(0,1)];
        [table setTexture:MTLResourceID{} atIndex:6];
        [table setSamplerState:MTLResourceID{} atIndex:4];
        [r endEncoding];
        [cmd endCommandBuffer];
        if (mode==10) [draw setFragmentBuffer:stale offset:16 atIndex:3];
        const auto before=t.submissions;
        t.draws=0;
        t.reg.clear();
        t.sampled[0]=(mode ? first : second).backing->gpuAddress();
        t.sampled[1]=mode ? second.backing->gpuAddress() : 0;
        auto result=submit(q,cmd);
        if (mode<6 && result) NSLog(@"sampled ICB %u %@",mode,result);
        CHECK(bool(result)==(mode>=6));
        CHECK(t.draws==(mode>=6 ? 0u : mode ? 2u : 1u));
        if (mode>=6) CHECK(t.submissions==before);
        else if (mode) CHECK((t.roots[0]!=t.roots[1])==(mode>=2));
        [allocator reset];
    }
    t.sampled[0]=t.sampled[1]=0;
    std::puts("PASS Metal 4 explicit ICB texture and sampler snapshots, barriers before indirect draws, 11 draws and 5 rejections");
}

void exercise(xMetalDevice *d,Trace &t,xMetalLibrary *lib)
{
    NSError *error=nil;
    auto descriptor=[xMetalRenderPipelineDescriptor new];
    descriptor.vertexFunction=[lib newFunctionWithName:@"canvas"];
    descriptor.fragmentFunction=[lib newFunctionWithName:@"resetColor"];
    descriptor.colorPixelFormat=color;
    descriptor.depthAttachmentPixelFormat=MTLPixelFormatDepth32Float;
    auto depth=[d newRenderPipelineStateWithDescriptor:descriptor error:&error];
    CHECK(depth && !error);
    auto function=[&](NSString *name) {
        auto entry=[MTL4LibraryFunctionDescriptor new];
        entry.library=(id)lib;
        entry.name=name;
        return entry;
    };
    auto compiler=[d newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&error];
    auto r=[MTL4RenderPipelineDescriptor new];
    r.vertexFunctionDescriptor=function(@"airFullscreen");
    r.fragmentFunctionDescriptor=function(@"airQuadDepth");
    r.colorAttachments[0].pixelFormat=color;
    auto modernDepth=[compiler newRenderPipelineStateWithDescriptor:r compilerTaskOptions:nil error:&error];
    CHECK(modernDepth && !error);
    auto sampled=[MTL4RenderPipelineDescriptor new];
    sampled.vertexFunctionDescriptor=function(@"airFullscreen");
    sampled.fragmentFunctionDescriptor=function(@"airBiased");
    sampled.colorAttachments[0].pixelFormat=color;
    sampled.supportIndirectCommandBuffers=MTL4IndirectCommandBufferSupportStateEnabled;
    auto textured=[compiler newRenderPipelineStateWithDescriptor:sampled compilerTaskOptions:nil error:&error];
    CHECK(textured && !error);
    r.colorAttachments[1].pixelFormat=color;
    r.colorAttachments[1].writeMask=MTLColorWriteMaskNone;
    auto identity=[compiler newRenderPipelineStateWithDescriptor:r compilerTaskOptions:nil error:&error];
    if (error) NSLog(@"%@",error);
    CHECK(identity && !error);
    r.colorAttachmentMappingState=MTL4LogicalToPhysicalColorAttachmentMappingStateInherited;
    r.supportIndirectCommandBuffers=MTL4IndirectCommandBufferSupportStateEnabled;
    auto dynamic=[compiler newRenderPipelineStateWithDescriptor:r compilerTaskOptions:nil error:&error];
    CHECK(dynamic && !error);
    r=[MTL4RenderPipelineDescriptor new];
    r.vertexFunctionDescriptor=function(@"airFullscreen");
    r.fragmentFunctionDescriptor=function(@"airSparse");
    r.colorAttachments[3].pixelFormat=MTLPixelFormatRG16Float;
    r.colorAttachments[3].writeMask=MTLColorWriteMaskNone;
    r.colorAttachments[7].pixelFormat=MTLPixelFormatR32Float;
    r.colorAttachmentMappingState=MTL4LogicalToPhysicalColorAttachmentMappingStateInherited;
    auto fetch=[compiler newRenderPipelineStateWithDescriptor:r compilerTaskOptions:nil error:&error];
    if (error) NSLog(@"%@",error);
    CHECK(fetch && !error);
    auto queue=[d newCommandQueue];
    auto q=[d newMTL4CommandQueue];
    auto allocator=[d newCommandAllocatorWithDescriptor:[MTL4CommandAllocatorDescriptor new] error:&error];
    CHECK(q && queue && allocator && !error);
    auto one=target(d,color),two=target(d,color),z=target(d,MTLPixelFormatDepth32Float);
    sampledIndirect(d,t,q,allocator,textured,one);
    auto red=target(d,MTLPixelFormatR32Float),pair=target(d,MTLPixelFormatRG16Float);
    for (unsigned mode=0;mode<6;++mode) @autoreleasepool {
        auto desc=[MTLIndirectCommandBufferDescriptor new];
        desc.commandTypes=MTLIndirectCommandTypeDraw;
        desc.inheritPipelineState=mode==0 || mode==2;
        desc.inheritBuffers=YES;
        desc.supportColorAttachmentMapping=mode!=2;
        auto device=(id<MTLDevice>)d;
        auto icb=[device newIndirectCommandBufferWithDescriptor:desc maxCommandCount:1 options:0];
        auto draw=[icb indirectRenderCommandAtIndex:0];
        CHECK(draw);
        if (!desc.inheritPipelineState) [draw setRenderPipelineState:dynamic];
        [draw drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3 instanceCount:1 baseInstance:0];
        auto set=[device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
        CHECK(set && !error);
        [set addAllocation:icb];
        if (mode!=3) [set addAllocation:dynamic];
        [set commit];
        auto cmd=[d newCommandBuffer];
        [cmd beginCommandBufferWithAllocator:allocator];
        [cmd useResidencySet:set];
        if (mode==5) {
            desc.supportColorAttachmentMapping=NO;
            auto copy=[device newIndirectCommandBufferWithDescriptor:desc maxCommandCount:1 options:0];
            CHECK(copy);
            [set addAllocation:copy];
            [set commit];
            auto e=[cmd computeCommandEncoder];
            [e copyIndirectCommandBuffer:icb sourceRange:NSMakeRange(0,1) destination:copy destinationIndex:0];
            [e endEncoding];
        }
        auto pass=[MTL4RenderPassDescriptor new];
        pass.supportColorAttachmentMapping=mode!=4;
        for (unsigned i=0;i<2;++i) {
            pass.colorAttachments[i].texture=(id)(i ? two : one);
            pass.colorAttachments[i].loadAction=MTLLoadActionClear;
            pass.colorAttachments[i].storeAction=MTLStoreActionStore;
        }
        auto enc=[cmd renderCommandEncoderWithDescriptor:pass];
        if (desc.inheritPipelineState) [enc setRenderPipelineState:dynamic];
        auto map=[MTLLogicalToPhysicalColorAttachmentMap new];
        [map setPhysicalIndex:1 forLogicalIndex:0];
        [map setPhysicalIndex:0 forLogicalIndex:1];
        if (mode!=4) [enc setColorAttachmentMap:map];
        [map reset];
        [enc executeCommandsInBuffer:icb withRange:NSMakeRange(0,1)];
        [enc endEncoding];
        [cmd endCommandBuffer];
        t.draws=0;
        t.reg.clear();
        auto result=submit(q,cmd);
        if (mode<2 && result) NSLog(@"ICB color map mode %u %@",mode,result);
        CHECK(bool(result)==(mode>=2) && t.draws==unsigned(mode<2));
        [allocator reset];
    }
    std::puts("PASS Metal 4 ICB color attachment mapping, inherited and explicit pipelines, 2 draws and 4 rejections");
    for (bool modern:{false,true})
    for (unsigned mode=0;mode<12;++mode) @autoreleasepool {
        bool wantsDepth=mode==0 || (mode>=6 && mode<10);
        t.draws=0;
        t.reg.clear();
        t.depth=wantsDepth;
        t.fetch=mode>=10;
        auto p=[xMetalRenderPassDescriptor new];
        p.supportColorAttachmentMapping=mode!=3;
        p.colorTexture=t.fetch ? red : one;
        p.loadAction=MTLLoadActionClear;
        p.storeAction=MTLStoreActionStore;
        if (wantsDepth) p.depthTexture=z;
        else {
            p.secondaryColorTexture=t.fetch ? pair : two;
            p.secondaryLoadAction=MTLLoadActionClear;
        }
        xMetalCommandBuffer *cmd=nil;
        id<MTL4CommandBuffer> cmd4=nil;
        id<MTLRenderCommandEncoder> enc=nil;
        if (modern) {
            cmd4=[d newCommandBuffer];
            [cmd4 beginCommandBufferWithAllocator:allocator];
            auto pass=[MTL4RenderPassDescriptor new];
            pass.supportColorAttachmentMapping=p.supportColorAttachmentMapping;
            for (unsigned i=0;i<(wantsDepth?1u:2u);++i) {
                auto attachment=pass.colorAttachments[i];
                attachment.texture=(id)(i ? p.secondaryColorTexture : p.colorTexture);
                attachment.loadAction=MTLLoadActionClear;
                attachment.storeAction=MTLStoreActionStore;
            }
            if (wantsDepth) {
                pass.depthAttachment.texture=(id)z;
                pass.depthAttachment.loadAction=MTLLoadActionClear;
                pass.depthAttachment.storeAction=MTLStoreActionDontCare;
            }
            enc=(id)[cmd4 renderCommandEncoderWithDescriptor:pass];
        } else {
            cmd=[queue commandBuffer];
            enc=(id)[cmd renderCommandEncoderWithDescriptor:p];
        }
        CHECK(enc);
        if (wantsDepth) {
            [enc setRenderPipelineState:modern ? modernDepth : (id)depth];
            [enc setDepthTestMinBound:mode==6?-1.f:mode==7?NAN:mode==8?.875f:.25f maxBound:mode==9?2.f:.75f];
            auto draw=[&] {
                [enc drawPrimitives:modern ? MTLPrimitiveTypeTriangle : MTLPrimitiveTypeTriangleStrip
                        vertexStart:0 vertexCount:modern ? 3 : 4];
            };
            draw();
            [enc setDepthTestMinBound:0 maxBound:1];
            draw();
            [enc setDepthTestMinBound:.5f maxBound:.5f];
            draw();
        } else if (t.fetch) {
            auto map=[MTLLogicalToPhysicalColorAttachmentMap new];
            [map setPhysicalIndex:mode==10 forLogicalIndex:3];
            [map setPhysicalIndex:mode!=10 forLogicalIndex:7];
            [enc setRenderPipelineState:fetch];
            [enc setColorAttachmentMap:map];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        } else {
            auto map=[MTLLogicalToPhysicalColorAttachmentMap new];
            [map setPhysicalIndex:1 forLogicalIndex:0];
            if (mode!=2) [map setPhysicalIndex:0 forLogicalIndex:1];
            [enc setRenderPipelineState:dynamic];
            if (mode!=3) [enc setColorAttachmentMap:map];
            [map reset];
            if (mode==4) [enc setDepthTestMinBound:.5f maxBound:.75f];
            if (mode==5) {
                [map setPhysicalIndex:7 forLogicalIndex:0];
                [enc setColorAttachmentMap:map];
            }
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc setRenderPipelineState:identity];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            if (mode!=3) [enc setColorAttachmentMap:nil];
            [enc setRenderPipelineState:dynamic];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        }
        [enc endEncoding];
        NSError *result=nil;
        if (modern) {
            [cmd4 endCommandBuffer];
            result=submit(q,cmd4);
            [allocator reset];
        } else {
            [cmd commit]; [cmd waitUntilCompleted];
            result=cmd.error;
        }
        unsigned expected=mode<2 ? 3u : mode==10 ? 1u : 0u;
        if (expected && result) NSLog(@"modern=%d mode=%u %@",modern,mode,result);
        CHECK(bool(result)==!expected && t.draws==expected);
    }
    descriptor.depthAttachmentPixelFormat=MTLPixelFormatDepth16Unorm;
    auto depth16=[d newRenderPipelineStateWithDescriptor:descriptor error:&error];
    CHECK(depth16 && !error && depth16.depthAttachmentPixelFormat==MTLPixelFormatDepth16Unorm);
    auto z16=target(d,MTLPixelFormatDepth16Unorm);
    for (bool modern : {false,true}) @autoreleasepool {
        t.draws=0;
        t.reg.clear();
        t.depth=true;
        t.fetch=false;
        xMetalCommandBuffer *cmd=nil;
        id<MTL4CommandBuffer> cmd4=nil;
        id<MTLRenderCommandEncoder> enc=nil;
        if (modern) {
            cmd4=[d newCommandBuffer];
            [cmd4 beginCommandBufferWithAllocator:allocator];
            auto pass=[MTL4RenderPassDescriptor new];
            pass.colorAttachments[0].texture=(id)one;
            pass.colorAttachments[0].loadAction=MTLLoadActionClear;
            pass.colorAttachments[0].storeAction=MTLStoreActionStore;
            pass.depthAttachment.texture=(id)z16;
            pass.depthAttachment.loadAction=MTLLoadActionClear;
            pass.depthAttachment.storeAction=MTLStoreActionDontCare;
            enc=(id)[cmd4 renderCommandEncoderWithDescriptor:pass];
        } else {
            auto p=[xMetalRenderPassDescriptor new];
            p.colorTexture=one;
            p.loadAction=MTLLoadActionClear;
            p.storeAction=MTLStoreActionStore;
            p.depthTexture=z16;
            cmd=[queue commandBuffer];
            enc=(id)[cmd renderCommandEncoderWithDescriptor:p];
        }
        CHECK(enc);
        [enc setRenderPipelineState:modern ? modernDepth : (id)depth16];
        [enc setDepthTestMinBound:.25f maxBound:.75f];
        auto draw=[&] {
            [enc drawPrimitives:modern ? MTLPrimitiveTypeTriangle : MTLPrimitiveTypeTriangleStrip
                    vertexStart:0 vertexCount:modern ? 3 : 4];
        };
        draw();
        [enc setDepthTestMinBound:0 maxBound:1];
        draw();
        [enc setDepthTestMinBound:.5f maxBound:.5f];
        draw();
        [enc endEncoding];
        NSError *result=nil;
        if (modern) {
            [cmd4 endCommandBuffer];
            result=submit(q,cmd4);
            [allocator reset];
        } else {
            [cmd commit]; [cmd waitUntilCompleted];
            result=cmd.error;
        }
        CHECK(!result && t.draws==3);
    }
    for (unsigned bad=0;bad<3;++bad) @autoreleasepool {
        t.draws=0;
        auto p=[xMetalRenderPassDescriptor new];
        p.colorTexture=one;
        p.loadAction=MTLLoadActionClear;
        p.storeAction=MTLStoreActionStore;
        if (bad==0) p.depthTexture=z16;
        if (bad==1) p.depthTexture=z;
        auto cmd=[queue commandBuffer];
        auto enc=[cmd renderCommandEncoderWithDescriptor:p];
        CHECK(enc);
        [enc setRenderPipelineState:bad==0 ? depth : depth16];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [enc endEncoding];
        [cmd commit]; [cmd waitUntilCompleted];
        CHECK(cmd.error && !cmd.submittedFence && !t.draws);
    }
}
}

int main(int argc,char **argv)
{
    CHECK(argc==2);
    @autoreleasepool {
        Trace t;
        auto channel=std::make_unique<TimelineChannel>();
        channel->inspect=[&](HostChannel &h,const NativeAdrenoAbiSubmitBuffer &ib) {
            ++t.submissions;
            t.inspect(h,ib.iova,ib.bytes/4);
        };
        channel->allow(40);
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto d=[[xMetalDevice alloc] initWithSession:std::move(session)];
        auto data=[NSData dataWithContentsOfFile:[NSString stringWithUTF8String:argv[1]]];
        auto bytes=dispatch_data_create(data.bytes,data.length,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        auto lib=[d newLibraryWithData:bytes error:nil];
        CHECK(lib);
        exercise(d,t,lib);
    }
    std::puts("PASS Metal 3 and 4 A840 depth bounds (D32F + D16Unorm), dynamic and fixed MRT and framebuffer fetch, 20 draws and 21 rejections");
}
