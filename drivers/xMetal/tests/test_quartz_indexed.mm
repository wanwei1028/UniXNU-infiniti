// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalRender.h"
#import "../System/LibraryFiles.h"
#import "../RecordedWork.hpp"
#include "HostChannel.hpp"
#include "IB2Oracle.hpp"
#include "../NativeTransformed.hpp"

using namespace xmetal::driver;
using namespace xmetal::driver::test;

@interface xMetalDevice (IndexTests)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

@interface xMetalRenderPipelineState (Testing)
- (const xmetal::air::Shader *)vertex;
- (const xmetal::air::Shader *)fragment;
@end

static xMetalFunction *fixed(xMetalLibrary *lib,NSString *name)
{
    auto fn=[lib newFunctionWithName:name];
    auto values=[MTLFunctionConstantValues new];
    for (MTLFunctionConstant *c in fn.functionConstantsDictionary.allValues) {
        uint32_t value=0;
        switch (c.index) {
        case 5: case 7: case 15: case 32: case 51: case 53: value=1; break;
        case 28: value=0x44; break;
        case 29: value=63; break;
        }
        [values setConstantValue:&value type:c.type withName:c.name];
    }
    NSError *error=nil;
    fn=[lib newFunctionWithName:name constantValues:values error:&error];
    if (!fn) NSLog(@"%@ %@",name,error);
    CHECK(fn && !error && !fn.functionConstantsDictionary.count);
    return fn;
}

static MTLVertexDescriptor *layout()
{
    auto vd=[MTLVertexDescriptor vertexDescriptor];
    for (unsigned i=0;i<4;++i) {
        auto a=vd.attributes[i];
        a.bufferIndex=1;
        a.offset=i ? (i+1)*8 : 0;
        a.format=!i ? MTLVertexFormatFloat4 : i!=3 ? MTLVertexFormatFloat2 : MTLVertexFormatHalf4;
    }
    vd.layouts[1].stride=48;
    return vd;
}

