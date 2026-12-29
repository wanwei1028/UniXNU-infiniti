// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalLibrary.h"
#import "../xMetalRender.h"
#import "../System/LibraryFiles.h"
#import "../RecordedWork.hpp"
#include "TimelineChannel.hpp"
#include "../NativeSampler.hpp"
#include "xMetalGeneralCompute.hpp"
#include "A840ImageLayout.hpp"
#include <map>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
namespace air=xmetal::air;

@interface xMetalDevice (ArgumentComputeTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalComputePipelineState (ArgumentComputeTest)
- (const air::GeneralComputeLayout *)generalTemplate;
@end

namespace {
// Direct Metal ABI. Resource IDs and GPU addresses occupy different fields.
struct ImageList { MTLResourceID src[3], dst[2]; uint32_t selector, padding; };
struct BranchRoot { MTLGPUAddress links; };
struct Branches { MTLGPUAddress children[3]; uint32_t first, padding; };
struct BranchLeaf { MTLGPUAddress src,dst; uint32_t index,padding; };
static_assert(sizeof(ImageList)==48 && offsetof(ImageList,selector)==40 &&
              sizeof(BranchRoot)==8 && sizeof(Branches)==32 && offsetof(Branches,first)==24 &&
              sizeof(BranchLeaf)==24 && offsetof(BranchLeaf,dst)==8);

// Observe the submitted addresses rather than inferring binding success from
// the API return value. No shader execution is simulated by this channel.
struct Trace {
    unsigned launches=0, draws=0, copies=0, instances=1, baseInstance=0;
    bool vertex=false;
    bool bank=false, combined=false, multi=false, mixed=false;
    std::array<uint32_t,4> directState{};
    uint64_t direct=0;
    uint64_t stream=0;
    std::vector<uint8_t> records;
    uint64_t selectorAddress=0;
    uint32_t selector=0;
    std::vector<uint64_t> buffers, samples;
    std::vector<xmetal::a8xx::ImageView> shapes;
    std::vector<std::array<uint32_t,4>> samplers;
    std::map<unsigned,uint32_t> regs;
    void inspect(HostChannel &host,uint64_t address,unsigned words,unsigned depth=0) {
        CHECK(depth<3 && words && words<=0xfffff);
        auto *p=reinterpret_cast<const uint32_t *>(host.translate(address,words*4,1));
        for (unsigned i=0;i<words;) {
            auto header=p[i++],type=header>>28,n=header&(type==4 ? 127u : 16383u);
            CHECK((type==4 || type==7) && i+n<=words);
            if (type==4) {
                for (unsigned j=0;j<n;++j) regs[((header>>8)&0x3ffff)+j]=p[i+j];
            } else if (((header>>16)&127)==0x3f) {
                CHECK(n==3);
                inspect(host,p[i]|(uint64_t(p[i+1])<<32),p[i+2],depth+1);
            } else if (((header>>16)&127)==0x38) {
                CHECK(n==3 && p[i+1]==instances && regs.at(0xa00f)==baseInstance);
                if (vertex && !records.empty()) {
                    const uint64_t at=regs.at(0xa010)|(uint64_t(regs.at(0xa011))<<32);
                    CHECK(!stream || at==stream);
                    CHECK(regs.at(0xa012)==records.size() && regs.at(0xa013)==16 &&
                          (regs.at(0xa090)&0x20000) && regs.at(0xa091)==1);
                    CHECK(!std::memcmp(records.data(),host.translate(at,records.size(),stream ? 3 : 1),records.size()));
                    ++draws;
                    i+=n;
                    continue;
                }
                if (bank) {
                    const unsigned expectedMask = combined ? 3u : (1u << unsigned(vertex));
                    CHECK(regs.at(0xab08)==expectedMask && regs.at(0xa9c0)==expectedMask);
                    uint64_t previous=0;
                    for (unsigned set=0;set<2;++set) {
                        const unsigned config=regs.at(set ? 0xa823 : 0xab04);
                        if (!combined && set!=unsigned(vertex)) { CHECK(!(config&3)); continue; }
                        const bool regular=(combined || mixed) && !set;
                        CHECK((config&3)==(samplers.empty() ? 1u : 3u) && ((config>>9)&255u)==unsigned(regular) &&
                              ((config>>17)&31u)==unsigned(regular) &&
                              regs.at(set ? 0xa822 : 0xa9a7)==unsigned(regular));
                        if (regular) {
                            const uint64_t base=regs.at(0xa9e4)|(uint64_t(regs.at(0xa9e5))<<32);
                            auto *desc=reinterpret_cast<const uint32_t *>(host.translate(base,64,1));
                            CHECK((desc[0]|(uint64_t(desc[1]&0x1ffffu)<<32))==direct);
                            if (mixed) {
                                const uint64_t at=regs.at(0xa9e0)|(uint64_t(regs.at(0xa9e1))<<32);
                                CHECK(!std::memcmp(host.translate(at,16,1),directState.data(),16));
                            }
                        }
                        const unsigned base=0xab0a+set*2;
                        const uint64_t word=regs.at(base)|(uint64_t(regs.at(base+1))<<32);
                        CHECK((word&63)==3 && word!=previous);
                        previous=word;
                        const size_t nt=combined && set ? 32 : samples.size();
                        const size_t ns=combined && set ? 17 : samplers.size();
                        auto *t=reinterpret_cast<const uint32_t *>(host.translate(word&~63ull,(nt+ns)*64,1));
                        size_t firstView=0,firstState=0;
                        auto group=[&](size_t views,size_t states) {
                            for (size_t j=0;j<views;++j,t+=16) {
                                if (!shapes.empty()) CHECK(!std::memcmp(t,shapes.at(firstView).sampled.data(),64));
                                CHECK((t[0]|(uint64_t(t[1]&0x1ffffu)<<32))==samples.at(firstView++));
                            }
                            for (size_t j=0;j<states;++j,t+=16) {
                                CHECK(!std::memcmp(t,samplers.at(firstState++).data(),16));
                                for (unsigned k=4;k<16;++k) CHECK(!t[k]);
                            }
                        };
                        if (multi) group(nt==32 ? 16 : 17,ns==32 ? 16 : ns==2 ? 1 : 2);
                        group(nt-firstView,ns-firstState);
                        CHECK(firstView==nt && firstState==ns);
                    }
                    ++draws;
                    i+=n;
                    continue;
                }
                CHECK(regs.at(vertex ? 0xa822 : 0xa9a7)==samples.size() && !samples.empty() && samples.size()<=16);
                const auto config=regs.at(vertex ? 0xa823 : 0xab04);
                CHECK(((config>>9)&255u)==samples.size() && ((config>>17)&31u)==samples.size());
                const auto base=vertex ? 0xa8a8 : 0xa9e4;
                const uint64_t at=regs.at(base)|(uint64_t(regs.at(base+1))<<32);
                auto *t=reinterpret_cast<const uint32_t *>(host.translate(at,samples.size()*64,1));
                for (auto va:samples) {
                    CHECK(va==(t[0]|(uint64_t(t[1]&0x1ffffu)<<32)));
                    t+=16;
                }
                if (!samplers.empty()) {
                    CHECK(samplers.size()==samples.size());
                    const auto sampler=vertex ? 0xa8a0 : 0xa9e0;
                    const uint64_t sa=regs.at(sampler)|(uint64_t(regs.at(sampler+1))<<32);
                    const size_t bytes=samplers.size()*sizeof(samplers.front());
                    CHECK(sa==at+64*samples.size() && !std::memcmp(samplers.data(),host.translate(sa,bytes,1),bytes));
                }
                ++draws;
            } else if (((header>>16)&127)==0x33) {
                CHECK(n==4 && p[i+1]==1 && p[i+2]==1 && p[i+3]==1);
                auto table=[&](unsigned base,unsigned count,const auto &expected) {
                    CHECK(regs.at(count)==expected.size());
                    if (expected.empty()) return;
                    uint64_t address=regs.at(base)|(uint64_t(regs.at(base+1))<<32);
                    auto *d=reinterpret_cast<const uint32_t *>(host.translate(address,expected.size()*64,1));
                    for (auto va:expected) {
                        CHECK(va==(d[0]|(uint64_t(d[1]&0x1ffffu)<<32)));
                        d+=16;
                    }
                };
                table(0xa9f8,0xaa00,buffers);
                table(0xa9e6,0xa9ba,samples);
                if (!samplers.empty()) {
                    const uint64_t at=regs.at(0xa9e2)|(uint64_t(regs.at(0xa9e3))<<32);
                    const size_t bytes=samplers.size()*sizeof(samplers.front());
                    CHECK(!std::memcmp(samplers.data(),host.translate(at,bytes,1),bytes));
                }
                if (selectorAddress) {
                    uint32_t actual=0;
                    std::memcpy(&actual,host.translate(selectorAddress,sizeof(actual),3),sizeof(actual));
                    CHECK(actual==selector);
                }
                ++launches;
            }
            i+=n;
        }
    }
};

// The two GPU indices are independent. A different value and a different
// guarded destination at every coordinate expose a transposed or lost index.
void dualIndex(id<MTLDevice> device,NSString *path,Trace *trace,TimelineChannel *wire)
{
    struct Row { MTLGPUAddress src[3], dst[3]; };
    struct Root { MTLGPUAddress children[2]; };
    static_assert(sizeof(Row)==48 && offsetof(Row,dst)==24 && sizeof(Root)==16);
    const bool apple=!trace;
    NSError *error=nil;
    auto library=[device newLibraryWithURL:[NSURL fileURLWithPath:path] error:&error];
    auto fn=[library newFunctionWithName:@"dualIndex"];
    auto pipeline=[device newComputePipelineStateWithFunction:fn error:&error];
    auto queue=[device newCommandQueue];
    CHECK(library && fn && pipeline && !error && queue);
    auto buffer=[&] { return [device newBufferWithLength:256 options:MTLResourceStorageModeShared]; };
    id<MTLBuffer> root=buffer(), producer=buffer(), rows[]={buffer(),buffer()};
    id<MTLBuffer> inputs[6],outputs[6];
    for (unsigned k=0;k<6;++k) {
        inputs[k]=buffer();
        outputs[k]=buffer();
        CHECK(inputs[k] && outputs[k]);
    }
    CHECK(root && producer && rows[0] && rows[1]);
    for (unsigned mode=0;mode<(apple ? 3u : 10u);++mode) @autoreleasepool {
        const bool valid=mode<3, late=mode==1 || mode==2;
        Root top{};
        Row child[2]{};
        for (unsigned y=0;y<2;++y) {
            top.children[y]=rows[y].gpuAddress+32;
            for (unsigned x=0;x<3;++x) {
                const unsigned k=y*3+x;
                child[y].src[x]=inputs[k].gpuAddress+4*(k+1);
                child[y].dst[x]=outputs[k].gpuAddress+4*(k+8);
                auto *in=static_cast<float *>(inputs[k].contents);
                auto *out=static_cast<float *>(outputs[k].contents);
                std::fill_n(in,64,-100.0f);
                std::fill_n(out,64,-200.0f);
                in[k+1]=float(10*mode+k);
            }
        }
        const auto prior=wire ? wire->snapshot().submissions : 0;
        const auto launches=trace ? trace->launches : 0;
        if (trace) {
            trace->samples.clear();
            trace->samplers.clear();
            trace->selectorAddress=0;
            trace->buffers={root.gpuAddress+16,top.children[0],top.children[1]};
            for (auto &r:child) for (auto a:r.src) trace->buffers.push_back(a);
            for (auto &r:child) for (auto a:r.dst) trace->buffers.push_back(a);
        }
        if (mode==3) top.children[1]=rows[1].gpuAddress+rows[1].length-8;
        if (mode==4) child[1].src[2]+=2;
        if (mode==5) child[0].dst[1]=outputs[1].gpuAddress+outputs[1].length;
        if (mode==6) child[1].dst[2]=child[0].dst[0];
        auto cmd=[queue commandBuffer];
        if (late) {
            const auto length=mode==1 ? sizeof(top) : sizeof(Row);
            if (mode==1) {
                std::memcpy(producer.contents,&top,length);
                std::swap(top.children[0],top.children[1]);
            } else {
                std::memcpy(producer.contents,child+1,length);
                std::swap(child[1].src[1],child[1].src[2]);
            }
            auto blit=[cmd blitCommandEncoder];
            [blit copyFromBuffer:producer sourceOffset:0 toBuffer:mode==1 ? root : rows[1]
                  destinationOffset:mode==1 ? 16 : 32 size:length];
            [blit endEncoding];
        }
        std::memcpy(static_cast<char *>(root.contents)+16,&top,sizeof(top));
        for (unsigned y=0;y<2;++y) std::memcpy(static_cast<char *>(rows[y].contents)+32,child+y,sizeof(Row));
        auto cs=[cmd computeCommandEncoder];
        [cs setComputePipelineState:pipeline];
        [cs setBuffer:root offset:16 atIndex:1];
        [cs useResource:rows[0] usage:MTLResourceUsageRead];
        if (mode!=7) [cs useResource:rows[1] usage:MTLResourceUsageRead];
        for (unsigned k=0;k<6;++k) {
            if (mode!=8 || k!=5) [cs useResource:inputs[k] usage:MTLResourceUsageRead];
            [cs useResource:outputs[k] usage:mode==9 && k==4 ? MTLResourceUsageRead : MTLResourceUsageWrite];
        }
        [cs dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(3,2,1)];
        [cs endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        if ((cmd.status==MTLCommandBufferStatusCompleted)!=valid) NSLog(@"dualIndex mode %u %@",mode,cmd.error);
        CHECK((cmd.status==MTLCommandBufferStatusCompleted)==valid);
        if (trace) {
            CHECK(trace->launches==launches+unsigned(valid));
            CHECK(wire->snapshot().submissions==prior+unsigned(valid)+unsigned(late));
        } else {
            for (unsigned k=0;k<6;++k) for (unsigned j=0;j<64;++j) {
                CHECK(static_cast<float *>(outputs[k].contents)[j]==(j==k+8 ? float(10*mode+k+1) : -200.f));
                CHECK(static_cast<float *>(inputs[k].contents)[j]==(j==k+1 ? float(10*mode+k) : -100.f));
            }
        }
    }
    if (apple) puts("PASS Apple GPU dualIndex 2x3, 18 values, late parent and child copies, input and output guards");
    else puts("PASS xMetal dualIndex 2x3, 15 descriptors per launch, 3 launches, 2 late copies, 7 rejected bindings");
}

void selectedChildren(id<MTLDevice> device,id<MTLLibrary> library,Trace *trace,TimelineChannel *wire)
{
    if (trace) *trace=Trace{};
    constexpr unsigned n=32;
    auto queue=[device newCommandQueue];
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                           width:n height:4 mipmapped:NO];
    td.storageMode=MTLStorageModeShared;
    td.usage=MTLTextureUsageRenderTarget;
    auto color=[device newTextureWithDescriptor:td];
    td.width=td.height=2;
    td.usage=MTLTextureUsageShaderRead;
    auto sd=[MTLSamplerDescriptor new];
    sd.supportArgumentBuffers=YES;
    id<MTLSamplerState> states[2]{};
    states[0]=[device newSamplerStateWithDescriptor:sd];
    sd.minFilter=sd.magFilter=MTLSamplerMinMagFilterLinear;
    states[1]=[device newSamplerStateWithDescriptor:sd];
    id<MTLTexture> textures[2]{};
    for (unsigned j=0;j<2;++j) {
        textures[j]=[device newTextureWithDescriptor:td];
        CHECK(textures[j]);
        if (!trace) {
            uint8_t px[4][4]{};
            for (unsigned i=0;i<4;++i) {
                px[i][0]=21+j;
                px[i][1]=16+192*(i&1);
                px[i][3]=255;
            }
            [textures[j] replaceRegion:MTLRegionMake2D(0,0,2,2) mipmapLevel:0 withBytes:px bytesPerRow:8];
        }
    }
    CHECK(queue && color && states[0] && states[1]);
    for (NSString *name in @[@"fsChildArray",@"csChildArray",@"fsChildChain",@"csChildChain"]) {
        const bool chain=[name hasSuffix:@"Chain"];
        const bool graphics=[name hasPrefix:@"fs"];
        NSError *error=nil;
        auto fn=[library newFunctionWithName:name];
        id<MTLRenderPipelineState> drawPS=nil;
        id<MTLComputePipelineState> computePS=nil;
        if (graphics) {
            auto vertex=[library newFunctionWithName:@"argumentVertex"];
            auto pd=[MTLRenderPipelineDescriptor new];
            pd.colorAttachments[0].pixelFormat=color.pixelFormat;
            if (trace) drawPS=(id)[(xMetalDevice *)device newRenderPipelineStateWithDescriptor:pd
                                     vertexFunction:(id)vertex fragmentFunction:(id)fn error:&error];
            else {
                pd.vertexFunction=vertex;
                pd.fragmentFunction=fn;
                drawPS=[device newRenderPipelineStateWithDescriptor:pd error:&error];
            }
        } else computePS=[device newComputePipelineStateWithFunction:fn error:&error];
        if (error) NSLog(@"%@ %@",name,error);
        CHECK(fn && !error && (graphics ? bool(drawPS) : bool(computePS)));
        auto buffer=[&](unsigned size){return [device newBufferWithLength:size options:MTLResourceStorageModeShared];};
        for (unsigned trial=0;trial<(trace ? (chain ? 16u : 12u) : 3u);++trial) @autoreleasepool {
            const bool valid=trial<3;
            const auto before=wire ? wire->snapshot().submissions : 0;
            const auto commands=trace ? trace->draws+trace->launches : 0;
            auto cmd=[queue commandBuffer];
            auto out=buffer(n*4+512),root=buffer(chain ? 24 : 32);
            auto links=chain ? buffer(32) : root;
            id<MTLBuffer> children[2]={buffer(32),buffer(32)};
            CHECK(out && root && children[0] && children[1]);
            CHECK(links);
            auto *table=static_cast<MTLGPUAddress *>(links.contents)+2;
            if (chain) static_cast<MTLGPUAddress *>(root.contents)[2]=links.gpuAddress+
                (trial==14 ? 22 : trial==15 ? 32 : 24);
            std::memset(out.contents,0xab,out.length);
            for (unsigned j=0;j<2;++j) {
                table[j]=children[j].gpuAddress+16;
                auto *ids=static_cast<MTLResourceID *>(children[j].contents)+2;
                ids[0]=textures[j].gpuResourceID;
                ids[1]=states[j].gpuResourceID;
            }
            auto *last=static_cast<MTLResourceID *>(children[1].contents)+2;
            if (trial==3) table[1]+=2;
            if (trial==4) table[1]+=8;
            if (trial==5) last[0]=states[1].gpuResourceID;
            if (trial==6) last[1]=textures[1].gpuResourceID;
            if (trial==1 || trial==2 || trial==11) {
                const uint64_t src[2]={trial==2 ? textures[1].gpuResourceID._impl : table[1],
                    trial==2 ? states[0].gpuResourceID._impl : trial==11 ? 0 : table[0]};
                auto upload=[device newBufferWithBytes:src length:16 options:MTLResourceStorageModeShared];
                auto blit=[cmd blitCommandEncoder];
                [blit copyFromBuffer:upload sourceOffset:0 toBuffer:trial==2 ? children[1] : links
                    destinationOffset:16 size:16];
                [blit endEncoding];
            }
            if (trace) {
                trace->buffers={root.gpuAddress+16,out.gpuAddress+256};
                trace->samples.clear();
                trace->samplers.clear();
                if (chain) trace->buffers.push_back(links.gpuAddress+24);
                for (unsigned j=0;j<(chain ? 1u : 2u);++j) {
                    const unsigned v=(chain ? 1u : j)^unsigned(trial==1);
                    trace->buffers.push_back(children[v].gpuAddress+16);
                    trace->samples.push_back([(xMetalTexture *)textures[v] backing]->gpuAddress());
                    sm8850gpu::draw::FragmentSampler state{};
                    std::array<uint32_t,4> encoded{};
                    auto *expected=(xMetalSamplerState *)states[trial==2 ? 0 : v];
                    CHECK(fragmentSampler((xMetalDevice *)device,expected,j,state) &&
                          sm8850gpu::draw::detail::sampledSampler(state,encoded.data()));
                    trace->samplers.push_back(encoded);
                }
            }
            if (graphics) {
                auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
                pass.colorAttachments[0].loadAction=MTLLoadActionClear;
                pass.colorAttachments[0].storeAction=MTLStoreActionStore;
                id<MTLRenderCommandEncoder> draw;
                if (trace) draw=(id)[(xMetalCommandBuffer *)cmd renderCommandEncoderWithDescriptor:pass colorTexture:(id)color];
                else {pass.colorAttachments[0].texture=color; draw=[cmd renderCommandEncoderWithDescriptor:pass];}
                [draw setRenderPipelineState:drawPS];
                [draw setFragmentBuffer:root offset:trial==7 ? 24 : 16 atIndex:4];
                if (chain && trial!=12) [draw useResource:links usage:trial==13 ? MTLResourceUsageWrite :
                    MTLResourceUsageRead stages:MTLRenderStageFragment];
                for (unsigned j=0;j<2;++j) {
                    if (!j || trial!=8) [draw useResource:children[j] usage:j && trial==9 ? MTLResourceUsageWrite :
                                         MTLResourceUsageRead stages:MTLRenderStageFragment];
                    if (!j || trial!=10) [draw useResource:textures[j] usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
                }
                [draw drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [draw endEncoding];
            } else {
                auto cs=[cmd computeCommandEncoder];
                [cs setComputePipelineState:computePS];
                [cs setBuffer:root offset:trial==7 ? 24 : 16 atIndex:4];
                if (chain && trial!=12) [cs useResource:links usage:trial==13 ? MTLResourceUsageWrite : MTLResourceUsageRead];
                [cs setBuffer:out offset:256 atIndex:6];
                for (unsigned j=0;j<2;++j) {
                    if (!j || trial!=8) [cs useResource:children[j] usage:j && trial==9 ? MTLResourceUsageWrite : MTLResourceUsageRead];
                    if (!j || trial!=10) [cs useResource:textures[j] usage:MTLResourceUsageRead];
                }
                [cs dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(n,1,1)];
                [cs endEncoding];
            }
            [cmd commit]; [cmd waitUntilCompleted];
            if ((cmd.status==MTLCommandBufferStatusCompleted)!=valid) NSLog(@"%@ trial %u %@",name,trial,cmd.error);
            CHECK((cmd.status==MTLCommandBufferStatusCompleted)==valid);
            if (trace) {
                CHECK(trace->draws+trace->launches==commands+unsigned(valid));
                // Compute resolves child addresses after the blit retires.
                // Graphics can forward complete writes while recording.
                const auto submissions=valid ? 1u+unsigned(!graphics && trial!=0) : 0u;
                CHECK(wire->snapshot().submissions==before+submissions);
            } else {
                uint8_t px[4][n][4]{};
                auto *data=static_cast<uint8_t *>(out.contents);
                if (graphics) [color getBytes:px bytesPerRow:4*n fromRegion:MTLRegionMake2D(0,0,n,4) mipmapLevel:0];
                else for (unsigned j=0;j<256;++j) CHECK(data[j]==0xab && data[256+n*4+j]==0xab);
                for (unsigned i=0;i<(graphics ? n*4 : n);++i) {
                    auto *v=graphics ? px[i/n][i%n] : data+256+i*4;
                    const unsigned view=(chain ? 1u : i&1)^unsigned(trial==1);
                    CHECK(v[0]==21+view && v[1]==(view && trial!=2 ? 64 : 16) && !v[2] && v[3]==255);
                }
            }
        }
    }
    for (unsigned rows:{2u,3u}) {
        auto fn=[library newFunctionWithName:rows==2 ? @"csChildRows" : @"csChildRows3"];
        NSError *error=nil;
        auto pipeline=[device newComputePipelineStateWithFunction:fn error:&error];
        CHECK(fn && pipeline && !error);
        for (unsigned trial=0;trial<(trace ? 12u : 3u);++trial) @autoreleasepool {
            auto buffer=[&](unsigned bytes){return [device newBufferWithLength:bytes options:MTLResourceStorageModeShared];};
            auto cmd=[queue commandBuffer];
            auto root=buffer(24),child=buffer((rows+1)*16),out=buffer(n*4+512);
            CHECK(root && child && out);
            auto *cell=static_cast<MTLGPUAddress *>(root.contents)+2;
            *cell=child.gpuAddress+16;
            auto *pairs=static_cast<MTLResourceID *>(child.contents)+2;
            auto *values=static_cast<uint8_t *>(out.contents);
            std::memset(values,0xab,out.length);
            const auto before=trace ? trace->launches : 0;
            const auto prior=wire ? wire->snapshot().submissions : 0;
            if (trace) {
                trace->buffers={root.gpuAddress+16,out.gpuAddress+256,child.gpuAddress+16};
                trace->samples.clear();
                trace->samplers.clear();
            }
            for (unsigned row=0;row<rows;++row) {
                const auto j=row&1;
                pairs[2*row]=textures[j].gpuResourceID;
                pairs[2*row+1]=states[j].gpuResourceID;
                if (trace) {
                    trace->samples.push_back([(xMetalTexture *)textures[j] backing]->gpuAddress());
                    sm8850gpu::draw::FragmentSampler state{};
                    std::array<uint32_t,4> encoded{};
                    auto *expected=(xMetalSamplerState *)states[trial==2 ? 0 : j];
                    CHECK(fragmentSampler((xMetalDevice *)device,expected,row,state) &&
                          sm8850gpu::draw::detail::sampledSampler(state,encoded.data()));
                    trace->samplers.push_back(encoded);
                }
            }
            if (trial==1 || trial==2 || trial==11) {
                const uint64_t word=trial==11 ? 0 : trial==2 ? states[0].gpuResourceID._impl : *cell;
                auto src=[device newBufferWithBytes:&word length:8 options:MTLResourceStorageModeShared];
                if (trial==1) *cell=0;
                if (trial==2) pairs[3]={};
                auto blit=[cmd blitCommandEncoder];
                [blit copyFromBuffer:src sourceOffset:0 toBuffer:trial==2 ? child : root
                    destinationOffset:trial==2 ? 40 : 16 size:8];
                [blit endEncoding];
            }
            if (trial==3) *cell+=2;
            if (trial==4) *cell+=8;
            if (trial==5) pairs[2*rows-2]=states[0].gpuResourceID;
            if (trial==6) pairs[2*rows-1]=textures[0].gpuResourceID;
            auto cs=[cmd computeCommandEncoder];
            [cs setComputePipelineState:pipeline];
            [cs setBuffer:root offset:trial==7 ? 24 : 16 atIndex:4];
            [cs setBuffer:out offset:256 atIndex:6];
            if (trial!=8) [cs useResource:child usage:trial==9 ? MTLResourceUsageWrite : MTLResourceUsageRead];
            [cs useResource:textures[0] usage:MTLResourceUsageRead];
            if (trial!=10) [cs useResource:textures[1] usage:MTLResourceUsageRead];
            [cs dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(n,1,1)];
            [cs endEncoding];
            [cmd commit]; [cmd waitUntilCompleted];
            if ((cmd.status==MTLCommandBufferStatusCompleted)!=(trial<3)) NSLog(@"rows %u trial %u %@",rows,trial,cmd.error);
            CHECK((cmd.status==MTLCommandBufferStatusCompleted)==(trial<3));
            if (trace) {
                CHECK(trace->launches==before+unsigned(trial<3));
                CHECK(wire->snapshot().submissions==prior+(trial<3 ? 1u+unsigned(trial!=0) : 0u));
            } else {
                for (unsigned j=0;j<256;++j) CHECK(values[j]==0xab && values[256+n*4+j]==0xab);
                for (unsigned j=0;j<n;++j) {
                    auto *v=values+256+4*j;
                    const auto view=(j%rows)&1;
                    CHECK(v[0]==21+view && v[1]==(view && trial!=2 ? 64 : 16) && !v[2] && v[3]==255);
                }
            }
        }
    }
    if (trace) {
        CHECK(trace->draws==6 && trace->launches==12 && trace->copies==12);
        puts("PASS dynamic child addresses, chains and indexed rows, 12 PM4 dispatches and 6 draws, 12 copies and 62 rejects");
    } else puts("PASS Apple GPU dynamic child addresses, chains and indexed rows, 768 pixels and 384 vectors including late parent and child copies");
}

void bankBindings(id<MTLDevice> device,id<MTLLibrary> library,Trace *trace,TimelineChannel *wire,NSString *name)
{
    const bool depth=[name isEqualToString:@"fsDepth33"], integer=[name isEqualToString:@"fsUIntRead17"];
    const unsigned count=depth ? 33 : 17;
    if (trace) *trace=Trace{};
    auto queue=[device newCommandQueue];
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                           width:64 height:4 mipmapped:NO];
    td.storageMode=MTLStorageModeShared;
    td.usage=MTLTextureUsageRenderTarget;
    auto color=[device newTextureWithDescriptor:td];
    td.usage=MTLTextureUsageShaderRead;
    if (!depth && !integer) td.pixelFormat=MTLPixelFormatR16Uint;
    auto wrong=[device newTextureWithDescriptor:td];
    td.width=32;
    td.height=16;
    td.pixelFormat=integer ? MTLPixelFormatR16Uint : MTLPixelFormatRGBA8Unorm;
    if (depth) {
        td.pixelFormat=MTLPixelFormatDepth32Float;
        td.storageMode=MTLStorageModePrivate;
        td.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
    }
    id<MTLTexture> planes[2]{[device newTextureWithDescriptor:td],[device newTextureWithDescriptor:td]};
    auto sd=[MTLSamplerDescriptor new];
    sd.supportArgumentBuffers=YES;
    auto state=[device newSamplerStateWithDescriptor:sd];
    auto vertex=[library newFunctionWithName:@"argumentVertex"];
    auto fragment=[library newFunctionWithName:name];
    auto pd=[MTLRenderPipelineDescriptor new];
    pd.colorAttachments[0].pixelFormat=color.pixelFormat;
    NSError *error=nil;
    id<MTLRenderPipelineState> pipeline;
    if (trace) pipeline=(id)[(xMetalDevice *)device newRenderPipelineStateWithDescriptor:pd
                            vertexFunction:(id)vertex fragmentFunction:(id)fragment error:&error];
    else {
        pd.vertexFunction=vertex;
        pd.fragmentFunction=fragment;
        pipeline=[device newRenderPipelineStateWithDescriptor:pd error:&error];
    }
    if (error) NSLog(@"%@ %@",name,error);
    CHECK(queue && color && wrong && planes[0] && planes[1] && state && vertex && fragment && pipeline && !error);
    for (unsigned mode=0;mode<(trace ? 6u : 2u);++mode) @autoreleasepool {
        const bool valid=mode<2,late=mode==1;
        const auto before=wire ? wire->snapshot().submissions : 0;
        auto cmd=[queue commandBuffer];
        auto root=[device newBufferWithLength:16+8*(count+unsigned(depth)) options:MTLResourceStorageModeShared];
        auto *ids=static_cast<MTLResourceID *>(root.contents)+2;
        if (trace) {
            trace->bank=true;
            trace->samples.clear();
            sm8850gpu::draw::FragmentSampler sampler{};
            std::array<uint32_t,4> encoded{};
            CHECK(fragmentSampler((xMetalDevice *)device,(xMetalSamplerState *)state,0,sampler) &&
                  sm8850gpu::draw::detail::sampledSampler(sampler,encoded.data()));
            trace->samplers.clear();
            if (depth) trace->samplers={encoded};
        } else if (!depth) {
            for (unsigned i=0;i<2;++i) {
                std::array<uint16_t,32*16*2> data{};
                auto *bytes=reinterpret_cast<uint8_t *>(data.data());
                if (integer) data[2*32+1]=i ? 191 : 64;
                else std::memset(bytes+(2*32+1)*4,i ? 191 : 64,4);
                [planes[i] replaceRegion:MTLRegionMake2D(0,0,32,16) mipmapLevel:0
                               withBytes:bytes bytesPerRow:integer ? 64 : 128];
            }
        } else for (unsigned i=0;i<2;++i) {
            auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
            pass.depthAttachment.texture=planes[i];
            pass.depthAttachment.loadAction=MTLLoadActionClear;
            pass.depthAttachment.storeAction=MTLStoreActionStore;
            pass.depthAttachment.clearDepth=i ? .75 : .25;
            [[cmd renderCommandEncoderWithDescriptor:pass] endEncoding];
        }
        for (unsigned i=0;i<count;++i) {
            ids[i]=planes[i&1].gpuResourceID;
            if (trace) trace->samples.push_back([(xMetalTexture *)planes[(i&1) || (late && i==count-1)] backing]->gpuAddress());
        }
        if (depth) ids[count]=state.gpuResourceID;
        if (late) {
            auto src=[device newBufferWithBytes:ids+1 length:8 options:MTLResourceStorageModeShared];
            auto blit=[cmd blitCommandEncoder];
            [blit copyFromBuffer:src sourceOffset:0 toBuffer:root destinationOffset:16+(count-1)*8 size:8];
            [blit endEncoding];
        }
        if (mode==3) ids[count-1]=wrong.gpuResourceID;
        if (mode==4) {
            if (depth) ids[count]=planes[0].gpuResourceID;
            else ids[count-1]=state.gpuResourceID;
        }
        auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].loadAction=MTLLoadActionClear;
        pass.colorAttachments[0].storeAction=MTLStoreActionStore;
        id<MTLRenderCommandEncoder> draw;
        if (trace) draw=(id)[(xMetalCommandBuffer *)cmd renderCommandEncoderWithDescriptor:pass colorTexture:(id)color];
        else {
            pass.colorAttachments[0].texture=color;
            draw=[cmd renderCommandEncoderWithDescriptor:pass];
        }
        [draw setRenderPipelineState:pipeline];
        [draw setFragmentBuffer:root offset:mode==2 ? 24 : 16 atIndex:4];
        [draw useResource:planes[0] usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
        if (mode!=5) [draw useResource:planes[1] usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
        if (mode==3) [draw useResource:wrong usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
        [draw drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [draw endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        if ((cmd.status==MTLCommandBufferStatusCompleted)!=valid) NSLog(@"%@ mode %u %@",name,mode,cmd.error);
        CHECK((cmd.status==MTLCommandBufferStatusCompleted)==valid);
        if (trace) CHECK(wire->snapshot().submissions==before+unsigned(valid));
        else {
            uint8_t pixels[4][64][4]{};
            [color getBytes:pixels bytesPerRow:256 fromRegion:MTLRegionMake2D(0,0,64,4) mipmapLevel:0];
            for (unsigned y=0;y<4;++y) for (unsigned x=0;x<64;++x) {
                const uint8_t expected=(x%count)&1 || (late && x%count==count-1) ? 191 : 64;
                for (unsigned c=0;c<4;++c)
                    CHECK(pixels[y][x][c]==(integer && c ? unsigned(c==3) : expected));
            }
        }
    }
    if (trace) CHECK(trace->draws==2 && trace->copies==1);
    std::printf("PASS %s %s %s\n", trace ? "PM4" : "Apple",name.UTF8String,
                trace ? "2 draws, 1 late replacement and 4 rejected bindings" : "512 RGBA pixels and late final ID");
}
void runtimeBindings(id<MTLDevice> device,id<MTLLibrary> library,Trace *trace,TimelineChannel *wire)
{
    if (trace) *trace=Trace{};
    auto queue=[device newCommandQueue];
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                           width:32 height:16 mipmapped:NO];
    td.storageMode=MTLStorageModeShared;
    td.usage=MTLTextureUsageShaderRead;
    id<MTLTexture> planes[2]{[device newTextureWithDescriptor:td],[device newTextureWithDescriptor:td]};
    auto sd=[MTLSamplerDescriptor new];
    sd.supportArgumentBuffers=YES;
    auto state=[device newSamplerStateWithDescriptor:sd];
    auto vertex=[library newFunctionWithName:@"argumentVertex"];
    auto fragment=[library newFunctionWithName:@"fsRowsUnbounded"];
    auto pd=[MTLRenderPipelineDescriptor new];
    pd.colorAttachments[0].pixelFormat=td.pixelFormat;
    NSError *error=nil;
    id<MTLRenderPipelineState> pipeline;
    if (trace) pipeline=(id)[(xMetalDevice *)device newRenderPipelineStateWithDescriptor:pd
                            vertexFunction:(id)vertex fragmentFunction:(id)fragment error:&error];
    else {
        pd.vertexFunction=vertex;
        pd.fragmentFunction=fragment;
        pipeline=[device newRenderPipelineStateWithDescriptor:pd error:&error];
    }
    if (error) NSLog(@"runtime %@",error);
    CHECK(queue && planes[0] && planes[1] && state && vertex && fragment && pipeline && !error);
    td.height=4;
    td.usage=MTLTextureUsageRenderTarget;
    std::array<uint32_t,4> encoded{};
    if (trace) {
        trace->bank=true;
        sm8850gpu::draw::FragmentSampler sampler{};
        CHECK(fragmentSampler((xMetalDevice *)device,(xMetalSamplerState *)state,0,sampler) &&
              sm8850gpu::draw::detail::sampledSampler(sampler,encoded.data()));
    } else for (unsigned i=0;i<2;++i) {
        std::array<uint8_t,32*16*4> data{};
        data.fill(i ? 191 : 64);
        [planes[i] replaceRegion:MTLRegionMake2D(0,0,32,16) mipmapLevel:0 withBytes:data.data() bytesPerRow:128];
    }
    for (unsigned n:{1u,37u,128u,129u}) @autoreleasepool {
        td.width=trace ? 64 : n;
        auto color=[device newTextureWithDescriptor:td];
        CHECK(color);
        for (unsigned mode=0;mode<(trace ? 9u : 3u);++mode) @autoreleasepool {
            const bool valid=mode<3,late=mode==1;
            const auto before=wire ? wire->snapshot().submissions : 0;
            auto cmd=[queue commandBuffer];
            auto root=[device newBufferWithLength:16+16*n options:MTLResourceStorageModeShared];
            auto *ids=static_cast<MTLResourceID *>(root.contents)+2;
            if (trace) {
                trace->samples.clear();
                trace->samplers.assign(n,encoded);
            }
            for (unsigned i=0;i<n;++i) {
                ids[i*2]=planes[i&1].gpuResourceID;
                ids[i*2+1]=state.gpuResourceID;
                const unsigned expected=(i&1)^(late && i+1==n);
                if (trace) trace->samples.push_back([(xMetalTexture *)planes[expected] backing]->gpuAddress());
            }
            if (late) {
                auto id2=planes[n&1].gpuResourceID;
                auto src=[device newBufferWithBytes:&id2 length:8 options:MTLResourceStorageModeShared];
                auto blit=[cmd blitCommandEncoder];
                [blit copyFromBuffer:src sourceOffset:0 toBuffer:root destinationOffset:16*n size:8];
                [blit endEncoding];
            }
            if (mode==3) ids[2*n-2]=state.gpuResourceID;
            if (mode==4) ids[2*n-1]=planes[0].gpuResourceID;
            auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].loadAction=MTLLoadActionClear;
            pass.colorAttachments[0].storeAction=MTLStoreActionStore;
            id<MTLRenderCommandEncoder> draw;
            if (trace) draw=(id)[(xMetalCommandBuffer *)cmd renderCommandEncoderWithDescriptor:pass colorTexture:(id)color];
            else {
                pass.colorAttachments[0].texture=color;
                draw=[cmd renderCommandEncoderWithDescriptor:pass];
            }
            [draw setRenderPipelineState:pipeline];
            if (mode==2 || mode==8) {
                [draw setFragmentBytes:ids length:16*n-(mode==8 ? 8 : 0) atIndex:4];
                std::memset(ids,0,16*n);
            } else [draw setFragmentBuffer:root offset:mode==6 ? 24 : mode==7 ? 20 : 16 atIndex:4];
            if (mode!=5) [draw useResource:planes[0] usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
            [draw useResource:planes[1] usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
            [draw drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [draw endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            if ((cmd.status==MTLCommandBufferStatusCompleted)!=valid) NSLog(@"runtime %u mode %u %@",n,mode,cmd.error);
            CHECK((cmd.status==MTLCommandBufferStatusCompleted)==valid);
            if (trace) CHECK(wire->snapshot().submissions==before+unsigned(valid));
            else {
                std::vector<uint8_t> pixels(n*4*4);
                [color getBytes:pixels.data() bytesPerRow:n*4 fromRegion:MTLRegionMake2D(0,0,n,4) mipmapLevel:0];
                for (unsigned y=0;y<4;++y) for (unsigned x=0;x<n;++x) {
                    const uint8_t expected=((x&1)^(late && x+1==n)) ? 191 : 64;
                    for (unsigned c=0;c<4;++c) CHECK(pixels[(y*n+x)*4+c]==expected);
                }
            }
        }
    }
    if (trace) CHECK(trace->draws==12 && trace->copies==4);
    std::puts(trace ? "PASS runtime 1/37/128/129 rows, 12 PM4 draws, 4 late replacements, 24 rejected"
                    : "PASS Apple runtime 1/37/128/129 rows, 3540 RGBA pixels, buffer, late ID and inline");
}
void recordBindings(id<MTLDevice> device,id<MTLLibrary> library,Trace *trace,TimelineChannel *wire)
{
    if (trace) *trace=Trace{};
    auto queue=[device newCommandQueue];
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                           width:32 height:4 mipmapped:NO];
    td.storageMode=MTLStorageModeShared;
    td.usage=MTLTextureUsageRenderTarget;
    auto color=[device newTextureWithDescriptor:td];
    td.width=td.height=2;
    td.usage=MTLTextureUsageShaderRead;
    auto sd=[MTLSamplerDescriptor new];
    sd.supportArgumentBuffers=YES;
    id<MTLSamplerState> states[2]{};
    states[0]=[device newSamplerStateWithDescriptor:sd];
    sd.minFilter=sd.magFilter=MTLSamplerMinMagFilterLinear;
    states[1]=[device newSamplerStateWithDescriptor:sd];
    CHECK(queue && color && states[0] && states[1]);
    for (NSString *name in @[@"fsDeviceRows",@"fsRows17",@"fsLiteral",@"fsDirect17",@"fsLine17",@"fsChildRows",@"fsChildRows17"]) @autoreleasepool {
        auto vertex=[library newFunctionWithName:@"argumentVertex"];
        auto fragment=[library newFunctionWithName:name];
        auto pd=[MTLRenderPipelineDescriptor new];
        pd.colorAttachments[0].pixelFormat=color.pixelFormat;
        NSError *error=nil;
        id<MTLRenderPipelineState> pipeline;
        if (trace) pipeline=(id)[(xMetalDevice *)device newRenderPipelineStateWithDescriptor:pd
                                vertexFunction:(id)vertex fragmentFunction:(id)fragment error:&error];
        else {
            pd.vertexFunction=vertex;
            pd.fragmentFunction=fragment;
            pipeline=[device newRenderPipelineStateWithDescriptor:pd error:&error];
        }
        if (error) NSLog(@"%@ %@",name,error);
        CHECK(fragment && pipeline && !error);
        const bool direct=[name isEqualToString:@"fsDirect17"], line=[name isEqualToString:@"fsLine17"];
        const bool literal=[name isEqualToString:@"fsLiteral"], pair=[name isEqualToString:@"fsDeviceRows"];
        const bool nested=[name hasPrefix:@"fsChildRows"];
        const unsigned nt=literal || direct ? 1 : pair || [name isEqualToString:@"fsChildRows"] ? 2 : 17;
        const unsigned ns=direct ? 17 : line ? 1 : nt;
        const unsigned cells=literal ? 8 : direct ? ns : nt+ns;
        td.textureType=line ? MTLTextureType1D : MTLTextureType2D;
        td.height=line ? 1 : 2;
        id<MTLTexture> inputs[17]{};
        for (unsigned i=0;i<nt;++i) {
            inputs[i]=[device newTextureWithDescriptor:td];
            CHECK(inputs[i]);
            if (!trace) {
                uint8_t p[4][4]{};
                for (unsigned j=0;j<4;++j) {
                    p[j][0]=11+i;
                    p[j][1]=16+192*(j&1);
                    p[j][3]=255;
                }
                [inputs[i] replaceRegion:MTLRegionMake2D(0,0,2,line ? 1 : 2) mipmapLevel:0
                               withBytes:p bytesPerRow:line ? 0 : 8];
            }
        }
        for (unsigned mode=0;mode<(trace ? (nested ? 7u : 5u) : 2u);++mode) @autoreleasepool {
            const bool valid=mode<2,late=mode==1;
            const auto before=wire ? wire->snapshot().submissions : 0;
            const auto draws=trace ? trace->draws : 0;
            if (trace) {
                trace->samples.clear();
                trace->samplers.clear();
                trace->bank=nt==17 || ns==17;
            }
            auto cmd=[queue commandBuffer];
            auto root=[device newBufferWithLength:16+8*cells options:MTLResourceStorageModeShared];
            auto *tokens=static_cast<MTLResourceID *>(root.contents)+2;
            std::memset(tokens,0,cells*8);
            for (unsigned i=0;i<nt;++i) {
                if (!direct) tokens[literal ? 6 : line ? i : i*2]=inputs[i].gpuResourceID;
                if (trace) trace->samples.push_back([(xMetalTexture *)inputs[i] backing]->gpuAddress());
            }
            for (unsigned i=0;i<ns;++i) {
                const bool linear=(i&1) || i==ns-1;
                tokens[literal ? 7 : direct ? i : line ? 17 : 2*i+1]=states[linear].gpuResourceID;
                if (trace) {
                    sm8850gpu::draw::FragmentSampler state{};
                    std::array<uint32_t,4> encoded{};
                    auto *expected=(xMetalSamplerState *)states[linear && !(late && i==ns-1)];
                    CHECK(fragmentSampler((xMetalDevice *)device,expected,0,state) &&
                          sm8850gpu::draw::detail::sampledSampler(state,encoded.data()));
                    trace->samplers.push_back(encoded);
                }
            }
            if (late) {
                tokens[cells-1]={};
                const auto token=states[0].gpuResourceID;
                auto src=[device newBufferWithBytes:&token length:8 options:MTLResourceStorageModeShared];
                auto blit=[cmd blitCommandEncoder];
                [blit copyFromBuffer:src sourceOffset:0 toBuffer:root destinationOffset:16+8*(cells-1) size:8];
                [blit endEncoding];
            }
            if (mode==3) tokens[cells-1]=inputs[0].gpuResourceID;
            auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].loadAction=MTLLoadActionClear;
            pass.colorAttachments[0].storeAction=MTLStoreActionStore;
            id<MTLRenderCommandEncoder> draw;
            if (trace) draw=(id)[(xMetalCommandBuffer *)cmd renderCommandEncoderWithDescriptor:pass colorTexture:(id)color];
            else {
                pass.colorAttachments[0].texture=color;
                draw=[cmd renderCommandEncoderWithDescriptor:pass];
            }
            [draw setRenderPipelineState:pipeline];
            if (nested) {
                const uint64_t address=root.gpuAddress+(mode==2 ? 24 : mode==6 ? 17 : 16);
                auto parent=[device newBufferWithBytes:&address length:8 options:MTLResourceStorageModeShared];
                [draw setFragmentBuffer:parent offset:0 atIndex:4];
                if (mode!=5) [draw useResource:root usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
            } else [draw setFragmentBuffer:root offset:mode==2 ? 24 : 16 atIndex:4];
            if (direct) {
                if (mode!=4) [draw setFragmentTexture:inputs[0] atIndex:6];
            } else for (unsigned i=0;i<nt;++i) if (mode!=4 || i+1<nt)
                [draw useResource:inputs[i] usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
            [draw drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [draw endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            if ((cmd.status==MTLCommandBufferStatusCompleted)!=valid) NSLog(@"%@ mode %u %@",name,mode,cmd.error);
            CHECK((cmd.status==MTLCommandBufferStatusCompleted)==valid);
            if (trace) {
                CHECK(wire->snapshot().submissions==before+unsigned(valid) && trace->draws==draws+unsigned(valid));
            } else {
                uint8_t pixels[4][32][4]{};
                [color getBytes:pixels bytesPerRow:128 fromRegion:MTLRegionMake2D(0,0,32,4) mipmapLevel:0];
                for (unsigned y=0;y<4;++y) for (unsigned x=0;x<32;++x) {
                    const auto *p=pixels[y][x];
                    const auto s=x%ns;
                    CHECK(p[0]==11+x%nt && p[1]==((s==ns-1 ? !late : s&1) ? 64 : 16) && !p[2] && p[3]==255);
                }
            }
        }
    }
    if (trace) {
        CHECK(trace->draws==14 && trace->copies==7);
        puts("PASS device, strided and static rows, direct texture plus 17 samplers, 1D bank, 2/17 nested rows, 14 PM4 draws, 7 late replacements, 25 rejections");
    } else puts("PASS Apple GPU device, strided and static rows, direct texture plus 17 samplers, 1D bank, 2/17 nested rows, 1792 pixels and 7 late replacements");
}

// Independent Metal reference. Rendering a 2x2 ramp into 16x16 pixels
// distinguishes nearest/linear interpolation and repeat/clamp at the edge.
void fragmentReference(id<MTLDevice> device, NSString *path)
{
    NSError *error=nil;
    auto library=[device newLibraryWithURL:[NSURL fileURLWithPath:path] error:&error];
    auto vertex=[library newFunctionWithName:@"argumentVertex"];
    for (NSString *name in @[@"fsDepth33",@"fsRead17",@"fsUIntRead17"])
        bankBindings(device,library,nullptr,nullptr,name);
    runtimeBindings(device,library,nullptr,nullptr);
    recordBindings(device,library,nullptr,nullptr);
    selectedChildren(device,library,nullptr,nullptr);
    auto queue=[device newCommandQueue];
    CHECK(library && vertex && queue && !error);
    auto colorDesc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                      width:16 height:16 mipmapped:NO];
    colorDesc.storageMode=MTLStorageModeShared;
    colorDesc.usage=MTLTextureUsageRenderTarget;
    auto color=[device newTextureWithDescriptor:colorDesc];
    auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                 width:2 height:2 mipmapped:NO];
    desc.storageMode=MTLStorageModeShared;
    desc.usage=MTLTextureUsageShaderRead;
    id<MTLTexture> views[16]{};
    id<MTLSamplerState> states[16]{};
    for (unsigned k=0;k<16;++k) {
        views[k]=[device newTextureWithDescriptor:desc];
        auto sd=[MTLSamplerDescriptor new];
        sd.supportArgumentBuffers=YES;
        if (k&1) sd.magFilter=sd.minFilter=MTLSamplerMinMagFilterLinear;
        if (k&2) sd.sAddressMode=MTLSamplerAddressModeRepeat;
        if (k&4) sd.tAddressMode=MTLSamplerAddressModeRepeat;
        states[k]=[device newSamplerStateWithDescriptor:sd];
        CHECK(views[k] && states[k]);
        uint8_t cells[4][4]{};
        for (unsigned i=0;i<4;++i) {
            cells[i][0]=10+15*k;
            cells[i][1]=16+192*(i&1);
            cells[i][2]=16+192*(i>>1);
            cells[i][3]=255;
        }
        [views[k] replaceRegion:MTLRegionMake2D(0,0,2,2) mipmapLevel:0 withBytes:cells bytesPerRow:8];
    }
    for (NSString *name in @[@"indexedSamplerFragment",@"constantSamplerFragment",@"fullSamplerFragment",
                             @"sparseRaster",@"sparseRasterPair",@"excessSamplerFragment",@"fsRows",@"fsRowsThree",
                             @"deeperSamplerFragment",@"sixteenSamplerFragment",@"allSamplerFragment"]) {
        const bool sparse=[name hasPrefix:@"sparseRaster"], rows=[name hasPrefix:@"fsRows"];
        const bool pair=[name isEqualToString:@"sparseRasterPair"];
        const bool fixed=[name isEqualToString:@"constantSamplerFragment"];
        const bool all=[name isEqualToString:@"allSamplerFragment"];
        const bool many=[name isEqualToString:@"sixteenSamplerFragment"];
        const bool deep=[name isEqualToString:@"deeperSamplerFragment"];
        const bool extra=[name isEqualToString:@"excessSamplerFragment"];
        const unsigned n=sparse ? 1u : [name isEqualToString:@"fsRowsThree"] ? 3 : all ? 16 : deep ? 8 :
            (extra || [name isEqualToString:@"fullSamplerFragment"]) ? 4u : 2u;
        const unsigned ns=all || many ? 16 : deep ? 3 : extra ? 5 : n;
        auto fn=[library newFunctionWithName:name];
        auto pd=[MTLRenderPipelineDescriptor new];
        pd.vertexFunction=vertex;
        pd.fragmentFunction=fn;
        pd.colorAttachments[0].pixelFormat=color.pixelFormat;
        auto pipeline=[device newRenderPipelineStateWithDescriptor:pd error:&error];
        if (!pipeline || error) NSLog(@"%@ %@",name,error);
        CHECK(fn && pipeline && !error);
        for (bool late:{false,true}) @autoreleasepool {
            auto root=[device newBufferWithLength:256 options:MTLResourceStorageModeShared];
            auto producer=[device newBufferWithLength:256 options:MTLResourceStorageModeShared];
            auto cmd=[queue commandBuffer];
            CHECK(root && producer && cmd && color);
            auto *fields=static_cast<MTLResourceID *>(root.contents);
            for (unsigned i=0;i<n;++i) fields[rows ? i*2 : i]=views[i].gpuResourceID;
            for (unsigned i=0;i<ns;++i) fields[rows ? i*2+1 : n+i]=states[i].gpuResourceID;
            if (sparse) {
                auto args=[fn newArgumentEncoderWithBufferIndex:4];
                CHECK(args && args.encodedLength==(pair ? 16u : 8u));
                [args setArgumentBuffer:root offset:0];
                [args setTexture:views[0] atIndex:42];
                if (pair) [args setSamplerState:states[1] atIndex:91];
                CHECK(fields[0]._impl==views[0].gpuResourceID._impl &&
                      (!pair || fields[1]._impl==states[1].gpuResourceID._impl));
            }
            if (late) {
                auto blit=[cmd blitCommandEncoder];
                *static_cast<MTLResourceID *>(producer.contents)=sparse ? views[1].gpuResourceID : states[0].gpuResourceID;
                [blit copyFromBuffer:producer sourceOffset:0 toBuffer:root destinationOffset:sparse ? 0 : (n+ns-1)*8 size:8];
                [blit endEncoding];
            }
            auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture=color;
            pass.colorAttachments[0].loadAction=MTLLoadActionClear;
            pass.colorAttachments[0].storeAction=MTLStoreActionStore;
            auto draw=[cmd renderCommandEncoderWithDescriptor:pass];
            [draw setRenderPipelineState:pipeline];
            if (sparse && !late) [draw setFragmentBytes:fields length:pair ? 16 : 8 atIndex:4];
            else [draw setFragmentBuffer:root offset:0 atIndex:4];
            for (unsigned i=0;i<(sparse ? 2u : n);++i)
                [draw useResource:views[i] usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
            [draw drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [draw endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status==MTLCommandBufferStatusCompleted);
            uint8_t pixels[16][16][4]{};
            [color getBytes:pixels bytesPerRow:64 fromRegion:MTLRegionMake2D(0,0,16,16) mipmapLevel:0];
            for (unsigned y=0;y<16;++y) for (unsigned x=0;x<16;++x) {
                const unsigned v=sparse ? unsigned(late) : fixed ? 1 : x%n;
                unsigned s=sparse ? unsigned(pair) : fixed ? 1 : rows ? v : y%ns;
                if (!sparse && late && s==ns-1) s=0;
                auto ramp=[&](int coord,bool repeat) {
                    if (!(s&1)) return coord<8 ? 16 : 208;
                    int t=coord*2-7; // In sixteenths of the interval between texel centers.
                    if (repeat && t<0) t=-t;
                    if (repeat && t>16) t=32-t;
                    return 16+12*std::clamp(t,0,16);
                };
                const auto *p=pixels[y][x];
                CHECK(p[0]==10+15*v && std::abs(p[1]-ramp(x,s&2))<=1 &&
                      std::abs(p[2]-ramp(y,s&4))<=1 && p[3]==255);
            }
        }
    }
    puts("PASS Apple GPU fragment arrays, bounded rows and sparse IDs, 5632 pixels, 9 late sampler and 2 late texture replacements");
}

// Exercise every 128x32 pair, including high selectors, replacement of the
// last ID in each range by a blit, mixed RGBA/BGRA formats and simultaneous
// VS/FS tables plus a separate texture(3) sample.
void graphicsReference(id<MTLDevice> device, NSString *path)
{
    NSError *error=nil;
    auto library=[device newLibraryWithURL:[NSURL fileURLWithPath:path] error:&error];
    auto queue=[device newCommandQueue];
    CHECK(library && queue && !error);
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                            width:128 height:32 mipmapped:NO];
    td.storageMode=MTLStorageModeShared;
    td.usage=MTLTextureUsageRenderTarget;
    auto color=[device newTextureWithDescriptor:td];
    td.width=td.height=2;
    td.usage=MTLTextureUsageShaderRead;
    id<MTLTexture> views[128]{};
    id<MTLSamplerState> states[32]{};
    for (unsigned i=0;i<128;++i) {
        td.pixelFormat=(i&1) ? MTLPixelFormatBGRA8Unorm : MTLPixelFormatRGBA8Unorm;
        views[i]=[device newTextureWithDescriptor:td];
        CHECK(views[i]);
        uint8_t pixels[4][4]{};
        for (unsigned j=0;j<4;++j) {
            pixels[j][(i&1) ? 2 : 0]=10+i;
            pixels[j][1]=16+192*(j&1);
            pixels[j][(i&1) ? 0 : 2]=16+192*(j>>1);
            pixels[j][3]=255;
        }
        [views[i] replaceRegion:MTLRegionMake2D(0,0,2,2) mipmapLevel:0 withBytes:pixels bytesPerRow:8];
    }
    for (unsigned i=0;i<32;++i) {
        auto desc=[MTLSamplerDescriptor new];
        desc.supportArgumentBuffers=YES;
        if (i&1) desc.magFilter=desc.minFilter=MTLSamplerMinMagFilterLinear;
        if (i&2) desc.sAddressMode=MTLSamplerAddressModeRepeat;
        if (i&4) desc.tAddressMode=MTLSamplerAddressModeRepeat;
        states[i]=[device newSamplerStateWithDescriptor:desc];
        CHECK(states[i]);
    }
    for (NSString *name in @[@"fixedInline",@"fixedDirect",@"fixedTable",@"fsFixed17",@"excessViewsFragment",@"wideGraphics",@"largeGraphics",@"combinedGraphics"]) {
        const bool combined=[name isEqualToString:@"combinedGraphics"];
        const bool fixed=[name hasPrefix:@"fixed"];
        const bool tab=[name isEqualToString:@"fixedTable"];
        const bool direct=[name isEqualToString:@"fixedDirect"];
        const bool extra=fixed || [name isEqualToString:@"excessViewsFragment"];
        const bool wide=[name isEqualToString:@"wideGraphics"];
        const bool scalar=[name isEqualToString:@"fsFixed17"];
        const unsigned nt=scalar ? 1 : extra ? 17 : wide ? 32 : 128;
        const unsigned ns=scalar ? 17 : fixed && !tab ? 0 : extra ? 2 : wide ? 17 : 32;
        auto pd=[MTLRenderPipelineDescriptor new];
        pd.vertexFunction=[library newFunctionWithName:combined ? @"wideGraphicsVertex" : @"argumentVertex"];
        pd.fragmentFunction=[library newFunctionWithName:name];
        pd.colorAttachments[0].pixelFormat=color.pixelFormat;
        auto pipeline=[device newRenderPipelineStateWithDescriptor:pd error:&error];
        if (!pipeline || error) NSLog(@"%@ %@",name,error);
        CHECK(pipeline && !error);
        for (bool late:{false,true}) @autoreleasepool {
            auto cmd=[queue commandBuffer];
            auto source=[device newBufferWithLength:16 options:MTLResourceStorageModeShared];
            auto *replacement=static_cast<MTLResourceID *>(source.contents);
            replacement[0]=views[0].gpuResourceID;
            replacement[1]=states[0].gpuResourceID;
            auto table=[&](unsigned count,unsigned n) {
                auto root=[device newBufferWithLength:8*(count+n) options:MTLResourceStorageModeShared];
                auto *ids=static_cast<MTLResourceID *>(root.contents);
                for (unsigned i=0;i<count;++i) ids[i]=views[i].gpuResourceID;
                for (unsigned i=0;i<n;++i)
                    ids[count+i]=states[scalar && i==16 ? 1 : i].gpuResourceID;
                if (late) {
                    auto blit=[cmd blitCommandEncoder];
                    [blit copyFromBuffer:source sourceOffset:0 toBuffer:root destinationOffset:8*(count-1) size:8];
                    if (n) [blit copyFromBuffer:source sourceOffset:8 toBuffer:root destinationOffset:8*(count+n-1) size:8];
                    [blit endEncoding];
                }
                return root;
            };
            auto fs=table(nt,ns);
            auto vs=combined ? table(32,17) : nil;
            auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture=color;
            pass.colorAttachments[0].loadAction=MTLLoadActionClear;
            pass.colorAttachments[0].storeAction=MTLStoreActionStore;
            auto draw=[cmd renderCommandEncoderWithDescriptor:pass];
            [draw setRenderPipelineState:pipeline];
            [draw setFragmentBuffer:fs offset:0 atIndex:4];
            if (direct) [draw setFragmentSamplerState:states[1] atIndex:15];
            if (combined) {
                [draw setVertexBuffer:vs offset:0 atIndex:4];
                [draw setFragmentTexture:views[120] atIndex:3];
            }
            for (unsigned i=0;i<nt;++i)
                [draw useResource:views[i] usage:MTLResourceUsageRead stages:combined && i<32 ?
                    MTLRenderStageVertex|MTLRenderStageFragment : MTLRenderStageFragment];
            [draw drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3
                   instanceCount:1 baseInstance:combined ? 543 : 0];
            [draw endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status==MTLCommandBufferStatusCompleted);
            uint8_t pixels[32][128][4]{};
            [color getBytes:pixels bytesPerRow:512 fromRegion:MTLRegionMake2D(0,0,128,32) mipmapLevel:0];
            for (unsigned y=0;y<32;++y) for (unsigned x=0;x<128;++x) {
                const auto *px=pixels[y][x];
                const unsigned t=late && x%nt==nt-1 ? 0 : x%nt;
                const unsigned s=fixed ? unsigned(direct || (tab && !late)) :
                                 scalar && y%ns==16 ? unsigned(!late) : late && y%ns==ns-1 ? 0 : y%ns;
                CHECK(px[0]==10+t && px[3]==255);
                if (combined) {
                    CHECK(px[1]==(late ? 10 : 41) && px[2]==130);
                    continue;
                }
                auto ramp=[&](int coord,int size,bool repeat) {
                    if (!(s&1)) return coord<size/2 ? 16 : 208;
                    int term=2*coord+1-size/2;
                    if (repeat && term<0) term=-term;
                    if (repeat && term>size) term=2*size-term;
                    return 16+192*std::clamp(term,0,size)/size;
                };
                CHECK(std::abs(px[1]-ramp(x,128,s&2))<=1 && std::abs(px[2]-ramp(y,32,s&4))<=1);
            }
        }
    }
    // Six faces per cube, two array layers and two depth slices. The +Z
    // direction lands at (.375,.375), with the expected 1/4 linear blend.
    for (NSString *name in @[@"shapeCube",@"shapeCubes",@"shapeVolume",@"shapeLayers",@"shapeCubeVertex"]) {
        const bool vertex=[name hasSuffix:@"Vertex"], cube=[name hasPrefix:@"shapeCube"];
        const bool cubes=[name isEqualToString:@"shapeCubes"], volume=[name isEqualToString:@"shapeVolume"];
        auto pd=[MTLRenderPipelineDescriptor new];
        pd.vertexFunction=[library newFunctionWithName:vertex ? name : @"argumentVertex"];
        pd.fragmentFunction=[library newFunctionWithName:vertex ? @"tableVertexColor" : name];
        pd.colorAttachments[0].pixelFormat=color.pixelFormat;
        auto pipeline=[device newRenderPipelineStateWithDescriptor:pd error:&error];
        CHECK(pipeline && !error);
        auto descriptor=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                       width:2 height:2 mipmapped:NO];
        descriptor.textureType=cubes ? MTLTextureTypeCubeArray : cube ? MTLTextureTypeCube :
                               volume ? MTLTextureType3D : MTLTextureType2DArray;
        if (volume) descriptor.depth=2;
        else if (cubes || !cube) descriptor.arrayLength=2;
        descriptor.storageMode=MTLStorageModeShared;
        descriptor.usage=MTLTextureUsageShaderRead;
        id<MTLTexture> shaped[17]{};
        for (unsigned i=0;i<17;++i) {
            shaped[i]=[device newTextureWithDescriptor:descriptor];
            CHECK(shaped[i]);
            for (unsigned j=0;j<(cubes ? 12u : cube ? 6u : 2u);++j) {
                uint8_t pixels[4][4]{};
                for (unsigned k=0;k<4;++k) {
                    pixels[k][0]=10+i;
                    pixels[k][1]=9+j*13;
                    pixels[k][2]=16+192*(k&1);
                    pixels[k][3]=255;
                }
                const auto region=MTLRegionMake3D(0,0,volume ? j : 0,2,2,1);
                [shaped[i] replaceRegion:region mipmapLevel:0 slice:volume ? 0 : j
                               withBytes:pixels bytesPerRow:8 bytesPerImage:16];
            }
        }
        for (bool late:{false,true}) @autoreleasepool {
            auto cmd=[queue commandBuffer];
            auto root=[device newBufferWithLength:8*19 options:MTLResourceStorageModeShared];
            auto *ids=static_cast<MTLResourceID *>(root.contents);
            for (unsigned i=0;i<17;++i) ids[i]=shaped[i].gpuResourceID;
            ids[17]=states[0].gpuResourceID;
            ids[18]=states[1].gpuResourceID;
            if (late) {
                MTLResourceID replacement[]{ids[0],ids[17]};
                auto src=[device newBufferWithBytes:replacement length:16 options:MTLResourceStorageModeShared];
                auto blit=[cmd blitCommandEncoder];
                [blit copyFromBuffer:src sourceOffset:0 toBuffer:root destinationOffset:16*8 size:8];
                [blit copyFromBuffer:src sourceOffset:8 toBuffer:root destinationOffset:18*8 size:8];
                [blit endEncoding];
            }
            auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture=color;
            pass.colorAttachments[0].loadAction=MTLLoadActionClear;
            pass.colorAttachments[0].storeAction=MTLStoreActionStore;
            auto draw=[cmd renderCommandEncoderWithDescriptor:pass];
            [draw setRenderPipelineState:pipeline];
            if (vertex) [draw setVertexBuffer:root offset:0 atIndex:4];
            else [draw setFragmentBuffer:root offset:0 atIndex:4];
            for (id<MTLTexture> input:shaped)
                [draw useResource:input usage:MTLResourceUsageRead stages:vertex ? MTLRenderStageVertex : MTLRenderStageFragment];
            [draw drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3 instanceCount:1 baseInstance:vertex ? 33 : 0];
            [draw endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status==MTLCommandBufferStatusCompleted);
            uint8_t pixels[32][128][4]{};
            [color getBytes:pixels bytesPerRow:512 fromRegion:MTLRegionMake2D(0,0,128,32) mipmapLevel:0];
            for (unsigned y=0;y<32;++y) for (unsigned x=0;x<128;++x) {
                const auto *px=pixels[y][x];
                const auto i=vertex ? 16 : x%17;
                CHECK(px[0]==10+(late && i==16 ? 0 : i) && px[1]==9+13*(cubes ? 10 : cube ? 4 : 1) &&
                      px[2]==(!late && (vertex || (y&1)) ? 64 : 16) && px[3]==255);
            }
        }
    }
    puts("PASS Apple GPU VS/FS 17x2 layered, 3D, cube and cube array, 40960 pixels, 10 late replacements");
    for (NSString *name in @[@"multiGraphics",@"multiFixed",@"multiVertex",@"multiSixteen"]) @autoreleasepool {
        const bool vertex=[name isEqualToString:@"multiVertex"];
        const bool fixed=[name isEqualToString:@"multiFixed"];
        const bool shortPair=[name isEqualToString:@"multiSixteen"];
        const unsigned n=fixed ? 17 : shortPair ? 16 : 32, m=shortPair ? 16 : 17;
        auto pd=[MTLRenderPipelineDescriptor new];
        pd.vertexFunction=[library newFunctionWithName:vertex ? name : @"argumentVertex"];
        pd.fragmentFunction=[library newFunctionWithName:vertex ? @"tableVertexColor" : name];
        pd.colorAttachments[0].pixelFormat=color.pixelFormat;
        auto pipeline=[device newRenderPipelineStateWithDescriptor:pd error:&error];
        CHECK(pipeline && !error);
        for (bool late:{false,true}) @autoreleasepool {
            auto cmd=[queue commandBuffer];
            auto make=[&](unsigned base,unsigned count,unsigned samplerCount) {
                auto b=[device newBufferWithLength:8*(count+samplerCount) options:MTLResourceStorageModeShared];
                auto *ids=static_cast<MTLResourceID *>(b.contents);
                for (unsigned i=0;i<count;++i) ids[i]=views[base+i].gpuResourceID;
                for (unsigned i=0;i<samplerCount;++i) ids[count+i]=states[i&1].gpuResourceID;
                return b;
            };
            auto a=make(0,m,fixed ? 0 : shortPair ? 16 : 2);
            auto b=make(40,n,fixed ? 0 : m);
            if (late) {
                MTLResourceID ids[]{views[40].gpuResourceID,states[1].gpuResourceID};
                auto upload=[device newBufferWithBytes:ids length:sizeof(ids) options:MTLResourceStorageModeShared];
                auto blit=[cmd blitCommandEncoder];
                [blit copyFromBuffer:upload sourceOffset:0 toBuffer:b destinationOffset:8*(n-1) size:8];
                if (!fixed && !shortPair) [blit copyFromBuffer:upload sourceOffset:8 toBuffer:b destinationOffset:8*(n+16) size:8];
                [blit endEncoding];
            }
            auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture=color;
            pass.colorAttachments[0].loadAction=MTLLoadActionClear;
            pass.colorAttachments[0].storeAction=MTLStoreActionStore;
            auto draw=[cmd renderCommandEncoderWithDescriptor:pass];
            [draw setRenderPipelineState:pipeline];
            if (vertex) {
                [draw setVertexBuffer:a offset:0 atIndex:4];
                [draw setVertexBuffer:b offset:0 atIndex:21];
            } else {
                [draw setFragmentBuffer:a offset:0 atIndex:4];
                [draw setFragmentBuffer:b offset:0 atIndex:21];
                [draw setFragmentSamplerState:states[1] atIndex:15];
                if (!fixed) [draw setFragmentTexture:views[120] atIndex:7];
            }
            for (unsigned i=0;i<m+n;++i)
                [draw useResource:views[i<m ? i : 40+i-m] usage:MTLResourceUsageRead
                             stages:vertex ? MTLRenderStageVertex : MTLRenderStageFragment];
            [draw drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3
                   instanceCount:1 baseInstance:vertex ? 543 : 0];
            [draw endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status==MTLCommandBufferStatusCompleted);
            uint8_t pixels[32][128][4]{};
            [color getBytes:pixels bytesPerRow:512 fromRegion:MTLRegionMake2D(0,0,128,32) mipmapLevel:0];
            for (unsigned y=0;y<32;++y) for (unsigned x=0;x<128;++x) {
                const auto *px=pixels[y][x];
                const unsigned first=vertex ? 543%17 : x%m;
                const unsigned second=vertex ? 543%32 : fixed ? y%17 : shortPair ? (x>>1)%16 : x%32;
                CHECK(px[0]==10+first && px[1]==50+(late && second==n-1 ? 0 : second));
                const auto ramp=[&](bool linear) {
                    if (vertex) return linear ? 64 : 16;
                    return linear ? 16+192*std::clamp(2*int(x)+1-64,0,128)/128 : x<64 ? 16 : 208;
                };
                const unsigned state=vertex ? 543%17 : y%17;
                CHECK(std::abs(px[2]-ramp(!fixed))<=1 &&
                      (shortPair ? px[3]==10+(y&15) : std::abs(px[3]-ramp(fixed || (state&1) || (late && state==16)))<=1));
            }
        }
    }
    puts("PASS Apple GPU simultaneous per-stage tables, 32768 pixels, 6 replacements");
    puts("PASS Apple GPU 1x17, 17x2, 32x17, 128x32 and simultaneous VS/FS/direct, fixed inline/direct/table, 65536 pixels, 16 late replacements");
}

void vertexReference(id<MTLDevice> device,NSString *path)
{
    NSError *error=nil;
    auto library=[device newLibraryWithURL:[NSURL fileURLWithPath:path] error:&error];
    auto fragment=[library newFunctionWithName:@"tableVertexColor"];
    auto queue=[device newCommandQueue];
    CHECK(library && fragment && queue && !error);
    auto colorDesc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                   width:8 height:8 mipmapped:NO];
    colorDesc.storageMode=MTLStorageModeShared;
    colorDesc.usage=MTLTextureUsageRenderTarget;
    auto color=[device newTextureWithDescriptor:colorDesc];
    auto sd=[MTLSamplerDescriptor new];
    sd.supportArgumentBuffers=YES;
    auto nearest=[device newSamplerStateWithDescriptor:sd];
    sd.magFilter=sd.minFilter=MTLSamplerMinMagFilterLinear;
    auto linear=[device newSamplerStateWithDescriptor:sd];
    CHECK(nearest && linear && color);
    for (NSString *name in @[@"tableSampleVertex",@"tableCubeVertex",@"tableRecordVertex",
                              @"tablePointerVertex",@"independentVertex"]) @autoreleasepool {
        const bool independent=[name isEqualToString:@"independentVertex"];
        const unsigned nt=independent ? 4 : 2;
        const bool cube=[name isEqualToString:@"tableCubeVertex"];
        const bool array=[name isEqualToString:@"tablePointerVertex"];
        const bool texture=!array && ![name isEqualToString:@"tableRecordVertex"];
        auto pd=[MTLRenderPipelineDescriptor new];
        pd.vertexFunction=[library newFunctionWithName:name];
        pd.fragmentFunction=fragment;
        pd.colorAttachments[0].pixelFormat=color.pixelFormat;
        auto pipeline=[device newRenderPipelineStateWithDescriptor:pd error:&error];
        CHECK(pipeline && !error);
        id<MTLTexture> views[4]{};
        auto records=[device newBufferWithLength:8192 options:MTLResourceStorageModeShared];
        CHECK(records);
        for (unsigned i=0;i<512;++i) {
            auto *p=static_cast<float *>(records.contents)+4*i;
            p[0]=float((i*17+7)%251)/255.f;
            p[1]=float(i/2)/255.f;
            p[2]=float(i%251)/255.f;
            p[3]=1;
        }
        if (texture) for (unsigned k=0;k<nt;++k) {
            auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                width:2 height:2 mipmapped:NO];
            if (cube) desc.textureType=MTLTextureTypeCube;
            desc.storageMode=MTLStorageModeShared;
            desc.usage=MTLTextureUsageShaderRead;
            views[k]=[device newTextureWithDescriptor:desc];
            CHECK(views[k]);
            uint8_t cells[4][4]{};
            for (unsigned i=0;i<4;++i) {
                cells[i][0]=40+60*k;
                cells[i][1]=16+(cube ? 0 : 192*(i&1));
                cells[i][2]=16+(cube ? 0 : 192*(i>>1));
                cells[i][3]=255;
            }
            for (unsigned face=0;face<(cube ? 6u : 1u);++face)
                [views[k] replaceRegion:MTLRegionMake2D(0,0,2,2) mipmapLevel:0 slice:face
                               withBytes:cells bytesPerRow:8 bytesPerImage:16];
        }
        const unsigned rounds=independent ? 21 : 5;
        for (unsigned mode=0;mode<rounds;++mode) @autoreleasepool {
            const bool late=mode+1==rounds;
            const unsigned base=late ? 509 : mode;
            const unsigned count=late ? 3 : 1;
            const unsigned last=base+count-1;
            auto root=[device newBufferWithLength:4096 options:MTLResourceStorageModeShared];
            auto producer=[device newBufferWithLength:16 options:MTLResourceStorageModeShared];
            auto cmd=[queue commandBuffer];
            CHECK(root && producer && cmd);
            auto *fields=static_cast<uint64_t *>(root.contents);
            if (texture) {
                for (unsigned i=0;i<nt;++i) fields[i]=views[i].gpuResourceID._impl;
                for (unsigned i=0;i<(cube ? 1u : independent ? 5u : 2u);++i)
                    fields[nt+i]=(i&1 ? linear : nearest).gpuResourceID._impl;
            } else if (array) {
                for (unsigned k=base;k<=last;++k) fields[k]=records.gpuAddress+16*(511-k);
            } else fields[0]=records.gpuAddress;
            if (late) {
                const unsigned slot=independent ? 4+((last>>2)%5) : texture ? (cube ? 1 : 3) : array ? 511 : 0;
                auto blit=[cmd blitCommandEncoder];
                *static_cast<uint64_t *>(producer.contents)=fields[slot];
                fields[slot]=0;
                [blit copyFromBuffer:producer sourceOffset:0 toBuffer:root destinationOffset:8*slot size:8];
                [blit endEncoding];
            }
            auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture=color;
            pass.colorAttachments[0].loadAction=MTLLoadActionClear;
            pass.colorAttachments[0].storeAction=MTLStoreActionStore;
            auto draw=[cmd renderCommandEncoderWithDescriptor:pass];
            [draw setRenderPipelineState:pipeline];
            [draw setVertexBuffer:root offset:0 atIndex:4];
            if (texture) {
                for (unsigned i=0;i<nt;++i) [draw useResource:views[i] usage:MTLResourceUsageRead stages:MTLRenderStageVertex];
            } else [draw useResource:records usage:MTLResourceUsageRead stages:MTLRenderStageVertex];
            [draw drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3
                  instanceCount:count baseInstance:base];
            [draw endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status==MTLCommandBufferStatusCompleted);
            uint8_t pixels[64][4]{};
            [color getBytes:pixels bytesPerRow:32 fromRegion:MTLRegionMake2D(0,0,8,8) mipmapLevel:0];
            for (const auto &pixel:pixels) {
                if (texture) {
                    const unsigned state=(last>>(independent ? 2 : 1))%(independent ? 5 : 2);
                    const unsigned channel=(!cube && (state&1)) ? 64 : 16;
                    CHECK(pixel[0]==40+60*(last%nt) && pixel[1]==channel && pixel[2]==channel && pixel[3]==255);
                } else {
                    const unsigned row=array ? 511-last : last;
                    CHECK(pixel[0]==(row*17+7)%251 && pixel[1]==row/2 && pixel[2]==row%251 && pixel[3]==255);
                }
            }
        }
    }
    puts("PASS Apple GPU vertex texture/sampler arrays and instance records, 2624 pixels, 5 late replacements");
}
}

int main(int argc,char **argv)
{
    CHECK(argc==3 || argc==4);
    if (!std::strcmp(argv[2],"--apple")) {
        @autoreleasepool {
            auto device=MTLCreateSystemDefaultDevice();
            dualIndex(device,@(argv[1]),nullptr,nullptr);
            if (argc==4) {
                fragmentReference(device,@(argv[3]));
                graphicsReference(device,@(argv[3]));
                vertexReference(device,@(argv[3]));
            }
        }
        return 0;
    }
    @autoreleasepool {
        Trace trace;
        auto channel=std::make_unique<TimelineChannel>();
        auto *wire=channel.get();
        channel->host.device.va_size=128u<<20;
        channel->host.params.max_bo_bytes=32u<<20;
        channel->inspect=[&](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
            auto *first=reinterpret_cast<const uint32_t *>(host.translate(ib.iova,4,1));
            if (*first==0x70758005) {
                host.replay(ib);
                ++trace.copies;
            } else trace.inspect(host,ib.iova,ib.bytes/4);
        };
        channel->allow(272);
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto device=[[xMetalDevice alloc] initWithSession:session];
        NSError *err=nil;
        auto lib=[device newLibraryWithFile:[NSString stringWithUTF8String:argv[1]] error:&err];
        auto queue=[device newCommandQueue];
        CHECK(lib && !err && queue);
        auto buffer=[&] { return [device newBufferWithLength:1024 options:0]; };
        auto texture=[&](MTLPixelFormat format) {
            auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:16 height:16 mipmapped:NO];
            td.storageMode=MTLStorageModeShared;
            td.usage=MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite;
            return [device newTextureWithDescriptor:td];
        };
        auto root=buffer(), leaf=buffer(), producer=buffer();
        auto src=buffer(), aux=buffer(), dest=buffer(), alt=buffer();
        auto a=texture(MTLPixelFormatRGBA8Unorm), b=texture(MTLPixelFormatBGRA8Unorm);
        auto c=texture(MTLPixelFormatRGBA16Float), d=texture(MTLPixelFormatRGBA8Unorm);
        auto e=texture(MTLPixelFormatRGBA16Float);
        CHECK(root && leaf && producer && src && aux && dest && alt && a && b && c && d && e);
        unsigned rejected=0;
        for (NSString *entry in @[@"directBuffers",@"nestedBuffers",@"indexedPointers",
                                  @"indexedImages",@"sampledImages",@"rwImages"]) @autoreleasepool {
            bool nested=[entry isEqualToString:@"nestedBuffers"], array=[entry isEqualToString:@"indexedPointers"];
            bool rw=[entry isEqualToString:@"rwImages"], indexed=[entry isEqualToString:@"indexedImages"];
            bool images=rw || indexed || [entry isEqualToString:@"sampledImages"];
            const unsigned index=rw ? 2 : 1;
            auto fn=[lib newFunctionWithName:entry];
            auto pso=[device newComputePipelineStateWithFunction:fn error:&err];
            auto enc=[fn newArgumentEncoderWithBufferIndex:index];
            auto sub=nested ? [enc newArgumentEncoderForBufferAtIndex:2] : enc;
            CHECK(fn && pso && !err && pso.generalTemplate && enc && sub);
            for (unsigned mode=0;mode<8;++mode) @autoreleasepool {
                const bool valid=mode<3;
                const auto prior=wire->snapshot().submissions;
                const auto before=trace.launches;
                const bool generated=mode==2;
                trace.buffers={root.gpuAddress+16};
                trace.samples.clear();
                trace.selectorAddress=0;
                [enc setArgumentBuffer:(id)root offset:16];
                if (nested) {
                    [sub setArgumentBuffer:(id)leaf offset:24];
                    [enc setBuffer:(id)leaf offset:24 atIndex:2];
                    trace.buffers.push_back(leaf.gpuAddress+24);
                }
                auto *fields=static_cast<uint64_t *>(nested ? leaf.contents : root.contents)+(nested ? 3 : 2);
                if (!images) {
                    [sub setBuffer:(id)src offset:16 atIndex:array ? 2 : 1];
                    [sub setBuffer:(id)dest offset:32 atIndex:array ? 6 : 5];
                    trace.buffers.push_back(src.gpuAddress+16);
                    if (array) {
                        [sub setBuffer:(id)aux offset:32 atIndex:3];
                        [sub setBuffer:(id)alt offset:64 atIndex:7];
                        trace.buffers.push_back(aux.gpuAddress+32);
                    } else *static_cast<uint32_t *>([sub constantDataAtIndex:8])=64;
                    trace.buffers.push_back(dest.gpuAddress+32);
                    if (array) trace.buffers.push_back(alt.gpuAddress+64);
                    if (mode==3) fields[0]=src.gpuAddress+src.length;
                    if (mode==4) fields[array ? 2 : 1]=dest.gpuAddress+(array ? 2 : 4);
                    if (mode==5) fields[array ? 2 : 1]=src.gpuAddress+16;
                    if (nested && mode==7) static_cast<uint64_t *>(root.contents)[2]=leaf.gpuAddress+leaf.length-8;
                } else {
                    if (!rw) {
                        [enc setTexture:(id)a atIndex:indexed ? 2 : 3];
                        [enc setTexture:(id)b atIndex:indexed ? 3 : 4];
                        trace.samples={a.backing->gpuAddress(),b.backing->gpuAddress()};
                        if (indexed) {
                            [enc setTexture:(id)c atIndex:4];
                            *static_cast<uint32_t *>([enc constantDataAtIndex:10])=1;
                            trace.samples.push_back(c.backing->gpuAddress());
                        }
                    }
                    [enc setTexture:(id)d atIndex:rw ? 4 : indexed ? 6 : 9];
                    trace.buffers.push_back(d.backing->gpuAddress());
                    if (rw || indexed) {
                        [enc setTexture:(id)e atIndex:rw ? 5 : 7];
                        trace.buffers.push_back(e.backing->gpuAddress());
                    }
                    if (mode==3) fields[0]=0;
                    if (mode==4) fields[trace.samples.size()]=src.gpuAddress;
                    if (mode==5) fields[trace.samples.size()+(rw ? 1 : 0)]=fields[0];
                }
                auto cmd=mode==1 ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
                if (generated) {
                    // Replace the target table via GPU copy. Capturing it during
                    // recording or before the producer retires would read zeros.
                    auto table=nested ? leaf : root;
                    const unsigned offset=nested ? 24 : 16;
                    if (indexed) {
                        // C layout bypasses the argument encoder. The preceding
                        // table names different, valid input and output resources.
                        auto rid=[](xMetalTexture *t) { return [(id<MTLTexture>)t gpuResourceID]; };
                        const ImageList ids{{rid(c),rid(a),rid(b)},{rid(e),rid(d)},2,0};
                        CHECK(sub.encodedLength==sizeof(ids));
                        std::memcpy(producer.contents,&ids,sizeof(ids));
                        trace.samples={c.backing->gpuAddress(),a.backing->gpuAddress(),b.backing->gpuAddress()};
                        trace.buffers={root.gpuAddress+16,e.backing->gpuAddress(),d.backing->gpuAddress()};
                        trace.selectorAddress=root.gpuAddress+16+offsetof(ImageList,selector);
                        trace.selector=ids.selector;
                    } else {
                        std::memcpy(producer.contents,fields,sub.encodedLength);
                        std::memset(fields,0,sub.encodedLength);
                    }
                    auto blit=[cmd blitCommandEncoder];
                    [blit copyFromBuffer:producer sourceOffset:0 toBuffer:table destinationOffset:offset size:sub.encodedLength];
                    [blit endEncoding];
                }
                auto cs=[cmd computeCommandEncoder];
                [cs setComputePipelineState:pso];
                [cs setBuffer:root offset:16 atIndex:index];
                if (!images) {
                    if (nested) [cs useResource:(id)leaf usage:MTLResourceUsageRead];
                    if (mode!=6) [cs useResource:(id)src usage:mode==5 ? MTLResourceUsageRead|MTLResourceUsageWrite : MTLResourceUsageRead];
                    if (mode!=7 || nested) [cs useResource:(id)dest usage:MTLResourceUsageWrite];
                    if (array) {
                        [cs useResource:(id)aux usage:MTLResourceUsageRead];
                        [cs useResource:(id)alt usage:MTLResourceUsageWrite];
                    }
                } else {
                    if (!rw) {
                        if (mode!=6) [cs useResource:(id)a usage:mode==5 ? MTLResourceUsageRead|MTLResourceUsageWrite : MTLResourceUsageRead];
                        [cs useResource:(id)b usage:MTLResourceUsageRead];
                        if (indexed) [cs useResource:(id)c usage:MTLResourceUsageRead];
                    }
                    if (mode!=7) [cs useResource:(id)d usage:rw && mode!=6 ? MTLResourceUsageRead|MTLResourceUsageWrite : MTLResourceUsageWrite];
                    if (rw || indexed) [cs useResource:(id)e usage:MTLResourceUsageRead|MTLResourceUsageWrite];
                }
                [cs dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
                [cs endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                if ((cmd.status==MTLCommandBufferStatusCompleted)!=valid) NSLog(@"%@ mode %u %@",entry,mode,cmd.error);
                CHECK((cmd.status==MTLCommandBufferStatusCompleted)==valid && bool(cmd.submittedFence)==valid);
                CHECK(wire->snapshot().submissions==prior+unsigned(valid)+unsigned(generated));
                CHECK(trace.launches==before+unsigned(valid));
                if (!valid) ++rejected;
            }
        }
        auto nestedLibrary=[device newLibraryWithFile:[NSString stringWithUTF8String:argv[2]] error:&err];
        auto nested=[nestedLibrary newFunctionWithName:@"nestedBranches"];
        auto pipeline=[device newComputePipelineStateWithFunction:nested error:&err];
        CHECK(nestedLibrary && nested && pipeline && !err && pipeline.generalTemplate);
        auto links=buffer(), oldLinks=buffer(), children=buffer();
        xMetalBuffer *inputs[]={src,aux,buffer()}, *outputs[]={dest,alt,buffer()};
        trace.samples.clear();
        for (unsigned mode=0;mode<11;++mode) @autoreleasepool {
            const bool valid=mode<5, gpu=mode>=2 && mode<=4;
            const auto prior=wire->snapshot().submissions;
            const auto before=trace.launches;
            BranchRoot top{links.gpuAddress+32};
            Branches branches{{},mode%3,0};
            BranchLeaf leaves[3]{};
            trace.buffers={root.gpuAddress+16,top.links};
            trace.selectorAddress=top.links+offsetof(Branches,first);
            trace.selector=branches.first;
            for (unsigned i=0;i<3;++i) {
                branches.children[i]=children.gpuAddress+48+sizeof(BranchLeaf)*i;
                leaves[i]={inputs[i].gpuAddress+8,outputs[i].gpuAddress+32,i,0};
                trace.buffers.push_back(branches.children[i]);
            }
            for (auto &leaf:leaves) trace.buffers.push_back(leaf.src);
            for (auto &leaf:leaves) trace.buffers.push_back(leaf.dst);
            if (mode==5) branches.children[2]=children.gpuAddress+children.length-8;
            if (mode==6) leaves[1].dst+=4; // float4 requires 16-byte alignment.
            if (mode==7) leaves[2].dst=leaves[0].dst;
            if (mode==8) top.links=root.gpuAddress+root.length;
            std::memcpy(static_cast<char *>(root.contents)+16,&top,sizeof(top));
            std::memcpy(static_cast<char *>(links.contents)+32,&branches,sizeof(branches));
            std::memcpy(static_cast<char *>(children.contents)+48,leaves,sizeof(leaves));
            auto cmd=mode==1 ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
            if (gpu) {
                // Replace a valid but stale GPU address at each depth.
                xMetalBuffer *target=mode==2 ? root : mode==3 ? links : children;
                const NSUInteger at=mode==2 ? 16 : mode==3 ? 32 : 48;
                const NSUInteger len=mode==2 ? sizeof(top) : mode==3 ? sizeof(branches) : sizeof(leaves);
                auto *bytes=static_cast<char *>(target.contents)+at;
                std::memcpy(producer.contents,bytes,len);
                if (mode==2) {
                    BranchRoot old{oldLinks.gpuAddress+32};
                    std::memcpy(static_cast<char *>(oldLinks.contents)+32,&branches,sizeof(branches));
                    std::memcpy(bytes,&old,sizeof(old));
                } else if (mode==3) {
                    std::swap(branches.children[0],branches.children[1]);
                    branches.first=1;
                    std::memcpy(bytes,&branches,sizeof(branches));
                } else {
                    std::swap(leaves[1].dst,leaves[2].dst);
                    std::memcpy(bytes,leaves,sizeof(leaves));
                }
                auto blit=[cmd blitCommandEncoder];
                [blit copyFromBuffer:producer sourceOffset:0 toBuffer:target destinationOffset:at size:len];
                [blit endEncoding];
            }
            auto cs=[cmd computeCommandEncoder];
            [cs setComputePipelineState:pipeline];
            [cs setBuffer:root offset:16 atIndex:1];
            [cs useResource:(id)links usage:MTLResourceUsageRead];
            [cs useResource:(id)oldLinks usage:MTLResourceUsageRead];
            if (mode!=9) [cs useResource:(id)children usage:MTLResourceUsageRead];
            for (unsigned i=0;i<3;++i) {
                [cs useResource:(id)inputs[i] usage:MTLResourceUsageRead];
                [cs useResource:(id)outputs[i] usage:mode==10 && i==1 ? MTLResourceUsageRead : MTLResourceUsageWrite];
            }
            [cs dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(8,1,1)];
            [cs endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            if ((cmd.status==MTLCommandBufferStatusCompleted)!=valid) NSLog(@"nestedBranches mode %u %@",mode,cmd.error);
            CHECK((cmd.status==MTLCommandBufferStatusCompleted)==valid && bool(cmd.submittedFence)==valid);
            CHECK(wire->snapshot().submissions==prior+unsigned(valid)+unsigned(gpu));
            CHECK(trace.launches==before+unsigned(valid));
            if (!valid) ++rejected;
        }
        // Exercise both a single table sampler and independent per-invocation
        // texture/sampler array indices. A late blit swaps nearest and linear.
        auto sd=[MTLSamplerDescriptor new];
        auto directOnly=[device newSamplerStateWithDescriptor:sd];
        sd.supportArgumentBuffers=YES;
        auto nearest=[device newSamplerStateWithDescriptor:sd];
        sd.minFilter=sd.magFilter=MTLSamplerMinMagFilterLinear;
        auto linear=[device newSamplerStateWithDescriptor:sd];
        CHECK(directOnly && nearest && linear && !directOnly.supportArgumentBuffers);
        trace.selectorAddress=0;
        for (bool pair:{false,true}) @autoreleasepool {
            const unsigned index=pair ? 3 : 2;
            auto fn=pair ? [lib newFunctionWithName:@"indexedSamplers"] : [nestedLibrary newFunctionWithName:@"go"];
            auto pso=[device newComputePipelineStateWithFunction:fn error:&err];
            auto args=[fn newArgumentEncoderWithBufferIndex:index];
            CHECK(fn && pso && !err && pso.generalTemplate && args);
            CHECK(pso.generalTemplate->samplers.size()==(pair ? 2 : 1));
            auto inner=pair ? nil : [args newArgumentEncoderForBufferAtIndex:12];
            [args setArgumentBuffer:(id)root offset:16];
            [args setTexture:(id)a atIndex:pair ? 1 : 4];
            [args setTexture:(id)b atIndex:pair ? 2 : 5];
            trace.samples={a.backing->gpuAddress(),b.backing->gpuAddress()};
            if (pair) {
                [args setTexture:(id)d atIndex:7];
                trace.buffers={root.gpuAddress+16,d.backing->gpuAddress()};
            } else {
                CHECK(inner);
                [inner setArgumentBuffer:(id)leaf offset:24];
                [inner setBuffer:(id)aux offset:32 atIndex:1];
                [args setBuffer:(id)src offset:16 atIndex:2];
                [args setBuffer:(id)leaf offset:24 atIndex:12];
                *static_cast<uint32_t *>([args constantDataAtIndex:9])=1;
                std::memset([args constantDataAtIndex:11],0,16);
                trace.buffers={root.gpuAddress+16,dest.gpuAddress+32,src.gpuAddress+16,
                               leaf.gpuAddress+24,aux.gpuAddress+32};
            }
            for (unsigned mode=0;mode<6;++mode) @autoreleasepool {
                const bool valid=mode<3, gpu=mode==2;
                const auto prior=wire->snapshot().submissions;
                const auto before=trace.launches;
                auto cmd=mode==1 ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
                [args setSamplerState:(id)nearest atIndex:pair ? 5 : 6];
                if (pair) [args setSamplerState:(id)linear atIndex:6];
                auto *word=static_cast<uint64_t *>(root.contents)+2+(pair ? 2 : 3);
                if (mode==3) word[0]=0;
                if (mode==4) word[0]=[(id<MTLTexture>)a gpuResourceID]._impl;
                if (mode==5) word[0]=directOnly.gpuResourceID._impl;
                if (gpu) {
                    const MTLResourceID ids[]={linear.gpuResourceID,nearest.gpuResourceID};
                    std::memcpy(producer.contents,ids,sizeof(ids));
                    auto blit=[cmd blitCommandEncoder];
                    [blit copyFromBuffer:producer sourceOffset:0 toBuffer:root
                       destinationOffset:pair ? 32 : 40 size:pair ? 16 : 8];
                    [blit endEncoding];
                }
                trace.samplers.clear();
                for (unsigned j=0;j<(pair ? 2 : 1);++j) {
                    sm8850gpu::draw::FragmentSampler sampler{};
                    std::array<uint32_t,4> data{};
                    CHECK(fragmentSampler(device,(j!=gpu) ? linear : nearest,j,sampler) &&
                          sm8850gpu::draw::detail::sampledSampler(sampler,data.data()));
                    trace.samplers.push_back(data);
                }
                auto cs=[cmd computeCommandEncoder];
                [cs setComputePipelineState:pso];
                [cs setBuffer:root offset:16 atIndex:index];
                [cs useResource:(id)a usage:MTLResourceUsageRead];
                [cs useResource:(id)b usage:MTLResourceUsageRead];
                if (pair) [cs useResource:(id)d usage:MTLResourceUsageWrite];
                else {
                    [cs setBuffer:dest offset:32 atIndex:0];
                    for (auto *buf:{src,aux,leaf}) [cs useResource:(id)buf usage:MTLResourceUsageRead];
                }
                [cs dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(8,1,1)];
                [cs endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                if ((cmd.status==MTLCommandBufferStatusCompleted)!=valid)
                    NSLog(@"sampler pair %d mode %u %@",int(pair),mode,cmd.error);
                CHECK((cmd.status==MTLCommandBufferStatusCompleted)==valid && bool(cmd.submittedFence)==valid);
                CHECK(wire->snapshot().submissions==prior+unsigned(valid)+unsigned(gpu));
                CHECK(trace.launches==before+unsigned(valid));
                if (!valid) ++rejected;
            }
        }
        // Per-pixel indexing keeps both sampled views resident and samples
        // both in the original quad. The shader selects the requested result.
        auto vertex=[lib newFunctionWithName:@"argumentVertex"];
        auto fragment=[lib newFunctionWithName:@"indexedFragment"];
        auto pd=[MTLRenderPipelineDescriptor new];
        pd.colorAttachments[0].pixelFormat=MTLPixelFormatBGRA8Unorm;
        auto render=[device newRenderPipelineStateWithDescriptor:pd vertexFunction:vertex fragmentFunction:fragment error:&err];
        if (err) NSLog(@"indexedFragment PSO %@",err);
        CHECK(render && !err);
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:16 height:16 mipmapped:NO];
        td.usage=MTLTextureUsageRenderTarget;
        td.storageMode=MTLStorageModeShared;
        auto color=[device newTextureWithDescriptor:td];
        auto raster=[fragment newArgumentEncoderWithBufferIndex:4];
        CHECK(color && raster && raster.encodedLength==16);
        [raster setArgumentBuffer:(id)root offset:16];
        trace.samplers.clear();
        for (unsigned mode=0;mode<6;++mode) @autoreleasepool {
            const bool valid=mode<3, gpu=mode==2;
            const auto prior=wire->snapshot().submissions;
            const auto before=trace.draws;
            auto cmd=mode==1 ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
            [raster setTexture:(id)a atIndex:3];
            [raster setTexture:mode==3 ? nil : (id)b atIndex:4];
            trace.samples={a.backing->gpuAddress(),b.backing->gpuAddress()};
            if (gpu) {
                const MTLResourceID ids[]={[(id<MTLTexture>)b gpuResourceID],[(id<MTLTexture>)a gpuResourceID]};
                std::memcpy(producer.contents,ids,sizeof(ids));
                auto blit=[cmd blitCommandEncoder];
                [blit copyFromBuffer:producer sourceOffset:0 toBuffer:root destinationOffset:16 size:sizeof(ids)];
                [blit endEncoding];
                std::swap(trace.samples[0],trace.samples[1]);
            }
            auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].loadAction=MTLLoadActionClear;
            pass.colorAttachments[0].storeAction=MTLStoreActionStore;
            auto draw=[cmd renderCommandEncoderWithDescriptor:pass colorTexture:color];
            [draw setRenderPipelineState:render];
            [draw setFragmentBuffer:root offset:16 atIndex:4];
            [draw useResource:(id)a usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
            if (mode!=4) [draw useResource:(id)b usage:MTLResourceUsageRead
                                     stages:mode==5 ? MTLRenderStageVertex : MTLRenderStageFragment];
            [draw drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [draw endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            if ((cmd.status==MTLCommandBufferStatusCompleted)!=valid) NSLog(@"indexedFragment mode %u %@",mode,cmd.error);
            CHECK((cmd.status==MTLCommandBufferStatusCompleted)==valid && bool(cmd.submittedFence)==valid);
            CHECK(wire->snapshot().submissions==prior+unsigned(valid));
            CHECK(trace.draws==before+unsigned(valid));
            if (!valid) ++rejected;
        }
        CHECK(trace.launches==29 && trace.draws==3 && trace.copies==12 && rejected==45);
        // The physical FS table contains one pair for each combination of
        // independently selected texture and sampler. Inspect every pair,
        // including repeated views and slots at the descriptor limit.
        for (NSString *name in @[@"indexedSamplerFragment",@"constantSamplerFragment",@"fullSamplerFragment",
                                  @"indexedCubeFragment",@"indexedLayersFragment",@"indexedVolumeFragment",
                                  @"indexedCubeArrayFragment",@"indexedDepthFragment",@"fsRows",@"fsRowsThree"]) @autoreleasepool {
            const bool rows=[name hasPrefix:@"fsRows"];
            const bool cube=[name isEqualToString:@"indexedCubeFragment"];
            const bool cubes=[name isEqualToString:@"indexedCubeArrayFragment"];
            const bool volume=[name isEqualToString:@"indexedVolumeFragment"];
            const bool layers=[name isEqualToString:@"indexedLayersFragment"];
            const bool depth=[name isEqualToString:@"indexedDepthFragment"];
            const bool fixed=[name isEqualToString:@"constantSamplerFragment"];
            const bool full=[name isEqualToString:@"fullSamplerFragment"];
            const bool plain=!(cube || cubes || volume || layers || depth);
            const unsigned views=full ? 4 : [name isEqualToString:@"fsRowsThree"] ? 3 : 2, states=plain ? views : unsigned(cube);
            auto fn=[lib newFunctionWithName:name];
            auto pso=[device newRenderPipelineStateWithDescriptor:pd vertexFunction:vertex fragmentFunction:fn error:&err];
            auto args=[fn newArgumentEncoderWithBufferIndex:4];
            if (!fn || !pso || !args || err) NSLog(@"%@ PSO %@",name,err);
            const unsigned bytes=8*(views+states);
            CHECK(fn && pso && args && !err && args.encodedLength==(rows ? 16u : bytes));
            [args setArgumentBuffer:(id)root offset:16];
            auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:
                depth ? MTLPixelFormatDepth32Float : MTLPixelFormatRGBA8Unorm width:16 height:16 mipmapped:NO];
            desc.storageMode=depth ? MTLStorageModePrivate : MTLStorageModeShared;
            desc.usage=depth ? MTLTextureUsageShaderRead|MTLTextureUsageRenderTarget : MTLTextureUsageShaderRead;
            if (cube || cubes) desc.textureType=cubes ? MTLTextureTypeCubeArray : MTLTextureTypeCube;
            if (layers) desc.textureType=MTLTextureType2DArray;
            if (layers || cubes) desc.arrayLength=2;
            if (volume) {
                desc.textureType=MTLTextureType3D;
                desc.depth=2;
            }
            xMetalTexture *view[4]{};
            for (unsigned i=0;i<views;++i) {
                view[i]=[device newTextureWithDescriptor:desc];
                CHECK(view[i]);
            }
            for (unsigned mode=0;mode<(plain ? 10u : 3u);++mode) @autoreleasepool {
                const bool valid=plain ? (mode<3 || mode==9) : !mode;
                const bool late=plain && (mode==2 || mode==8);
                const auto prior=wire->snapshot().submissions;
                const auto before=trace.draws;
                auto cmd=plain && (mode==1 || mode==9) ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
                if (rows) {
                    for (unsigned i=0;i<views;++i) {
                        [args setArgumentBuffer:(id)root startOffset:16 arrayElement:i];
                        [args setTexture:(id)view[i] atIndex:0];
                        [args setSamplerState:(id)(i&1 ? linear : nearest) atIndex:1];
                    }
                } else {
                    for (unsigned i=0;i<views;++i) [args setTexture:(id)view[i] atIndex:3+i];
                    for (unsigned i=0;i<states;++i) [args setSamplerState:(id)(i&1 ? linear : nearest) atIndex:(cube ? 9 : 7)+i];
                }
                auto *tokens=static_cast<MTLResourceID *>(root.contents)+2;
                if (!plain && mode==1) tokens[1]=[(id<MTLTexture>)a gpuResourceID]; // Wrong shape or depth format.
                if (plain && mode==3) tokens[views+states-1]={};
                if (plain && mode==4) tokens[views+states-1]=tokens[0];
                if (plain && mode==5) tokens[views+states-1]=directOnly.gpuResourceID;
                if (fixed && valid) tokens[0]=tokens[views]={}; // Unused static cells must be dead.
                if (late) {
                    // Overwrite only the last sampler. The texture IDs and
                    // every earlier sampler are already valid and unchanged.
                    const MTLResourceID token=mode==8 ? MTLResourceID{} : nearest.gpuResourceID;
                    std::memcpy(producer.contents,&token,sizeof(token));
                    auto blit=[cmd blitCommandEncoder];
                    [blit copyFromBuffer:producer sourceOffset:0 toBuffer:root
                       destinationOffset:16+bytes-8 size:8];
                    [blit endEncoding];
                }
                trace.samples.clear();
                trace.samplers.clear();
                for (unsigned i=unsigned(fixed);i<views;++i) {
                    for (unsigned j=unsigned(fixed);j<(states ? states : 1);++j) {
                        if (rows && i!=j) continue;
                        trace.samples.push_back(view[i].backing->gpuAddress());
                        if (!states) continue;
                        sm8850gpu::draw::FragmentSampler sampler{};
                        std::array<uint32_t,4> data{};
                        auto expected=(j&1) && !(late && j+1==states) ? linear : nearest;
                        CHECK(fragmentSampler(device,expected,j,sampler) &&
                              sm8850gpu::draw::detail::sampledSampler(sampler,data.data()));
                        trace.samplers.push_back(data);
                    }
                }
                auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
                pass.colorAttachments[0].loadAction=MTLLoadActionClear;
                pass.colorAttachments[0].storeAction=MTLStoreActionStore;
                auto draw=[cmd renderCommandEncoderWithDescriptor:pass colorTexture:color];
                [draw setRenderPipelineState:pso];
                if (plain && mode==9) {
                    [draw setFragmentBytes:tokens length:bytes atIndex:4];
                    std::memset(tokens,0,bytes);
                } else [draw setFragmentBuffer:root offset:mode==7 ? root.length-bytes+8 : 16 atIndex:4];
                for (unsigned i=unsigned(fixed);i<views;++i)
                    if (i+1<views || (plain ? mode!=6 : mode!=2))
                        [draw useResource:(id)view[i] usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
                if (!plain && mode==1) [draw useResource:(id)a usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
                trace.instances=mode==1 ? 3 : 1;
                trace.baseInstance=mode==1 ? 7 : 0;
                [draw drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3
                      instanceCount:trace.instances baseInstance:trace.baseInstance];
                [draw endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                if ((cmd.status==MTLCommandBufferStatusCompleted)!=valid) NSLog(@"%@ mode %u %@",name,mode,cmd.error);
                CHECK((cmd.status==MTLCommandBufferStatusCompleted)==valid && bool(cmd.submittedFence)==valid);
                CHECK(wire->snapshot().submissions==prior+unsigned(valid));
                CHECK(trace.draws==before+unsigned(valid));
                if (!valid) ++rejected;
            }
        }
        trace.samplers.clear();
        trace.samples.clear();
        CHECK(trace.draws==28 && trace.copies==17 && rejected==85);
        if (argc==4) {
            dualIndex((id)device,@(argv[3]),&trace,wire);
            CHECK(trace.launches==32 && trace.copies==19);
        }
        // A scalar argument keeps its sparse Metal ID even when the driver
        // emits just one texture slot. Inline bytes are copied at set time.
        for (bool pair : {false,true}) @autoreleasepool {
            auto fn=[lib newFunctionWithName:pair ? @"sparseRasterPair" : @"sparseRaster"];
            auto pso=[device newRenderPipelineStateWithDescriptor:pd vertexFunction:vertex fragmentFunction:fn error:&err];
            auto args=[fn newArgumentEncoderWithBufferIndex:4];
            if (!pso || !args || err) NSLog(@"sparse raster pair=%u %@",unsigned(pair),err);
            CHECK(fn && pso && !err && args.encodedLength==(pair ? 16u : 8u));
            [args setArgumentBuffer:(id)root offset:16];
            auto residents=[(id<MTLDevice>)device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&err];
            CHECK(residents && !err);
            [residents addAllocation:(id)a];
            [residents commit];
            MTLResourceID stale{};
            @autoreleasepool {
                auto temp=texture(MTLPixelFormatRGBA8Unorm);
                stale=[(id<MTLTexture>)temp gpuResourceID];
                CHECK(stale._impl);
            }
            enum Case { Buffer, Inline, Late, Resident, Undeclared, VertexOnly, WriteOnly, Missing,
                        Stale, WrongClass, Truncated, Misaligned, WrongLate, InvalidSampler };
            for (auto mode:{Buffer,Inline,Late,Resident,Undeclared,VertexOnly,WriteOnly,Missing,Stale,
                           WrongClass,Truncated,Misaligned,WrongLate,InvalidSampler}) @autoreleasepool {
                if (mode==InvalidSampler && !pair) continue;
                const bool valid=mode<=Resident;
                const bool bytes=mode==Inline || mode==Resident || mode==Truncated || mode==VertexOnly ||
                                 mode==Stale || mode==InvalidSampler;
                const bool late=mode==Late || mode==WrongLate;
                const auto prior=wire->snapshot().submissions;
                const auto before=trace.draws;
                auto cmd=mode==Inline ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
                [args setTexture:(id)a atIndex:42];
                if (pair) [args setSamplerState:(id)linear atIndex:91];
                auto *ids=static_cast<MTLResourceID *>(root.contents)+2;
                CHECK(ids[0]._impl==[(id<MTLTexture>)a gpuResourceID]._impl &&
                      (!pair || ids[1]._impl==linear.gpuResourceID._impl));
                if (mode==Missing) ids[0]={};
                if (mode==Stale) ids[0]=stale;
                if (mode==WrongClass) ids[0]=nearest.gpuResourceID;
                if (mode==InvalidSampler) ids[1]=directOnly.gpuResourceID;
                if (late) {
                    *static_cast<MTLResourceID *>(producer.contents)=[(id<MTLTexture>)b gpuResourceID];
                    auto blit=[cmd blitCommandEncoder];
                    [blit copyFromBuffer:producer sourceOffset:0 toBuffer:root destinationOffset:16 size:8];
                    [blit endEncoding];
                }
                auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
                pass.colorAttachments[0].loadAction=MTLLoadActionClear;
                pass.colorAttachments[0].storeAction=MTLStoreActionStore;
                auto draw=[cmd renderCommandEncoderWithDescriptor:pass colorTexture:color];
                [draw setRenderPipelineState:pso];
                [draw setFragmentTexture:c atIndex:0]; // A direct binding cannot replace an argument ID.
                if (bytes) {
                    [draw setFragmentBytes:ids length:args.encodedLength-unsigned(mode==Truncated) atIndex:4];
                    std::memset(ids,0,args.encodedLength);
                } else [draw setFragmentBuffer:root offset:mode==Misaligned ? 12 : 16 atIndex:4];
                if (mode!=Resident && mode!=Undeclared)
                    [draw useResource:(id)(mode==Late ? b : a)
                                usage:mode==WriteOnly ? MTLResourceUsageWrite : MTLResourceUsageRead
                               stages:mode==VertexOnly ? MTLRenderStageVertex : MTLRenderStageFragment];
                trace.samples={(late ? b : a).backing->gpuAddress()};
                trace.samplers.clear();
                if (pair) {
                    sm8850gpu::draw::FragmentSampler sampler{};
                    std::array<uint32_t,4> words{};
                    CHECK(fragmentSampler(device,linear,0,sampler) &&
                          sm8850gpu::draw::detail::sampledSampler(sampler,words.data()));
                    trace.samplers.push_back(words);
                }
                trace.instances=1;
                trace.baseInstance=0;
                [draw drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [draw endEncoding];
                if (mode==Resident) [(id<MTLCommandBuffer>)cmd useResidencySet:residents];
                [cmd commit];
                [cmd waitUntilCompleted];
                if ((cmd.status==MTLCommandBufferStatusCompleted)!=valid)
                    NSLog(@"sparse raster pair=%u mode=%u %@",unsigned(pair),unsigned(mode),cmd.error);
                CHECK((cmd.status==MTLCommandBufferStatusCompleted)==valid && bool(cmd.submittedFence)==valid);
                CHECK(wire->snapshot().submissions==prior+unsigned(valid) && trace.draws==before+unsigned(valid));
            }
        }
        trace.samplers.clear();
        trace.samples.clear();
        puts("PASS sparse fragment IDs 42 and 91, 8 PM4 draws, inline snapshots, late copies, 19 rejections");
        const auto drawsBefore=trace.draws, rejectedBefore=rejected, copiesBefore=trace.copies;
        auto paint=[lib newFunctionWithName:@"tableVertexColor"];
        trace.vertex=true;
        auto table=[device newBufferWithLength:4112 options:0];
        auto records=[device newBufferWithLength:8208 options:0];
        CHECK(table && records && paint);
        auto *cells=static_cast<uint64_t *>(table.contents)+2;
        for (NSString *name in @[@"tableSampleVertex",@"tableCubeVertex",@"tableRecordVertex",
                                  @"tablePointerVertex"]) @autoreleasepool {
            const bool cube=[name isEqualToString:@"tableCubeVertex"];
            const bool array=[name isEqualToString:@"tablePointerVertex"];
            const bool stream=[name isEqualToString:@"tableRecordVertex"];
            const bool texture=!(array || stream);
            auto fn=[lib newFunctionWithName:name];
            auto pso=[device newRenderPipelineStateWithDescriptor:pd vertexFunction:fn fragmentFunction:paint error:&err];
            if (!fn || !pso || err) NSLog(@"%@ PSO %@",name,err);
            CHECK(fn && pso && !err);
            auto args=[fn newArgumentEncoderWithBufferIndex:4];
            CHECK(args && args.encodedLength==(array ? 4096 : stream ? 8 : cube ? 24 : 32));
            [args setArgumentBuffer:(id)table offset:16];
            auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                width:16 height:16 mipmapped:NO];
            desc.storageMode=MTLStorageModeShared;
            desc.usage=MTLTextureUsageShaderRead;
            if (cube) desc.textureType=MTLTextureTypeCube;
            auto left=[device newTextureWithDescriptor:desc], right=[device newTextureWithDescriptor:desc];
            CHECK(left && right);
            for (unsigned mode=0;mode<10;++mode) @autoreleasepool {
                const bool valid=mode<4;
                const auto prior=wire->snapshot().submissions;
                const auto before=trace.draws;
                auto cmd=mode==1 ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
                auto upload=[&](xMetalBuffer *target,size_t offset,const void *data,size_t size) {
                    std::memcpy(producer.contents,data,size);
                    auto blit=[cmd blitCommandEncoder];
                    [blit copyFromBuffer:producer sourceOffset:0 toBuffer:target destinationOffset:offset size:size];
                    [blit endEncoding];
                };
                trace.instances=3;
                trace.baseInstance=texture ? 3 : mode==1 ? 509 : mode==4 ? 510 : 2;
                trace.samples.clear();
                trace.samplers.clear();
                trace.records.clear();
                trace.stream=0;
                std::memset(cells,0,4096);
                if (texture) {
                    [args setTexture:(id)left atIndex:3];
                    [args setTexture:(id)right atIndex:4];
                    [args setSamplerState:(id)nearest atIndex:cube ? 9 : 7];
                    if (!cube) [args setSamplerState:(id)linear atIndex:8];
                    const unsigned last=cube ? 2 : 3;
                    if (mode==2) {
                        const auto token=(cube ? linear : nearest).gpuResourceID;
                        upload(table,16+8*last,&token,sizeof(token));
                    }
                    if (mode==3) upload(table,24,cells,8);
                    if (mode==4) cells[1]=0;
                    if (mode==5) cells[last]=directOnly.gpuResourceID._impl;
                    if (mode==8) cells[1]=cube ? [(id<MTLTexture>)a gpuResourceID]._impl : cells[last];
                    for (unsigned t=0;t<2;++t) for (unsigned j=0;j<(cube ? 1u : 2u);++j) {
                        trace.samples.push_back((t && mode!=3 ? right : left).backing->gpuAddress());
                        sm8850gpu::draw::FragmentSampler sampler{};
                        std::array<uint32_t,4> data{};
                        auto expected=(cube ? mode==2 : j && mode!=2) ? linear : nearest;
                        CHECK(fragmentSampler(device,expected,j,sampler) &&
                              sm8850gpu::draw::detail::sampledSampler(sampler,data.data()));
                        trace.samplers.push_back(data);
                    }
                } else {
                    const auto first=trace.baseInstance, end=first+trace.instances;
                    auto *data=static_cast<uint8_t *>(records.contents)+16;
                    std::memset(data,0,8192);
                    if (stream) {
                        trace.stream=records.gpuAddress+16;
                        cells[0]=trace.stream;
                    }
                    trace.records.resize(16*end);
                    for (unsigned i=first;i<std::min(512u,end);++i) {
                        const unsigned row=stream ? i : 511-i;
                        if (array) cells[i]=records.gpuAddress+16+16*row;
                        for (unsigned k=0;k<16;++k)
                            trace.records[i*16+k]=data[row*16+k]=uint8_t(i+3*k+11);
                    }
                    auto &pointer=cells[stream ? 0 : std::min(511u,end-1)];
                    if (mode==2) {
                        upload(table,16+(stream ? 0 : end-1)*8,&pointer,8);
                        pointer=0;
                    }
                    if (mode==3) {
                        size_t row=stream ? end-1 : 512-end;
                        upload(records,16+16*row,data+16*row,16);
                        std::memset(data+16*row,0,16);
                    }
                    if (mode==6) pointer+=4;
                    if (mode==7) pointer=records.gpuAddress+records.length-8;
                    if (mode==9) {
                        const uint64_t invalid=0;
                        upload(table,16+(stream ? 0 : end-1)*8,&invalid,8);
                    }
                }
                auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
                pass.colorAttachments[0].loadAction=MTLLoadActionClear;
                pass.colorAttachments[0].storeAction=MTLStoreActionStore;
                auto draw=[cmd renderCommandEncoderWithDescriptor:pass colorTexture:color];
                [draw setRenderPipelineState:pso];
                const bool shortTable=texture ? mode==9 : mode==8;
                [draw setVertexBuffer:table offset:shortTable ? table.length-args.encodedLength+8 : 16 atIndex:4];
                if (texture) {
                    [draw useResource:(id)left usage:MTLResourceUsageRead stages:MTLRenderStageVertex];
                    if (mode!=6) [draw useResource:(id)right usage:MTLResourceUsageRead
                                             stages:mode==7 ? MTLRenderStageFragment : MTLRenderStageVertex];
                    if (mode==8) [draw useResource:(id)a usage:MTLResourceUsageRead stages:MTLRenderStageVertex];
                } else [draw useResource:(id)records usage:MTLResourceUsageRead
                                  stages:mode==5 ? MTLRenderStageFragment : MTLRenderStageVertex];
                [draw drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3
                      instanceCount:trace.instances baseInstance:trace.baseInstance];
                [draw endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                if ((cmd.status==MTLCommandBufferStatusCompleted)!=valid) NSLog(@"%@ mode %u %@",name,mode,cmd.error);
                CHECK((cmd.status==MTLCommandBufferStatusCompleted)==valid && bool(cmd.submittedFence)==valid);
                CHECK(wire->snapshot().submissions==prior+unsigned(valid)+unsigned(stream && mode==3));
                CHECK(trace.draws==before+unsigned(valid));
                if (!valid) ++rejected;
            }
        }
        CHECK(trace.draws==drawsBefore+16 && trace.copies==copiesBefore+8 && rejected==rejectedBefore+24);
        puts("PASS xMetal vertex descriptor arrays and VFD instance records, 16 PM4 draws, 8 late copies, 24 rejected bindings");
        const auto axisDraws=trace.draws, axisCopies=trace.copies, axisRejects=rejected;
        trace.bank=true;
        trace.records.clear();
        trace.stream=0;
        trace.instances=1;
        trace.baseInstance=0;
        for (NSString *name in @[@"excessSamplerFragment",@"deeperSamplerFragment",@"sixteenSamplerFragment",
                                  @"allSamplerFragment",@"independentVertex",@"excessViewsFragment",@"fixedInline",@"fixedDirect",
                                  @"fixedDirectVertex",@"fixedTable",@"fsFixed17",
                                  @"shapeCube",@"shapeCubes",@"shapeVolume",@"shapeLayers",@"shapeCubeVertex",
                                  @"wideGraphics",@"wideGraphicsVertex",@"largeGraphics",@"combinedGraphics"]) @autoreleasepool {
            const bool wide=[name hasPrefix:@"wideGraphics"];
            trace.vertex=[name hasSuffix:@"Vertex"];
            trace.combined=[name isEqualToString:@"combinedGraphics"];
            const bool direct=[name hasPrefix:@"fixedDirect"];
            const bool tab=[name isEqualToString:@"fixedTable"];
            const bool fixed=direct || [name isEqualToString:@"fixedInline"];
            const bool shaped=[name hasPrefix:@"shape"], volume=[name isEqualToString:@"shapeVolume"];
            const bool cube=[name hasPrefix:@"shapeCube"], cubes=[name isEqualToString:@"shapeCubes"];
            const bool extra=fixed || tab || shaped || [name isEqualToString:@"excessViewsFragment"];
            const bool large=trace.combined || [name isEqualToString:@"largeGraphics"];
            const bool deep=[name isEqualToString:@"deeperSamplerFragment"];
            const bool many=[name isEqualToString:@"sixteenSamplerFragment"];
            const bool all=[name isEqualToString:@"allSamplerFragment"];
            const bool scalar=[name isEqualToString:@"fsFixed17"];
            const unsigned nt=scalar ? 1 : large ? 128 : wide ? 32 : extra ? 17 : all ? 16 : deep ? 8 : many ? 2 : 4;
            const unsigned ns=scalar ? 17 : fixed ? 0 : large ? 32 : wide ? 17 : extra ? 2 : all || many ? 16 : deep ? 3 : 5;
            auto root=[device newBufferWithLength:16+8*(nt+ns) options:0];
            auto vsRoot=trace.combined ? [device newBufferWithLength:8*49 options:0] : nil;
            auto fn=[lib newFunctionWithName:name];
            auto vs=trace.combined ? [lib newFunctionWithName:@"wideGraphicsVertex"] : trace.vertex ? fn : vertex;
            auto pso=[device newRenderPipelineStateWithDescriptor:pd vertexFunction:vs
                        fragmentFunction:trace.vertex ? paint : fn error:&err];
            auto args=[fn newArgumentEncoderWithBufferIndex:4];
            if (!pso || !args || err) NSLog(@"%@ axes PSO %@",name,err);
            CHECK(fn && pso && !err && args.encodedLength==8*(nt+ns));
            [args setArgumentBuffer:(id)root offset:16];
            xMetalTexture *inputs[128]{};
            xMetalSamplerState *filters[32]{};
            for (unsigned i=0;i<nt;++i) {
                if (shaped) {
                    auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                 width:16 height:16 mipmapped:NO];
                    desc.storageMode=MTLStorageModeShared;
                    desc.usage=MTLTextureUsageShaderRead;
                    desc.textureType=cubes ? MTLTextureTypeCubeArray : cube ? MTLTextureTypeCube :
                                     volume ? MTLTextureType3D : MTLTextureType2DArray;
                    if (volume) desc.depth=2;
                    else if (cubes || !cube) desc.arrayLength=2;
                    inputs[i]=[device newTextureWithDescriptor:desc];
                } else inputs[i]=texture(i%3==2 ? MTLPixelFormatRGBA16Float :
                                  i%3==1 ? MTLPixelFormatBGRA8Unorm : MTLPixelFormatRGBA8Unorm);
                CHECK(inputs[i]);
            }
            auto fp32=texture(MTLPixelFormatRGBA32Float);
            CHECK(fp32);
            for (unsigned j=0;j<ns;++j) {
                auto descriptor=[MTLSamplerDescriptor new];
                descriptor.supportArgumentBuffers=YES;
                if ((j&1) || (scalar && j==16)) descriptor.magFilter=MTLSamplerMinMagFilterLinear;
                if (j&2) descriptor.minFilter=MTLSamplerMinMagFilterLinear;
                if (j&4) descriptor.sAddressMode=MTLSamplerAddressModeRepeat;
                if (j&8) descriptor.tAddressMode=MTLSamplerAddressModeRepeat;
                filters[j]=[device newSamplerStateWithDescriptor:descriptor];
                CHECK(filters[j]);
            }
            for (unsigned mode=0;mode<8;++mode) @autoreleasepool {
                const bool valid=mode<3;
                const auto prior=wire->snapshot().submissions, before=trace.draws;
                auto cmd=mode==1 ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
                for (unsigned i=0;i<nt;++i)
                    [args setTexture:(id)(!shaped && mode==5 && !i ? fp32 : inputs[i]) atIndex:3+i];
                for (unsigned j=0;j<ns;++j) [args setSamplerState:(id)filters[j] atIndex:3+nt+j];
                auto *fields=static_cast<MTLResourceID *>(root.contents)+2;
                if (mode==1 || mode==2 || mode==7) {
                    const unsigned at=mode==1 ? nt-1 : nt+ns-1;
                    *static_cast<MTLResourceID *>(producer.contents)=mode==7 ? MTLResourceID{} : fields[mode==1 ? 0 : fixed ? 1 : nt];
                    if (scalar) fields[at]={};
                    auto blit=[cmd blitCommandEncoder];
                    [blit copyFromBuffer:producer sourceOffset:0 toBuffer:root destinationOffset:16+at*8 size:8];
                    [blit endEncoding];
                }
                if (mode==3 && !direct) fields[nt+ns-1]=directOnly.gpuResourceID;
                if (mode==5 && fixed) fields[0]={};
                if (mode==5 && shaped) fields[0]=[(id<MTLTexture>)a gpuResourceID]; // Legal 2D ID, wrong type for this field.
                if (mode==6) fields[nt-1]=nearest.gpuResourceID;
                if (trace.combined) {
                    auto *v=static_cast<MTLResourceID *>(vsRoot.contents);
                    std::memcpy(v,fields,32*8);
                    std::memcpy(v+32,fields+nt,17*8);
                    trace.direct=a.backing->gpuAddress();
                }
                trace.samples.clear();
                trace.samplers.clear();
                trace.shapes.clear();
                for (unsigned i=0;i<nt;++i) {
                    auto *t=inputs[i==nt-1 && mode==1 ? 0 : i==nt-1 && fixed && mode==2 ? 1 : i];
                    trace.samples.push_back(t.backing->gpuAddress());
                    if (shaped) {
                        namespace a8=xmetal::a8xx;
                        a8::ImageSpec spec{a8::Format::RGBA8Unorm,a8::Placement::Linear,16,16,
                                           a8::Sampled,1,uint32_t(t.bytesPerRow)};
                        a8::ImageView view{};
                        const auto va=t.backing->gpuAddress(),len=t.backing->length();
                        CHECK(cube ? a8::bindCubeImage(spec,va,len,cubes ? 2 : 1,view) :
                                     a8::bindLayeredImage(spec,va,len,2,volume,view));
                        trace.shapes.push_back(view);
                    }
                }
                for (unsigned j=tab ? 1 : 0;j<(fixed ? 1u : ns);++j) {
                    auto state=fixed ? directOnly : filters[mode==2 && j==ns-1 ? 0 : j];
                    sm8850gpu::draw::FragmentSampler sampler{};
                    std::array<uint32_t,4> data{};
                    CHECK(fragmentSampler(device,state,0,sampler) &&
                          sm8850gpu::draw::detail::sampledSampler(sampler,data.data()));
                    trace.samplers.push_back(data);
                }
                auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
                pass.colorAttachments[0].loadAction=MTLLoadActionClear;
                pass.colorAttachments[0].storeAction=MTLStoreActionStore;
                auto draw=[cmd renderCommandEncoderWithDescriptor:pass colorTexture:color];
                [draw setRenderPipelineState:pso];
                if (trace.vertex) [draw setVertexBuffer:root offset:16 atIndex:4];
                else [draw setFragmentBuffer:root offset:16 atIndex:4];
                if (direct && mode!=3) {
                    if (trace.vertex) [(id<MTLRenderCommandEncoder>)draw setVertexSamplerState:(id)directOnly atIndex:15];
                    else [draw setFragmentSamplerState:directOnly atIndex:15];
                }
                if (trace.combined) {
                    [draw setVertexBuffer:vsRoot offset:0 atIndex:4];
                    [draw setFragmentTexture:a atIndex:3];
                    for (unsigned i=0;i<32;++i)
                        [draw useResource:(id)inputs[i] usage:MTLResourceUsageRead stages:MTLRenderStageVertex];
                }
                for (unsigned i=0;i<nt;++i) if (mode!=4 || i+1<nt)
                    [draw useResource:(id)(mode==5 && !i ? (shaped ? a : fp32) : inputs[i])
                                    usage:MTLResourceUsageRead stages:trace.vertex ? MTLRenderStageVertex : MTLRenderStageFragment];
                [draw drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [draw endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                if ((cmd.status==MTLCommandBufferStatusCompleted)!=valid) NSLog(@"%@ mode %u %@",name,mode,cmd.error);
                CHECK((cmd.status==MTLCommandBufferStatusCompleted)==valid && bool(cmd.submittedFence)==valid);
                CHECK(wire->snapshot().submissions==prior+unsigned(valid) && trace.draws==before+unsigned(valid));
                if (!valid) ++rejected;
            }
        }
        CHECK(trace.draws==axisDraws+60 && trace.copies==axisCopies+40 && rejected==axisRejects+100);
        puts("PASS independent graphics tables from 1x17 through 128x32, mixed VS/FS/direct, fixed inline/direct/table and layered views, 60 PM4 draws, 40 late copies, 100 rejects");
        trace.multi=true;
        trace.combined=false;
        const auto groupDraws=trace.draws, groupCopies=trace.copies, groupRejects=rejected;
        for (NSString *name in @[@"multiGraphics",@"multiFixed",@"multiVertex",@"multiSixteen"]) @autoreleasepool {
            trace.vertex=[name isEqualToString:@"multiVertex"];
            const bool shortPair=[name isEqualToString:@"multiSixteen"];
            trace.mixed=shortPair || [name isEqualToString:@"multiGraphics"];
            const bool fixed=[name isEqualToString:@"multiFixed"];
            const unsigned n=fixed ? 17 : shortPair ? 16 : 32, m=shortPair ? 16 : 17;
            const unsigned ns=fixed ? 0 : shortPair ? 16 : 2, ms=fixed ? 0 : m;
            auto fn=[lib newFunctionWithName:name];
            auto pso=[device newRenderPipelineStateWithDescriptor:pd vertexFunction:trace.vertex ? fn : vertex
                                             fragmentFunction:trace.vertex ? paint : fn error:&err];
            if (!pso || err) NSLog(@"%@ %@",name,err);
            CHECK(pso && !err);
            auto first=[device newBufferWithLength:16+8*(m+ns) options:0];
            auto second=[device newBufferWithLength:16+8*(n+ms) options:0];
            xMetalTexture *inputs[49]{};
            for (unsigned j=0;j<m+n;++j) {
                inputs[j]=texture(j<17 ? MTLPixelFormatRGBA8Unorm : MTLPixelFormatBGRA8Unorm);
                CHECK(inputs[j]);
            }
            auto encoded=[&](xMetalSamplerState *state) {
                sm8850gpu::draw::FragmentSampler sampler{};
                std::array<uint32_t,4> data{};
                CHECK(fragmentSampler(device,state,0,sampler) && sm8850gpu::draw::detail::sampledSampler(sampler,data.data()));
                return data;
            };
            trace.direct=a.backing->gpuAddress();
            trace.directState=encoded(linear);
            for (unsigned mode=0;mode<9;++mode) @autoreleasepool {
                const bool valid=mode<3;
                auto cmd=mode==1 ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
                const auto before=trace.draws, prior=wire->snapshot().submissions;
                auto *one=static_cast<MTLResourceID *>(first.contents)+2;
                auto *two=static_cast<MTLResourceID *>(second.contents)+2;
                trace.samples.clear();
                trace.samplers.clear();
                for (unsigned j=0;j<m+n;++j) {
                    auto &token=j<m ? one[j] : two[j-m];
                    token=((id<MTLTexture>)inputs[j]).gpuResourceID;
                    const unsigned k=mode==1 && j==m-1+n ? m : fixed && mode==2 && j==16 ? 0 : j;
                    trace.samples.push_back(inputs[k].backing->gpuAddress());
                }
                if (fixed) trace.samplers={encoded(nearest),encoded(linear)};
                else for (unsigned j=0;j<ns+ms;++j) {
                    auto &token=j<ns ? one[m+j] : two[n+j-ns];
                    token=(j&1 ? linear : nearest).gpuResourceID;
                    trace.samplers.push_back(encoded((j&1) != (mode==2 && j==ns+ms-1) ? linear : nearest));
                }
                if (mode==1 || mode==2 || mode==8) {
                    const bool left=fixed && mode==2;
                    const unsigned field=left ? 16 : mode==2 && !fixed ? n+ms-1 : n-1;
                    *static_cast<MTLResourceID *>(producer.contents)=mode==8 ? MTLResourceID{} :
                        left ? one[0] : mode==1 ? two[0] : (shortPair ? nearest : linear).gpuResourceID;
                    auto blit=[cmd blitCommandEncoder];
                    [blit copyFromBuffer:producer sourceOffset:0 toBuffer:left ? first : second
                      destinationOffset:16+field*8 size:8];
                    [blit endEncoding];
                }
                if (mode==3) two[n-1]=nearest.gpuResourceID;
                if (mode==4) (fixed ? one[16] : two[n+ms-1])=directOnly.gpuResourceID;
                if (mode==7 && trace.vertex) one[17]={};
                auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
                pass.colorAttachments[0].loadAction=MTLLoadActionClear;
                pass.colorAttachments[0].storeAction=MTLStoreActionStore;
                auto draw=[cmd renderCommandEncoderWithDescriptor:pass colorTexture:color];
                [draw setRenderPipelineState:pso];
                if (trace.vertex) {
                    [draw setVertexBuffer:first offset:16 atIndex:4];
                    [draw setVertexBuffer:second offset:mode==5 ? 24 : 16 atIndex:21];
                } else {
                    [draw setFragmentBuffer:first offset:16 atIndex:4];
                    [draw setFragmentBuffer:second offset:mode==5 ? 24 : 16 atIndex:21];
                    if (mode!=7) [draw setFragmentSamplerState:linear atIndex:15];
                    if (trace.mixed) [draw setFragmentTexture:a atIndex:7];
                }
                for (unsigned j=0;j<m+n;++j) if (mode!=6 || j!=n+m-1)
                    [draw useResource:(id)inputs[j] usage:MTLResourceUsageRead
                         stages:trace.vertex ? MTLRenderStageVertex : MTLRenderStageFragment];
                [draw drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [draw endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                if ((cmd.status==MTLCommandBufferStatusCompleted)!=valid) NSLog(@"%@ mode %u %@",name,mode,cmd.error);
                CHECK((cmd.status==MTLCommandBufferStatusCompleted)==valid && bool(cmd.submittedFence)==valid);
                CHECK(trace.draws==before+unsigned(valid) && wire->snapshot().submissions==prior+unsigned(valid));
                if (!valid) ++rejected;
            }
        }
        CHECK(trace.draws==groupDraws+12 && trace.copies==groupCopies+8 && rejected==groupRejects+24);
        for (NSString *name in @[@"fsDepth33",@"fsRead17",@"fsUIntRead17"])
            bankBindings((id)device,(id)lib,&trace,wire,name);
        runtimeBindings((id)device,(id)lib,&trace,wire);
        recordBindings((id)device,(id)lib,&trace,wire);
        selectedChildren((id)device,(id)lib,&trace,wire);
        puts("PASS two groups per VS/FS, direct filter, 12 PM4 draws, 8 late copies, 24 rejects");
        puts("PASS 9 compute kernels and 11 fragments, C layouts, sampler arrays, bounded rows, 29 PM4 dispatches, 28 draws, 17 GPU-produced tables, 85 rejected bindings");
    }
}
