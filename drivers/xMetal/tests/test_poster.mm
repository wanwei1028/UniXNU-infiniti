// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalRender.h"
#import "../System/LibraryFiles.h"
#include "../NativeTransformed.hpp"
#include "TimelineChannel.hpp"

using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalLibrary (Testing)
- (const xmetal::air::Library *)catalog;
@end
@interface xMetalRenderPipelineState (Testing)
- (const xmetal::air::Shader *)vertex;
- (const xmetal::air::Shader *)fragment;
@end

namespace {
struct Capture {
    std::map<unsigned,uint32_t> state;
    unsigned draws=0, first=0, stride=0, slots=0;
    bool bicubic=false;
    const uint8_t *position=nullptr, *uv=nullptr;

    void inspect(HostChannel &host, uint64_t address, size_t count, unsigned depth=0)
    {
        CHECK(depth<3 && count && count<=0xfffff);
        const auto *p=reinterpret_cast<const uint32_t *>(host.translate(address,count*4,1));
        for (size_t i=0;i<count;) {
            auto h=p[i++];
            const unsigned type=h>>28, n=h&(type==4?127:16383);
            CHECK((type==4 || type==7) && i+n<=count);
            if (type==4) {
                for (unsigned j=0;j<n;++j) state[((h>>8)&0x3ffff)+j]=p[i+j];
            } else if (((h>>16)&127)==0x3f) {
                CHECK(n==3);
                inspect(host,p[i]|(uint64_t(p[i+1])<<32),p[i+2],depth+1);
            } else if (((h>>16)&127)==0x38) {
                CHECK(n==3 && p[i+1]==1 && p[i+2]==4 && state.at(0xa000)==0x202);
                CHECK(state.at(0xa001)==0xfcfcfcfc && state.at(0x9b0c)==2 && state.at(0xa00e)==first);
                for (unsigned stream=0;stream<2;++stream) {
                    const unsigned r=0xa010+4*stream, step=stream?8:stride;
                    const auto gpu=state.at(r)|(uint64_t(state.at(r+1))<<32);
                    const auto bytes=(first+4)*step;
                    CHECK(state.at(r+2)==bytes && state.at(r+3)==step);
                    CHECK(host.translate(gpu,bytes,3)==(stream?uv:position));
                    const unsigned fetch=state.at(0xa090+2*stream);
                    CHECK(fetch==((step==8?0x46800000:0x48300000)|stream));
                    CHECK((state.at(0xa0d0+stream)&15)==(step==8?3:15));
                }
                CHECK(state.at(0xab04)==(0x100|(slots<<9)|(slots<<17)));
                if (slots) {
                    const auto base=state.at(0xa9e0)|(uint64_t(state.at(0xa9e1))<<32);
                    auto *s=reinterpret_cast<const uint32_t *>(host.translate(base,16*slots,1));
                    for (unsigned j=0;j<slots;++j,s+=4) {
                        CHECK(s[0]==(bicubic?0x127eu:0x1256u));
                        CHECK(s[1]==(bicubic?64u:0x20000040u) && !s[2] && !s[3]);
                    }
                }
                ++draws;
            }
            i+=n;
        }
    }
};
}

