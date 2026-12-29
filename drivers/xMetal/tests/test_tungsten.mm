// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalRender.h"
#import "../RecordedWork.hpp"
#import "../System/LibraryFiles.h"
#include "TimelineChannel.hpp"
#include "IB2Oracle.hpp"
#include "xMetalAir.hpp"

using namespace xmetal::driver;
using namespace xmetal::driver::test;

@interface xMetalDevice (TungstenTests)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalRenderPipelineState (TungstenTests)
- (const xmetal::air::Shader *)vertex;
- (const xmetal::air::Shader *)fragment;
@end

#include <map>

namespace {
struct Trace {
    std::array<uint64_t,5> buffers{};
    std::vector<uint64_t> textures;
    std::map<uint32_t,uint32_t> regs;
    unsigned draws=0;
    void inspect(HostChannel &host,uint64_t base,unsigned words,unsigned level=0) {
        CHECK(level<3 && words && words<=0xfffff);
        if (!level) regs.clear();
        auto data=reinterpret_cast<const uint32_t *>(host.translate(base,4*words,1));
        auto va=[&](unsigned key){return regs.at(key)|(uint64_t(regs.at(key+1))<<32);};
        CHECK(ib2_test::walk(data,words,[&](size_t,bool reg,unsigned op,const uint32_t *p,unsigned n) {
            if (reg) {
                for (unsigned i=0;i<n;++i) regs[op+i]=p[i];
            } else if (op==0x3f) {
                CHECK(n==3);
                inspect(host,ib2_test::address(p),p[2],level+1);
            } else if (op==0x38) {
                CHECK(n==3 && p[1]==1 && p[2]==3);
                auto verify=[&](bool vertex,const auto &expected) {
                    const auto config=regs.at(vertex ? 0xa823 : 0xab04);
                    CHECK(!(config&3) && ((config>>9)&255)==expected.size() &&
                          ((config>>17)&31)==expected.size() && regs.at(vertex ? 0xa822 : 0xa9a7)==expected.size());
                    auto start=va(vertex ? 0xa8a8 : 0xa9e4);
                    CHECK(va(vertex ? 0xa8a0 : 0xa9e0)==start+expected.size()*64);
                    auto *d=reinterpret_cast<const uint32_t *>(host.translate(start,expected.size()*64,1));
                    for (auto gpu:expected) {
                        CHECK(gpu && gpu==(d[0]|(uint64_t(d[1]&0x1ffffu)<<32)));
                        d+=16;
                    }
                };
                verify(true,buffers);
                verify(false,textures);
                ++draws;
            }
            return true;
        }));
    }
};
}

