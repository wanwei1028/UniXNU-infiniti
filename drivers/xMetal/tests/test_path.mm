// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalRender.h"
#import "../System/LibraryFiles.h"
#include "../NativeTransformed.hpp"
#include "TimelineChannel.hpp"
#include "wave1/PathBlit.hpp"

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
@interface xMetalCommandBuffer (ReplayPassTest)
- (xMetalRenderCommandEncoder *)replayRenderPass:(MTLRenderPassDescriptor *)pass;
@end

namespace {
struct Capture {
    std::map<unsigned,uint32_t> state;
    unsigned draws=0, instances=0, stride=0, divisor=0, count=0;
    uint32_t colorReg=0;
    const uint8_t *base=nullptr;
    bool tiled=false,compressed=false,blit=false,clear=false;

    void inspect(HostChannel &host, uint64_t address, size_t words, unsigned depth=0)
    {
        CHECK(depth<3 && words && words<=0xfffff);
        const auto *p=reinterpret_cast<const uint32_t *>(host.translate(address,words*4,1));
        for (size_t i=0;i<words;) {
            auto h=p[i++];
            const unsigned type=h>>28, n=h&(type==4?127:16383);
            CHECK((type==4 || type==7) && i+n<=words);
            if (type==4) {
                for (unsigned j=0;j<n;++j) state[((h>>8)&0x3ffff)+j]=p[i+j];
            } else if (((h>>16)&127)==0x3f) {
                CHECK(n==3);
                inspect(host,p[i]|(uint64_t(p[i+1])<<32),p[i+2],depth+1);
            } else if (((h>>16)&127)==0x38) {
                CHECK(n==3 && p[i+1]==instances && p[i+2]==4);
                if (clear) {
                    ++draws;
                    i+=n;
                    continue;
                }
                if (blit) {
                    CHECK(state.at(0xa98d)==3 && state.at(0x880c)==3 && state.at(0xa98b)==0x1ff);
                    CHECK(state.at(0x9240)==0x55 && !state.at(0x9241) && state.at(0x8080)==0xc0);
                    CHECK(state.at(0xa9c9)==0xfcfcfcfc);
                    CHECK(state.at(0xa9a7)==1 && state.at(0xa012)==48 && state.at(0xa013)==24);
                    ++draws;
                    i+=n;
                    continue;
                }
                CHECK(state.at(0xa000)==0x101*count && !state.at(0xa00f));
                CHECK(state.at(0xa98b)==1 && state.at(0x880d)==1 && state.at(0xa98e)==colorReg);
                CHECK(state.at(0xa98f)==XMETAL_IR3_NO_REG && state.at(0xa990)==XMETAL_IR3_NO_REG);
                CHECK((state.at(0x8905)!=0)==compressed && ((state.at(0x8800)&0x3ff)!=0)==tiled);
                const unsigned bytes=((instances+divisor-1)/divisor)*stride;
                for (unsigned j=0;j<count;++j) {
                    const unsigned r=0xa010+4*j, op=0xa090+2*j;
                    const unsigned lanes=std::min(4u,stride/4-4*j);
                    const unsigned format=lanes==1?0x4b:lanes==2?0x68:0x83;
                    const auto gpu=state.at(r)|(uint64_t(state.at(r+1))<<32);
                    CHECK(state.at(r+2)==bytes && state.at(r+3)==stride && host.translate(gpu,bytes,3)==base);
                    CHECK(state.at(op)==(0x40020000|(format<<20)|(j*16<<5)|j) && state.at(op+1)==divisor);
                    CHECK((state.at(0xa0d0+j)&15)==(1u<<lanes)-1);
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
        trace->allow(96);
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto d=[[xMetalDevice alloc] initWithSession:std::move(session)];
        NSError *error=nil;
        auto lib=[d newLibraryWithFile:[NSString stringWithUTF8String:argv[1]] error:&error];
        CHECK(lib && !error);
        if (argc==4) CHECK(const_cast<xmetal::air::Library *>(lib.catalog)->enableGraphicsCache(argv[2]));
        auto queue=[d newCommandQueue];
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                               width:256 height:256 mipmapped:NO];
        td.usage=MTLTextureUsageRenderTarget;
        auto pd=[MTLRenderPipelineDescriptor new];
        pd.colorAttachments[2].pixelFormat=MTLPixelFormatR32Float;
        pd.colorAttachments[2].writeMask=MTLColorWriteMaskRed;
        auto live=[NSMutableArray<xMetalRenderPipelineState *> array];
        for (NSString *suffix in @[@"lpf",@"lph"])
        for (NSString *kind in @[@"rect",@"cubic0",@"cubic1",@"clear"]) @autoreleasepool {
            const bool cubic=[kind hasPrefix:@"cubic"];
            const bool eight=[kind isEqualToString:@"cubic1"];
            auto vertex=[(eight?@"path_cubic_vert_1_":cubic?@"path_cubic_vert_0_":@"path_rect_vert_")
                          stringByAppendingString:suffix];
            auto fragment=[NSString stringWithFormat:@"path_%@_frag_%@",cubic?@"cubic":kind,suffix];
            auto vs=[lib newFunctionWithName:vertex], fs=[lib newFunctionWithName:fragment];
            auto p=[d newRenderPipelineStateWithDescriptor:pd vertexFunction:vs fragmentFunction:fs error:&error];
            if (!p) NSLog(@"%@ %@ %@",vertex,fragment,error);
            CHECK(p && !error);
            [live addObject:p];
            capture.stride=cubic?40:20;
            capture.divisor=eight?8:cubic?2:1;
            capture.count=cubic?3:2;
            const auto &v=p.vertex->interpolated();
            const auto &f=p.fragment->binary();
            CHECK(v.instanceSource==1 && v.instanceDivisor==capture.divisor && v.instanceStride==capture.stride &&
                  v.instanceAlignment==(cubic?8:4) && v.inputCount()==capture.count);
            CHECK(f.output_count==1 && f.outputs[0].slot==6 && f.outputs[0].mask==1 && f.color_reg==XMETAL_IR3_NO_REG);
            capture.colorReg=f.outputs[0].reg;
            const float mvp[16]={1,0,0,0,0,1,0,0,0,0,1,0,0,0,0,1};
            const float size[4]={256,256,0,0};
            const float rect[5]={-.5f,.5f,.5f,-.5f,1};
            const float curve[10]={0,1,.125f,.25f,.25f,.125f,.5f,.5f,-.5f,-.5f};
            for (auto mode:{xMetalRenderModeSysmem,xMetalRenderModeGmem,xMetalRenderModeGmemCompressed})
            for (unsigned instances:{1u,eight?9u:5u}) @autoreleasepool {
                capture.instances=instances;
                const unsigned records=(instances+capture.divisor-1)/capture.divisor;
                auto table=[d newBufferWithLength:16+records*capture.stride options:MTLResourceStorageModeShared];
                CHECK(table);
                auto *ptr=static_cast<uint8_t *>(table.contents)+16;
                for (unsigned j=0;j<records;++j)
                    std::memcpy(ptr+j*capture.stride,cubic?curve:rect,capture.stride);
                capture.base=ptr;
                capture.tiled=mode!=xMetalRenderModeSysmem;
                capture.compressed=mode==xMetalRenderModeGmemCompressed;
                td.storageMode=capture.compressed?MTLStorageModePrivate:MTLStorageModeShared;
                td.allowGPUOptimizedContents=capture.compressed;
                auto target=[d newTextureWithDescriptor:td];
                auto pass=[xMetalRenderPassDescriptor new];
                pass.executionMode=mode;
                CHECK(target && queue);
                [pass setColorTexture:target resolveTexture:nil loadAction:MTLLoadActionLoad
                          storeAction:MTLStoreActionStore clearColor:MTLClearColorMake(0,0,0,0) atIndex:2];
                for (unsigned off:{0u,24u,16u}) @autoreleasepool {
                    capture.state.clear();
                    auto cmd=[queue commandBuffer];
                    auto e=[cmd renderCommandEncoderWithDescriptor:pass];
                    CHECK(e);
                    [e setRenderPipelineState:p];
                    if (off) [e setVertexBuffer:table offset:off atIndex:1];
                    [e setVertexBytes:mvp length:sizeof(mvp) atIndex:2];
                    [e setVertexBytes:size length:sizeof(size) atIndex:5];
                    [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:instances];
                    [e endEncoding];
                    auto before=trace->snapshot().submissions;
                    [cmd commit];
                    [cmd waitUntilCompleted];
                    if (off!=16) CHECK(cmd.status==MTLCommandBufferStatusError && !cmd.submittedFence &&
                                      trace->snapshot().submissions==before);
                    else {
                        if (cmd.error) NSLog(@"%@ %@ %@",vertex,fragment,cmd.error);
                        CHECK(cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence &&
                              trace->snapshot().submissions==before+1 && capture.draws==before+1);
                    }
                }
            }
        }
        CHECK(capture.draws==48 && live.count==8);
        if (argc==4) {
            auto hits=lib.catalog->graphicsCacheHits();
            std::printf("QuartzCore path %s %llu/12 stage hits\n",argv[3],hits);
            CHECK(hits==(!std::strcmp(argv[3],"warm")?12:0));
        }
        std::puts("PASS host QuartzCore path 8 PSOs, 48 R32F draws, 96 rejected instance bindings");
        capture.blit=true;
        capture.instances=2;
        td.storageMode=MTLStorageModeShared;
        for (NSString *precision in @[@"lpf",@"lph"]) @autoreleasepool {
            auto target=[d newTextureWithDescriptor:td];
            slots::PathResult result;
            capture.state.clear();
            CHECK(slots::pathBlit(d,lib,precision,target,result));
        }
        CHECK(capture.draws==50);
        if (argc==4) CHECK(lib.catalog->graphicsCacheHits()==(!std::strcmp(argv[3],"warm")?16:0));
        std::puts("PASS QuartzCore instanced path, flat half4, two RGBA16F stores and R32F fetch/clear");

        // Regression: QuartzCore clear_memoryless_texture_ (op=0x83) pairs 0-stage_in
        // instanced vertex shaders with its shared default 4-attribute layout[0]
        // MTLVertexDescriptor and 3-attachment memoryless GMEM passes.
        capture.blit=false;
        capture.clear=true;
        capture.instances=1;
        auto sharedVD=[MTLVertexDescriptor vertexDescriptor];
        sharedVD.attributes[0].format=MTLVertexFormatFloat4;
        sharedVD.attributes[0].offset=0;
        sharedVD.attributes[0].bufferIndex=1;
        sharedVD.attributes[1].format=MTLVertexFormatFloat2;
        sharedVD.attributes[1].offset=16;
        sharedVD.attributes[1].bufferIndex=1;
        sharedVD.attributes[2].format=MTLVertexFormatFloat2;
        sharedVD.attributes[2].offset=24;
        sharedVD.attributes[2].bufferIndex=1;
        sharedVD.attributes[3].format=MTLVertexFormatFloat4;
        sharedVD.attributes[3].offset=32;
        sharedVD.attributes[3].bufferIndex=1;
        sharedVD.layouts[1].stride=48;

        auto bgraDesc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                              width:256 height:256 mipmapped:NO];
        bgraDesc.usage=MTLTextureUsageRenderTarget;
        bgraDesc.storageMode=MTLStorageModeShared;
        auto bgraTex=[d newTextureWithDescriptor:bgraDesc];
        auto memF16Desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                width:256 height:256 mipmapped:NO];
        memF16Desc.usage=MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        memF16Desc.storageMode=MTLStorageModeMemoryless;
        auto memF16=[d newTextureWithDescriptor:memF16Desc];
        auto memR32Desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                width:256 height:256 mipmapped:NO];
        memR32Desc.usage=MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        memR32Desc.storageMode=MTLStorageModeMemoryless;
        auto memR32=[d newTextureWithDescriptor:memR32Desc];
        CHECK(bgraTex && memF16 && memR32);

