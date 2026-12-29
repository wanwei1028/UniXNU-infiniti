// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalRender.h"
#import "../System/LibraryFiles.h"
#include "../NativeTransformed.hpp"
#include "../RecordedWork.hpp"
#include "../NativePrograms.hpp"
#include "TimelineChannel.hpp"

using namespace xmetal::driver;
using namespace xmetal::driver::test;
namespace air=xmetal::air;
@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalRenderPipelineState (Testing)
- (BOOL)pinPrograms:(BorrowedResources::Programs &)programs;
@end
@interface xMetalLibrary (Testing)
- (const air::Library *)catalog;
@end

namespace {
struct Capture {
    unsigned draws=0, slots=0, varying=0;
    bool repeated=false, glassLayout=false;
    uint64_t rampAddress=0;
    void inspect(HostChannel &host,uint64_t address,size_t words,bool nested=false) {
        CHECK(words && words<=0xfffff);
        auto *p=reinterpret_cast<const uint32_t *>(host.translate(address,words*4,1));
        uint64_t sampler=0,texture=0;
        bool linked=false;
        unsigned loads=0, fetches=0, offsets=0;
        const unsigned start = (!nested && words >= sm8850gpu::context::prefixWords &&
            !std::memcmp(p, sm8850gpu::context::prefix.data(), sm8850gpu::context::commonWords * 4))
            ? unsigned(sm8850gpu::context::prefixWords) : 0u;
        for (unsigned i=start;i<words;) {
            auto h=p[i++];
            const unsigned type=h>>28,n=h&(type==4?127:16383);
            CHECK((type==4 || type==7) && i+n<=words);
            if (type==4) {
                auto reg=(h>>8)&0x3ffff;
                if (glassLayout && reg==0xa000) CHECK(n==1 && p[i]==0x303);
                if (glassLayout && reg>=0xa010 && reg<0xa030 && !(reg&3)) {
                    CHECK(reg==0xa010+4*fetches && n==4 && p[i+3]==48);
                    ++fetches;
                }
                if (glassLayout && reg>=0xa090 && reg<0xa0a0) {
                    CHECK(reg==0xa090+2*offsets && n==2);
                    CHECK(((p[i]>>5)&4095)==(offsets?8*(offsets+1):0));
                    ++offsets;
                }
                if (reg==0xa803) {
                    CHECK(n==1 && (p[i]&255)==varying);
                    linked=true;
                }
                if (reg==0xab04) CHECK(p[i]==(0x100|(slots<<9)|(slots<<17)));
                if (reg==0xa9a7) CHECK(p[i]==slots);
                if (reg==0xa9e0 || reg==0xa9e4) {
                    CHECK(n==2);
                    (reg==0xa9e0?sampler:texture)=p[i]|(uint64_t(p[i+1])<<32);
                }
            } else if (((h>>16)&127)==0x3f) {
                CHECK(!nested && n==3);
                return inspect(host,p[i]|(uint64_t(p[i+1])<<32),p[i+2],true);
            } else if (((h>>16)&127)==0x34 && n==3 && ((p[i]>>18)&15)==4) {
                CHECK((p[i]>>22)==slots && (p[i+1]|(uint64_t(p[i+2])<<32))==
                      ((p[i]&(1u<<14))?texture:sampler));
                ++loads;
            }
            i+=n;
        }
        CHECK(!glassLayout || (fetches==3 && offsets==3));
        CHECK(linked && loads==2 && texture && sampler==texture+slots*64);
        auto *t=reinterpret_cast<const uint32_t *>(host.translate(texture,80*slots,1));
        for (unsigned i=0;i<slots;++i) {
            const auto *entry=t+16*i;
            if (rampAddress && i==1) {
                CHECK((entry[0]|(uint64_t(entry[1]&0x1ffff)<<32))==rampAddress);
                CHECK(entry[2]==(256|(1u<<15)) && (entry[3]&255)==0x62 && !entry[4]);
                CHECK((entry[6]&0xffffff)==2048*8 && entry[7]==2);
                CHECK(host.translate(rampAddress,2048,3));
            } else {
                CHECK((entry[2]&0x7fff)==64+(repeated?0:16*i) && (entry[2]>>15)==64);
                CHECK((entry[3]&255)==0x30 && (i==0 || repeated==(entry[0]==t[0])));
            }
            CHECK(t[16*slots+4*i]!=0 && !t[16*slots+4*i+3]);
        }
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
        trace->inspect=[&](HostChannel &h,const NativeAdrenoAbiSubmitBuffer &ib){capture.inspect(h,ib.iova,ib.bytes/4);};
        trace->allow(70);
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto d=[[xMetalDevice alloc] initWithSession:std::move(session)];
        NSError *error=nil;
        auto lib=[d newLibraryWithFile:[NSString stringWithUTF8String:argv[1]] error:&error];
        CHECK(lib && !error);
        if (argc==4) CHECK(const_cast<air::Library *>(lib.catalog)->enableGraphicsCache(argv[2]));
        auto queue=[d newCommandQueue];
        auto storage=[d newBufferWithLength:4096 options:MTLResourceStorageModeShared];
        auto sampler=[d newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
        auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                               width:64 height:64 mipmapped:NO];
        desc.storageMode=MTLStorageModeShared;
        desc.usage=MTLTextureUsageRenderTarget;
        auto target=[d newTextureWithDescriptor:desc], second=[d newTextureWithDescriptor:desc];
        desc.pixelFormat=MTLPixelFormatRGBA16Float;
        auto glassTarget=[d newTextureWithDescriptor:desc];
        desc.pixelFormat=MTLPixelFormatRGBA8Unorm;
        desc.usage=MTLTextureUsageShaderRead;
        xMetalTexture *sources[3]{};
        for (unsigned i=0;i<3;++i) {
            desc.width=64+16*i;
            sources[i]=[d newTextureWithDescriptor:desc];
            CHECK(sources[i]);
        }
        CHECK(target && second && glassTarget && sampler && storage && queue);
        auto live=[NSMutableArray<xMetalRenderPipelineState *> array];
        for (NSString *suffix in @[@"lpf",@"lph"])
        for (NSString *stem in @[@"variable_blur_frag",@"displacement_map",@"chromatic_aberration_map",
            @"glass_background_minimal",@"glass_background_e",@"glass_background_r",@"glass_background_re",
            @"glass_background_c",@"glass_background_ce",@"glass_background_cr",@"glass_background_all",
            @"glass_foreground",@"radial_shading_frag",@"radial_complex_shading_frag",@"conic_shading_frag",
            @"apply_apl_dimming",@"home_affordance_base"]) @autoreleasepool {
            bool mrt=[stem containsString:@"shading"];
            bool stdVS=mrt || [stem hasPrefix:@"apply_"] || [stem hasPrefix:@"home_"];
            auto vs=[lib newFunctionWithName:[(stdVS?@"std_vert1_":@"variable_blur_vert_") stringByAppendingString:suffix]];
            auto name=[NSString stringWithFormat:@"%@_%@",stem,suffix];
            auto fs=[lib newFunctionWithName:name];
            auto pd=[MTLRenderPipelineDescriptor new];
            capture.glassLayout=[stem isEqualToString:@"glass_background_cr"];
            auto color=capture.glassLayout?glassTarget:target;
            pd.colorAttachments[0].pixelFormat=color.pixelFormat;
            if (capture.glassLayout) {
                auto a=pd.colorAttachments[0];
                a.blendingEnabled=YES;
                a.destinationRGBBlendFactor=a.destinationAlphaBlendFactor=MTLBlendFactorOneMinusSourceAlpha;
            }
            if (mrt) pd.colorAttachments[1].pixelFormat=MTLPixelFormatRGBA8Unorm;
            auto vd=[MTLVertexDescriptor vertexDescriptor];
            const unsigned binding=capture.glassLayout?1:30;
            for (unsigned i=0;i<3;++i) {
                auto a=vd.attributes[stdVS && i==2?3:i];
                a.bufferIndex=binding;
                a.offset=i?8*(i+1):0;
                a.format=!i || (stdVS && i==2)?MTLVertexFormatFloat4:MTLVertexFormatFloat2;
            }
            vd.layouts[binding].stride=capture.glassLayout?48:stdVS?40:32;
            if (capture.glassLayout) {
                vd.attributes[3].format=MTLVertexFormatHalf4;
                vd.attributes[3].offset=32;
                vd.attributes[3].bufferIndex=binding;
                MTLVertexDescriptor *bad=[vd copy];
                bad.attributes[2]=[MTLVertexAttributeDescriptor new];
                pd.vertexDescriptor=bad;
                CHECK(![d newRenderPipelineStateWithDescriptor:pd vertexFunction:vs fragmentFunction:fs error:&error]);
                CHECK(error);
                error=nil;
            }
            pd.vertexDescriptor=vd;
            auto p=[d newRenderPipelineStateWithDescriptor:pd vertexFunction:vs fragmentFunction:fs error:&error];
            if (!p) NSLog(@"%@ %@",name,error);
            CHECK(p && !error);
            [live addObject:p];
            BorrowedResources::Programs stages;
            CHECK([p pinPrograms:stages] && stages.size()==2 && stages[0]->directGraphics && stages[1]->directGraphics);
            auto &l=stages[1]->primary->interpolated();
            capture.varying=stages[0]->primary->binary().outputs[stdVS && !mrt?2:1].reg;
            capture.slots=[stem isEqualToString:@"variable_blur_frag"]?3:2;
            CHECK(l.sampleCount()==capture.slots && l.sample(0).textureIndex==3 &&
                  l.sample(1).textureIndex==((mrt || [stem hasPrefix:@"apply_"])?9u:4u));
            if (capture.slots==3) CHECK(l.sample(2).textureIndex==9);
            auto pass=[xMetalRenderPassDescriptor new];
            pass.colorTexture=color;
            pass.secondaryColorTexture=mrt?second:nil;
            pass.loadAction=pass.secondaryLoadAction=MTLLoadActionLoad;
            pass.storeAction=pass.secondaryStoreAction=MTLStoreActionStore;
            const bool dimming=[stem isEqualToString:@"apply_apl_dimming"];
            for (int mode=-2;mode<=(dimming?2:1);++mode) @autoreleasepool {
                auto cmd=[queue commandBuffer];
                auto e=[cmd renderCommandEncoderWithDescriptor:pass];
                CHECK(e);
                [e setRenderPipelineState:p];
                [e setVertexBuffer:storage offset:0 atIndex:binding];
                for (auto u:stages[0]->primary->interpolated().buffers)
                    [e setVertexBytes:storage.contents length:u.bytes atIndex:u.index];
                for (auto u:l.buffers) [e setFragmentBuffer:storage offset:512 atIndex:u.index];
                capture.repeated=mode==1;
                capture.rampAddress=0;
                for (unsigned i=0;i<capture.slots;++i) {
                    auto slot=l.sample(i);
                    if (i==1 && mode==-2) continue;
                    auto source=i==1 && mode==-1?color:sources[capture.repeated?0:i];
                    if (i==1 && mode==2) {
                        // QuartzCore creates a one-row sample view inside a 4 KiB buffer.
                        auto b=[d newBufferWithLength:4096 options:MTLResourceStorageModeShared];
                        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                   width:256 height:1 mipmapped:NO];
                        td.storageMode=MTLStorageModeShared;
                        td.usage=MTLTextureUsageShaderRead;
                        const NSUInteger offset=[suffix isEqualToString:@"lpf"]?0:2048;
                        source=[b newLinearTextureWithDescriptor:td offset:offset bytesPerRow:2048 bytesPerImage:2048];
                        CHECK(source && source.buffer==b && source.bufferOffset==offset && b.allocatedSize==4096);
                        capture.rampAddress=b.gpuAddress+offset;
                    }
                    [e setFragmentTexture:source atIndex:slot.textureIndex];
                    if (!slot.inlineSampler.enabled) [e setFragmentSamplerState:sampler atIndex:slot.samplerIndex];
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
        CHECK(capture.draws==70 && live.count==34);
        if (argc==4) {
            auto hits=lib.catalog->graphicsCacheHits();
            std::printf("QuartzCore multitexture %s %llu/38 stage hits\n",argv[3],hits);
            CHECK(hits==(!std::strcmp(argv[3],"warm")?38:0));
        }
        std::puts("PASS host QuartzCore 34 multi-texture PSOs, 70 draws including two 4 KiB ramps, 68 rejected bindings");
    }
}
