// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "xMetalBinning.h"

// Host-only PM4 checks. The trace logs the same count for direct and indexed
// draws. Exercise both with generated geometry, not captured wallpaper data.
namespace celosia_test {
constexpr unsigned columns=113, rows=36, count=columns*rows*6;
static_assert(count==24408 && count<UINT16_MAX);
constexpr unsigned submissionsPerProfile=2;

inline void checkResolve(const a8xx_test::PassTrace &pass,uint64_t resolve)
{
    CHECK(pass.starts==3 && pass.jumps==pass.starts && !pass.stores && pass.blits.size()==pass.starts);
    unsigned tile=0;
    for (const auto &b:pass.blits) {
        CHECK(b.tile==++tile && b.base==resolve && b.pitch==5120/64);
        // TILE6_2, 2x averaged sRGB input, linear single-sample BGRA8 sRGB
        // destination and full-mask R2D_UNORM8_SRGB with clipping enabled.
        CHECK(b.src==0x546230 && b.size==(1272u|(2772u<<15)) && b.dst==0x2430);
        CHECK(b.rb==0x1f13000 && b.gras==b.rb && b.output==0xf980);
    }
}

template<class T> xMetalBuffer *indices(xMetalDevice *d)
{
    auto b=[d newBufferWithLength:(count+1)*sizeof(T) options:MTLResourceStorageModeShared];
    CHECK(b && b.contents && b.length==(count+1)*sizeof(T));
    auto *v=static_cast<T *>(b.contents);
    v[0]=T(-1); // An ignored prefix, not part of the index range.
    for (unsigned i=0;i<count;++i) v[i+1]=T((i+3)%count);
    return b;
}

struct Streams {
    struct Fetch { uint64_t base; unsigned stride; };
    std::array<Fetch,4> vertex{};
    uint64_t index16=0,index32=0;
    unsigned binAttributes=0;

    void child(HostChannel &host,uint64_t addr,unsigned words,bool bin) const
    {
        const auto *ib=reinterpret_cast<const uint32_t *>(host.translate(addr,4ull*words,1));
        const unsigned attrs=bin?binAttributes:vertex.size();
        unsigned draws=0,fetch=0,ps=0,mode=0,base=0;
        CHECK(ib2_test::walk(ib,words,[&](size_t,bool reg,unsigned key,const uint32_t *p,unsigned n) {
            if (reg && key==0xa007) { CHECK(n==1 && p[0]==unsigned(bin)); ++mode; }
            if (reg && key==0xa00e) { CHECK(n==2 && !p[0] && !p[1]); ++base; }
            if (reg && key==0xa982) {
                CHECK(!bin && !draws && !ps && n==3 && !p[0] && ib2_test::address(p+1));
                ++ps;
            }
            if (reg && key>=0xa010 && key<0xa090) {
                CHECK(fetch<attrs && key==0xa010+4*fetch && n==4);
                const auto &v=vertex[fetch++];
                CHECK(ib2_test::address(p)==v.base && p[2]==count*v.stride && p[3]==v.stride);
                CHECK(host.translate(v.base,p[2],3));
            }
            if (reg || key!=0x38) return true;
            CHECK(draws<3 && fetch==attrs && mode==1 && base==1 && ps==unsigned(!bin));
            CHECK(n==(draws?7u:3u) && p[1]==1 && p[2]==count);
            if (!draws) CHECK(p[0]==0x184);
            else {
                const bool wide=draws==2;
                const unsigned width=wide?4:2;
                CHECK(p[0]==(wide?0x904u:0x504u) && !p[3] && p[6]==count);
                const auto start=ib2_test::address(p+4);
                CHECK(start==(wide?index32:index16)+width);
                const auto *data=host.translate(start,width*count,3);
                for (unsigned i=0;i<count;++i) {
                    const auto index=wide?reinterpret_cast<const uint32_t *>(data)[i]:
                                          reinterpret_cast<const uint16_t *>(data)[i];
                    CHECK(index<count && index==(i+3)%count);
                }
            }
            ++draws;
            fetch=mode=base=0;
            return true;
        }));
        CHECK(draws==3);
    }

