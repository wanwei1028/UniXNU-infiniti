// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalRender.h"
#import "../System/LibraryFiles.h"
#import "../RecordedWork.hpp"
#include "../NativeTransformed.hpp"
#include "TimelineChannel.hpp"
#include "A840GeneralCompute.hpp"
using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (BlockTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalCommandBuffer (BlockTest)
- (xMetalRenderCommandEncoder *)replayRenderPass:(MTLRenderPassDescriptor *)pass;
@end
@interface xMetalRenderPipelineState (BlockTest)
- (const xmetal::air::Shader *)fragment;
- (NSUInteger)imageblockSampleLength;
- (NSUInteger)imageblockMemoryLengthForDimensions:(MTLSize)dimensions;
@end
@interface xMetalComputePipelineState (BlockTest)
- (const xmetal::air::GeneralComputeLayout *)generalTemplate;
@end
struct Trace {
    unsigned exports=0;
    unsigned draws=0, ribbonDraws=0, samples=0, sampleReg=0xfc;
    unsigned blockSamples=0;
    std::array<unsigned,3> blockFetchCounts{};
    std::array<unsigned,3> blockDescriptorCounts{};
    uint64_t blockResolve=0;
    unsigned packedClears=0;
    uint64_t position=0,uv=0,texture=0;
    std::map<unsigned,uint32_t> regs;
    void visit(HostChannel &h, uint64_t addr, unsigned words, unsigned depth=0) {
        CHECK(depth<3 && words && words<=0xfffff);
        auto *p=reinterpret_cast<const uint32_t *>(h.translate(addr,words*4,1));
        unsigned blockStores = 0;
        for (unsigned i=0;i<words;) {
            const unsigned packet=p[i++], type=packet>>28, n=packet&(type==4 ? 127 : 16383);
            CHECK((type==4 || type==7) && i+n<=words);
            if (type==4) {
                for (unsigned j=0;j<n;++j) regs[((packet>>8)&0x3ffff)+j]=p[i+j];
            } else if (blockSamples && !depth && ((packet>>16)&127) == 0x46 &&
                       n == 1 && (p[i] & 255) == 0x1e && !(regs.at(0x88e3) & 3)) {
                CHECK(regs.at(0x8802) == (blockSamples == 4 ? 2u : 1u));
                CHECK((regs.at(0x88d8) | (uint64_t(regs.at(0x88d9)) << 32)) == blockResolve);
                ++blockStores;
            } else if (((packet>>16)&127)==0x3f) {
                CHECK(n==3);
                visit(h,p[i]|(uint64_t(p[i+1])<<32),p[i+2],depth+1);
            } else if (((packet>>16)&127)==0x33) {
                if (regs.at(0xa9b6)) {
                    const uint64_t base=regs.at(0xa9b7)|(uint64_t(regs.at(0xa9b8))<<32);
                    CHECK(n==4 && p[i+1]==1 && p[i+2]==1 && p[i+3]==1);
                    CHECK(regs.at(0xa9b6)==1 && (regs.at(0xa9b9)&0x7fffffff)==512 &&
                          regs.at(0xa9bd)==1024 && !(base&4095) && h.translate(base,12u<<20,3));
                    CHECK(regs.at(0xa9b1)==(exports ? 15u : 7u));
                    ++exports;
                    i+=n;
                    continue;
                }
                CHECK(n==4 && p[i+1]==2 && p[i+2]==3 && p[i+3]==1);
                CHECK(regs.at(0xaa00)==0 && regs.at(0xa9b1)==1);
                CHECK(regs.at(0xa9d5)==(packedClears ? 32u : 16u) && regs.at(0xa9d7)==24);
                ++packedClears;
            } else if (((packet>>16)&127)==0x38) {
                if (samples) {
                    const bool fetch=!(ribbonDraws&1), perSample=fetch && samples>1;
                    const unsigned id=perSample ? sampleReg : 0xfcu;
                    CHECK(((regs.at(0xa9c8)>>8)&255)==id && regs.at(0x880a)==(perSample?8u:0u));
                    for (auto r:{0x8810,0x8102,0x8109}) CHECK(regs.at(r)==perSample);
                    CHECK(regs.at(0xa9ae)==0x302u+4u*fetch+perSample);
                    if (fetch) {
                        const auto base=regs.at(0xa9e4)|(uint64_t(regs.at(0xa9e5))<<32);
                        const auto *t=reinterpret_cast<const uint32_t *>(h.translate(base+64,64,1));
                        // Second TEX is the GMEM input, not the single-sample resolve.
                        CHECK(!t[0] && t[1]==0x120000 && (t[2]&0x3fffffff)==(64u|(64u<<15)) &&
                              (1u<<(t[2]>>30))==samples && (t[3]&0x3ff)==48 && t[4]==0x22 &&
                              t[6]==96u*32u*samples && !t[7] && !t[8]);
                    }
                    ++ribbonDraws;
                } else if (position) {
                    auto va=[&](unsigned r){ return regs.at(r)|(uint64_t(regs.at(r+1))<<32); };
                    CHECK(va(0xa010)==position && va(0xa014)==uv && regs.at(0xa9a7)==1);
                    const auto *t=reinterpret_cast<const uint32_t *>(h.translate(va(0xa9e4),80,1));
                    CHECK((t[0]|(uint64_t(t[1]&0x1ffff)<<32))==texture);
                } else {
                    CHECK(regs.at(0xa98d)==4 && regs.at(0x880c)==4);
                    const auto mask=draws<2 ? 0x133fu : 0xfu;
                    CHECK(regs.at(0xa98b)==mask && regs.at(0x880d)==mask);
                    if (blockSamples) {
                        CHECK(draws < blockFetchCounts.size());
                        const unsigned fetch = blockFetchCounts[draws];
                        CHECK(regs.at(0x880a) == (fetch ? 8u : 0u));
                        if (fetch) {
                            const unsigned slots = blockDescriptorCounts[draws];
                            const auto base = regs.at(0xa9e4) | (uint64_t(regs.at(0xa9e5)) << 32);
                            auto t = reinterpret_cast<const uint32_t *>(h.translate(base, slots * 64, 1));
                            for (unsigned j = slots - fetch; j < slots; ++j) {
                                const auto *d = t + j * 16;
                                CHECK(!(d[0] & 63u) && d[1] == 0x120000 && (1u << (d[2] >> 30)) == blockSamples);
                                CHECK((d[4] & 2u) && d[6] && !d[7] && !d[8]);
                                for (unsigned k = slots - fetch; k < j; ++k) CHECK(d[0] != t[k * 16]);
                            }
                        }
                    }
                }
                ++draws;
            }
            i+=n;
        }
        if (blockSamples && !depth) CHECK(blockStores == 1);
    }
};
int main(int argc,char **argv)
{
    CHECK(argc==2 || argc==3);
    @autoreleasepool {
        Trace trace;
        auto channel=std::make_unique<TimelineChannel>();
        channel->host.device.va_size=128u<<20;
        channel->host.params.max_bo_bytes=32u<<20;
        channel->inspect=[&](HostChannel &h,const NativeAdrenoAbiSubmitBuffer &ib){trace.visit(h,ib.iova,ib.bytes/4);};
        channel->allow(21);
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto d=[[xMetalDevice alloc] initWithSession:std::move(session)];
        auto lib=[d newLibraryWithFile:[NSString stringWithUTF8String:argv[1]] error:nil];
        auto v=[lib newFunctionWithName:@"Flyover::screen_vertex"];
        auto pd=[MTLRenderPipelineDescriptor new];
        pd.colorAttachments[0].pixelFormat=MTLPixelFormatBGRA8Unorm;
        auto states=[NSMutableArray<xMetalRenderPipelineState *> array];
        for (NSString *name in @[@"Flyover::clear_tile",@"Flyover::intermediate_resolve_tile",
                                @"Flyover::final_resolve_color",@"Flyover::final_resolve_depth"]) {
            auto f=[lib newFunctionWithName:name];
            NSError *err=nil;
            auto s=[d newRenderPipelineStateWithDescriptor:pd vertexFunction:v fragmentFunction:f error:&err];
            if (err) NSLog(@"%@ %@",name,err);
            CHECK(s && !err && s.imageblockSampleLength==20);
            CHECK([s imageblockMemoryLengthForDimensions:MTLSizeMake(8,8,1)]==1280);
            CHECK(![s imageblockMemoryLengthForDimensions:MTLSizeMake(NSUIntegerMax,2,1)]);
            const auto &l=s.fragment->interpolated();
            CHECK(l.imageblockBytes==20 && !(l.framebufferMask&~15u));
            if (states.count==1) CHECK((l.framebufferMask&14u)==14u);
            [states addObject:s];
            pd.colorAttachments[1].pixelFormat=MTLPixelFormatRG32Float;
            CHECK(![d newRenderPipelineStateWithDescriptor:pd vertexFunction:v fragmentFunction:f error:&err] && err);
            pd.colorAttachments[1].pixelFormat=MTLPixelFormatInvalid;
        }
        auto queue=[d newCommandQueue];
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:128 height:64 mipmapped:NO];
        td.usage=MTLTextureUsageRenderTarget;
        td.storageMode=MTLStorageModeShared;
        auto color=[d newTextureWithDescriptor:td];
        CHECK(color);
        struct BlockCase { NSUInteger bytes, tileW, tileH; bool ok; };
        for (auto c:{BlockCase{20,0,0,true},BlockCase{28,0,0,true},BlockCase{32,32,32,true},
                     BlockCase{64,16,16,true},BlockCase{0,0,0,false},BlockCase{16,0,0,false},
                     BlockCase{22,0,0,false},BlockCase{32,16,32,false},BlockCase{32,4,4,false},
                     BlockCase{NSUIntegerMax-3,0,0,false}}) {
            const auto n=c.bytes;
            trace.draws=0;
            auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].loadAction=MTLLoadActionClear;
            pass.colorAttachments[0].storeAction=MTLStoreActionStore;
            pass.imageblockSampleLength=n;
            pass.tileWidth=c.tileW;
            pass.tileHeight=c.tileH;
            auto cmd=[queue commandBuffer];
            auto enc=[cmd renderCommandEncoderWithDescriptor:pass colorTexture:color];
            if (n && !c.ok) CHECK(!enc);
            else {
                CHECK(enc);
                if (n) {
                    auto native=(id<MTLRenderCommandEncoder>)enc;
                    CHECK(native.tileWidth==(c.tileW ?: 16) && native.tileHeight==native.tileWidth);
                }
                for (unsigned i=0;i<3;++i) {
                    [enc setRenderPipelineState:states[i]];
                    if (n) [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                }
                [enc endEncoding];
            }
            [cmd commit];
            [cmd waitUntilCompleted];
            if (c.ok) {
                if (cmd.error) NSLog(@"%@",cmd.error);
                CHECK(cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence && trace.draws==3);
            } else CHECK(cmd.status==MTLCommandBufferStatusError && !cmd.submittedFence && !trace.draws);
        }
        puts("PASS VectorKit 4 fragment block pipelines, 12 GMEM draws, 20/28/32/64 B, 16/32 tiles, 6 rejects");
        {
            // Real VectorKit stages access the three private planes at the
            // sample rate. Only the public color attachment resolves.
            for (unsigned n : {2u, 4u}) @autoreleasepool {
                auto msDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                     width:64 height:64 mipmapped:NO];
                msDesc.textureType = MTLTextureType2DMultisample;
                msDesc.sampleCount = n;
                msDesc.storageMode = MTLStorageModeMemoryless;
                msDesc.usage = MTLTextureUsageRenderTarget;
                auto msColor = [d newTextureWithDescriptor:msDesc];
                auto resDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                      width:64 height:64 mipmapped:NO];
                resDesc.storageMode = MTLStorageModeShared;
                resDesc.usage = MTLTextureUsageRenderTarget;
                auto resolved = [d newTextureWithDescriptor:resDesc];
                CHECK(msColor && resolved);
                pd.rasterSampleCount = n;
                auto msStates = [NSMutableArray<xMetalRenderPipelineState *> array];
                for (NSString *name in @[@"Flyover::clear_tile", @"Flyover::intermediate_resolve_tile",
                                          @"Flyover::final_resolve_color"]) {
                    auto f = [lib newFunctionWithName:name];
                    NSError *err = nil;
                    auto state = [d newRenderPipelineStateWithDescriptor:pd vertexFunction:v fragmentFunction:f error:&err];
                    if (err) NSLog(@"%ux %@ %@", n, name, err);
                    CHECK(state && !err && state.imageblockSampleLength == 20);
                    CHECK([state imageblockMemoryLengthForDimensions:MTLSizeMake(16,16,1)] == 20u * n * 16u * 16u);
                    const auto &shader = *state.fragment;
                    CHECK(shader.binary().sample_shading == bool(shader.interpolated().framebufferMask));
                    trace.blockFetchCounts[msStates.count] = shader.interpolated().framebufferCount();
                    trace.blockDescriptorCounts[msStates.count] = shader.interpolated().descriptorCount();
                    [msStates addObject:state];
                }
                auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
                pass.colorAttachments[0].texture = (id)msColor;
                pass.colorAttachments[0].resolveTexture = (id)resolved;
                pass.colorAttachments[0].loadAction = MTLLoadActionClear;
                pass.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
                pass.imageblockSampleLength = 32;
                trace.blockSamples = n;
                trace.blockResolve = resolved.backing->gpuAddress();
                trace.draws = 0;
                auto cmd = [queue commandBuffer];
                auto enc = [cmd replayRenderPass:pass];
                CHECK(enc);
                for (xMetalRenderPipelineState *state in msStates) {
                    [enc setRenderPipelineState:state];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                }
                [enc endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                if (cmd.error) NSLog(@"%ux VectorKit %@", n, cmd.error);
                CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence && trace.draws == 3);

                // A multisample imageblock PSO still requires a reservation.
                pass.imageblockSampleLength = 0;
                auto badCmd = [queue commandBuffer];
                auto badEnc = [badCmd replayRenderPass:pass];
                CHECK(badEnc);
                [badEnc setRenderPipelineState:msStates[0]];
                [badEnc endEncoding];
                [badCmd commit];
                [badCmd waitUntilCompleted];
                CHECK(badCmd.status == MTLCommandBufferStatusError && !badCmd.submittedFence);
                trace.blockSamples = 0;
            }
            pd.rasterSampleCount = 1;
            puts("PASS VectorKit 2x/4x fragment imageblocks with multisample fetch and resolve, two missing reservations rejected");
        }
        trace.draws=0;
        auto stage=[&](NSString *name,unsigned first,unsigned last) {
            auto values=[MTLFunctionConstantValues new];
            bool off=false;
            for (unsigned i=first;i<=last;++i) [values setConstantValue:&off type:MTLDataTypeBool atIndex:i];
            NSError *e=nil;
            auto fn=[lib newFunctionWithName:name constantValues:values error:&e];
            CHECK(fn && !e);
            return fn;
        };
        auto mesh=stage(@"Flyover::flyover_bindless_vertex",3,4);
        auto pixel=stage(@"Flyover::flyover_bindless_fragment",2,3);
        NSError *error=nil;
        auto pipeline=[d newRenderPipelineStateWithDescriptor:pd vertexFunction:mesh fragmentFunction:pixel error:&error];
        CHECK(pipeline && !error);
        auto splat=[d newRenderPipelineStateWithDescriptor:pd vertexFunction:stage(@"Flyover::splat_vertex",1,4)
                                    fragmentFunction:stage(@"Flyover::splat_fragment",1,1) error:&error];
        CHECK(splat && !error);
        auto make=[&](NSUInteger n){ return [d newBufferWithLength:n options:0]; };
        auto shared=make(16),table=make(524288),a=make(80),b=make(272),pos=make(128),uv=make(128);
        td.usage=MTLTextureUsageShaderRead;
        auto tex=[d newTextureWithDescriptor:td];
        CHECK(shared && table && a && b && pos && uv && tex);
        auto roots=static_cast<uint64_t *>(shared.contents);
        auto slots=static_cast<uint64_t *>(table.contents);
        roots[0]=a.gpuAddress;
        roots[1]=b.gpuAddress;
        trace.position=pos.gpuAddress+8;
        trace.uv=uv.gpuAddress+4;
        trace.texture=tex.backing->gpuAddress();
        slots[32768+17]=trace.uv;
        slots[49152+29]=[(id<MTLTexture>)tex gpuResourceID]._impl;
        auto residents=[(id<MTLDevice>)d newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
        CHECK(residents && !error);
        for (auto *buf:{a,b,pos,uv}) [residents addAllocation:(id)buf];
        [residents addAllocation:(id)tex];
        [residents commit];
        for (unsigned mode=0;mode<11;++mode) @autoreleasepool {
            const bool ok=mode<2 || mode==7 || mode==8;
            auto record=static_cast<uint32_t *>(b.contents);
            record[196/4]=mode==2 ? 16384 : 17;
            record[200/4]=mode==3 ? 16384 : 29;
            slots[17]=mode==4 ? pos.gpuAddress+128 : trace.position;
            auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].loadAction=MTLLoadActionClear;
            pass.colorAttachments[0].storeAction=MTLStoreActionStore;
            auto cmd=mode==1 ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
            auto enc=[cmd renderCommandEncoderWithDescriptor:pass colorTexture:color];
            CHECK(enc);
            [enc setRenderPipelineState:pipeline];
            [enc setVertexBuffer:shared offset:0 atIndex:0];
            [enc setVertexBuffer:table offset:0 atIndex:1];
            [enc setFragmentBuffer:shared offset:0 atIndex:0];
            [enc setFragmentBuffer:table offset:0 atIndex:1];
            if (mode!=7 && mode!=8 && mode!=10) {
                for (auto *buf:{a,b,pos,uv}) if (buf!=uv || mode!=5)
                    [enc useResource:(id)buf usage:MTLResourceUsageRead];
                if (mode!=6)
                    [enc useResource:(id)tex usage:MTLResourceUsageRead
                              stages:mode==9 ? MTLRenderStageVertex : MTLRenderStageFragment];
            }
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            if (mode==7) [(id<MTLCommandBuffer>)cmd useResidencySet:residents];
            if (mode==8) [(id<MTLCommandQueue>)queue addResidencySet:residents];
            [cmd commit];
            if (mode==8) [(id<MTLCommandQueue>)queue removeResidencySet:residents];
            [cmd waitUntilCompleted];
            if (ok && cmd.error) NSLog(@"%@",cmd.error);
            CHECK((cmd.status==MTLCommandBufferStatusCompleted)==ok && bool(cmd.submittedFence)==ok);
        }
        CHECK(trace.draws==4);
        puts("PASS VectorKit mesh and splat pipelines, 4 indexed PM4 draws, 7 stage, residency and range rejections");
        auto reset=[lib newFunctionWithName:@"DaVinci::resetLM"];
        auto clear=[d newComputePipelineStateWithFunction:reset error:&error];
        CHECK(reset && clear && !error);
        CHECK([clear imageblockMemoryLengthForDimensions:MTLSizeMake(8,8,1)]==256);
        CHECK([clear imageblockMemoryLengthForDimensions:MTLSizeMake(16,8,1)]==512);
        for (unsigned mode=0;mode<6;++mode) @autoreleasepool {
            auto cmd=mode==1 ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
            auto enc=[cmd computeCommandEncoder];
            CHECK(enc);
            if (mode!=1) [enc setComputePipelineState:clear];
            if (mode!=2) [enc setImageblockWidth:mode==1 || mode==3 ? 16 : 8 height:8];
            if (mode==1) [enc setComputePipelineState:clear];
            auto threads=MTLSizeMake(mode==1 ? 16 : 8,8,mode==4 ? 2 : 1);
            if (mode==5) [enc dispatchThreads:MTLSizeMake(15,24,1) threadsPerThreadgroup:threads];
            else [enc dispatchThreadgroups:MTLSizeMake(2,3,1) threadsPerThreadgroup:threads];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            if (mode<2 && cmd.error) NSLog(@"%@",cmd.error);
            CHECK((cmd.status==MTLCommandBufferStatusCompleted)==(mode<2) && bool(cmd.submittedFence)==(mode<2));
        }
        CHECK(trace.packedClears==2);
        puts("PASS VectorKit resetLM packed compute imageblocks, two local sizes and four rejected dispatches");
        // Synthetic constants isolate the fetch switch in the shipped Maps
        // stages. Exercise per-sample input, resolve and reset in one pass.
        {
            auto ribbon=[&](bool fetch,unsigned n,unsigned slot=0) {
                auto stage=[&](NSString *name,std::initializer_list<unsigned> ids) {
                    auto values=[MTLFunctionConstantValues new];
                    NSError *e=nil;
                    for (auto index:ids) {
                        bool value=index==0 && fetch;
                        [values setConstantValue:&value type:MTLDataTypeBool atIndex:index];
                    }
                    auto fn=[lib newFunctionWithName:name constantValues:values error:&e];
                    if(e) NSLog(@"%@",e);
                    CHECK(fn && !e);
                    return fn;
                };
                auto vertex=stage(@"PatternedRibbon::patternedRibbon_vertex",{1,2,5});
                auto fragment=stage(@"PatternedRibbon::patternedRibbon_fragment",{0,5,6,11});
                auto pd=[MTLRenderPipelineDescriptor new];
                pd.rasterSampleCount=n;
                pd.colorAttachments[slot].pixelFormat=MTLPixelFormatBGRA8Unorm_sRGB;
                pd.depthAttachmentPixelFormat=MTLPixelFormatDepth32Float_Stencil8;
                pd.stencilAttachmentPixelFormat=MTLPixelFormatDepth32Float_Stencil8;
                auto vd=[MTLVertexDescriptor vertexDescriptor];
                for(unsigned i=0;i<5;++i) {
                    vd.attributes[i].format=i<3?MTLVertexFormatFloat2:MTLVertexFormatFloat;
                    vd.attributes[i].bufferIndex=0;
                    vd.attributes[i].offset=i<4?i*8:28;
                }
                vd.layouts[0].stride=32;
                pd.vertexDescriptor=vd;
                NSError *err=nil;
                auto obj=[d newRenderPipelineStateWithDescriptor:pd vertexFunction:vertex fragmentFunction:fragment error:&err];
                if (n>4 || slot) CHECK(!obj && err);
                else CHECK(obj && !err);
                return obj;
            };
            auto make=[&](MTLPixelFormat format,unsigned n,MTLStorageMode mode,MTLTextureUsage usage) {
                auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:64 height:64 mipmapped:NO];
                td.textureType=n>1?MTLTextureType2DMultisample:MTLTextureType2D;
                td.sampleCount=n;
                td.storageMode=mode;
                td.usage=usage;
                return [d newTextureWithDescriptor:td];
            };
            auto src=make(MTLPixelFormatRGBA8Unorm,1,MTLStorageModeShared,MTLTextureUsageShaderRead);
            auto sampler=[d newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
            auto vb=[d newBufferWithLength:1024 options:0];
            auto constants=[d newBufferWithLength:4096 options:0];
            auto resolved=make(MTLPixelFormatBGRA8Unorm_sRGB,1,MTLStorageModeShared,MTLTextureUsageRenderTarget);
            CHECK(src && sampler && vb && constants && queue && resolved);
            CHECK(!ribbon(true,8) && !ribbon(true,4,1));
            for (unsigned n:{2,4,1}) for (bool mem:{false,true}) @autoreleasepool {
                trace.samples=n;
                auto mode=mem ? MTLStorageModeMemoryless : MTLStorageModePrivate;
                auto color=make(MTLPixelFormatBGRA8Unorm_sRGB,n,mode,MTLTextureUsageRenderTarget);
                auto depth=make(MTLPixelFormatDepth32Float_Stencil8,n,mode,MTLTextureUsageRenderTarget);
                CHECK(color && depth);
                auto rp=[xMetalRenderPassDescriptor new];
                rp.colorTexture=color;
                if (n>1) rp.resolveTexture=resolved;
                rp.loadAction=MTLLoadActionClear;
                rp.storeAction=n>1?MTLStoreActionMultisampleResolve:MTLStoreActionDontCare;
                rp.depthTexture=depth;
                rp.stencilTexture=depth;
                rp.depthLoadAction=rp.stencilLoadAction=MTLLoadActionClear;
                rp.depthStoreAction=rp.stencilStoreAction=MTLStoreActionDontCare;
                auto cmd=[queue commandBuffer];
                auto enc=[cmd renderCommandEncoderWithDescriptor:rp];
                CHECK(enc);
                for (bool fetch:{true,false}) {
                    auto pso=ribbon(fetch,n);
                    const auto &binary=pso.fragment->binary();
                    CHECK(binary.sample_shading==(n>1 && fetch));
                    CHECK(pso.fragment->interpolated().framebufferMask==unsigned(fetch));
                    if (fetch) {
                        trace.sampleReg=0xfc;
                        for (unsigned i=0;i<binary.input_count;++i) {
                            const auto &in=binary.inputs[i];
                            if (in.system && in.slot==29) {
                                CHECK(in.half && in.mask==1 && in.reg<0xfc && trace.sampleReg==0xfc);
                                trace.sampleReg=in.reg;
                            }
                        }
                        CHECK((trace.sampleReg!=0xfc)==(n>1));
                    }
                    [enc setRenderPipelineState:pso];
                    [enc setVertexBuffer:vb offset:0 atIndex:0];
                    for(unsigned i=1;i<=3;++i) [enc setVertexBuffer:constants offset:i*512 atIndex:i];
                    [enc setFragmentBuffer:constants offset:0 atIndex:0];
                    [enc setFragmentTexture:src atIndex:0];
                    [enc setFragmentSamplerState:sampler atIndex:0];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                }
                [enc endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                if (cmd.error) NSLog(@"%@",cmd.error);
                CHECK(cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence && !cmd.error);
            }
            CHECK(trace.ribbonDraws==12);
            trace.samples=0;
            puts("PASS VectorKit PatternedRibbon 1x/2x/4x private and memoryless GMEM fetch, 12 PM4 draws, 2 rejects");
        }
        if (argc==2) return 0;
        auto quartz=[d newLibraryWithFile:[NSString stringWithUTF8String:argv[2]] error:&error];
        CHECK(quartz && !error);
        for (NSString *name in @[@"backdrop_capture_compute_tile_lph",@"backdrop_capture_compute_tile_lpf"]) {
            auto values=[MTLFunctionConstantValues new];
            const bool off=false;
            for (unsigned index : {0,7,8,9,10,11,15,16,17,18,19,20,21,23,24,25,26,27,67,68,69,70})
                [values setConstantValue:&off type:MTLDataTypeBool atIndex:index];
            auto fn=[quartz newFunctionWithName:name constantValues:values error:&error];
            CHECK(fn && !error);
            auto state=[d newComputePipelineStateWithFunction:fn error:&error];
            if (error) NSLog(@"%@",error);
            CHECK(state && !error);
            auto *layout=[state generalTemplate];
            CHECK(layout && layout->imageblockSampleLength==([name hasSuffix:@"h"] ? 8u : 16u));
            CHECK([state imageblockMemoryLengthForDimensions:MTLSizeMake(32,32,1)]==
                  layout->imageblockSampleLength*1024);
            for (unsigned mode=0;mode<4;++mode) @autoreleasepool {
                auto cmd=[queue commandBuffer];
                auto e=[cmd computeCommandEncoder];
                [e setComputePipelineState:state];
                for (auto &s:layout->buffers) {
                    auto b=[d newBufferWithLength:std::max(4096u,s.minimumBytes) options:0];
                    CHECK(b);
                    [e setBuffer:b offset:0 atIndex:s.index];
                }
                auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                              width:64 height:64 mipmapped:NO];
                desc.storageMode=MTLStorageModeShared;
                for (auto &s:layout->samples) {
                    desc.usage=MTLTextureUsageShaderRead;
                    [e setTexture:[d newTextureWithDescriptor:desc] atIndex:s.index];
                }
                for (auto &s:layout->storages) if (mode!=3) {
                    desc.usage=MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
                    [e setTexture:[d newTextureWithDescriptor:desc] atIndex:s.index];
                }
                const NSUInteger side=mode==1 ? 16 : 32;
                if (mode!=2) [e setImageblockWidth:side height:side];
                [e dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(side,side,1)];
                [e endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                if (!mode && cmd.error) NSLog(@"%@",cmd.error);
                CHECK((cmd.status==MTLCommandBufferStatusCompleted)==(!mode) && bool(cmd.submittedFence)==(!mode));
            }
        }
        CHECK(trace.exports==2);
        puts("PASS QuartzCore two explicit 32x32 planes, private-memory PM4 and six invalid dispatches");
    }
}