        for (NSString *precision in @[@"lpf",@"lph"]) @autoreleasepool {
            auto vs=[lib newFunctionWithName:[@"path_blit_vert_" stringByAppendingString:precision]];
            auto fs=[lib newFunctionWithName:[@"attachment_clear_frag_" stringByAppendingString:precision]];
            CHECK(vs && fs);
            auto clearPD=[MTLRenderPipelineDescriptor new];
            clearPD.vertexDescriptor=sharedVD;
            clearPD.colorAttachments[0].pixelFormat=MTLPixelFormatBGRA8Unorm;
            clearPD.colorAttachments[0].writeMask=MTLColorWriteMaskNone;
            clearPD.colorAttachments[1].pixelFormat=MTLPixelFormatRGBA16Float;
            clearPD.colorAttachments[1].writeMask=MTLColorWriteMaskAll;
            clearPD.colorAttachments[2].pixelFormat=MTLPixelFormatR32Float;
            clearPD.colorAttachments[2].writeMask=MTLColorWriteMaskNone;
            error=nil;
            auto clearPSO=[d newRenderPipelineStateWithDescriptor:clearPD vertexFunction:vs fragmentFunction:fs error:&error];
            if (!clearPSO) NSLog(@"clear_memoryless %@ %@",precision,error);
            CHECK(clearPSO && !error);

            struct alignas(8) ClearRect { float rect[4]; uint16_t color[4]; };
            const ClearRect rect={{-1.f,-1.f,1.f,1.f},{0,0,0,0}};
            alignas(16) const float mvp[16]={1,0,0,0,0,1,0,0,0,0,1,0,0,0,0,1};
            auto buf=[d newBufferWithBytes:&rect length:sizeof(rect) options:MTLResourceStorageModeShared];
            auto pass=[xMetalRenderPassDescriptor new];
            pass.executionMode=xMetalRenderModeGmem;
            [pass setColorTexture:bgraTex resolveTexture:nil loadAction:MTLLoadActionClear
                      storeAction:MTLStoreActionStore clearColor:MTLClearColorMake(0,0,0,1) atIndex:0];
            [pass setColorTexture:memF16 resolveTexture:nil loadAction:MTLLoadActionDontCare
                      storeAction:MTLStoreActionDontCare clearColor:MTLClearColorMake(0,0,0,0) atIndex:1];
            [pass setColorTexture:memR32 resolveTexture:nil loadAction:MTLLoadActionDontCare
                      storeAction:MTLStoreActionDontCare clearColor:MTLClearColorMake(0,0,0,0) atIndex:2];
            auto cmd=[queue commandBuffer];
            auto e=[cmd renderCommandEncoderWithDescriptor:pass];
            CHECK(e && buf);
            [e setRenderPipelineState:clearPSO];
            [e setVertexBuffer:buf offset:0 atIndex:1];
            [e setVertexBytes:mvp length:sizeof(mvp) atIndex:2];
            [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:1];
            [e endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            if (cmd.error) NSLog(@"clear_memoryless draw %@ %@",precision,cmd.error);
            CHECK(cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence && !cmd.error);
        }
        CHECK(capture.draws==52);

        // QuartzCore mip-level BGRA8 (level=1) + oversized full-res Memoryless color1/color2 (including R16Float) + barrier spill.
        @autoreleasepool {
            auto mipDesc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                            width:256 height:256 mipmapped:YES];
            mipDesc.mipmapLevelCount=4;
            mipDesc.storageMode=MTLStorageModePrivate;
            mipDesc.usage=MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            auto bgraMip=[d newTextureWithDescriptor:mipDesc];
            auto memR16Desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Float
                                                                               width:256 height:256 mipmapped:NO];
            memR16Desc.usage=MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            memR16Desc.storageMode=MTLStorageModeMemoryless;
            auto memR16=[d newTextureWithDescriptor:memR16Desc];
            auto vs=[lib newFunctionWithName:@"path_blit_vert_lph"];
            auto fs=[lib newFunctionWithName:@"attachment_clear_frag_lph"];
            CHECK(bgraMip && memR16 && vs && fs);
            auto clearPD=[MTLRenderPipelineDescriptor new];
            clearPD.vertexDescriptor=sharedVD;
            clearPD.colorAttachments[0].pixelFormat=MTLPixelFormatBGRA8Unorm;
            clearPD.colorAttachments[0].writeMask=MTLColorWriteMaskNone;
            clearPD.colorAttachments[1].pixelFormat=MTLPixelFormatRGBA16Float;
            clearPD.colorAttachments[1].writeMask=MTLColorWriteMaskAll;
            clearPD.colorAttachments[2].pixelFormat=MTLPixelFormatR16Float;
            clearPD.colorAttachments[2].writeMask=MTLColorWriteMaskNone;
            error=nil;
            auto clearPSO=[d newRenderPipelineStateWithDescriptor:clearPD vertexFunction:vs fragmentFunction:fs error:&error];
            CHECK(clearPSO && !error);
            struct alignas(8) ClearRect { float rect[4]; uint16_t color[4]; };
            const ClearRect rect={{-1.f,-1.f,1.f,1.f},{0,0,0,0}};
            alignas(16) const float mvp[16]={1,0,0,0,0,1,0,0,0,0,1,0,0,0,0,1};
            auto buf=[d newBufferWithBytes:&rect length:sizeof(rect) options:MTLResourceStorageModeShared];
            auto rp=[MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture=(id)bgraMip;
            rp.colorAttachments[0].level=1;
            rp.colorAttachments[0].loadAction=MTLLoadActionClear;
            rp.colorAttachments[0].storeAction=MTLStoreActionStore;
            rp.colorAttachments[1].texture=(id)memF16;
            rp.colorAttachments[1].loadAction=MTLLoadActionDontCare;
            rp.colorAttachments[1].storeAction=MTLStoreActionDontCare;
            rp.colorAttachments[2].texture=(id)memR16;
            rp.colorAttachments[2].loadAction=MTLLoadActionDontCare;
            rp.colorAttachments[2].storeAction=MTLStoreActionDontCare;
            rp.renderTargetWidth=128;
            rp.renderTargetHeight=128;
            auto cmd=[queue commandBuffer];
            auto e=[cmd replayRenderPass:rp];
            CHECK(e && buf);
            id<MTLRenderCommandEncoder> api=(id)e;
            [e setRenderPipelineState:clearPSO];
            [e setVertexBuffer:buf offset:0 atIndex:1];
            [e setVertexBytes:mvp length:sizeof(mvp) atIndex:2];
            [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:1];
            [api memoryBarrierWithScope:MTLBarrierScopeTextures
                            afterStages:MTLRenderStageFragment beforeStages:MTLRenderStageFragment];
            [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:1];
            [e endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            if (cmd.error) NSLog(@"oversized mem composite draw %@",cmd.error);
            CHECK(cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence && !cmd.error);
        }
        CHECK(capture.draws==54);

        // Also verify other QuartzCore 0-stage_in instanced vertex shaders accept shared layout[0].
        for (NSString *vsName in @[@"path_rect_vert_lph",@"buffer_image_blit_vert_lph",@"image_rect_blit_vert_lph"]) @autoreleasepool {
            auto vs=[lib newFunctionWithName:vsName];
            auto fs=[lib newFunctionWithName:@"attachment_clear_frag_lph"];
            if (!vs || !fs) continue;
            auto pd2=[MTLRenderPipelineDescriptor new];
            pd2.vertexDescriptor=sharedVD;
            pd2.colorAttachments[0].pixelFormat=MTLPixelFormatBGRA8Unorm;
            pd2.colorAttachments[0].writeMask=MTLColorWriteMaskNone;
            pd2.colorAttachments[1].pixelFormat=MTLPixelFormatRGBA16Float;
            pd2.colorAttachments[1].writeMask=MTLColorWriteMaskAll;
            error=nil;
            auto p2=[d newRenderPipelineStateWithDescriptor:pd2 vertexFunction:vs fragmentFunction:fs error:&error];
            if (!p2) NSLog(@"sharedVD %@ %@",vsName,error);
            CHECK(p2 && !error);
        }
        std::puts("PASS QuartzCore memoryless attachment_clear + shared layout[0] VD pruning");
    }
}