    void verify(HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib,uint64_t resolve) const
    {
        const auto &bo=host.bo(ib.handle);
        CHECK(ib.iova==bo.va && !(ib.bytes&3));
        const auto *p=reinterpret_cast<const uint32_t *>(host.translate(ib.iova,ib.bytes,1));
        if (resolve) {
            constexpr unsigned start=sm8850gpu::context::commonWords;
            a8xx_test::PassTrace pass{};
            CHECK(ib.bytes>4*start && pass.decode(p+start,ib.bytes/4-start,true));
            CHECK(pass.msaa==1 && pass.grasDepth==1 && pass.depthBuffer[0]==0x61);
            checkResolve(pass,resolve);
        }
        unsigned bins=0,tiles=0,calls=0,renderWords=0;
        uint64_t render=0;
        CHECK(ib2_test::walk(p,ib.bytes/4,[&](size_t,bool reg,unsigned key,const uint32_t *q,unsigned n) {
            if (reg) return true;
            bins += key == 0x56 && n == 9 && ib2_test::address(q + 7) != 0;
            tiles+=key==0x2e;
            if (key!=0x3f) return true;
            CHECK(n==3 && q[2]);
            const auto addr=ib2_test::address(q);
            CHECK(!(addr&3) && addr>=bo.va+ib.bytes && addr<bo.va+bo.bytes &&
                  4ull*q[2]<=bo.va+bo.bytes-addr);
            const bool bin=bins && !calls;
            if (!bin) {
                if (!render) { render=addr; renderWords=q[2]; }
                CHECK(addr==render && q[2]==renderWords);
            }
            child(host,addr,q[2],bin);
            ++calls;
            return true;
        }));
        // Depth and MSAA both disqualify serial VSC. The large single-sample
        // control must run one position-only IB2 before the three tile replays.
#if XMETAL_VSC
        CHECK(bins==unsigned(!resolve));
#else
        CHECK(!bins);
#endif
        CHECK(tiles==(bins?3u:0u) && calls==3+bins);
    }
};

static void exercise(TimelineChannel &trace,xMetalCommandQueue *queue,
                     xMetalRenderPipelineState *msaa,xMetalRenderPassDescriptor *pass,
                     xMetalDepthStencilState *depth,xMetalFunction *v,xMetalFunction *f,
                     xMetalBuffer *uniforms,xMetalSamplerState *sampler,xMetalTexture *const *petals)
{
    auto d=msaa.device;
    auto u16=indices<uint16_t>(d),u32=indices<uint32_t>(d);
    Streams streams{};
    streams.index16=u16.backing->gpuAddress();
    streams.index32=u32.backing->gpuAddress();
    const auto &vs=msaa.vertex->interpolated();
    CHECK(vs.attributes.empty() && vs.vertexStreams.size()==streams.vertex.size());
    xMetalBuffer *vertices[4]{};
    for (unsigned i=0;i<streams.vertex.size();++i) {
        auto s=vs.vertexStreams[i];
        CHECK(!s.offset && s.stride==s.lanes()*4 && (s.lanes()==2 || s.lanes()==3));
        auto b=[d newBufferWithLength:count*s.stride options:MTLResourceStorageModeShared];
        CHECK(b && b.contents && b.length==count*s.stride);
        vertices[i]=b;
        streams.vertex[i]={b.backing->gpuAddress(),s.stride};
        auto *dst=static_cast<float *>(b.contents);
        for (unsigned j=0;j<count;++j) {
            const float x=float((j/6)%columns+(j%6==1 || j%6==4 || j%6==5))/columns;
            const float y=float((j/6)/columns+(j%6==2 || j%6==3 || j%6==5))/rows;
            *dst++=s.lanes()==2?x:2*x-1;
            *dst++=s.lanes()==2?y:2*y-1;
            if (s.lanes()==3) *dst++=0.5f;
        }
    }
    enum class Case { Valid, ShortVertex, Short16, Short32, MissingRequired };
    auto submit=[&](xMetalRenderPipelineState *state,xMetalRenderPassDescriptor *target,Case test) {
        const bool valid=test==Case::Valid;
        const auto before=trace.snapshot().submissions;
        auto cmd=[queue commandBuffer];
        auto enc=[cmd renderCommandEncoderWithDescriptor:target];
        CHECK(enc);
        [enc setRenderPipelineState:state];
        if (target.depthTexture) [enc setDepthStencilState:depth];
        [enc setCullMode:MTLCullModeBack];
        for (unsigned i=0;i<streams.vertex.size();++i) {
            const auto s=vs.vertexStreams[i];
            const unsigned offset=test==Case::ShortVertex && !i?s.stride:0;
            [enc setVertexBuffer:vertices[i] offset:offset atIndex:s.index];
        }
        for (auto b:vs.buffers) [enc setVertexBuffer:uniforms offset:0 atIndex:b.index];
        const auto &fs=state.fragment->interpolated();
        CHECK(fs.sampleCount()==7 || fs.sampleCount()==12);
        unsigned nullable=0,mask=0;
        for (auto b:fs.buffers) [enc setFragmentBuffer:uniforms offset:0 atIndex:b.index];
        for (unsigned i=0;i<fs.sampleCount();++i) {
            auto s=fs.sample(i);
            CHECK(s.textureIndex<12 && petals[s.textureIndex]);
            mask|=1u<<s.textureIndex;
            if (s.textureIndex==11) nullable|=1u<<i;
            [enc setFragmentTexture:petals[s.textureIndex] atIndex:s.textureIndex];
            if (!s.inlineSampler.enabled) [enc setFragmentSamplerState:sampler atIndex:s.samplerIndex];
        }
        CHECK((mask==0x83f || mask==0xfff) && fs.nullCheckedSamples==nullable);
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:count];
        [enc setFragmentTexture:nil atIndex:test==Case::MissingRequired?0:11];
        [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:count indexType:MTLIndexTypeUInt16
                       indexBuffer:u16 indexBufferOffset:test==Case::Short16?4:2];
        [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:count indexType:MTLIndexTypeUInt32
                       indexBuffer:u32 indexBufferOffset:test==Case::Short32?8:4];
        [enc endEncoding];
        const uint64_t resolve=target.resolveTexture?target.resolveTexture.backing->gpuAddress():0;
        trace.inspect=[streams,resolve,valid](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
            CHECK(valid);
            streams.verify(host,ib,resolve);
        };
        [cmd commit];
        [cmd waitUntilCompleted];
        trace.inspect=nullptr;
        if (!valid) CHECK(cmd.error && cmd.status==MTLCommandBufferStatusError && !cmd.submittedFence);
        else {
            if (cmd.error) NSLog(@"Celosia large draw %@",cmd.error);
            CHECK(cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence);
        }
        CHECK(trace.snapshot().submissions==before+valid);
    };
    submit(msaa,pass,Case::Valid);
    // One element short at aligned offsets, or a nil required sample.
    // A bad draw must also keep preceding valid draws off the GPU.
    submit(msaa,pass,Case::ShortVertex);
    submit(msaa,pass,Case::Short16);
    submit(msaa,pass,Case::Short32);
    submit(msaa,pass,Case::MissingRequired);
    auto pd=[MTLRenderPipelineDescriptor new];
    pd.colorAttachments[0].pixelFormat=msaa.colorPixelFormat;
    auto single=[d newRenderPipelineStateWithDescriptor:pd vertexFunction:v fragmentFunction:f error:nullptr];
    CHECK(single && single.rasterSampleCount==1);
#if XMETAL_VSC
    xMetalBinningView bin{};
    CHECK(xmetal_binary_binning(&single.vertex->binary(),&bin,nullptr,0));
    streams.binAttributes=bin.attribute_count;
    CHECK(streams.binAttributes && streams.binAttributes<=streams.vertex.size());
#endif
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:msaa.colorPixelFormat
                                                             width:2048 height:4096 mipmapped:NO];
    td.storageMode=MTLStorageModeShared;
    td.usage=MTLTextureUsageRenderTarget;
    auto control=[xMetalRenderPassDescriptor new];
    control.colorTexture=[d newTextureWithDescriptor:td];
    control.loadAction=MTLLoadActionClear;
    control.storeAction=MTLStoreActionStore;
    control.executionMode=xMetalRenderModeGmem;
    CHECK(control.colorTexture);
    submit(single,control,Case::Valid);
}
} // namespace celosia_test
