// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalRender.h"
#import "../System/LibraryFiles.h"
#import "../RecordedWork.hpp"
#include "../OwnedSurface.hpp"
#include "xMetalAir.hpp"
#include "TimelineChannel.hpp"
#include "IB2Oracle.hpp"

using namespace xmetal::driver;
using namespace xmetal::driver::test;

@interface xMetalDevice (StorageDrawTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalLibrary (StorageDrawTest)
- (const xmetal::air::Library *)catalog;
@end
@interface xMetalRenderPipelineState (StorageDrawTest)
- (const xmetal::air::Shader *)fragment;
@end

namespace {
constexpr unsigned width=77,height=26;
constexpr auto format=MTLPixelFormatRGBA16Float;
constexpr float vertices[4][12]={
    {-1, 1,0,1,width,0}, {1, 1,0,1,0,0},
    {-1,-1,0,1,width,height}, {1,-1,0,1,0,height}
};

MTLRenderPipelineDescriptor *pipeline()
{
    auto p=[MTLRenderPipelineDescriptor new];
    auto vd=[MTLVertexDescriptor vertexDescriptor];
    for (unsigned i=0;i<4;++i) {
        auto a=vd.attributes[i];
        a.bufferIndex=1;
        a.offset=i ? (i+1)*8 : 0;
        a.format=!i ? MTLVertexFormatFloat4 : i!=3 ? MTLVertexFormatFloat2 : MTLVertexFormatHalf4;
    }
    vd.layouts[1].stride=sizeof(vertices[0]);
    p.vertexDescriptor=vd;
    p.colorAttachments[0].pixelFormat=format;
    return p;
}

MTLTextureDescriptor *texture(MTLTextureUsage usage)
{
    auto t=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
    t.storageMode=MTLStorageModeShared;
    t.usage=usage;
    return t;
}

template<class Encoder,class Buffer>
void bindVertices(Encoder e,Buffer b)
{
    constexpr float identity[]={1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1};
    constexpr float uv[]={1,1,0,0};
    [e setVertexBuffer:b offset:0 atIndex:1];
    [e setVertexBytes:identity length:sizeof(identity) atIndex:2];
    [e setVertexBytes:uv length:sizeof(uv) atIndex:3];
}

void reference(NSString *path)
{
    auto d=MTLCreateSystemDefaultDevice();
    auto q=[d newCommandQueue];
    auto lib=[d newLibraryWithURL:[NSURL fileURLWithPath:path] error:nullptr];
    auto b=[d newBufferWithBytes:vertices length:sizeof(vertices) options:MTLResourceStorageModeShared];
    auto src=[d newTextureWithDescriptor:texture(MTLTextureUsageRenderTarget)];
    auto dst=[d newTextureWithDescriptor:texture(MTLTextureUsageShaderWrite)];
    CHECK(q && lib && b && src && dst);
    const auto region=MTLRegionMake2D(0,0,width,height);
    std::array<uint64_t,width*height> input{},pixels{};
    for (unsigned i=0;i<input.size();++i) input[i]=UINT64_C(0x3c00340038002000)+i;
    for (NSString *suffix in @[@"lpf",@"lph"]) {
        auto p=pipeline();
        p.vertexFunction=[lib newFunctionWithName:[@"std_vert1_" stringByAppendingString:suffix]];
        p.fragmentFunction=[lib newFunctionWithName:[@"inplace_copy_" stringByAppendingString:suffix]];
        NSError *error=nil;
        auto state=[d newRenderPipelineStateWithDescriptor:p error:&error];
        if (!state) NSLog(@"%@ %@",suffix,error);
        CHECK(state);
        pixels.fill(0);
        [src replaceRegion:region mipmapLevel:0 withBytes:input.data() bytesPerRow:width*8];
        [dst replaceRegion:region mipmapLevel:0 withBytes:pixels.data() bytesPerRow:width*8];
        auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture=src;
        pass.colorAttachments[0].loadAction=MTLLoadActionLoad;
        pass.colorAttachments[0].storeAction=MTLStoreActionStore;
        auto cmd=[q commandBuffer];
        auto e=[cmd renderCommandEncoderWithDescriptor:pass];
        [e setRenderPipelineState:state];
        bindVertices(e,b);
        [e setFragmentTexture:dst atIndex:3];
        [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [e endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(cmd.status==MTLCommandBufferStatusCompleted && !cmd.error);
        [src getBytes:pixels.data() bytesPerRow:width*8 fromRegion:region mipmapLevel:0];
        CHECK(pixels==input);
        [dst getBytes:pixels.data() bytesPerRow:width*8 fromRegion:region mipmapLevel:0];
        for (unsigned y=0;y<height;++y) for (unsigned x=0;x<width;++x)
            CHECK(pixels[y*width+x]==input[y*width+width-1-x]);
        printf("PASS %s inplace_copy_%s %zu mirrored pixels, RT0 preserved\n",d.name.UTF8String,suffix.UTF8String,input.size());
    }
}

struct Capture {
    std::map<unsigned,uint32_t> regs;
    struct Binding { uint64_t source,destination,w,h,srcPitch,dstPitch; unsigned srcFormat; };
    std::deque<Binding> expected;
    uint64_t loaded=0;
    unsigned draws=0;

    void expect(xMetalTexture *src,xMetalTexture *dst)
    {
        expected.push_back({src.backing->gpuAddress(),dst.backing->gpuAddress(),src.width,src.height,
                            src.bytesPerRow,dst.bytesPerRow,src.pixelFormat==format?98u:48u});
    }

    void inspect(HostChannel &host,uint64_t va,unsigned words,unsigned depth=0)
    {
        CHECK(depth<3 && words && words<=0xfffff);
        auto data=reinterpret_cast<const uint32_t *>(host.translate(va,4*words,1));
        CHECK(ib2_test::walk(data,words,[&](size_t,bool reg,unsigned op,const uint32_t *p,unsigned n) {
            if (reg) {
                for (unsigned i=0;i<n;++i) regs[op+i]=p[i];
            } else if (op==0x3f) {
                CHECK(n==3);
                inspect(host,ib2_test::address(p),p[2],depth+1);
            } else if (op==0x36 && n==3 && p[0]==((2u<<16)|(14u<<18)|(1u<<22))) {
                loaded=ib2_test::address(p+1);
            } else if (op==0x38) {
                CHECK(!expected.empty());
                const auto binding=expected.front();
                expected.pop_front();
                CHECK(n==3 && p[0]==0x186 && p[1]==1 && p[2]==4);
                auto addr=[&](unsigned r){return regs.at(r)|(uint64_t(regs.at(r+1))<<32);};
                CHECK(regs.at(0x8230)==8 && addr(0x8825)==binding.source && binding.source!=binding.destination);
                CHECK(!regs.at(0xa98b) && !regs.at(0x880d) && regs.at(0xa98e)==XMETAL_IR3_NO_REG);
                CHECK(!((regs.at(0x8820)|regs.at(0xaa04))&(15u<<7)));
                CHECK(regs.at(0x8089)==1 && regs.at(0x8870)==1);
                CHECK(regs.at(0xab09)==1 && (regs.at(0xab04)>>22)==1 && regs.at(0xa9a7)==1);
                CHECK(loaded && loaded==addr(0xab1a) && loaded!=addr(0xa9e4));
                auto descriptor=[&](uint64_t table,uint64_t address,unsigned format,uint64_t pitch) {
                    auto d=reinterpret_cast<const uint32_t *>(host.translate(table,64,1));
                    CHECK((d[0]|(uint64_t(d[1]&0x1ffff)<<32))==address);
                    CHECK(d[2]==(binding.w|(binding.h<<15)) && (d[3]&255)==format && !(d[4]&7));
                    CHECK((d[6]&0xffffff)==pitch*8 && host.translate(address,pitch*binding.h,3));
                };
                descriptor(addr(0xa9e4),binding.source,binding.srcFormat,binding.srcPitch);
                descriptor(loaded,binding.destination,98,binding.dstPitch);
                ++draws;
            }
            return true;
        }));
    }
};
}

int main(int argc,char **argv)
{
    @autoreleasepool {
        if (argc==3 && !strcmp(argv[2],"--apple")) { reference(@(argv[1])); return 0; }
        if (argc!=4 || (strcmp(argv[3],"cold") && strcmp(argv[3],"warm"))) return 2;
        Capture capture;
        auto channel=std::make_unique<TimelineChannel>();
        auto trace=channel.get();
        trace->host.device.va_size=64u<<20;
        trace->host.params.max_bo_bytes=32u<<20;
        trace->inspect=[&](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
            CHECK(!(ib.bytes%4));
            capture.regs.clear();
            capture.loaded=0;
            capture.inspect(host,ib.iova,ib.bytes/4);
            CHECK(!capture.regs.at(0x8089) && !capture.regs.at(0x8870) && !capture.regs.at(0xab09));
        };
        trace->allow(22);
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto d=[[xMetalDevice alloc] initWithSession:std::move(session)];
        auto q=[d newCommandQueue];
        auto lib=[d newLibraryWithFile:@(argv[1]) error:nullptr];
        auto b=[d newBufferWithBytes:vertices length:sizeof(vertices) options:MTLResourceStorageModeShared];
        auto src=[d newTextureWithDescriptor:texture(MTLTextureUsageRenderTarget|MTLTextureUsageShaderWrite)];
        auto mid=[d newTextureWithDescriptor:texture(MTLTextureUsageRenderTarget|MTLTextureUsageShaderWrite)];
        auto dst=[d newTextureWithDescriptor:texture(MTLTextureUsageShaderWrite)];
        CHECK(q && lib && b && src && mid && dst && src.bytesPerRow==dst.bytesPerRow && mid.bytesPerRow==dst.bytesPerRow);
        CHECK(const_cast<xmetal::air::Library *>(lib.catalog)->enableGraphicsCache(argv[2]));
        auto frame=texture(MTLTextureUsageRenderTarget);
        frame.width=OwnedSurface::width;
        frame.height=OwnedSurface::height;
        frame.pixelFormat=MTLPixelFormatBGRA8Unorm;
        auto bgra=[d newTextureWithDescriptor:frame];
        frame.pixelFormat=format;
        frame.usage=MTLTextureUsageShaderWrite;
        auto wide=[d newTextureWithDescriptor:frame];
        CHECK(bgra && wide && bgra.bytesPerRow==OwnedSurface::pitch && bgra.backing->length()==OwnedSurface::allocationBytes);
        auto live=[NSMutableArray<xMetalRenderPipelineState *> array];
        unsigned rejected=0;
        for (NSString *suffix in @[@"lpf",@"lph"]) {
            auto vs=[lib newFunctionWithName:[@"std_vert1_" stringByAppendingString:suffix]];
            auto fs=[lib newFunctionWithName:[@"inplace_copy_" stringByAppendingString:suffix]];
            CHECK(vs && fs);
            auto compile=[&](MTLRenderPipelineDescriptor *p,bool valid) {
                NSError *error=nil;
                auto state=[d newRenderPipelineStateWithDescriptor:p vertexFunction:vs fragmentFunction:fs error:&error];
                if (!valid) { CHECK(!state && error); ++rejected; return state; }
                if (!state) NSLog(@"%@ %@",fs.name,error);
                CHECK(state && !error);
                [live addObject:state];
                auto &l=state.fragment->interpolated();
                auto &f=state.fragment->binary();
                CHECK(l.storageIndex==3 && l.framebufferMask==1 && !l.sampleCount() && l.descriptorCount()==1);
                CHECK(!f.output_count && f.uav_count==1 && f.texture_count==1);
                return state;
            };
            auto p=pipeline();
            auto normal=compile(p,true);
            p.colorAttachments[0].writeMask=MTLColorWriteMaskNone;
            auto masked=compile(p,true);
            p.colorAttachments[0].writeMask=MTLColorWriteMaskRed;
            auto partial=compile(p,true);
            auto display=pipeline();
            display.colorAttachments[0].pixelFormat=MTLPixelFormatBGRA8Unorm;
            auto readonly=compile(display,true);
            auto reject=[&](auto change){auto bad=pipeline();change(bad);compile(bad,false);};
            reject([](auto p){p.colorAttachments[0].blendingEnabled=YES;});
            reject([](auto p){p.colorAttachments[0].pixelFormat=MTLPixelFormatInvalid;});
            reject([](auto p){p.colorAttachments[0].pixelFormat=MTLPixelFormatInvalid;p.colorAttachments[1].pixelFormat=format;});
            reject([](auto p){p.colorAttachments[1].pixelFormat=format;});
            reject([](auto p){p.rasterSampleCount=4;});
            reject([](auto p){p.depthAttachmentPixelFormat=MTLPixelFormatDepth32Float;});
            auto draw=[&](xMetalRenderPipelineState *state,xMetalTexture *out,bool valid,
                          xMetalRenderMode mode=xMetalRenderModeSysmem,unsigned index=3,
                          MTLLoadAction load=MTLLoadActionLoad,MTLStoreAction store=MTLStoreActionStore,bool chained=false,
                          bool useFence=true) {
                @autoreleasepool {
                    auto pass=[xMetalRenderPassDescriptor new];
                    pass.executionMode=mode;
                    pass.loadAction=load;
                    pass.storeAction=store;
                    auto cmd=state==partial ? [q commandBufferWithUnretainedReferences] : [q commandBuffer];
                    auto fence=chained && useFence && valid ? [d newFence] : nil;
                    for (unsigned i=0;i<=unsigned(chained);++i) {
                        auto input=i ? mid : state==readonly ? bgra : src;
                        auto output=chained && !i ? mid : out;
                        pass.colorTexture=input;
                        auto e=[cmd renderCommandEncoderWithDescriptor:pass];
                        CHECK(cmd && (e || !valid));
                        if (fence && i) [e waitForFence:fence beforeStages:MTLRenderStageVertex];
                        [e setRenderPipelineState:state];
                        bindVertices(e,b);
                        if (output) [e setFragmentTexture:output atIndex:index];
                        [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                        if (fence && !i) [e updateFence:fence afterStages:MTLRenderStageFragment];
                        [e endEncoding];
                        if (valid) capture.expect(input,output);
                    }
                    auto before=trace->snapshot().submissions;
                    [cmd commit];
                    [cmd waitUntilCompleted];
                    if (valid) {
                        if (cmd.error) NSLog(@"%@ %@",fs.name,cmd.error);
                        CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence);
                        if (state==readonly) {
                            std::unique_ptr<OwnedSurface> result;
                            Completion done{};
                            CHECK(Session::copyRetiredDraw(*bgra.backing,cmd.submittedFence,result,done)==kIOReturnBadArgument);
                        }
                    } else {
                        CHECK(cmd.error && cmd.status==MTLCommandBufferStatusError && !cmd.submittedFence);
                        ++rejected;
                    }
                    auto total=before+(valid ? 1+unsigned(chained) : 0);
                    auto events=trace->snapshot();
                    CHECK(events.submissions==total && events.waits==total && capture.draws==total && capture.expected.empty());
                }
            };
            for (auto mode:{xMetalRenderModeSysmem,xMetalRenderModeAutomatic}) {
                draw(normal,dst,true,mode);
                draw(masked,dst,true,mode);
                draw(partial,dst,true,mode);
            }
            for (auto fenced:{false,true}) draw(normal,dst,true,xMetalRenderModeSysmem,3,MTLLoadActionLoad,MTLStoreActionStore,true,fenced);
            draw(readonly,wide,true);
            draw(normal,nil,false);
            draw(normal,dst,false,xMetalRenderModeSysmem,2);
            draw(normal,src,false);
            auto alias=[src newTextureViewWithPixelFormat:format];
            CHECK(alias && alias.backing==src.backing);
            draw(normal,alias,false);
            draw(normal,dst,false,xMetalRenderModeGmem);
            draw(normal,dst,false,xMetalRenderModeSysmem,3,MTLLoadActionClear);
            draw(normal,dst,false,xMetalRenderModeSysmem,3,MTLLoadActionDontCare);
            draw(normal,dst,false,xMetalRenderModeSysmem,3,MTLLoadActionLoad,MTLStoreActionDontCare);
            auto invalid=[&](auto change) {
                auto t=texture(MTLTextureUsageShaderWrite);
                change(t);
                auto other=[d newTextureWithDescriptor:t];
                CHECK(other);
                draw(normal,other,false);
            };
            invalid([](auto t){t.usage=MTLTextureUsageShaderRead;});
            invalid([](auto t){t.pixelFormat=MTLPixelFormatRGBA8Unorm;});
            invalid([](auto t){t.width++;});
            invalid([](auto t){t.height++;});
            invalid([](auto t){t.usage|=MTLTextureUsageShaderRead;t.mipmapLevelCount=2;});
            auto t=texture(MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite);
            t.width*=2; t.height*=2; t.mipmapLevelCount=2;
            auto root=[d newTextureWithDescriptor:t];
            auto leaf=[root newTextureViewWithPixelFormat:format textureType:MTLTextureType2D
                                                   levels:NSMakeRange(1,1) slices:NSMakeRange(0,1)];
            CHECK(leaf && leaf.width==width && leaf.height==height && leaf.mipBase==1);
            draw(normal,leaf,false);
        }
        auto hits=lib.catalog->graphicsCacheHits();
        CHECK(hits==(!strcmp(argv[3],"warm")?4:0));
        CHECK(live.count==8 && capture.draws==22 && rejected==40);
        printf("PASS QuartzCore inplace_copy %s, %llu/4 stage hits, %u sysmem draws, %u rejections\n",
               argv[3],hits,capture.draws,rejected);
    }
}
