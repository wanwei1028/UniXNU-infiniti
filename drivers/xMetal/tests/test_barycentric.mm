// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalRender.h"
#import "../System/LibraryFiles.h"
#import "../RecordedWork.hpp"
#include "../NativeTransformed.hpp"
#include "TimelineChannel.hpp"
using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (BasisTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalCommandBuffer (BasisTest)
- (xMetalRenderCommandEncoder *)replayRenderPass:(MTLRenderPassDescriptor *)pass;
@end
@interface xMetalRenderPipelineState (BasisTest)
- (const xmetal::air::Shader *)fragment;
- (const xmetal::air::Shader *)vertex;
@end
static unsigned countDraws(HostChannel &h,uint64_t addr,unsigned words,unsigned depth=0)
{
    CHECK(depth<3 && words && words<=0xfffff);
    auto *p=reinterpret_cast<const uint32_t *>(h.translate(addr,words*4,1));
    unsigned count=0;
    for (unsigned i=0;i<words;) {
        const unsigned packet=p[i++], type=packet>>28, n=packet&(type==4 ? 127 : 16383);
        CHECK((type==4 || type==7) && i+n<=words);
        if (type==7 && ((packet>>16)&127)==0x3f) {
            CHECK(n==3);
            count+=countDraws(h,p[i]|(uint64_t(p[i+1])<<32),p[i+2],depth+1);
        } else if (type==7 && ((packet>>16)&127)==0x38) ++count;
        i+=n;
    }
    return count;
}
int main(int argc,char **argv)
{
    CHECK(argc>=2);
    @autoreleasepool {
        auto channel=std::make_unique<TimelineChannel>();
        channel->host.device.va_size=128u<<20;
        channel->host.params.max_bo_bytes=32u<<20;
        unsigned draws=0;
        channel->inspect=[&](HostChannel &h,const NativeAdrenoAbiSubmitBuffer &ib) {
            draws+=countDraws(h,ib.iova,ib.bytes/4);
        };
        channel->allow(36);
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto d=[[xMetalDevice alloc] initWithSession:std::move(session)];
        auto lib=[d newLibraryWithFile:[NSString stringWithUTF8String:argv[1]] error:nil];
        auto stage=[&](NSString *name,unsigned last,bool basis) {
            auto values=[MTLFunctionConstantValues new];
            for (unsigned i=1;i<=last;++i) {
                bool value=i==1 && basis;
                [values setConstantValue:&value type:MTLDataTypeBool atIndex:i];
            }
            NSError *e=nil;
            auto fn=[lib newFunctionWithName:name constantValues:values error:&e];
            CHECK(fn && !e);
            return fn;
        };
        auto pd=[MTLRenderPipelineDescriptor new];
        pd.colorAttachments[0].pixelFormat=MTLPixelFormatBGRA8Unorm;
        auto queue=[d newCommandQueue];
        auto make=[&](NSUInteger n){
            auto b=[d newBufferWithLength:n options:0];
            CHECK(b);
            memset(b.contents,0,n);
            return b;
        };
        auto shared=make(16),table=make(393216),a=make(80),b=make(256);
        auto pos=make(128),properties=make(128),orders=make(128),indices=make(6);
        auto roots=static_cast<uint64_t *>(shared.contents);
        auto slots=static_cast<uint64_t *>(table.contents);
        roots[0]=a.gpuAddress;
        roots[1]=b.gpuAddress;
        slots[0]=pos.gpuAddress;
        slots[16384]=properties.gpuAddress;
        slots[32768]=orders.gpuAddress;
        auto ids=static_cast<uint16_t *>(indices.contents);
        ids[1]=1;
        ids[2]=2;
        for (unsigned n:{1u,2u,4u}) @autoreleasepool {
            pd.rasterSampleCount=n;
            auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                             width:64 height:64 mipmapped:NO];
            td.usage=MTLTextureUsageRenderTarget;
            td.storageMode=MTLStorageModeShared;
            auto resolve=[d newTextureWithDescriptor:td];
            auto color=resolve;
            if (n>1) {
                td.textureType=MTLTextureType2DMultisample;
                td.sampleCount=n;
                td.storageMode=MTLStorageModeMemoryless;
                color=[d newTextureWithDescriptor:td];
            }
            CHECK(color && resolve);
            for (bool basis:{false,true}) {
                auto vs=stage(@"Flyover::splat_vertex",4,basis);
                auto fs=stage(@"Flyover::splat_fragment",1,basis);
                NSError *error=nil;
                auto s=[d newRenderPipelineStateWithDescriptor:pd vertexFunction:vs fragmentFunction:fs error:&error];
                if (error) NSLog(@"%@",error);
                CHECK(s && !error && s.fragment->interpolated().triangleBasis()==basis &&
                      s.vertex->interpolated().triangleBasis()==basis && s.fragment->binary().sample_shading==(n>1));
                if (basis) {
                    pd.inputPrimitiveTopology=MTLPrimitiveTopologyClassLine;
                    CHECK(![d newRenderPipelineStateWithDescriptor:pd vertexFunction:vs fragmentFunction:fs error:&error] && error);
                    pd.inputPrimitiveTopology=MTLPrimitiveTopologyClassUnspecified;
                }
                for (unsigned mode=0;mode<(basis ? 6u : 1u);++mode) @autoreleasepool {
                    auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
                    pass.colorAttachments[0].texture=(id)color;
                    pass.colorAttachments[0].loadAction=MTLLoadActionClear;
                    pass.colorAttachments[0].storeAction=n==1 ? MTLStoreActionStore : MTLStoreActionMultisampleResolve;
                    if (n>1) pass.colorAttachments[0].resolveTexture=(id)resolve;
                    pass.imageblockSampleLength=20;
                    auto cmd=[queue commandBuffer];
                    auto enc=[cmd replayRenderPass:pass];
                    CHECK(enc);
                    [enc setRenderPipelineState:s];
                    [enc setVertexBuffer:shared offset:0 atIndex:0];
                    [enc setVertexBuffer:table offset:0 atIndex:1];
                    for (auto *buf:{a,b,pos,properties,orders})
                        [enc useResource:(id)buf usage:MTLResourceUsageRead stages:MTLRenderStageVertex];
                    if (mode==5) {
                        [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:3 indexType:MTLIndexTypeUInt16
                                      indexBuffer:indices indexBufferOffset:0];
                    } else {
                        auto primitive=mode==3 ? MTLPrimitiveTypeTriangleStrip : mode==4 ? MTLPrimitiveTypeLine : MTLPrimitiveTypeTriangle;
                        [enc drawPrimitives:primitive vertexStart:mode==2 ? 1 : mode==1 ? 3 : 0 vertexCount:mode==4 ? 2 : 3];
                    }
                    [enc endEncoding];
                    draws=0;
                    [cmd commit];
                    [cmd waitUntilCompleted];
                    const bool ok=mode<2;
                    if (ok && cmd.error) NSLog(@"%u %d %u %@",n,basis,mode,cmd.error);
                    CHECK((cmd.status==MTLCommandBufferStatusCompleted)==ok && bool(cmd.submittedFence)==ok && draws==unsigned(ok));
                }
            }
        }
        puts("PASS VectorKit 6 splat pipelines, 9 draw submissions and 15 rejections at 1x/2x/4x");
    }
}