int main(int argc,char **argv)
{
    if (argc!=2 && (argc!=4 || (std::strcmp(argv[3],"cold") && std::strcmp(argv[3],"warm")))) return 2;
    @autoreleasepool {
        Capture capture;
        auto channel=std::make_unique<TimelineChannel>();
        auto *trace=channel.get();
        trace->host.device.va_size=64u<<20;
        trace->inspect=[&](HostChannel &h,const NativeAdrenoAbiSubmitBuffer &ib){capture.inspect(h,ib.iova,ib.bytes/4);};
        trace->allow(48);
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto d=[[xMetalDevice alloc] initWithSession:std::move(session)];
        NSError *error=nil;
        auto lib=[d newLibraryWithFile:[NSString stringWithUTF8String:argv[1]] error:&error];
        CHECK(lib && !error);
        if (argc==4) CHECK(const_cast<xmetal::air::Library *>(lib.catalog)->enableGraphicsCache(argv[2]));
        auto queue=[d newCommandQueue];
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                               width:256 height:256 mipmapped:NO];
        td.storageMode=MTLStorageModeShared;
        td.usage=MTLTextureUsageShaderRead;
        auto mono=[d newTextureWithDescriptor:td], normal=[d newTextureWithDescriptor:td];
        CHECK(queue && mono && normal);
        td.usage=MTLTextureUsageRenderTarget;
        auto pd=[MTLRenderPipelineDescriptor new];
        pd.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
        auto live=[NSMutableArray<xMetalRenderPipelineState *> array];
        for (NSString *vertex in @[@"cardVertex",@"textureVertex"])
        for (NSString *fragment in @[@"fragmentShader_Background_Gradient",@"fragmentShader_Monogram_Gradient_Embossed",
                                      @"alphaToLumaFragment",@"normalGeneratorFragment"])
        @autoreleasepool {
            auto vs=[lib newFunctionWithName:vertex], fs=[lib newFunctionWithName:fragment];
            auto p=[d newRenderPipelineStateWithDescriptor:pd vertexFunction:vs fragmentFunction:fs error:&error];
            if (!p) NSLog(@"%@ %@ %@",vertex,fragment,error);
            CHECK(p && !error);
            [live addObject:p];
            const auto &v=p.vertex->interpolated(), &f=p.fragment->interpolated();
            capture.stride=[vertex isEqualToString:@"cardVertex"]?8:16;
            capture.bicubic=[fragment hasSuffix:@"Fragment"];
            capture.slots=[fragment hasSuffix:@"Background_Gradient"]?0:[fragment hasPrefix:@"alpha"]?1:2;
            CHECK(v.vertexStreams.size()==2 && v.buffers.empty() && v.attributes.empty());
            CHECK(v.vertexStreams[0].index==0 && v.vertexStreams[0].stride==capture.stride);
            CHECK(v.vertexStreams[1].index==1 && v.vertexStreams[1].stride==8);
            const unsigned bytes=capture.bicubic?(capture.slots==1?0:16):144;
            CHECK(f.buffers.size()==unsigned(!!bytes) && (!bytes || (f.buffers[0].index==0 && f.buffers[0].bytes==bytes)));
            CHECK(f.sampleCount()==capture.slots);
            for (unsigned i=0;i<capture.slots;++i) CHECK(f.sample(i).inlineSampler.bicubic==capture.bicubic);
            auto pass=[xMetalRenderPassDescriptor new];
            pass.loadAction=MTLLoadActionLoad;
            pass.storeAction=MTLStoreActionStore;
            for (auto mode:{xMetalRenderModeSysmem,xMetalRenderModeGmem,xMetalRenderModeGmemCompressed})
            for (unsigned first:{0u,2u}) @autoreleasepool {
                capture.first=first;
                auto pos=[d newBufferWithLength:16+(4+first)*capture.stride options:MTLResourceStorageModeShared];
                auto uv=[d newBufferWithLength:8+(4+first)*8 options:MTLResourceStorageModeShared];
                CHECK(pos && uv);
                capture.position=static_cast<const uint8_t *>(pos.contents)+16;
                capture.uv=static_cast<const uint8_t *>(uv.contents)+8;
                td.storageMode=mode==xMetalRenderModeGmemCompressed?MTLStorageModePrivate:MTLStorageModeShared;
                td.allowGPUOptimizedContents=td.storageMode==MTLStorageModePrivate;
                pass.executionMode=mode;
                pass.colorTexture=[d newTextureWithDescriptor:td];
                for (unsigned t=0;t<3;++t) @autoreleasepool {
                    capture.state.clear();
                    auto cmd=[queue commandBuffer];
                    auto e=[cmd renderCommandEncoderWithDescriptor:pass];
                    CHECK(e);
                    [e setRenderPipelineState:p];
                    [e setVertexBuffer:pos offset:t==1?20:16 atIndex:0];
                    [e setVertexBuffer:uv offset:t==2?12:8 atIndex:1];
                    alignas(16) uint8_t uniforms[144]{};
                    if (bytes) [e setFragmentBytes:uniforms length:bytes atIndex:0];
                    if (capture.slots) [e setFragmentTexture:mono atIndex:0];
                    if (capture.slots>1) [e setFragmentTexture:normal atIndex:1];
                    [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:first vertexCount:4];
                    [e endEncoding];
                    auto before=trace->snapshot().submissions;
                    [cmd commit];
                    [cmd waitUntilCompleted];
                    if (t) CHECK(cmd.status==MTLCommandBufferStatusError && !cmd.submittedFence &&
                                 trace->snapshot().submissions==before);
                    else {
                        if (cmd.error) NSLog(@"%@ %@",vertex,cmd.error);
                        CHECK(cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence &&
                              trace->snapshot().submissions==before+1 && capture.draws==before+1);
                    }
                }
            }
        }
        CHECK(capture.draws==48 && live.count==8);
        if (argc==4) {
            auto hits=lib.catalog->graphicsCacheHits();
            std::printf("MonogramPoster %s %llu/6 stage hits\n",argv[3],hits);
            CHECK(hits==(!std::strcmp(argv[3],"warm")?6:0));
        }
        std::puts("PASS host MonogramPoster 8 PSOs, 48 dual-stream draws, 96 rejected bindings");
    }
}