int main(int argc,char **argv)
{
    if (argc!=2) return 2;
    @autoreleasepool {
        auto channel=std::make_unique<TimelineChannel>();
        auto *trace=channel.get();
        trace->host.device.va_size=128u<<20;
        Trace packets;
        trace->inspect=[&](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
            CHECK(!(ib.bytes%4));
            packets.inspect(host,ib.iova,ib.bytes/4);
        };
        trace->allow(32);
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto d=[[xMetalDevice alloc] initWithSession:std::move(session)];
        NSError *error=nil;
        auto lib=[d newLibraryWithFile:@(argv[1]) error:&error];
        if (error) NSLog(@"%@",error);
        CHECK(lib && !error);
        auto queue=[d newCommandQueue];
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                               width:128 height:64 mipmapped:NO];
        td.storageMode=MTLStorageModeShared;
        td.usage=MTLTextureUsageShaderRead;
        auto source=[d newTextureWithDescriptor:td];
        auto sampler=[d newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
        td.usage=MTLTextureUsageRenderTarget;
        auto target=[d newTextureWithDescriptor:td];
        td.pixelFormat=MTLPixelFormatDepth32Float_Stencil8;
        td.storageMode=MTLStorageModePrivate;
        auto depth=[d newTextureWithDescriptor:td];
        auto lutDesc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                    width:8 height:8 mipmapped:NO];
        lutDesc.textureType=MTLTextureType3D;
        lutDesc.depth=8;
        lutDesc.storageMode=MTLStorageModeShared;
        lutDesc.usage=MTLTextureUsageShaderRead;
        auto lut=[d newTextureWithDescriptor:lutDesc];
        CHECK(source && sampler && target && depth && lut);
        uint64_t last=0;
        // Bits 20, 22, 26, 28 are the four vertex predicates in this
        // system library. Other constants exercise compiled fragment paths,
        // including a live by-value array of 3D textures at Metal slots 11-13.
        constexpr unsigned valid=20;
        for (unsigned n=0;n<valid+6;++n) @autoreleasepool {
            auto c=[xMetalFunctionConstantValues new];
            uint32_t flags[9]={(n&1)<<20 | (n&2)<<21 | (n&4)<<24 | (n&8)<<25};
            if (n==16) flags[6]=1;
            if (n==17) flags[8]=1;
            if (n==18) flags[0]|=1u<<21;
            const bool volume=n==19 || n==valid+5;
            if (volume) flags[7]=1;
            [c setConstantValue:flags type:MTLDataTypeInt atIndex:0];
            auto v=[lib newFunctionWithName:@"vertex_main" constantValues:c error:&error];
            if (error) NSLog(@"%@",error);
            CHECK(v && !error);
            [c setConstantValues:flags type:MTLDataTypeInt withRange:NSMakeRange(0,9)];
            auto f=[lib newFunctionWithName:@"fragment_main" constantValues:c error:&error];
            if (error) NSLog(@"%@",error);
            CHECK(f && !error);
            auto pd=[MTLRenderPipelineDescriptor new];
            pd.colorAttachments[0].pixelFormat=MTLPixelFormatBGRA8Unorm;
            pd.depthAttachmentPixelFormat=pd.stencilAttachmentPixelFormat=MTLPixelFormatDepth32Float_Stencil8;
            auto state=[d newRenderPipelineStateWithDescriptor:pd vertexFunction:v fragmentFunction:f error:&error];
            if (error) NSLog(@"%@",error);
            CHECK(state && !error);
            const auto &vs=state.vertex->interpolated();
            CHECK(vs.lookupIndex==2 && vs.byteBufferIndex==3 && vs.extraReadCount()==3 &&
                  vs.lookupCount()==5 && vs.validLookup());
            for (unsigned i=0;i<3;++i) CHECK(vs.extraReads[i].index==4+i);
            const auto &fs=state.fragment->interpolated();
            if (volume) CHECK(fs.sampleCount()==2 && fs.sample(1).textureIndex==11 &&
                              fs.sample(1).shape==xmetal::air::InterpolatedLayout::Sample::volume);
            packets.textures.clear();
            auto pass=[xMetalRenderPassDescriptor new];
            pass.colorTexture=target;
            pass.loadAction=MTLLoadActionClear;
            pass.storeAction=MTLStoreActionStore;
            pass.depthTexture=pass.stencilTexture=depth;
            pass.depthLoadAction=pass.stencilLoadAction=MTLLoadActionClear;
            pass.depthStoreAction=pass.stencilStoreAction=MTLStoreActionStore;
            auto cmd=[queue commandBuffer];
            auto enc=[cmd renderCommandEncoderWithDescriptor:pass];
            CHECK(enc);
            [enc setRenderPipelineState:state];
            for (unsigned i=0;i<7;++i) {
                if (n>=valid && n<valid+5 && i==n-valid+2) continue;
                auto b=[d newBufferWithLength:4096 options:MTLResourceStorageModeShared];
                CHECK(b);
                const unsigned offset=16*i;
                if (i>=2) packets.buffers[i-2]=b.gpuAddress+offset;
                [enc setVertexBuffer:b offset:offset atIndex:i];
            }
            alignas(16) uint8_t data[4096]{};
            for (auto b:fs.buffers) {
                CHECK(b.bytes<=sizeof(data));
                [enc setFragmentBytes:data length:b.bytes atIndex:b.index];
            }
            for (unsigned i=0;i<fs.sampleCount();++i) {
                auto s=fs.sample(i);
                auto tex=s.shape ? lut : source;
                packets.textures.push_back([(xMetalTexture *)tex backing]->gpuAddress());
                [enc setFragmentTexture:tex atIndex:s.textureIndex+unsigned(s.shape && n==valid+5)];
                if (!s.inlineSampler.enabled) [enc setFragmentSamplerState:sampler atIndex:s.samplerIndex];
            }
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            if (n>=valid) {
                CHECK(cmd.status==MTLCommandBufferStatusError && cmd.error);
                continue;
            }
            if (cmd.error) NSLog(@"%@",cmd.error);
            CHECK(cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence>last);
            last=cmd.submittedFence;
        }
        CHECK(trace->snapshot().submissions==valid && packets.draws==valid);
        std::printf("PASS Tungsten vertex_main + fragment_main, 16 flags, 20 draws, 6 rejects, 5 dynamic buffers, BGRA8 and D32S8\n");
    }
}
