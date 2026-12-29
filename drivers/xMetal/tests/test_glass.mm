// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalRender.h"
#import "../System/LibraryFiles.h"
#include "../NativeTransformed.hpp"
#include "../RecordedWork.hpp"
#include "../NativePrograms.hpp"
#include "TimelineChannel.hpp"
#include <thread>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
namespace air=xmetal::air;
@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalRenderPipelineState (Testing)
- (BOOL)pinPrograms:(BorrowedResources::Programs &)programs;
- (LiveProgram)controlVariant:(const CapturedData (&)[31])bytes;
@end
@interface xMetalLibrary (Testing)
- (const air::Library *)catalog;
@end

namespace {
struct ControlBlock final : InlineData {
    uint8_t value[28];
    explicit ControlBlock(const uint8_t *p) : InlineData(value,sizeof(value)) {
        std::memcpy(value,p,sizeof(value));
    }
};

struct Capture {
    const air::Shader *shader=nullptr;
    unsigned draws=0, ranges=0, bytes=0, largest=0, baseInstructions=0, foldedInstructions=0;
    alignas(16) uint8_t data[10][512]{};

    void verify(HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib)
    {
        const auto &b=shader->binary();
        auto &code=host.program(ib,0xa982);
        CHECK(code.bytes>=b.code_bytes && !std::memcmp(code.data,b.code,b.code_bytes));
        largest=std::max(largest,unsigned(b.code_bytes));
        const auto *p=reinterpret_cast<const uint32_t *>(host.translate(ib.iova,ib.bytes,1));
        unsigned found=0;
        bool sampler=false;
        const size_t start = (ib.bytes / 4 >= sm8850gpu::context::prefixWords &&
            !std::memcmp(p, sm8850gpu::context::prefix.data(), sm8850gpu::context::commonWords * 4))
            ? sm8850gpu::context::prefixWords : 0u;
        for (size_t i=start;i<ib.bytes/4;) {
            const auto h=p[i++];
            const unsigned type=h>>28, n=h&(type==4?127:16383);
            CHECK((type==4 || type==7) && i+n<=ib.bytes/4);
            if (type==4 && ((h>>8)&0x3ffff)==0xa9e0) {
                CHECK(n==2);
                auto addr=p[i]|(uint64_t(p[i+1])<<32);
                const auto *s=reinterpret_cast<const uint32_t *>(host.translate(addr,16,1));
                CHECK(s[0]==0x1255 && s[1]==(1u<<29) && !s[2] && !s[3]);
                sampler=true;
            } else if (type==7 && ((h>>16)&127)==0x34 && n>3 && ((p[i]>>18)&15)==12) {
                CHECK(found<b.uniform_range_count);
                const auto &u=b.uniform_ranges[found++];
                const auto &arg=shader->interpolated().buffers.at(u.slot);
                CHECK((p[i]&0x3fff)*16==u.constant_offset && (p[i]>>22)*16==u.constant_bytes &&
                      (n-3)*4==u.constant_bytes && u.source_offset+u.source_bytes<=arg.bytes);
                const auto *payload=reinterpret_cast<const uint8_t *>(p+i+3);
                CHECK(!std::memcmp(payload,data[arg.index]+u.source_offset,u.source_bytes));
                for (auto j=u.source_bytes;j<u.constant_bytes;++j) CHECK(!payload[j]);
                bytes+=u.source_bytes;
            }
            i+=n;
        }
        CHECK(sampler && found && found==b.uniform_range_count);
        ranges+=found;
        ++draws;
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
        trace->inspect=[&](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib){capture.verify(host,ib);};
        trace->allow(50);
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto d=[[xMetalDevice alloc] initWithSession:std::move(session)];
        NSError *error=nil;
        auto lib=[d newLibraryWithFile:[NSString stringWithUTF8String:argv[1]] error:&error];
        CHECK(lib && !error);
        if (argc==4) CHECK(const_cast<air::Library *>(lib.catalog)->enableGraphicsCache(argv[2]));
        auto queue=[d newCommandQueue];
        auto vertices=[d newBufferWithLength:128 options:MTLResourceStorageModeShared];
        auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                               width:256 height:256 mipmapped:NO];
        desc.storageMode=MTLStorageModeShared;
        desc.usage=MTLTextureUsageShaderRead;
        auto source=[d newTextureWithDescriptor:desc];
        desc.usage=MTLTextureUsageRenderTarget;
        auto pass=[xMetalRenderPassDescriptor new];
        pass.colorTexture=[d newTextureWithDescriptor:desc];
        pass.loadAction=MTLLoadActionLoad;
        pass.storeAction=MTLStoreActionStore;
        CHECK(queue && vertices && source && pass.colorTexture);
        auto pd=[MTLRenderPipelineDescriptor new];
        pd.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
        auto vd=[MTLVertexDescriptor vertexDescriptor];
        for (unsigned i=0;i<3;++i) {
            vd.attributes[i].bufferIndex=0;
            vd.attributes[i].offset=i?8*(i+1):0;
            vd.attributes[i].format=i?MTLVertexFormatFloat2:MTLVertexFormatFloat4;
        }
        vd.layouts[0].stride=32;
        pd.vertexDescriptor=vd;
        auto live=[NSMutableArray<xMetalRenderPipelineState *> array];
        for (NSString *suffix in @[@"lpf",@"lph"]) {
            auto vs=[lib newFunctionWithName:[@"sdf_filter_vert_" stringByAppendingString:suffix]];
            const bool half=[suffix isEqualToString:@"lph"];
            for (NSString *kind in @[@"minimal",@"e",@"r",@"re",@"c",@"ce",@"cr",@"all",@"foreground"])
            @autoreleasepool {
                const bool back=![kind isEqualToString:@"foreground"];
                NSString *name=back?[NSString stringWithFormat:@"glass_background_sdf_%@_%@",kind,suffix]:
                                    [@"glass_foreground_sdf_" stringByAppendingString:suffix];
                auto fs=[lib newFunctionWithName:name];
                CHECK(vs && fs);
                auto state=[d newRenderPipelineStateWithDescriptor:pd vertexFunction:vs fragmentFunction:fs error:&error];
                if (!state) NSLog(@"%@ %@",name,error);
                CHECK(state && !error);
                [live addObject:state];
                BorrowedResources::Programs stages;
                CHECK([state pinPrograms:stages] && stages.size()==2 &&
                      stages[0]->directGraphics && stages[1]->directGraphics);
                capture.shader=stages[1]->primary.get();
                const auto &l=capture.shader->interpolated();
                CHECK(l.sampled() && l.textureIndex==3 && l.inlineSampler.mipLinear && l.derivatives &&
                      l.computedLevel==back && capture.shader->binary().has_kill==back &&
                      l.buffers.size()==(back?3u:2u) && l.buffers[0].index==1 &&
                      l.buffers[0].bytes==(back?(half?288u:368u):128u) &&
                      l.buffers.back().index==6 && l.buffers.back().bytes==(half?2u:4u));
                if (back) CHECK(l.buffers[1].index==9 && l.buffers[1].bytes==28);
                for (auto u:l.buffers) for (unsigned i=0;i<u.bytes;++i)
                    capture.data[u.index][i]=uint8_t(37*u.index+13*i+live.count);
                const auto &mask=stages[1]->controls;
                const bool chroma=[kind isEqualToString:@"all"] || [kind hasPrefix:@"c"];
                CHECK(mask.size()==(back?(chroma?4u:1u):0u));
                constexpr unsigned controls[]={20,21,22,24};
                for (size_t i=0;i<mask.size();++i) {
                    const auto k=mask[i];
                    CHECK(k.index==9 && k.offset==controls[i]);
                    capture.data[9][k.offset]=0;
                }
                for (int mode=-1;mode<=(back?2:0);++mode) @autoreleasepool {
                    if (mode>0) {
                        capture.data[9][20]=mode-1;
                        CapturedData bytes[31]{};
                        bytes[9]=std::make_shared<ControlBlock>(capture.data[9]);
                        using namespace std::chrono;
                        auto deadline=steady_clock::now()+seconds(5);
                        LiveProgram variant;
                        while (!(variant=[state controlVariant:bytes]) && steady_clock::now()<deadline)
                            std::this_thread::sleep_for(milliseconds(1));
                        CHECK(variant && variant->directGraphics && variant->primary);
                        const auto &b=variant->primary->binary(), &a=capture.shader->binary();
                        CHECK(a.code_bytes!=b.code_bytes || std::memcmp(a.code,b.code,a.code_bytes));
                        capture.baseInstructions+=stages[1]->primary->binary().instruction_count;
                        capture.foldedInstructions+=b.instruction_count;
                        capture.shader=variant->primary.get();
                    }
                    auto cmd=[queue commandBuffer];
                    auto e=[cmd renderCommandEncoderWithDescriptor:pass];
                    CHECK(e);
                    [e setRenderPipelineState:state];
                    [e setVertexBuffer:vertices offset:0 atIndex:0];
                    [e setVertexBytes:capture.data[0] length:64 atIndex:2];
                    [e setVertexBytes:capture.data[0] length:16 atIndex:3];
                    [e setFragmentTexture:source atIndex:3];
                    for (auto u:l.buffers) {
                        uint8_t tmp[512];
                        std::memcpy(tmp,capture.data[u.index],u.bytes);
                        [e setFragmentBytes:tmp length:u.bytes-(mode<0 && u.index==1) atIndex:u.index];
                        std::memset(tmp,0,sizeof(tmp));
                    }
                    [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                    [e endEncoding];
                    auto before=trace->snapshot().submissions;
                    [cmd commit];
                    [cmd waitUntilCompleted];
                    if (mode<0) CHECK(cmd.status==MTLCommandBufferStatusError && !cmd.submittedFence &&
                                       trace->snapshot().submissions==before);
                    else {
                        if (cmd.error) NSLog(@"%@ %@",name,cmd.error);
                        CHECK(cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence &&
                              trace->snapshot().submissions==before+1 && capture.draws==before+1);
                    }
                }
            }
        }
        CHECK(capture.draws==50 && capture.largest>16384 && live.count==18);
        if (argc==4) {
            auto hits=lib.catalog->graphicsCacheHits();
            std::printf("QuartzCore glass %s %llu/52 stage hits\n",argv[3],hits);
            CHECK(hits==(!std::strcmp(argv[3],"warm")?52:0));
        }
        std::printf("PASS host QuartzCore glass 18 PSOs, 32 folded draws, 18 short bindings rejected, %u ranges, "
                    "%u UBO bytes, largest FS %u bytes, static IR3 instructions %u -> %u\n",
                    capture.ranges,capture.bytes,capture.largest,capture.baseInstructions,capture.foldedInstructions);
    }
}