namespace {
struct Inspect final : Channel {
    HostChannel host;
    bool poolTransientBOs() const override { return true; }
    bool poolOwnedBuffers() const override { return true; }
    bool useStatusPage() const override { return false; }
    uint64_t indices=0, vertices=0, texture=0, textureBytes=0;
    static constexpr uint16_t quad[]={0,1,2,2,1,3};
    explicit Inspect(Events &ev) : host(ev) {
        host.device.va_size = 256u<<20;
        host.params.max_bo_bytes = 64u<<20;
    }
    IOReturn map(uint32_t t,void **a,uint64_t *n) override { return host.map(t,a,n); }
    IOReturn unmap(uint32_t t,void *a) override { return host.unmap(t,a); }
    IOReturn close() override { return host.close(); }
    IOReturn call(uint32_t method,const void *in,size_t n,void *out,size_t m) override {
        if (method!=NativeAdrenoMethodWaitFence) return host.call(method,in,n,out,m);
        CHECK(host.busy && host.batch.buffer_count==1);
        const auto &bo=host.bo(host.ib.handle);
        CHECK(host.ib.iova==bo.va && host.ib.bytes<=bo.bytes && !(host.ib.bytes&3));
        unsigned calls=0,tiles=0,streams=0,clears=0;
        uint64_t render=0;
        unsigned renderWords=0;
        constexpr auto common = sm8850gpu::context::commonWords;
        const auto ibWords = host.ib.bytes/4;
        CHECK(ibWords > common);
        CHECK(ib2_test::walk(static_cast<const uint32_t *>(bo.data)+common,ibWords-common,
              [&](size_t,bool reg,uint32_t key,const uint32_t *p,uint32_t count) {
            if (reg) return true;
            if (key==0x56 && count==9) {
                CHECK(p[0]==8 && p[3]==9 && p[6]==10);
                const auto scratch=ib2_test::address(p+7);
                if (scratch) {
                    const auto draws=ib2_test::address(p+1), sizes=ib2_test::address(p+4);
                    CHECK(!calls && !streams && scratch<draws && draws<sizes);
                    CHECK(host.translate(scratch,sizes-scratch+4,3));
                    ++streams;
                } else {
                    CHECK(streams==1 && calls==4 && !ib2_test::address(p+1) && !ib2_test::address(p+4));
                    ++clears;
                }
            }
            tiles+=key==0x2e;
            if (key!=0x3f) return true;
            CHECK(count==3 && p[2]);
            const auto addr=ib2_test::address(p);
            CHECK(addr>=bo.va+host.ib.bytes && addr+4ull*p[2]<=bo.va+bo.bytes);
            const bool positionOnly=streams && !calls;
            if (!positionOnly) {
                if (!render) { render=addr; renderWords=p[2]; }
                CHECK(render==addr && renderWords==p[2]);
            }
            unsigned draws=0,fragments=0,fetches=0,bases=0,tables=0;
            uint64_t sampler=0;
            const auto *ib=static_cast<const uint32_t *>(bo.data)+(addr-bo.va)/4;
            CHECK(ib2_test::walk(ib,p[2],[&](size_t,bool reg,uint32_t op,const uint32_t *q,uint32_t words) {
                if (reg && op==0xa00e) { CHECK(words==2 && !q[0] && !q[1]); ++bases; }
                if (reg && op>=0xa010 && op<0xa090) {
                    CHECK(op==0xa010+4*fetches && words==4 && ib2_test::address(q)==vertices);
                    CHECK(q[2]==8192 && q[3]==48 && 4*q[3]<=q[2] && host.translate(vertices,q[2],3));
                    ++fetches;
                }
                if (reg && op==0xa9e0) { CHECK(words==2 && !sampler); sampler=ib2_test::address(q); }
                if (reg && op==0xa9e4) {
                    CHECK(!positionOnly && words==2 && sampler==ib2_test::address(q)+64);
                    auto *t=reinterpret_cast<const uint32_t *>(host.translate(sampler-64,80,1));
                    CHECK((t[0]|(uint64_t(t[1]&0x1ffffu)<<32))==texture);
                    CHECK(t[2]==(1272u|(2274u<<15)) && t[6]==5120u*8 && textureBytes>=5120ull*2274);
                    CHECK(host.translate(texture,textureBytes,3));
                    ++tables;
                }
                if (reg && op==0xa982) {
                    // This pass never changes PSO. Each tile must establish
                    // its own fragment program before draw zero and reuse it.
                    CHECK(!positionOnly && !draws && !fragments && words==3 && !q[0]);
                    const auto fs=ib2_test::address(q+1);
                    bool found=false;
                    for (const auto &[_,program]:host.bos) if (fs>=program.va && fs+4<=program.va+program.bytes) {
                        CHECK(!found && program.data && program.bytes>=4 && program.permissions==1 &&
                              program.mapped && program.leased);
                        found=true;
                    }
                    CHECK(found);
                    ++fragments;
                }
                if (reg || op!=0x38) return true;
                CHECK(fragments==unsigned(!positionOnly));
                CHECK(bases==1 && fetches==(positionOnly?1u:3u) && tables==unsigned(!positionOnly));
                CHECK(words==7 && q[0]==0x504 && !q[3] && q[1]==1 && q[2]==6 && q[6]==6);
                CHECK(ib2_test::address(q+4)==indices && !memcmp(host.translate(indices,sizeof(quad),3),quad,sizeof(quad)));
                bases=fetches=tables=0;
                sampler=0;
                ++draws;
                return true;
            }));
            CHECK(draws==3);
            ++calls;
            return true;
        }));
#if XMETAL_VSC
        CHECK(streams==1 && clears==1 && tiles>=3 && calls==tiles+1);
#else
        CHECK(!streams && !clears && !tiles && calls>=3);
#endif
        std::printf("PASS QuartzCore 1272x2274, indexed=%u, VSC=%u, IB2=%u\n",unsigned(indices!=0),streams,calls);
        host.busy=false;
        ++host.events.waits;
        return kIOReturnSuccess;
    }
};
void exercise(NSString *path,Events &events)
{
    auto ch=std::make_unique<Inspect>(events);
    auto &inspect=*ch;
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(ch),session));
    auto d=[[xMetalDevice alloc] initWithSession:session];
    auto lib=[d newLibraryWithFile:path error:nullptr];
    auto pd=[MTLRenderPipelineDescriptor new];
    auto vs=fixed(lib,@"fixed_vert_lph_spc");
    auto fs=fixed(lib,@"fixed_frag_lph_cph");
    pd.colorAttachments[0].pixelFormat=MTLPixelFormatBGRA8Unorm;
    pd.colorAttachments[0].blendingEnabled=YES;
    pd.colorAttachments[0].destinationRGBBlendFactor=MTLBlendFactorOneMinusSourceAlpha;
    pd.colorAttachments[1].pixelFormat=MTLPixelFormatRGBA16Float;
    pd.colorAttachments[2].pixelFormat=MTLPixelFormatR32Float;
    for (unsigned i:{1u,2u}) pd.colorAttachments[i].writeMask=MTLColorWriteMaskNone;
    pd.vertexDescriptor=layout();
    NSError *err=nil;
    auto state=[d newRenderPipelineStateWithDescriptor:pd vertexFunction:vs fragmentFunction:fs error:&err];
    if (err) NSLog(@"%@",err);
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pd.colorAttachments[0].pixelFormat
                                 width:1272 height:2274 mipmapped:NO];
    td.storageMode=MTLStorageModeShared;
    td.usage=MTLTextureUsageShaderRead;
    auto src=[d newTextureWithDescriptor:td];
    td.usage=MTLTextureUsageRenderTarget;
    auto pass=[xMetalRenderPassDescriptor new];
    pass.colorTexture=[d newTextureWithDescriptor:td];
    td.storageMode=MTLStorageModeMemoryless;
    for (unsigned i:{1u,2u}) {
        td.pixelFormat=pd.colorAttachments[i].pixelFormat;
        auto t=[d newTextureWithDescriptor:td]; CHECK(t);
        [pass setColorTexture:t resolveTexture:nil loadAction:MTLLoadActionDontCare storeAction:MTLStoreActionDontCare clearColor:MTLClearColor{} atIndex:i];
    }
    pass.executionMode=xMetalRenderModeGmem;
    pass.loadAction=MTLLoadActionLoad;
    pass.storeAction=MTLStoreActionStore;
    auto sampler=[d newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
    auto queue=[d newCommandQueue];
    CHECK(state && queue && sampler && src && pass.colorTexture && pass.secondaryColorTexture);
    auto b=[d newBufferWithLength:8192 options:MTLResourceStorageModeShared];
    memset(b.contents,0,b.length);
    for (unsigned i=0; i<3; ++i) @autoreleasepool {
        auto cmd=[queue commandBuffer];
        auto enc=[cmd renderCommandEncoderWithDescriptor:pass];
        [enc setRenderPipelineState:state];
        [enc setVertexBuffer:b offset:0 atIndex:1];
        for (auto u:state.vertex->interpolated().buffers) [enc setVertexBytes:b.contents length:u.bytes atIndex:u.index];
        const auto &l=state.fragment->interpolated();
        for (auto u:l.buffers) [enc setFragmentBuffer:b offset:512 atIndex:u.index];
        if (l.byteBufferIndex!=UINT8_MAX) [enc setFragmentBuffer:b offset:0 atIndex:l.byteBufferIndex];
        if (l.lookupIndex<31) [enc setFragmentBuffer:b offset:0 atIndex:l.lookupIndex];
        for (unsigned j=0;j<l.sampleCount();++j) {
            auto s=l.sample(j);
            [enc setFragmentTexture:src atIndex:s.textureIndex];
            if (!s.inlineSampler.enabled) [enc setFragmentSamplerState:sampler atIndex:s.samplerIndex];
        }
        CHECK(l.descriptorCount()==1 && l.sampleCount()==1 && src.bytesPerRow==5120);
        inspect.vertices=b.backing->gpuAddress();
        inspect.texture=src.backing->gpuAddress();
        inspect.textureBytes=src.allocatedSize;
        auto buffer=[d newBufferWithBytes:Inspect::quad length:sizeof(Inspect::quad) options:MTLResourceStorageModeShared];
        inspect.indices=buffer.backing->gpuAddress();
        for (unsigned j=0; j<3; ++j)
            [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:6 indexType:MTLIndexTypeUInt16 indexBuffer:buffer indexBufferOffset:0];
        buffer=nil;
        [enc endEncoding];
        auto before=events.submissions;
        [cmd commit];
        [cmd waitUntilCompleted];
        if (cmd.error) NSLog(@"%@",cmd.error);
        CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted);
        CHECK(cmd.submittedFence && events.submissions==before+1);
#if XMETAL_VSC
        CHECK(session->binnedFence()==cmd.submittedFence);
#endif
    }
}
}
int main(int argc,char **argv)
{
    CHECK(argc==2);
    Events ev;
    @autoreleasepool { exercise([NSString stringWithUTF8String:argv[1]],ev); }
    CHECK(ev.waitForClose());
    CHECK(ev.waits==3 && ev.allocations==ev.frees && ev.closes==1);
    std::puts("PASS indexed lifetimes, all BOs retired");
}
