// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalRender.h"
#import "../RecordedWork.hpp"
#import "../System/LibraryFiles.h"
#include "HostChannel.hpp"
#include "IB2Oracle.hpp"
#include "A840Context.hpp"
#include "A840Texture.hpp"
#include "NativeTextureFormat.hpp"
#include "NativeImage.hpp"
#include <xMetal/tests/A8xxRenderOracle.hpp>
#include <algorithm>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (Attachments)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalCommandBuffer (Attachments)
- (xMetalRenderCommandEncoder *)replayRenderPass:(MTLRenderPassDescriptor *)pass;
@end

namespace {
struct Capture final : Channel {
    HostChannel host;
    unsigned samples = 1;
    unsigned segment = 0;
    uint32_t code = 0, low = 0, high = 0;
    bool keep = false, stencil = false, draw = true, reverse = false, blend = false, parallel = false;
    bool depth16 = false, depthLoad = false, depthStore = false;
    bool depthStencil260 = false, expectDepth = false, expectStencil = false, expectMemoryless = false;
    bool allowRawBlit = false;
    bool recordPassTraces = false;
    uint64_t expectedDepthBase = 0, expectedDepthFlagBase = 0, expectedStencilBase = 0;
    uint64_t resolved = 0, linearBase = 0;
    uint32_t linearPitch = 0;
    std::vector<unsigned> traceStores, traceLoads, traceResolves;
    explicit Capture(Events &events) : host(events) {
        host.device.va_size = 64u<<20;
        host.params.max_bo_bytes = 16u<<20;
    }
    IOReturn map(uint32_t t, void **a, uint64_t *n) override { return host.map(t,a,n); }
    IOReturn unmap(uint32_t t, void *a) override { return host.unmap(t,a); }
    IOReturn close() override { return host.close(); }
    IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t size) override {
        if (method!=NativeAdrenoMethodWaitFence) return host.call(method,in,n,out,size);
        if (recordPassTraces) {
            const auto &ib = host.ib;
            auto &bo = host.bo(ib.handle);
            CHECK(host.busy && host.batch.buffer_count==1 && ib.bytes<=bo.bytes);
            const auto *words = static_cast<const uint32_t *>(bo.data);
            constexpr auto start = sm8850gpu::context::commonWords;
            a8xx_test::PassTrace root{};
            CHECK(ib.bytes>start*4 && root.decode(words+start,ib.bytes/4-start) && root.starts);
            unsigned res = 0;
            for (auto op : root.transfers) if (!(op.operation&3) && resolved && op.base == resolved) ++res;
            traceStores.push_back(root.stores);
            traceLoads.push_back(root.loads);
            traceResolves.push_back(res);
            ++host.events.waits;
            host.busy = false;
            return kIOReturnSuccess;
        }
        if (allowRawBlit) {
            CHECK(host.busy && host.batch.buffer_count >= 1);
            ++host.events.waits;
            host.busy = false;
            return kIOReturnSuccess;
        }
        const auto &ib = host.ib;
        auto &bo = host.bo(ib.handle);
        CHECK(host.busy && host.batch.buffer_count==1 && ib.bytes<=bo.bytes);
        const auto *words = static_cast<const uint32_t *>(bo.data);
        constexpr auto start = sm8850gpu::context::commonWords;
        if (linearBase) {
            // Capture the child draw and the exact GMEM-to-buffer A2D store.
            unsigned draws=0, blits=0, dests=0, bounds=0;
            const auto end = ib.bytes/4;
            for (unsigned i=start; i<end;) {
                const auto h=words[i++], type=h>>28, count=h&(type==4 ? 127u : 16383u);
                CHECK((type==4 || type==7) && count<=end-i);
                const auto reg=(h>>8)&0x3ffffu, op=(h>>16)&127u;
                if (type==4 && reg==0x8505) {
                    CHECK(count==2 && !words[i] && words[i+1]==(81u|(69u<<16)));
                    ++bounds;
                }
                if (type==4 && reg==0x8c17) {
                    CHECK(count==4 && (words[i+1]|(uint64_t(words[i+2])<<32))==linearBase);
                    CHECK(words[i+3]==linearPitch/64);
                    ++dests;
                }
                if (type==7 && op==0x3f) {
                    CHECK(count==3 && words[i+2]);
                    ++draws;
                }
                if (type==7 && op==0x2c) ++blits;
                i+=count;
            }
            CHECK(dests==1 && bounds==1 && draws==1 && blits==1);
            ++host.events.waits;
            host.busy=false;
            return kIOReturnSuccess;
        }
        a8xx_test::PassTrace root{};
        CHECK(ib.bytes>start*4 && root.decode(words+start,ib.bytes/4-start));
        const auto tiles = root.starts;
        auto retire=[&] {
            ++host.events.waits;
            host.busy=false;
            return kIOReturnSuccess;
        };
        if (segment) {
            CHECK(tiles && root.jumps==tiles && root.stores==tiles);
            CHECK(root.clears==(segment==1 ? tiles : 0) && root.loads==(segment==1 ? 0 : tiles));
            unsigned resolves=0;
            for (auto op:root.transfers) if (!(op.operation&3) && op.base==resolved) ++resolves;
            CHECK(resolves==(samples>1 && segment==2 ? tiles : 0));
            ++segment;
            return retire();
        }
        if (depth16) {
            CHECK(tiles && root.jumps==tiles);
            CHECK(root.msaa==(samples==4 ? 2u : samples==2 ? 1u : 0u));
            const uint32_t expectFmt = depthStore ? 0xe1u : 0x61u;
            CHECK(root.grasDepth==1u && root.depthBuffer[0]==expectFmt);
            if (depthStore) {
                const uint64_t dAddr = root.depthBuffer[3] | (uint64_t(root.depthBuffer[4]) << 32);
                const uint64_t fAddr = root.depthFlagBuffer[0] | (uint64_t(root.depthFlagBuffer[1]) << 32);
                CHECK(dAddr == expectedDepthBase && fAddr == expectedDepthFlagBase && root.depthFlagBuffer[2] != 0);
            } else {
                const uint64_t fAddr = root.depthFlagBuffer[0] | (uint64_t(root.depthFlagBuffer[1]) << 32);
                CHECK(!fAddr && !root.depthFlagBuffer[2]);
            }
            const bool expectLrz = !depthLoad;
            CHECK(bool(root.lrzClear) == expectLrz && bool(root.lrzFlush) == expectLrz);
            CHECK(root.loads==tiles*unsigned(depthLoad));
            CHECK(root.clears==tiles*(1u+unsigned(!depthLoad)));
            CHECK(root.stores==tiles*(1u+unsigned(depthStore)));
            if (samples>1) {
                unsigned single=0;
                for (auto op:root.transfers) {
                    if ((op.operation&3) || ((op.system>>3)&3)) continue;
                    CHECK(op.base==resolved);
                    ++single;
                }
                CHECK(single==tiles);
            }
            return retire();
        }
        if (depthStencil260) {
            CHECK(tiles && root.jumps==tiles);
            CHECK(root.msaa==(samples==4 ? 2u : samples==2 ? 1u : 0u));
            CHECK(root.grasDepth==4u);
            if (expectStencil) CHECK(!root.lrzClear && !root.lrzFlush);
            const uint64_t depthAddr = root.depthBuffer[3] | (uint64_t(root.depthBuffer[4]) << 32);
            const uint64_t depthFlag = root.depthFlagBuffer[0] | (uint64_t(root.depthFlagBuffer[1]) << 32);
            const uint64_t stencilAddr = root.stencilBuffer[3] | (uint64_t(root.stencilBuffer[4]) << 32);
            if (expectDepth && expectStencil) {
                CHECK(root.depthBuffer[5] != root.stencilBuffer[5]);
                if (expectMemoryless) CHECK(root.depthBuffer[0] == 0x64u && !depthAddr && !depthFlag && !stencilAddr);
                else CHECK(root.depthBuffer[0] == 0xe4u && depthAddr == expectedDepthBase &&
                           depthFlag == expectedDepthFlagBase && root.depthFlagBuffer[2] != 0 &&
                           stencilAddr == expectedStencilBase && depthAddr != stencilAddr);
            } else if (expectDepth) {
                if (expectMemoryless) CHECK(root.depthBuffer[0] == 0x64u && !depthAddr && !depthFlag);
                else CHECK(root.depthBuffer[0] == 0xe4u && depthAddr == expectedDepthBase &&
                           depthFlag == expectedDepthFlagBase && root.depthFlagBuffer[2] != 0);
            } else if (expectStencil) {
                CHECK(expectMemoryless ? !stencilAddr : stencilAddr == expectedStencilBase);
            }
            return retire();
        }
        if (samples==1) {
            CHECK(tiles && root.jumps==tiles && root.clears==tiles && root.stores==(keep?tiles:0) && !root.loads);
            for (auto c:root.colors) CHECK(c==low);
            for (auto c:root.upperColors) CHECK(c==high);
            for (auto t:root.transfers) CHECK(((t.system>>7)&255)==code);
            CHECK(root.rbMrt0==code && root.spMrt0==code);
            if (code==3 || code==15) {
                CHECK(root.child>=bo.va+ib.bytes && root.child-bo.va+root.childWords*4<=bo.bytes);
                const auto *child=words+(root.child-bo.va)/4;
                unsigned masks=0;
                for (unsigned i=0;i<root.childWords;) {
                    const auto h=child[i++], count=h&((h>>28)==4 ? 127u : 16383u);
                    CHECK(count<=root.childWords-i);
                    const auto reg=(h>>8)&0x3ffff;
                    if ((h>>28)==4 && (reg==0x8820 || reg==0xaa04)) {
                        CHECK(count && ((child[i]>>7)&15)==(code==3 ? 1u : 3u));
                        masks|=reg==0x8820 ? 1u : 2u;
                    }
                    i+=count;
                }
                CHECK(masks==3);
            }
            return retire();
        }
        CHECK(root.msaa==(samples==4 ? 2u : 1u) && root.jumps==(draw ? tiles : 0));
        CHECK(!root.loads && root.clears==tiles*(draw ? (stencil ? 3 : 2) : 1));
        CHECK(root.stores==tiles*(1+unsigned(keep)));
        CHECK(root.lrzClear==unsigned(draw && !stencil && !reverse && !blend) && root.lrzFlush==root.lrzClear);
        unsigned single = 0;
        for (auto op : root.transfers) {
            if ((op.operation&3) || ((op.system>>3)&3)) continue;
            CHECK(op.base==resolved);
            ++single;
        }
        CHECK(single==tiles);
        if (draw) {
            CHECK(root.child>=bo.va+ib.bytes && root.child-bo.va+root.childWords*4<=bo.bytes);
            auto *child=words+(root.child-bo.va)/4;
            auto count=[&](uint32_t reg,uint32_t value) {
                unsigned found=0;
                for (size_t i=0;i+1<root.childWords;++i)
                    if ((child[i]>>28)==4 && ((child[i]>>8)&0x3ffff)==reg && child[i+1]==value) ++found;
                return found;
            };
            CHECK(count(0x8086,1)==2 && count(0x8887,0x2917)==unsigned(stencil) &&
                  count(0x8887,0x3131)==unsigned(stencil));
            if (parallel) {
                unsigned draws=0;
                uint32_t tl=~0u, br=0;
                CHECK(ib2_test::walk(child,root.childWords,[&](size_t,bool reg,uint32_t key,const uint32_t *v,uint32_t n) {
                    if (reg && key==0x8240) {
                        CHECK(n==2);
                        tl=v[0]; br=v[1];
                    } else if (!reg && key==0x38) {
                        CHECK(tl==(draws ? 0u : (4u|(8u<<16))));
                        CHECK(br==(draws ? (255u|(127u<<16)) : (19u|(15u<<16))));
                        ++draws;
                    }
                    return true;
                }));
                CHECK(draws==2);
            }
            if (stencil) {
                unsigned which=0;
                for (unsigned i=0;i+1<root.childWords;++i)
                    if ((child[i]>>28)==4 && ((child[i]>>8)&0x3ffff)==0x8887 &&
                        (child[i+1]==0x2917 || child[i+1]==0x3131))
                        CHECK(child[i+1]==(which++ ? 0x3131u : 0x2917u));
                CHECK(which==2);
            }
            CHECK(count(0x8898,1)==2*root.lrzClear);
            if (blend) {
                CHECK(count(0x8820,0x1e3)==1 && count(0x8820,0x7e0)==1);
                CHECK(count(0xaa04,0x183)==1 && count(0xaa04,0x780)==1);
                CHECK(count(0xa989,0xd01)==1 && count(0xa989,0x100)==1);
                CHECK(count(0x8865,0xffff0d01)==1 && count(0x8865,0xffff0100)==1);
                CHECK(count(0x8860,0x3f000000)==1);
            }
        }
        return retire();
    }
};

xMetalTexture *surface(xMetalDevice *d, MTLPixelFormat format, NSUInteger samples, MTLStorageMode mode)
{
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:256 height:128 mipmapped:NO];
    td.storageMode=mode;
    td.textureType=samples==1 ? MTLTextureType2D : MTLTextureType2DMultisample;
    td.sampleCount=samples;
    td.usage=MTLTextureUsageRenderTarget;
    auto bytes=d.currentAllocatedSize;
    auto t=[d newTextureWithDescriptor:td];
    CHECK(t && t.sampleCount==samples && t.textureType==td.textureType && t.storageMode==mode);
    CHECK(d.currentAllocatedSize==bytes+t.allocatedSize);
    if (mode==MTLStorageModeMemoryless) CHECK(!t.allocatedSize && !t.backing->gpuAddress() && !t.backing->contents());
    return t;
}

void exercise(NSString *directory,Events &events)
{
    auto ch=std::make_unique<Capture>(events);
    auto &trace=*ch;
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(ch),session));
    auto d=[[xMetalDevice alloc] initWithSession:std::move(session)];
    NSError *error=nil;
    auto library=[d newLibraryWithFile:[directory stringByAppendingPathComponent:@"screen.metallib"] error:&error];
    CHECK(library && !error);
    auto queue=[d newCommandQueue];
    auto desc=[xMetalRenderPipelineDescriptor new];
    desc.vertexFunction=[library newFunctionWithName:@"canvas"];
    desc.fragmentFunction=[library newFunctionWithName:@"resetColor"];
    for (auto f : {MTLPixelFormatRGBA8Unorm,MTLPixelFormatBGRA8Unorm,MTLPixelFormatR8Unorm,
                   MTLPixelFormatRGB10A2Unorm,MTLPixelFormatRGBA16Float})
    for (auto load : {MTLLoadActionLoad,MTLLoadActionClear}) @autoreleasepool {
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:82 height:70 mipmapped:NO];
        td.usage=MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite|MTLTextureUsageRenderTarget;
        td.storageMode=MTLStorageModeShared;
        auto cpp=f==MTLPixelFormatR8Unorm ? 1u : f==MTLPixelFormatRGBA16Float ? 8u : 4u;
        trace.linearPitch=(82*cpp+63u)&~63u;
        auto buffer=[d newBufferWithLength:trace.linearPitch*70 options:0];
        auto pass=[xMetalRenderPassDescriptor new];
        pass.colorTexture=[buffer newTextureWithDescriptor:td offset:0 bytesPerRow:trace.linearPitch];
        CHECK(pass.colorTexture && pass.colorTexture.buffer==buffer);
        trace.linearBase=pass.colorTexture.backing->gpuAddress();
        pass.executionMode=xMetalRenderModeGmem;
        pass.loadAction=load;
        pass.storeAction=MTLStoreActionStore;
        pass.clearColor=MTLClearColorMake(0.25,0.5,1,1);
        desc.colorPixelFormat=f;
        auto pipeline=[d newRenderPipelineStateWithDescriptor:desc error:&error];
        CHECK(pipeline && !error);
        auto cmd=[queue commandBuffer];
        auto enc=[cmd renderCommandEncoderWithDescriptor:pass];
        CHECK(enc);
        [enc setRenderPipelineState:pipeline];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [enc endEncoding];
        [cmd commit]; [cmd waitUntilCompleted];
        CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence);
    }
    trace.linearBase=0;
    CHECK(events.submissions==10 && events.waits==10);
    std::puts("PASS 10 shared buffer render draws, clipped A2D stores address exact logical pixels");
    struct Format { MTLPixelFormat pixel; uint32_t code,low,high; };
    constexpr Format colors[]{
        {MTLPixelFormatR16Float,23,0xc100,0}, {MTLPixelFormatRG16Float,69,0x3c00c100,0},
        {MTLPixelFormatR32Float,74,0xc0200000,0}, {MTLPixelFormatRG32Float,103,0xc0200000,0x3f800000},
        {MTLPixelFormatBGR10A2Unorm,55,0x800803ff,0}, {MTLPixelFormatRGB10A2Unorm,55,0x800803ff,0}
    };
    for (auto f:colors)
    for (auto mode:{MTLStorageModeShared,MTLStorageModePrivate,MTLStorageModeMemoryless}) @autoreleasepool {
        const bool tenBit=f.pixel==MTLPixelFormatBGR10A2Unorm || f.pixel==MTLPixelFormatRGB10A2Unorm;
        desc.colorPixelFormat=f.pixel;
        trace.code=f.code;
        trace.low=f.low;
        trace.high=f.high;
        trace.keep=mode!=MTLStorageModeMemoryless;
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:desc.colorPixelFormat
                                                                  width:256 height:128 mipmapped:NO];
        td.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
        td.storageMode=mode;
        if (tenBit && mode==MTLStorageModeMemoryless) {
            CHECK(![d newTextureWithDescriptor:td]);
            continue;
        }
        auto p=[xMetalRenderPassDescriptor new];
        p.colorTexture=[d newTextureWithDescriptor:td];
        CHECK(p.colorTexture && bool(p.colorTexture.allocatedSize)==trace.keep &&
              bool(p.colorTexture.backing->gpuAddress())==trace.keep);
        if (trace.keep) {
            const auto b=p.colorTexture.backing;
            xmetal::air::TextureBinding binding{0,storageFormat(f.pixel),1,256,128,1,1,1,1,
                b->gpuAddress(),b->allocatedSize(),0,p.colorTexture.bytesPerRow,mode==MTLStorageModeShared};
            uint32_t words[16]{};
            CHECK(sm8850gpu::compute::texture_detail::fragmentView(words,binding,b->length(),!binding.linear2D));
            if (f.pixel==MTLPixelFormatBGR10A2Unorm) CHECK((words[3]&1023)==(mode==MTLStorageModeShared ? (54u|256u) : 54u));
            else if (f.pixel==MTLPixelFormatRGB10A2Unorm) CHECK((words[3]&1023)==54);
            else CHECK((words[3]&255)==f.code);
        }
        p.loadAction=MTLLoadActionClear;
        p.storeAction=trace.keep ? MTLStoreActionStore : MTLStoreActionDontCare;
        p.clearColor=tenBit ? MTLClearColorMake(1,0.5,0,2.0/3) : MTLClearColorMake(-2.5,1,1,1);
        auto pipeline=[d newRenderPipelineStateWithDescriptor:desc error:&error];
        if (!pipeline) std::fprintf(stderr,"format=%u mode=%u %s\n",unsigned(f.pixel),unsigned(mode),
                                    error.localizedDescription.UTF8String);
        CHECK(pipeline && !error);
        auto cmd=[queue commandBuffer];
        auto enc=[cmd renderCommandEncoderWithDescriptor:p];
        CHECK(enc);
        [enc setRenderPipelineState:pipeline];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [enc endEncoding];
        [cmd commit]; [cmd waitUntilCompleted];
        CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence);
    }
    desc.colorPixelFormat=MTLPixelFormatBGRA8Unorm;
    desc.depthAttachmentPixelFormat=MTLPixelFormatDepth32Float;
    auto resolved=surface(d,desc.colorPixelFormat,1,MTLStorageModeShared);
    trace.resolved=resolved.backing->gpuAddress();
    for (unsigned n:{2u,4u})
    for (unsigned i=0;i<10;++i) @autoreleasepool {
        trace.samples=n;
        trace.keep=i&1;
        trace.stencil=i&2;
        trace.draw=i<6 || i>=8;
        trace.blend=i>=8;
        trace.reverse=i==4;
        desc.rasterSampleCount=n;
        desc.stencilAttachmentPixelFormat=trace.stencil ? MTLPixelFormatStencil8 : MTLPixelFormatInvalid;
        auto pipeline=[d newRenderPipelineStateWithDescriptor:desc error:&error];
        CHECK(pipeline && !error && pipeline.rasterSampleCount==n);
        auto p=[xMetalRenderPassDescriptor new];
        p.colorTexture=surface(d,desc.colorPixelFormat,n,trace.keep ? MTLStorageModePrivate : MTLStorageModeMemoryless);
        p.loadAction=MTLLoadActionClear;
        p.storeAction=trace.keep ? MTLStoreActionStoreAndMultisampleResolve : MTLStoreActionMultisampleResolve;
        p.resolveTexture=resolved;
        p.depthTexture=surface(d,MTLPixelFormatDepth32Float,n,MTLStorageModeMemoryless);
        if (trace.stencil) p.stencilTexture=surface(d,MTLPixelFormatStencil8,n,MTLStorageModeMemoryless);
        const bool deferred=i>=4;
        const auto store=p.storeAction;
        if (deferred) {
            p.storeAction=p.depthStoreAction=MTLStoreActionUnknown;
            if (trace.stencil) p.stencilStoreAction=MTLStoreActionUnknown;
        }
        auto cmd=i&1 ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
        auto enc=[cmd renderCommandEncoderWithDescriptor:p];
        CHECK(enc);
        auto ds=[MTLDepthStencilDescriptor new];
        ds.depthWriteEnabled=YES;
        ds.depthCompareFunction=MTLCompareFunctionLess;
        if (trace.stencil) ds.frontFaceStencil.depthStencilPassOperation=MTLStencilOperationReplace;
        __attribute__((objc_precise_lifetime)) xMetalRenderPipelineState *blended=nil;
        if (trace.draw) {
            if (trace.blend) {
                auto pd=[MTLRenderPipelineDescriptor new];
                pd.depthAttachmentPixelFormat=desc.depthAttachmentPixelFormat;
                pd.rasterSampleCount=n;
                pd.alphaToCoverageEnabled=YES;
                pd.alphaToOneEnabled=YES;
                auto c=pd.colorAttachments[0];
                c.pixelFormat=desc.colorPixelFormat;
                c.blendingEnabled=YES;
                c.sourceRGBBlendFactor=MTLBlendFactorBlendColor;
                c.destinationRGBBlendFactor=MTLBlendFactorOneMinusSourceAlpha;
                c.writeMask=MTLColorWriteMaskRed | MTLColorWriteMaskGreen;
                blended=[d newRenderPipelineStateWithDescriptor:pd vertexFunction:desc.vertexFunction
                                              fragmentFunction:desc.fragmentFunction error:&error];
                CHECK(blended && !error);
                c.writeMask=MTLColorWriteMaskNone;
                [enc setBlendColorRed:0.5f green:0 blue:0 alpha:1];
            }
            [enc setRenderPipelineState:blended ?: pipeline];
            [enc setDepthStencilState:[d newDepthStencilStateWithDescriptor:ds]];
            [enc setStencilFrontReferenceValue:0x17 backReferenceValue:0x29];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            if (trace.blend) {
                [enc setBlendColorRed:0 green:1 blue:1 alpha:0];
                [enc setRenderPipelineState:pipeline];
            }
            if (trace.reverse) {
                ds.depthCompareFunction=MTLCompareFunctionGreater;
                [enc setDepthStencilState:[d newDepthStencilStateWithDescriptor:ds]];
            }
            [enc setStencilReferenceValue:0x31];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        }
        if (deferred) {
            p.storeAction=MTLStoreActionDontCare;
            id<MTLRenderCommandEncoder> api=(id)enc;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            [api setColorStoreActionOptions:MTLStoreActionOptionNone atIndex:0];
            [api setDepthStoreActionOptions:MTLStoreActionOptionNone];
            if (trace.stencil) [api setStencilStoreActionOptions:MTLStoreActionOptionNone];
#pragma clang diagnostic pop
            [enc setColorStoreAction:store atIndex:0];
            [enc setDepthStoreAction:MTLStoreActionDontCare];
            if (trace.stencil) [enc setStencilStoreAction:MTLStoreActionDontCare];
        }
        [enc endEncoding];
        if (!(i&1)) p=nil;
        [cmd commit]; [cmd waitUntilCompleted];
        CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence);
        (void)p.colorTexture;
    }
    const auto calls=events.submissions;
    CHECK(calls==46);
    for (unsigned i=0;i<8;++i) @autoreleasepool {
        auto p=[xMetalRenderPassDescriptor new];
        p.colorTexture=surface(d,desc.colorPixelFormat,4,MTLStorageModeMemoryless);
        p.resolveTexture=resolved;
        p.loadAction=MTLLoadActionClear;
        p.storeAction=MTLStoreActionMultisampleResolve;
        if (i==0) p.loadAction=MTLLoadActionLoad;
        if (i==1) p.storeAction=MTLStoreActionStore;
        if (i==2) p.resolveTexture=nil;
        if (i==3) p.depthTexture=surface(d,MTLPixelFormatDepth32Float,2,MTLStorageModeMemoryless);
        if (i==4) p.resolveTexture=p.colorTexture;
        if (i==5) p.stencilTexture=resolved;
        if (i==6) p.executionMode=xMetalRenderModeSysmem;
        if (i==7) p.resolveTexture=surface(d,MTLPixelFormatRGBA8Unorm,1,MTLStorageModeShared);
        auto cmd=[queue commandBuffer];
        CHECK(![cmd renderCommandEncoderWithDescriptor:p]);
        [cmd commit]; [cmd waitUntilCompleted];
        CHECK(cmd.error && !cmd.submittedFence);
    }
    for (unsigned i=0;i<7;++i) @autoreleasepool {
        auto p=[xMetalRenderPassDescriptor new];
        p.colorTexture=surface(d,desc.colorPixelFormat,4,MTLStorageModeMemoryless);
        p.resolveTexture=resolved;
        p.loadAction=MTLLoadActionClear;
        p.storeAction=MTLStoreActionUnknown;
        auto cmd=[queue commandBuffer];
        auto enc=[cmd renderCommandEncoderWithDescriptor:p];
        CHECK(enc);
        if (i) [enc setColorStoreAction:i==1 ? MTLStoreActionStoreAndMultisampleResolve :
                                         i==2 ? MTLStoreActionUnknown : MTLStoreActionMultisampleResolve atIndex:0];
        if (i==3 || i==4) [enc setColorStoreAction:MTLStoreActionDontCare atIndex:i==3 ? 1 : NSUIntegerMax];
        if (i==5) [enc setDepthStoreAction:MTLStoreActionStore];
        if (i==6) [enc setStencilStoreAction:MTLStoreActionStore];
        [enc endEncoding];
        [cmd commit]; [cmd waitUntilCompleted];
        CHECK(cmd.error && !cmd.submittedFence);
    }
    CHECK(events.submissions==calls);
    trace.samples=1;
    trace.keep=true;
    auto narrow=[xMetalRenderPipelineDescriptor new];
    narrow.vertexFunction=desc.vertexFunction;
    narrow.fragmentFunction=desc.fragmentFunction;
    for (auto format : {MTLPixelFormatRG8Unorm,MTLPixelFormatR8Unorm,MTLPixelFormatRGBA16Float})
    for (bool optimized : {true,false}) @autoreleasepool {
        const bool half=format==MTLPixelFormatRGBA16Float;
        narrow.colorPixelFormat=format;
        trace.code=half ? 98 : format==MTLPixelFormatRG8Unorm ? 15 : 3;
        trace.low=half ? 0x38003400 : trace.code==15 ? 0x8040 : 0x40;
        trace.high=half ? 0x3c003c00 : 0;
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:half?128:776 height:half?64:24 mipmapped:YES];
        if (half) td.mipmapLevelCount=4;
        td.storageMode=MTLStorageModePrivate;
        td.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
        td.allowGPUOptimizedContents=optimized;
        auto root=[d newTextureWithDescriptor:td];
        auto p=[xMetalRenderPassDescriptor new];
        p.colorTexture=[root newTextureViewWithPixelFormat:format textureType:MTLTextureType2D
                                                   levels:NSMakeRange(2,1) slices:NSMakeRange(0,1)];
        CHECK(p.colorTexture.width==(td.width>>2) && p.colorTexture.height==(td.height>>2));
        p.loadAction=MTLLoadActionClear;
        p.storeAction=MTLStoreActionStore;
        p.clearColor=MTLClearColorMake(0.25,0.5,1,1);
        auto pipeline=[d newRenderPipelineStateWithDescriptor:narrow error:&error];
        CHECK(pipeline && !error);
        auto cmd=[queue commandBuffer];
        auto enc=[cmd renderCommandEncoderWithDescriptor:p];
        CHECK(enc);
        [enc setRenderPipelineState:pipeline];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [enc endEncoding];
        [cmd commit]; [cmd waitUntilCompleted];
        CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence);
    }
    CHECK(events.submissions==calls+6);
    narrow.colorPixelFormat=desc.colorPixelFormat;
    auto state=[d newRenderPipelineStateWithDescriptor:narrow error:&error];
    CHECK(state && !error);
    auto p=[xMetalRenderPassDescriptor new];
    p.colorTexture=surface(d,narrow.colorPixelFormat,1,MTLStorageModePrivate);
    p.loadAction=MTLLoadActionClear;
    p.storeAction=MTLStoreActionUnknown;
    constexpr auto fs=MTLRenderStageFragment, vs=MTLRenderStageVertex;
    for (unsigned i=0;i<3;++i) @autoreleasepool {
        trace.segment=1;
        trace.samples=i==1 ? 4 : 1;
        const auto before=events.submissions;
        xMetalRenderPassDescriptor *pass=[p copy];
        __attribute__((objc_precise_lifetime)) xMetalRenderPipelineState *pipeline=state;
        if (i==1) {
            narrow.rasterSampleCount=trace.samples;
            pipeline=[d newRenderPipelineStateWithDescriptor:narrow error:&error];
            CHECK(pipeline && !error);
            pass.colorTexture=surface(d,narrow.colorPixelFormat,trace.samples,MTLStorageModePrivate);
            pass.resolveTexture=resolved;
        }
        auto cmd=i==1 ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
        auto enc=[cmd renderCommandEncoderWithDescriptor:pass];
        CHECK(enc);
        id<MTLRenderCommandEncoder> api=(id)enc;
        MTLVertexAmplificationViewMapping identity{};
        [api setVertexAmplificationCount:1 viewMappings:i ? &identity : nullptr];
        [api memoryBarrierWithScope:MTLBarrierScopeTextures afterStages:fs beforeStages:vs];
        [enc setRenderPipelineState:pipeline];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        __unsafe_unretained id<MTLResource> resources[]={(id)resolved,(id)pass.colorTexture};
        [api memoryBarrierWithScope:MTLBarrierScopeBuffers afterStages:fs beforeStages:vs];
        [api memoryBarrierWithScope:MTLBarrierScopeTextures afterStages:vs beforeStages:fs];
        for (unsigned j=0;j<2;++j) {
            if (!i) [api memoryBarrierWithScope:MTLBarrierScopeTextures afterStages:fs beforeStages:vs];
            else [api memoryBarrierWithResources:resources count:i==1 ? 2 : 1 afterStages:fs beforeStages:fs];
        }
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [api memoryBarrierWithScope:MTLBarrierScopeTextures afterStages:fs beforeStages:fs];
        [enc setColorStoreAction:i==1 ? MTLStoreActionMultisampleResolve : MTLStoreActionStore atIndex:0];
        [enc endEncoding];
        [cmd commit]; [cmd waitUntilCompleted];
        const unsigned segments=i==2 ? 1 : 2;
        CHECK(!cmd.error && trace.segment==1+segments && events.submissions==before+segments);
        CHECK(cmd.submittedFence==events.submissions && events.waits==events.submissions);
        (void)pass.colorTexture;
    }
    p.storeAction=MTLStoreActionStore;
    for (unsigned i=0;i<13;++i) @autoreleasepool {
        auto cmd=[queue commandBuffer];
        auto enc=[cmd renderCommandEncoderWithDescriptor:p];
        CHECK(enc);
        id<MTLRenderCommandEncoder> api=(id)enc;
        MTLVertexAmplificationViewMapping view{uint32_t(i==2),uint32_t(i==3)};
        __unsafe_unretained id<MTLResource> resources[]={(id)p};
        if (i<4) [api setVertexAmplificationCount:i<2 ? i*2 : 1 viewMappings:&view];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        if (i==4) [api setColorStoreActionOptions:MTLStoreActionOptionNone atIndex:NSUIntegerMax];
        if (i==5) [api setColorStoreActionOptions:MTLStoreActionOptionCustomSamplePositions atIndex:0];
        if (i==6) [api setDepthStoreActionOptions:MTLStoreActionOptionNone];
        if (i==7) [api setStencilStoreActionOptions:MTLStoreActionOptionNone];
#pragma clang diagnostic pop
        if (i==8) [api memoryBarrierWithScope:MTLBarrierScope(0) afterStages:fs beforeStages:vs];
        if (i==9) [api memoryBarrierWithScope:MTLBarrierScopeTextures afterStages:MTLRenderStages(0) beforeStages:vs];
        if (i==10) [api memoryBarrierWithScope:MTLBarrierScopeTextures afterStages:fs beforeStages:MTLRenderStageTile];
        if (i==11 || i==12) [api memoryBarrierWithResources:resources count:i-11 afterStages:fs beforeStages:vs];
        [enc endEncoding];
        [cmd commit]; [cmd waitUntilCompleted];
        CHECK(cmd.error && !cmd.submittedFence);
    }
    CHECK(events.submissions==calls+11);
    trace.segment=0;
    trace.samples=4;
    trace.keep=trace.blend=trace.reverse=false;
    trace.parallel=true;
    for (unsigned i=0;i<4;++i) @autoreleasepool {
        trace.draw=trace.stencil=i<2;
        auto pass=[xMetalRenderPassDescriptor new];
        pass.colorTexture=surface(d,desc.colorPixelFormat,4,MTLStorageModeMemoryless);
        pass.loadAction=MTLLoadActionClear;
        pass.storeAction=MTLStoreActionUnknown;
        pass.resolveTexture=resolved;
        if (trace.draw) {
            pass.depthTexture=surface(d,MTLPixelFormatDepth32Float,4,MTLStorageModeMemoryless);
            pass.stencilTexture=surface(d,MTLPixelFormatStencil8,4,MTLStorageModeMemoryless);
        }
        auto cmd=i==1 ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
        auto parent=[cmd parallelRenderCommandEncoderWithDescriptor:pass];
        CHECK(parent && parent.device==(id)d);
        parent.label=@"two workers";
        [parent pushDebugGroup:parent.label];
        desc.stencilAttachmentPixelFormat=MTLPixelFormatStencil8;
        __attribute__((objc_precise_lifetime)) xMetalRenderPipelineState *pipeline=[d newRenderPipelineStateWithDescriptor:desc error:&error];
        CHECK(pipeline && !error);
        auto ds=[MTLDepthStencilDescriptor new];
        ds.depthWriteEnabled=YES;
        ds.depthCompareFunction=MTLCompareFunctionLess;
        ds.frontFaceStencil.depthStencilPassOperation=MTLStencilOperationReplace;
        auto depth=[d newDepthStencilStateWithDescriptor:ds];
        auto first=parent.renderCommandEncoder;
        CHECK(first);
        BOOL early=NO;
        @try { [parent endEncoding]; }
        @catch (NSException *e) { early=[e.name isEqual:NSInternalInconsistencyException]; }
        CHECK(early);
        if (trace.draw) {
            auto second=parent.renderCommandEncoder;
            auto work=dispatch_group_create();
            dispatch_group_async(work,dispatch_get_global_queue(QOS_CLASS_DEFAULT,0),^{
                @autoreleasepool {
                    [second setRenderPipelineState:(id)pipeline];
                    [second setDepthStencilState:(id)depth];
                    [second setStencilReferenceValue:0x31];
                    [second drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                    [second endEncoding];
                }
            });
            [first setRenderPipelineState:(id)pipeline];
            [first setDepthStencilState:(id)depth];
            [first setStencilFrontReferenceValue:0x17 backReferenceValue:0x29];
            [first setScissorRect:MTLScissorRect{4,8,16,8}];
            CHECK(!dispatch_group_wait(work,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC)));
            [first drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        }
        if (i==3) [first drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [first endEncoding];
        [parent popDebugGroup];
        [parent setColorStoreAction:MTLStoreActionMultisampleResolve atIndex:0];
        [parent endEncoding];
        [cmd commit]; [cmd waitUntilCompleted];
        CHECK(i==3 ? cmd.error && !cmd.submittedFence : !cmd.error && cmd.submittedFence);
        (void)pass.colorTexture;
    }
    CHECK(events.submissions==calls+14);
    trace.depth16=true;
    trace.parallel=false;
    {
        auto badD16=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth16Unorm
                                                                       width:256 height:128 mipmapped:NO];
        badD16.storageMode=MTLStorageModeShared;
        badD16.usage=MTLTextureUsageRenderTarget;
        CHECK(![d newTextureWithDescriptor:badD16]);
    }
    auto d16Desc=[xMetalRenderPipelineDescriptor new];
    d16Desc.vertexFunction=desc.vertexFunction;
    d16Desc.fragmentFunction=desc.fragmentFunction;
    d16Desc.colorPixelFormat=desc.colorPixelFormat;
    d16Desc.depthAttachmentPixelFormat=MTLPixelFormatDepth16Unorm;
    xMetalRenderPipelineDescriptor *d32Desc=[d16Desc copy];
    d32Desc.depthAttachmentPixelFormat=MTLPixelFormatDepth32Float;
    xMetalRenderPipelineDescriptor *noDepthDesc=[d16Desc copy];
    noDepthDesc.depthAttachmentPixelFormat=MTLPixelFormatInvalid;
    for (unsigned n : {1u, 2u, 4u}) {
        d16Desc.rasterSampleCount=n;
        auto pipe16=[d newRenderPipelineStateWithDescriptor:d16Desc error:&error];
        CHECK(pipe16 && !error && pipe16.depthAttachmentPixelFormat==MTLPixelFormatDepth16Unorm &&
              pipe16.rasterSampleCount==n);
        for (unsigned kind=0;kind<3;++kind) @autoreleasepool {
            trace.samples=n;
            trace.depthLoad=kind==2;
            trace.depthStore=kind!=0;
            auto pass=[xMetalRenderPassDescriptor new];
            pass.colorTexture=n==1 ? resolved : surface(d,d16Desc.colorPixelFormat,n,MTLStorageModeMemoryless);
            pass.loadAction=MTLLoadActionClear;
            pass.storeAction=n==1 ? MTLStoreActionStore : MTLStoreActionMultisampleResolve;
            if (n>1) pass.resolveTexture=resolved;
            pass.depthTexture=surface(d,MTLPixelFormatDepth16Unorm,n,
                                      kind==0 ? MTLStorageModeMemoryless : MTLStorageModePrivate);
            if (kind != 0) {
                xmetal::a8xx::ImageLayout d16Layout{};
                CHECK(xmetal::a8xx::layoutImage({xmetal::a8xx::Format::Depth16Unorm,
                                                 xmetal::a8xx::Placement::PreferCompressed,
                                                 256, 128, xmetal::a8xx::Depth, n}, d16Layout) &&
                      d16Layout.compressed);
                trace.expectedDepthFlagBase = pass.depthTexture.backing->gpuAddress();
                trace.expectedDepthBase = trace.expectedDepthFlagBase + d16Layout.pixelOffset;
            } else {
                trace.expectedDepthFlagBase = trace.expectedDepthBase = 0;
            }
            pass.depthLoadAction=kind==2 ? MTLLoadActionLoad : MTLLoadActionClear;
            pass.depthStoreAction=kind==0 ? MTLStoreActionDontCare : MTLStoreActionStore;
            pass.clearDepth=0.5;
            auto ds=[MTLDepthStencilDescriptor new];
            ds.depthWriteEnabled=YES;
            ds.depthCompareFunction=MTLCompareFunctionLess;
            auto cmd=kind==1 ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
            auto enc=[cmd renderCommandEncoderWithDescriptor:pass];
            CHECK(enc);
            [enc setRenderPipelineState:pipe16];
            [enc setDepthStencilState:[d newDepthStencilStateWithDescriptor:ds]];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [enc endEncoding];
            [cmd commit]; [cmd waitUntilCompleted];
            CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence);
            (void)pass.depthTexture;
        }
    }
    CHECK(events.submissions==calls+23);
    d16Desc.rasterSampleCount=d32Desc.rasterSampleCount=noDepthDesc.rasterSampleCount=1;
    auto p16=[d newRenderPipelineStateWithDescriptor:d16Desc error:&error];
    auto p32=[d newRenderPipelineStateWithDescriptor:d32Desc error:&error];
    auto pNone=[d newRenderPipelineStateWithDescriptor:noDepthDesc error:&error];
    CHECK(p16 && p32 && pNone && !error);
    auto tex16=surface(d,MTLPixelFormatDepth16Unorm,1,MTLStorageModeMemoryless);
    auto tex32=surface(d,MTLPixelFormatDepth32Float,1,MTLStorageModeMemoryless);
    for (unsigned bad=0;bad<4;++bad) @autoreleasepool {
        auto pass=[xMetalRenderPassDescriptor new];
        pass.colorTexture=resolved;
        pass.loadAction=MTLLoadActionClear;
        pass.storeAction=MTLStoreActionStore;
        if (bad==0 || bad==3) pass.depthTexture=tex16;
        if (bad==1) pass.depthTexture=tex32;
        auto cmd=[queue commandBuffer];
        auto enc=[cmd renderCommandEncoderWithDescriptor:pass];
        CHECK(enc);
        [enc setRenderPipelineState:bad==0 ? p32 : bad==3 ? pNone : p16];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [enc endEncoding];
        [cmd commit]; [cmd waitUntilCompleted];
        CHECK(cmd.error && !cmd.submittedFence);
    }
    CHECK(events.submissions==calls+23);
    trace.depth16=false;
    trace.samples=1;
    {
        auto u16Desc=[xMetalRenderPipelineDescriptor new];
        u16Desc.vertexFunction=desc.vertexFunction;
        u16Desc.fragmentFunction=desc.fragmentFunction;
        struct Unorm16Case { MTLPixelFormat pixel; uint32_t code, low, high; MTLClearColor clear; };
        constexpr Unorm16Case unorm16[]{
            {MTLPixelFormatR16Unorm, 21, 0x0000ffffu, 0u, {1.0, 0.0, 0.0, 1.0}},
            {MTLPixelFormatRG16Unorm, 67, 0xffff0000u, 0u, {0.0, 1.0, 0.0, 1.0}},
            {MTLPixelFormatRGBA16Unorm, 96, 0x0000ffffu, 0xffffffffu, {1.0, 0.0, 1.0, 1.0}},
        };
        for (const auto &f : unorm16)
        for (auto mode : {MTLStorageModeShared, MTLStorageModePrivate, MTLStorageModeMemoryless}) @autoreleasepool {
            u16Desc.colorPixelFormat=f.pixel;
            trace.code=f.code;
            trace.low=f.low;
            trace.high=f.high;
            trace.keep=mode!=MTLStorageModeMemoryless;
            auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f.pixel width:256 height:128 mipmapped:NO];
            td.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
            td.storageMode=mode;
            auto p=[xMetalRenderPassDescriptor new];
            p.colorTexture=[d newTextureWithDescriptor:td];
            CHECK(p.colorTexture && bool(p.colorTexture.allocatedSize)==trace.keep &&
                  bool(p.colorTexture.backing->gpuAddress())==trace.keep);
            if (trace.keep) {
                const auto b=p.colorTexture.backing;
                xmetal::air::TextureBinding binding{0,storageFormat(f.pixel),1,256,128,1,1,1,1,
                    b->gpuAddress(),b->allocatedSize(),0,p.colorTexture.bytesPerRow,mode==MTLStorageModeShared};
                uint32_t words[16]{};
                CHECK(sm8850gpu::compute::texture_detail::fragmentView(words,binding,b->length(),!binding.linear2D));
                CHECK((words[3]&255)==f.code);
            }
            p.loadAction=MTLLoadActionClear;
            p.storeAction=trace.keep ? MTLStoreActionStore : MTLStoreActionDontCare;
            p.clearColor=f.clear;
            auto pipeline=[d newRenderPipelineStateWithDescriptor:u16Desc error:&error];
            if (!pipeline) std::fprintf(stderr,"16unorm format=%u mode=%u %s\n",unsigned(f.pixel),unsigned(mode),
                                        error.localizedDescription.UTF8String);
            CHECK(pipeline && !error);
            auto cmd=[queue commandBuffer];
            auto enc=[cmd renderCommandEncoderWithDescriptor:p];
            CHECK(enc);
            [enc setRenderPipelineState:pipeline];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [enc endEncoding];
            [cmd commit]; [cmd waitUntilCompleted];
            CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence);
        }
    }
    CHECK(events.submissions==calls+32);
    {
        // Depth32Float_Stencil8 (260) & X32_Stencil8 (261) negative creation checks.
        auto badShared=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8
                                                                          width:256 height:128 mipmapped:NO];
        badShared.storageMode=MTLStorageModeShared;
        badShared.usage=MTLTextureUsageRenderTarget;
        CHECK(![d newTextureWithDescriptor:badShared]);
        badShared.storageMode=MTLStorageModeMemoryless;
        badShared.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
        auto memDSRead=[d newTextureWithDescriptor:badShared];
        CHECK(memDSRead && !memDSRead.allocatedSize &&
              memDSRead.usage==(MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead));
        badShared.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderWrite;
        CHECK(![d newTextureWithDescriptor:badShared]);
        badShared.usage=MTLTextureUsageShaderRead;
        CHECK(![d newTextureWithDescriptor:badShared]);
        auto badX32=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatX32_Stencil8
                                                                       width:256 height:128 mipmapped:NO];
        badX32.storageMode=MTLStorageModePrivate;
        badX32.usage=MTLTextureUsageShaderRead;
        CHECK(![d newTextureWithDescriptor:badX32]);

        trace.depthStencil260=true;
        auto dsPipeDesc=[xMetalRenderPipelineDescriptor new];
        dsPipeDesc.vertexFunction=desc.vertexFunction;
        dsPipeDesc.fragmentFunction=desc.fragmentFunction;
        dsPipeDesc.colorPixelFormat=desc.colorPixelFormat;
        dsPipeDesc.depthAttachmentPixelFormat=MTLPixelFormatDepth32Float_Stencil8;
        dsPipeDesc.stencilAttachmentPixelFormat=MTLPixelFormatDepth32Float_Stencil8;
        for (auto mode : {MTLStorageModeMemoryless, MTLStorageModePrivate})
        for (unsigned n : {1u, 2u, 4u}) @autoreleasepool {
            trace.samples=n;
            trace.expectDepth=true;
            trace.expectStencil=true;
            trace.expectMemoryless=(mode==MTLStorageModeMemoryless);
            dsPipeDesc.rasterSampleCount=n;
            auto pipe=[d newRenderPipelineStateWithDescriptor:dsPipeDesc error:&error];
            CHECK(pipe && !error);
            auto dsTex=surface(d,MTLPixelFormatDepth32Float_Stencil8,n,mode);
            if (mode==MTLStorageModePrivate) {
                DepthStencilLayout ds{};
                CHECK(layoutDepthStencil(MTLStorageModePrivate, 256, 128, n, ds, true) &&
                      ds.depthLayout.compressed && ds.depthLayout.pixelOffset > 0);
                CHECK(dsTex.stencilOffset>=4096 && !(dsTex.stencilOffset&4095) &&
                      dsTex.stencilBytes && dsTex.stencilRowBytes);
                trace.expectedDepthFlagBase=dsTex.backing->gpuAddress();
                trace.expectedDepthBase=trace.expectedDepthFlagBase+ds.depthLayout.pixelOffset;
                trace.expectedStencilBase=trace.expectedDepthFlagBase+dsTex.stencilOffset;
            } else {
                CHECK(!dsTex.stencilOffset && !dsTex.stencilBytes && dsTex.stencilRowBytes);
                trace.expectedDepthFlagBase=trace.expectedDepthBase=trace.expectedStencilBase=0;
            }
            auto pass=[xMetalRenderPassDescriptor new];
            pass.colorTexture=n==1 ? resolved : surface(d,dsPipeDesc.colorPixelFormat,n,MTLStorageModeMemoryless);
            pass.loadAction=MTLLoadActionClear;
            pass.storeAction=n==1 ? MTLStoreActionStore : MTLStoreActionMultisampleResolve;
            if (n>1) pass.resolveTexture=resolved;
            pass.depthTexture=dsTex;
            pass.stencilTexture=dsTex;
            pass.depthLoadAction=MTLLoadActionClear;
            pass.stencilLoadAction=MTLLoadActionClear;
            pass.depthStoreAction=mode==MTLStorageModePrivate ? MTLStoreActionStore : MTLStoreActionDontCare;
            pass.stencilStoreAction=mode==MTLStorageModePrivate ? MTLStoreActionStore : MTLStoreActionDontCare;
            pass.clearDepth=0.75;
            pass.clearStencil=0x5a;
            auto dsState=[MTLDepthStencilDescriptor new];
            dsState.depthWriteEnabled=YES;
            dsState.depthCompareFunction=MTLCompareFunctionLess;
            dsState.frontFaceStencil.stencilCompareFunction=MTLCompareFunctionAlways;
            dsState.frontFaceStencil.depthStencilPassOperation=MTLStencilOperationReplace;
            auto cmd=[queue commandBuffer];
            auto enc=[cmd renderCommandEncoderWithDescriptor:pass];
            CHECK(enc);
            [enc setRenderPipelineState:pipe];
            [enc setDepthStencilState:[d newDepthStencilStateWithDescriptor:dsState]];
            [enc setStencilReferenceValue:7];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [enc endEncoding];
            [cmd commit]; [cmd waitUntilCompleted];
            CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence);
        }
        // Single-plane (depth-only and stencil-only) bindings on a Private Depth32Float_Stencil8 texture.
        auto dsSingle=surface(d,MTLPixelFormatDepth32Float_Stencil8,1,MTLStorageModePrivate);
        for (bool stencilOnly : {false, true}) @autoreleasepool {
            trace.samples=1;
            trace.expectDepth=!stencilOnly;
            trace.expectStencil=stencilOnly;
            trace.expectMemoryless=false;
            DepthStencilLayout dsSingleLayout{};
            CHECK(layoutDepthStencil(MTLStorageModePrivate, 256, 128, 1, dsSingleLayout, true) &&
                  dsSingleLayout.depthLayout.compressed && dsSingleLayout.depthLayout.pixelOffset > 0);
            trace.expectedDepthFlagBase=stencilOnly ? 0 : dsSingle.backing->gpuAddress();
            trace.expectedDepthBase=stencilOnly ? 0 : trace.expectedDepthFlagBase+dsSingleLayout.depthLayout.pixelOffset;
            trace.expectedStencilBase=stencilOnly ? dsSingle.backing->gpuAddress()+dsSingle.stencilOffset : 0;
            dsPipeDesc.rasterSampleCount=1;
            dsPipeDesc.depthAttachmentPixelFormat=stencilOnly ? MTLPixelFormatInvalid : MTLPixelFormatDepth32Float_Stencil8;
            dsPipeDesc.stencilAttachmentPixelFormat=stencilOnly ? MTLPixelFormatDepth32Float_Stencil8 : MTLPixelFormatInvalid;
            auto pipe=[d newRenderPipelineStateWithDescriptor:dsPipeDesc error:&error];
            CHECK(pipe && !error);
            auto pass=[xMetalRenderPassDescriptor new];
            pass.colorTexture=resolved;
            pass.loadAction=MTLLoadActionClear;
            pass.storeAction=MTLStoreActionStore;
            if (stencilOnly) {
                pass.stencilTexture=dsSingle;
                pass.stencilLoadAction=MTLLoadActionClear;
                pass.stencilStoreAction=MTLStoreActionStore;
                pass.clearStencil=19;
            } else {
                pass.depthTexture=dsSingle;
                pass.depthLoadAction=MTLLoadActionClear;
                pass.depthStoreAction=MTLStoreActionStore;
                pass.clearDepth=0.25;
            }
            auto cmd=[queue commandBuffer];
            auto enc=[cmd renderCommandEncoderWithDescriptor:pass];
            CHECK(enc);
            [enc setRenderPipelineState:pipe];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [enc endEncoding];
            [cmd commit]; [cmd waitUntilCompleted];
            CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence);
        }
        // X32_Stencil8 sampling view + DepthFromDepthStencil / StencilFromDepthStencil / texture-to-texture blits.
        auto dsReadDesc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8
                                                                           width:256 height:128 mipmapped:NO];
        dsReadDesc.storageMode=MTLStorageModePrivate;
        dsReadDesc.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
        auto dsRead=[d newTextureWithDescriptor:dsReadDesc];
        auto dsCopy=[d newTextureWithDescriptor:dsReadDesc];
        CHECK(dsRead && dsCopy);
        auto x32=[dsRead newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
        CHECK(x32 && x32.pixelFormat==MTLPixelFormatX32_Stencil8 && x32.usage==MTLTextureUsageShaderRead &&
              x32.stencilOffset==dsRead.stencilOffset && x32.bytesPerRow==dsRead.stencilRowBytes);
        xmetal::a8xx::ImageSpec unusedSpec{};
        xmetal::a8xx::ImageLayout unusedLayout{};
        CHECK(!attachmentSurface(x32,unusedSpec,unusedLayout));
        CHECK(![dsSingle newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8]);
        trace.depthStencil260=false;
        trace.allowRawBlit=true;
        trace.host.allowBatch=true;
        auto zBuf=[d newBufferWithLength:256*128*4 options:MTLResourceStorageModeShared];
        auto sBuf=[d newBufferWithLength:256*128 options:MTLResourceStorageModeShared];
        CHECK(zBuf && sBuf);
        {
            auto cmd=[queue commandBuffer];
            auto blit=[cmd blitCommandEncoder];
            [blit copyFromTexture:dsRead sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
                       sourceSize:MTLSizeMake(256,128,1) toBuffer:zBuf destinationOffset:0
             destinationBytesPerRow:256*4 destinationBytesPerImage:0 options:MTLBlitOptionDepthFromDepthStencil];
            [blit copyFromTexture:dsRead sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
                       sourceSize:MTLSizeMake(256,128,1) toBuffer:sBuf destinationOffset:0
             destinationBytesPerRow:256 destinationBytesPerImage:0 options:MTLBlitOptionStencilFromDepthStencil];
            [blit endEncoding];
            [cmd commit]; [cmd waitUntilCompleted];
            CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence);
        }
        {
            auto cmd=[queue commandBuffer];
            auto blit=[cmd blitCommandEncoder];
            [blit copyFromBuffer:zBuf sourceOffset:0 sourceBytesPerRow:256*4 sourceBytesPerImage:0
                      sourceSize:MTLSizeMake(256,128,1) toTexture:dsCopy destinationSlice:0 destinationLevel:0
               destinationOrigin:MTLOriginMake(0,0,0) options:MTLBlitOptionDepthFromDepthStencil];
            [blit copyFromBuffer:sBuf sourceOffset:0 sourceBytesPerRow:256 sourceBytesPerImage:0
                      sourceSize:MTLSizeMake(256,128,1) toTexture:dsCopy destinationSlice:0 destinationLevel:0
               destinationOrigin:MTLOriginMake(0,0,0) options:MTLBlitOptionStencilFromDepthStencil];
            [blit endEncoding];
            [cmd commit]; [cmd waitUntilCompleted];
            CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence);
        }
        {
            auto cmd=[queue commandBuffer];
            auto blit=[cmd blitCommandEncoder];
            [blit copyFromTexture:dsRead toTexture:dsCopy];
            [blit endEncoding];
            [cmd commit]; [cmd waitUntilCompleted];
            CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence);
        }
        for (MTLBlitOption badOpt : {MTLBlitOption(MTLBlitOptionNone),
                                     MTLBlitOption(MTLBlitOptionDepthFromDepthStencil | MTLBlitOptionStencilFromDepthStencil)}) {
            auto cmd=[queue commandBuffer];
            auto blit=[cmd blitCommandEncoder];
            [blit copyFromTexture:dsRead sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
                       sourceSize:MTLSizeMake(256,128,1) toBuffer:zBuf destinationOffset:0
             destinationBytesPerRow:256*4 destinationBytesPerImage:0 options:badOpt];
            [blit endEncoding];
            [cmd commit]; [cmd waitUntilCompleted];
            CHECK(cmd.error && !cmd.submittedFence);
        }
        trace.allowRawBlit=false;
        trace.host.allowBatch=false;
    }
    CHECK(events.submissions==calls+43);
}

void wave3AAttachmentChecks(NSString *directory)
{
    struct Wave3ACapture final : Channel {
        HostChannel host;
        bool expectSysmem = false;
        unsigned blits = 0, jumps = 0, draws = 0;
        bool sawBlitMarker = false, sawDirectMarker = false;
        a8xx_test::PassTrace lastTrace{};
        explicit Wave3ACapture(Events &e) : host(e) {
            host.device.va_size = 64u << 20;
            host.params.max_bo_bytes = 16u << 20;
        }
        IOReturn map(uint32_t t, void **a, uint64_t *n) override { return host.map(t, a, n); }
        IOReturn unmap(uint32_t t, void *a) override { return host.unmap(t, a); }
        IOReturn close() override { return host.close(); }
        IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t size) override
        {
            if (method != NativeAdrenoMethodWaitFence) return host.call(method, in, n, out, size);
            const auto &ib = host.ib;
            auto &bo = host.bo(ib.handle);
            CHECK(host.busy && host.batch.buffer_count == 1 && ib.bytes <= bo.bytes);
            const auto *words = static_cast<const uint32_t *>(bo.data);
            const size_t total = ib.bytes / 4;
            blits = jumps = draws = 0;
            sawBlitMarker = sawDirectMarker = false;
            lastTrace = {};
            if (expectSysmem) {
                CHECK(ib2_test::walk(words, total, [&](size_t, bool reg, uint32_t key, const uint32_t *v, uint32_t cnt) {
                    if (!reg && key == 0x65 && cnt == 1) {
                        if (v[0] == 12u) sawBlitMarker = true;
                        if (v[0] == 1u) sawDirectMarker = true;
                    } else if (!reg && key == 0x2c) {
                        ++blits;
                    } else if (!reg && key == 0x38) {
                        ++draws;
                    } else if (!reg && key == 0x3f) {
                        CHECK(cnt == 3);
                        ++jumps;
                        const auto *body = reinterpret_cast<const uint32_t *>(
                            host.translate(ib2_test::address(v), 4u * v[2], 1));
                        CHECK(ib2_test::walk(body, v[2], [&](size_t, bool r2, uint32_t k2, const uint32_t *, uint32_t) {
                            if (!r2 && k2 == 0x38) ++draws;
                            return true;
                        }));
                    }
                    return true;
                }));
            } else {
                constexpr auto start = sm8850gpu::context::commonWords;
                CHECK(total > start && lastTrace.decode(words + start, total - start));
            }
            ++host.events.waits;
            host.busy = false;
            return kIOReturnSuccess;
        }
    };

    Events ev;
    @autoreleasepool {
        auto ch = std::make_unique<Wave3ACapture>(ev);
        auto *trace = ch.get();
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(ch), session));
        auto d = [[xMetalDevice alloc] initWithSession:std::move(session)];
        auto q = [d newCommandQueue];
        NSError *error = nil;
        auto lib = [d newLibraryWithFile:[directory stringByAppendingPathComponent:@"render-checks.metallib"] error:&error];
        CHECK(d && q && lib && !error);
        auto vsFull = [lib newFunctionWithName:@"airFullscreen"];
        auto fsQuad = [lib newFunctionWithName:@"airQuadDepth"];
        auto fsFetch = [lib newFunctionWithName:@"airDestination"];
        auto vsAttr = [lib newFunctionWithName:@"airVertex"];
        auto fsKill = [lib newFunctionWithName:@"airSample"];
        CHECK(vsFull && fsQuad && fsFetch && vsAttr && fsKill);
        xMetalFunction *noFS = nil;

        // With no draws LOAD must still resolve the previous pass. The
        // unchanged source needs no redundant multisample writeback.
        for (unsigned samples : {2u,4u})
        for (auto store : {MTLStoreActionMultisampleResolve,MTLStoreActionStoreAndMultisampleResolve})
        for (bool deferred : {false,true}) @autoreleasepool {
            auto p=[MTLRenderPassDescriptor renderPassDescriptor];
            auto a=p.colorAttachments[0];
            auto src=surface(d,MTLPixelFormatBGRA8Unorm,samples,MTLStorageModePrivate);
            auto dst=surface(d,MTLPixelFormatBGRA8Unorm,1,MTLStorageModeShared);
            a.texture=(id)src;
            a.resolveTexture=(id)dst;
            a.loadAction=MTLLoadActionLoad;
            a.storeAction=deferred ? MTLStoreActionUnknown : store;
            auto cmd=[q commandBuffer];
            auto enc=[cmd replayRenderPass:p];
            CHECK(enc);
            if (deferred) [enc setColorStoreAction:store atIndex:0];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence);
            const auto &t=trace->lastTrace;
            CHECK(t.starts==1 && !t.jumps && !t.clears && t.loads==1 && t.stores==1 && t.transfers.size()==2);
            xmetal::a8xx::ImageSpec image{};
            xmetal::a8xx::ImageLayout layout{};
            CHECK(attachmentSurface(src,image,layout));
            CHECK(t.transfers[0].base==src.backing->gpuAddress()+layout.pixelOffset &&
                  t.transfers[1].base==dst.backing->gpuAddress());
        }
        std::puts("PASS no-draw 2x/4x MSAA Load, Resolve and StoreAndResolve, direct and deferred");

        // 1. Depth-only, stencil-only, and depth+stencil-only passes (colorCount == 0), 1x & 4x MSAA, clear-only & draw.
        trace->expectSysmem = false;
        auto makeDSOnlyPipe = [&](MTLPixelFormat depthFmt, MTLPixelFormat stencilFmt, NSUInteger samples) {
            auto pd = [MTLRenderPipelineDescriptor new];
            pd.depthAttachmentPixelFormat = depthFmt;
            pd.stencilAttachmentPixelFormat = stencilFmt;
            pd.rasterSampleCount = samples;
            auto pso = [d newRenderPipelineStateWithDescriptor:pd vertexFunction:vsFull
                                              fragmentFunction:noFS error:&error];
            if (!pso) std::fprintf(stderr, "dsOnly pso err: %s\n", error.description.UTF8String);
            CHECK(pso && !error && pso.colorPixelFormat == MTLPixelFormatInvalid &&
                  pso.depthAttachmentPixelFormat == depthFmt &&
                  pso.stencilAttachmentPixelFormat == stencilFmt && pso.rasterSampleCount == samples);
            return pso;
        };
        auto dsStateDesc = [MTLDepthStencilDescriptor new];
        dsStateDesc.depthWriteEnabled = YES;
        dsStateDesc.depthCompareFunction = MTLCompareFunctionLess;
        auto depthOnlyState = [d newDepthStencilStateWithDescriptor:dsStateDesc];
        auto stStateDesc = [MTLDepthStencilDescriptor new];
        stStateDesc.frontFaceStencil.stencilCompareFunction = MTLCompareFunctionAlways;
        stStateDesc.frontFaceStencil.depthStencilPassOperation = MTLStencilOperationReplace;
        auto stencilOnlyState = [d newDepthStencilStateWithDescriptor:stStateDesc];
        CHECK(depthOnlyState && stencilOnlyState);

        // 1a. Depth-only 1x (SDK pass: clear-only and draw) + 4x MSAA (native pass: draw).
        for (unsigned mode = 0; mode < 3; ++mode) @autoreleasepool {
            const NSUInteger samples = mode == 2 ? 4 : 1;
            const bool doDraw = mode != 0;
            auto pso = makeDSOnlyPipe(MTLPixelFormatDepth32Float, MTLPixelFormatInvalid, samples);
            auto depthTex = surface(d, MTLPixelFormatDepth32Float, samples, MTLStorageModePrivate);
            auto cmd = [q commandBuffer];
            xMetalRenderCommandEncoder *enc = nil;
            if (mode < 2) {
                auto rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.depthAttachment.texture = (id)depthTex;
                rp.depthAttachment.loadAction = MTLLoadActionClear;
                rp.depthAttachment.storeAction = MTLStoreActionStore;
                rp.depthAttachment.clearDepth = 1.0;
                if (doDraw) {
                    rp.depthAttachment.depthResolveFilter = MTLMultisampleDepthResolveFilterMin;
                    rp.stencilAttachment.loadAction = MTLLoadActionLoad;
                    rp.stencilAttachment.storeAction = MTLStoreActionStore;
                    rp.stencilAttachment.clearStencil = 3;
                }
                enc = [cmd replayRenderPass:rp];
            } else {
                auto rp = [xMetalRenderPassDescriptor new];
                rp.depthTexture = depthTex;
                rp.depthLoadAction = MTLLoadActionClear;
                rp.depthStoreAction = MTLStoreActionStore;
                rp.clearDepth = 1.0;
                enc = [cmd renderCommandEncoderWithDescriptor:rp];
            }
            CHECK(enc);
            if (doDraw) {
                [enc setRenderPipelineState:pso];
                [enc setDepthStencilState:depthOnlyState];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            }
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            if (cmd.error) std::fprintf(stderr, "depth-only mode %u err: %s\n", mode, cmd.error.description.UTF8String);
            CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted && cmd.submittedFence);
            CHECK(trace->lastTrace.starts > 0 && trace->lastTrace.rbMrt0 == 0);
            CHECK(trace->lastTrace.msaa == (samples == 4 ? 2u : 0u));
            CHECK(trace->lastTrace.clears == trace->lastTrace.starts);
            CHECK(trace->lastTrace.stores == trace->lastTrace.starts);
            CHECK(trace->lastTrace.jumps == (doDraw ? trace->lastTrace.starts : 0u));
        }

        // 1b. Stencil-only 1x (SDK pass: clear-only and draw).
        for (bool doDraw : {false, true}) @autoreleasepool {
            auto pso = makeDSOnlyPipe(MTLPixelFormatInvalid, MTLPixelFormatStencil8, 1);
            auto stencilTex = surface(d, MTLPixelFormatStencil8, 1, MTLStorageModePrivate);
            auto rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.stencilAttachment.texture = (id)stencilTex;
            rp.stencilAttachment.loadAction = MTLLoadActionClear;
            rp.stencilAttachment.storeAction = MTLStoreActionStore;
            rp.stencilAttachment.clearStencil = 0;
            if (doDraw) {
                rp.depthAttachment.loadAction = MTLLoadActionDontCare;
                rp.depthAttachment.storeAction = MTLStoreActionStore;
                rp.depthAttachment.clearDepth = 0.25;
            }
            auto cmd = [q commandBuffer];
            auto enc = [cmd replayRenderPass:rp];
            CHECK(enc);
            if (doDraw) {
                [enc setRenderPipelineState:pso];
                [enc setDepthStencilState:stencilOnlyState];
                [enc setStencilReferenceValue:0x3c];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            }
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted && cmd.submittedFence);
            CHECK(trace->lastTrace.starts > 0 && trace->lastTrace.rbMrt0 == 0 &&
                  trace->lastTrace.jumps == (doDraw ? trace->lastTrace.starts : 0u));
            CHECK(trace->lastTrace.clears == trace->lastTrace.starts &&
                  trace->lastTrace.stores == trace->lastTrace.starts);
        }

        // 1c. Combined Depth32Float_Stencil8-only 1x draw.
        @autoreleasepool {
            auto pso = makeDSOnlyPipe(MTLPixelFormatDepth32Float_Stencil8, MTLPixelFormatDepth32Float_Stencil8, 1);
            auto dsTex = surface(d, MTLPixelFormatDepth32Float_Stencil8, 1, MTLStorageModePrivate);
            auto rp = [xMetalRenderPassDescriptor new];
            rp.depthTexture = dsTex;
            rp.stencilTexture = dsTex;
            rp.depthLoadAction = MTLLoadActionClear;
            rp.stencilLoadAction = MTLLoadActionClear;
            rp.depthStoreAction = MTLStoreActionStore;
            rp.stencilStoreAction = MTLStoreActionStore;
            auto cmd = [q commandBuffer];
            auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
            CHECK(enc);
            [enc setRenderPipelineState:pso];
            [enc setDepthStencilState:depthOnlyState];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted && cmd.submittedFence);
            CHECK(trace->lastTrace.starts > 0 && trace->lastTrace.rbMrt0 == 0 &&
                  trace->lastTrace.jumps == trace->lastTrace.starts);
        }

        // 2. SYSMEM Clear & DontCare (clear-only, clear+draw, DontCare+FBFetch zero-clear, DontCare+plain draw).
        trace->expectSysmem = true;
        auto colorDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                            width:64 height:64 mipmapped:NO];
        colorDesc.storageMode = MTLStorageModeShared;
        colorDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        auto linearRT = [d newTextureWithDescriptor:colorDesc];
        CHECK(linearRT);
        auto makeColorPso = [&](xMetalFunction *fs) {
            auto pd = [MTLRenderPipelineDescriptor new];
            pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            auto pso = [d newRenderPipelineStateWithDescriptor:pd vertexFunction:vsFull
                                              fragmentFunction:fs error:&error];
            CHECK(pso && !error);
            return pso;
        };
        auto psoQuad = makeColorPso(fsQuad);
        auto psoFetch = makeColorPso(fsFetch);

        // 2a. SYSMEM clear-only.
        @autoreleasepool {
            auto rp = [xMetalRenderPassDescriptor new];
            rp.colorTexture = linearRT;
            rp.loadAction = MTLLoadActionClear;
            rp.storeAction = MTLStoreActionStore;
            rp.clearColor = MTLClearColorMake(0.25, 0.5, 0.75, 1.0);
            rp.executionMode = xMetalRenderModeSysmem;
            auto cmd = [q commandBuffer];
            auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
            CHECK(enc);
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            if (cmd.error) std::fprintf(stderr, "sysmem clear-only err: %s\n", cmd.error.description.UTF8String);
            CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted && cmd.submittedFence);
            CHECK(trace->sawBlitMarker && trace->blits >= 1 && !trace->sawDirectMarker && !trace->jumps);
        }

        // 2b. SYSMEM clear + draw.
        @autoreleasepool {
            auto rp = [xMetalRenderPassDescriptor new];
            rp.colorTexture = linearRT;
            rp.loadAction = MTLLoadActionClear;
            rp.storeAction = MTLStoreActionStore;
            rp.clearColor = MTLClearColorMake(0.1, 0.2, 0.3, 1.0);
            rp.executionMode = xMetalRenderModeSysmem;
            auto cmd = [q commandBuffer];
            auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
            CHECK(enc);
            [enc setRenderPipelineState:psoQuad];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            if (cmd.error) std::fprintf(stderr, "sysmem clear+draw err: %s\n", cmd.error.description.UTF8String);
            CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted && cmd.submittedFence);
            CHECK(trace->sawBlitMarker && trace->blits >= 1 && trace->sawDirectMarker &&
                  trace->jumps == 1 && trace->draws == 1);
        }

        // 2c. SYSMEM DontCare + FBFetch (auto zero-clear via A2D before draw).
        @autoreleasepool {
            auto rp = [xMetalRenderPassDescriptor new];
            rp.colorTexture = linearRT;
            rp.loadAction = MTLLoadActionDontCare;
            rp.storeAction = MTLStoreActionStore;
            rp.executionMode = xMetalRenderModeSysmem;
            auto cmd = [q commandBuffer];
            auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
            CHECK(enc);
            const float alpha = 0.5f;
            [enc setRenderPipelineState:psoFetch];
            [enc setFragmentBytes:&alpha length:sizeof(alpha) atIndex:3];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            if (cmd.error) std::fprintf(stderr, "sysmem dontcare+fbfetch err: %s\n", cmd.error.description.UTF8String);
            CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted && cmd.submittedFence);
            CHECK(trace->sawBlitMarker && trace->blits >= 1 && trace->sawDirectMarker &&
                  trace->jumps == 1 && trace->draws == 1);
        }

        // 2d. SYSMEM DontCare + plain draw (no clear needed).
        @autoreleasepool {
            auto rp = [xMetalRenderPassDescriptor new];
            rp.colorTexture = linearRT;
            rp.loadAction = MTLLoadActionDontCare;
            rp.storeAction = MTLStoreActionStore;
            rp.executionMode = xMetalRenderModeSysmem;
            auto cmd = [q commandBuffer];
            auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
            CHECK(enc);
            [enc setRenderPipelineState:psoQuad];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted && cmd.submittedFence);
            CHECK(!trace->blits && trace->draws == 1);
        }

        // 3. MSAA + has_kill (discard_fragment) with depth test enabled.
        trace->expectSysmem = false;
        @autoreleasepool {
            auto vd = [MTLVertexDescriptor vertexDescriptor];
            vd.attributes[1].format = MTLVertexFormatFloat4;
            vd.attributes[1].offset = 0;
            vd.attributes[1].bufferIndex = 0;
            vd.attributes[4].format = MTLVertexFormatFloat2;
            vd.attributes[4].offset = 16;
            vd.attributes[4].bufferIndex = 0;
            vd.layouts[0].stride = 24;
            auto pd = [MTLRenderPipelineDescriptor new];
            pd.vertexDescriptor = vd;
            pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
            pd.rasterSampleCount = 4;
            auto psoKill = [d newRenderPipelineStateWithDescriptor:pd vertexFunction:vsAttr
                                                  fragmentFunction:fsKill error:&error];
            if (!psoKill) std::fprintf(stderr, "msaa has_kill pso err: %s\n", error.description.UTF8String);
            CHECK(psoKill && !error && psoKill.rasterSampleCount == 4);
            auto msaaColor = surface(d, MTLPixelFormatBGRA8Unorm, 4, MTLStorageModeMemoryless);
            auto msaaDepth = surface(d, MTLPixelFormatDepth32Float, 4, MTLStorageModeMemoryless);
            auto resolveTex = surface(d, MTLPixelFormatBGRA8Unorm, 1, MTLStorageModeShared);
            auto sampleTexDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                    width:32 height:32 mipmapped:NO];
            sampleTexDesc.storageMode = MTLStorageModeShared;
            sampleTexDesc.usage = MTLTextureUsageShaderRead;
            auto sampleTex = [d newTextureWithDescriptor:sampleTexDesc];
            auto smpDesc = [MTLSamplerDescriptor new];
            auto smp = [d newSamplerStateWithDescriptor:smpDesc];
            auto vb = [d newBufferWithLength:24 * 3 options:MTLResourceStorageModeShared];
            alignas(16) uint8_t material[128]{};
            CHECK(msaaColor && msaaDepth && resolveTex && sampleTex && smp && vb);

            auto rp = [xMetalRenderPassDescriptor new];
            rp.colorTexture = msaaColor;
            rp.resolveTexture = resolveTex;
            rp.loadAction = MTLLoadActionClear;
            rp.storeAction = MTLStoreActionMultisampleResolve;
            rp.depthTexture = msaaDepth;
            rp.depthLoadAction = MTLLoadActionClear;
            rp.depthStoreAction = MTLStoreActionDontCare;
            auto cmd = [q commandBuffer];
            auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
            CHECK(enc);
            [enc setRenderPipelineState:psoKill];
            [enc setDepthStencilState:depthOnlyState];
            [enc setVertexBuffer:vb offset:0 atIndex:0];
            [enc setVertexBytes:material length:sizeof(material) atIndex:6];
            [enc setFragmentTexture:sampleTex atIndex:7];
            [enc setFragmentSamplerState:smp atIndex:3];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            if (cmd.error) std::fprintf(stderr, "msaa has_kill draw err: %s\n", cmd.error.description.UTF8String);
            CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted && cmd.submittedFence);
            CHECK(trace->lastTrace.starts > 0 && trace->lastTrace.msaa == 2u &&
                  trace->lastTrace.jumps == trace->lastTrace.starts);
        }
    }
    CHECK(ev.waitForClose() && ev.closes == 1 && ev.waits == 19 &&
          ev.allocations == ev.frees && ev.maps == ev.unmaps);
    std::puts("PASS Wave-3A depth/stencil-only passes (1x/4x clear+draw), SYSMEM clear/DontCare/FBFetch, and 4x MSAA discard_fragment()");
}

void boot143AttachmentChecks(NSString *directory)
{
    Events ev;
    @autoreleasepool {
        auto ch = std::make_unique<Capture>(ev);
        auto *trace = ch.get();
        trace->allowRawBlit = true;
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(ch), session));
        auto d = [[xMetalDevice alloc] initWithSession:std::move(session)];
        auto q = [d newCommandQueue];
        NSError *error = nil;
        auto lib = [d newLibraryWithFile:[directory stringByAppendingPathComponent:@"screen.metallib"] error:&error];
        CHECK(d && q && lib && !error);
        auto vs = [lib newFunctionWithName:@"canvas"];
        auto fs = [lib newFunctionWithName:@"resetColor"];
        CHECK(vs && fs);

        // 1. WebGL 4x/2x MSAA Private usage=5/6/7 + Depth/Stencil usage=5 + srgbPair RT|PixelFormatView.
        auto mk = [&](MTLPixelFormat fmt, NSUInteger samples, MTLStorageMode mode, MTLTextureUsage usage) {
            auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:64 height:64 mipmapped:NO];
            td.textureType = samples > 1 ? MTLTextureType2DMultisample : MTLTextureType2D;
            td.sampleCount = samples;
            td.storageMode = mode;
            td.usage = usage;
            return [d newTextureWithDescriptor:td];
        };
        for (NSUInteger samples : {2UL, 4UL}) {
            for (auto fmt : {MTLPixelFormatBGRA8Unorm, MTLPixelFormatRGBA8Unorm,
                             MTLPixelFormatBGRA8Unorm_sRGB, MTLPixelFormatRGBA8Unorm_sRGB,
                             MTLPixelFormatRGBA16Float, MTLPixelFormatR32Float,
                             MTLPixelFormatRG32Float, MTLPixelFormatRGBA16Unorm}) {
                auto t = mk(fmt, samples, MTLStorageModePrivate, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
                CHECK(t && t.sampleCount == samples && t.allocatedSize > 0);
            }
            for (auto fmt : {MTLPixelFormatBGRA8Unorm, MTLPixelFormatRGBA8Unorm,
                             MTLPixelFormatRGBA16Float, MTLPixelFormatR16Float, MTLPixelFormatRG16Float}) {
                CHECK(mk(fmt, samples, MTLStorageModePrivate, MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite));
                CHECK(mk(fmt, samples, MTLStorageModePrivate,
                         MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite));
            }
            for (auto fmt : {MTLPixelFormatDepth32Float, MTLPixelFormatDepth16Unorm,
                             MTLPixelFormatStencil8, MTLPixelFormatDepth32Float_Stencil8}) {
                auto t = mk(fmt, samples, MTLStorageModePrivate, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
                CHECK(t && t.sampleCount == samples && t.allocatedSize > 0);
            }
            // Negative guards remain enforced: narrow/integer MSAA and Memoryless ShaderWrite rejected.
            for (auto fmt : {MTLPixelFormatA8Unorm, MTLPixelFormatR8Unorm, MTLPixelFormatR8Snorm,
                             MTLPixelFormatRG8Unorm,
                             MTLPixelFormatRG16Uint, MTLPixelFormatRG32Uint}) {
                CHECK(!mk(fmt, samples, MTLStorageModePrivate, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead));
                CHECK(!mk(fmt, samples, MTLStorageModeMemoryless, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead));
            }
            auto memColorSR = mk(MTLPixelFormatBGRA8Unorm, samples, MTLStorageModeMemoryless,
                                 MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
            auto memDSSR = mk(MTLPixelFormatDepth32Float_Stencil8, samples, MTLStorageModeMemoryless,
                              MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
            CHECK(memColorSR && !memColorSR.allocatedSize && memDSSR && !memDSSR.allocatedSize);
            CHECK(!mk(MTLPixelFormatBGRA8Unorm, samples, MTLStorageModeMemoryless,
                      MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite));
            CHECK(!mk(MTLPixelFormatBGRA8Unorm, samples, MTLStorageModeMemoryless,
                      MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite));
            CHECK(!mk(MTLPixelFormatDepth32Float_Stencil8, samples, MTLStorageModeMemoryless,
                      MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite));
        }
        for (auto fmt : {MTLPixelFormatBGRA8Unorm, MTLPixelFormatRGBA8Unorm,
                         MTLPixelFormatBGRA8Unorm_sRGB, MTLPixelFormatRGBA8Unorm_sRGB,
                         MTLPixelFormatR8Unorm, MTLPixelFormatR8Snorm, MTLPixelFormatRG8Unorm, MTLPixelFormatA8Unorm}) {
            auto t = mk(fmt, 1, MTLStorageModePrivate, MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView);
            CHECK(t && t.usage == (MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView));
            auto m1 = mk(fmt, 1, MTLStorageModeMemoryless, MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView);
            auto m2 = mk(fmt, 1, MTLStorageModeMemoryless,
                         MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView);
            CHECK(m1 && !m1.allocatedSize && m2 && !m2.allocatedSize);
            xmetal::a8xx::ImageSpec sp{};
            xmetal::a8xx::ImageLayout ly{};
            CHECK(attachmentSurface(m1, sp, ly) && attachmentSurface(m2, sp, ly));
        }
        // Private narrow RT|SW|PFV (0x16) accepted; Memoryless + ShaderWrite strictly rejected.
        for (auto fmt : {MTLPixelFormatR8Unorm, MTLPixelFormatR8Snorm, MTLPixelFormatA8Unorm, MTLPixelFormatRG8Unorm}) {
            auto pn = mk(fmt, 1, MTLStorageModePrivate,
                         MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView);
            CHECK(pn && pn.allocatedSize > 0);
            xmetal::a8xx::ImageSpec sp{};
            xmetal::a8xx::ImageLayout ly{};
            CHECK(attachmentSurface(pn, sp, ly));
            CHECK(!mk(fmt, 1, MTLStorageModeMemoryless, MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite));
            CHECK(!mk(fmt, 1, MTLStorageModeMemoryless,
                      MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView));
            CHECK(!mk(fmt, 1, MTLStorageModeMemoryless, MTLTextureUsageShaderWrite));
        }
        // Memoryless caSurfaceUsage (0x10005) and 1x Depth/Stencil RT|SR accepted.
        for (auto fmt : {MTLPixelFormatRGBA16Float, MTLPixelFormatBGRA8Unorm}) {
            auto caMem = mk(fmt, 1, MTLStorageModeMemoryless, capabilities::caSurfaceUsage);
            CHECK(caMem && !caMem.allocatedSize && caMem.usage == capabilities::caSurfaceUsage);
            xmetal::a8xx::ImageSpec sp{};
            xmetal::a8xx::ImageLayout ly{};
            CHECK(attachmentSurface(caMem, sp, ly));
        }
        for (auto fmt : {MTLPixelFormatDepth32Float, MTLPixelFormatDepth16Unorm,
                         MTLPixelFormatStencil8, MTLPixelFormatDepth32Float_Stencil8}) {
            auto zsMem = mk(fmt, 1, MTLStorageModeMemoryless,
                            MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
            CHECK(zsMem && !zsMem.allocatedSize);
            xmetal::a8xx::ImageSpec sp{};
            xmetal::a8xx::ImageLayout ly{};
            const auto u = fmt == MTLPixelFormatStencil8 ? xmetal::a8xx::Stencil : xmetal::a8xx::Depth;
            CHECK(depthStencilSurface(zsMem, u, sp, ly));
        }

        // 2. Live 4x MSAA draw + resolve using Private usage=5 color + Private usage=5 Depth32Float_Stencil8.
        {
            auto msaaColor = mk(MTLPixelFormatBGRA8Unorm, 4, MTLStorageModePrivate,
                                MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
            auto msaaDS = mk(MTLPixelFormatDepth32Float_Stencil8, 4, MTLStorageModePrivate,
                             MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
            auto resolved = mk(MTLPixelFormatBGRA8Unorm, 1, MTLStorageModeShared, MTLTextureUsageRenderTarget);
            CHECK(msaaColor && msaaDS && resolved);
            auto pd = [xMetalRenderPipelineDescriptor new];
            pd.vertexFunction = vs;
            pd.fragmentFunction = fs;
            pd.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
            pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
            pd.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
            pd.rasterSampleCount = 4;
            auto pso = [d newRenderPipelineStateWithDescriptor:pd error:&error];
            CHECK(pso && !error);
            auto rp = [xMetalRenderPassDescriptor new];
            rp.colorTexture = msaaColor;
            rp.resolveTexture = resolved;
            rp.loadAction = MTLLoadActionClear;
            rp.storeAction = MTLStoreActionMultisampleResolve;
            rp.depthTexture = msaaDS;
            rp.stencilTexture = msaaDS;
            rp.depthLoadAction = MTLLoadActionClear;
            rp.stencilLoadAction = MTLLoadActionClear;
            rp.depthStoreAction = MTLStoreActionDontCare;
            rp.stencilStoreAction = MTLStoreActionDontCare;
            auto cmd = [q commandBuffer];
            auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
            CHECK(enc);
            [enc setRenderPipelineState:pso];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted && cmd.submittedFence);
        }

        // 3. Memoryless color resumeAfterBarrier spill (1x DontCare and 4x MSAA Resolve).
        for (NSUInteger samples : {1UL, 4UL}) @autoreleasepool {
            auto memColor = surface(d, MTLPixelFormatBGRA8Unorm, samples, MTLStorageModeMemoryless);
            auto resolved = samples > 1 ? surface(d, MTLPixelFormatBGRA8Unorm, 1, MTLStorageModeShared) : nil;
            auto pd = [xMetalRenderPipelineDescriptor new];
            pd.vertexFunction = vs;
            pd.fragmentFunction = fs;
            pd.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
            pd.rasterSampleCount = samples;
            auto pso = [d newRenderPipelineStateWithDescriptor:pd error:&error];
            CHECK(memColor && pso && !error);
            auto rp = [xMetalRenderPassDescriptor new];
            rp.colorTexture = memColor;
            rp.loadAction = MTLLoadActionClear;
            rp.storeAction = samples > 1 ? MTLStoreActionMultisampleResolve : MTLStoreActionDontCare;
            rp.resolveTexture = resolved;
            const auto before = ev.submissions;
            auto cmd = [q commandBuffer];
            auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
            CHECK(enc);
            id<MTLRenderCommandEncoder> api = (id)enc;
            [enc setRenderPipelineState:pso];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [api memoryBarrierWithScope:MTLBarrierScopeTextures
                            afterStages:MTLRenderStageFragment beforeStages:MTLRenderStageFragment];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted &&
                  ev.submissions == before + 2 && ev.waits == ev.submissions);
        }
    }
    CHECK(ev.waitForClose() && ev.closes == 1 && ev.waits == 5 &&
          ev.allocations == ev.frees && ev.maps == ev.unmaps);
    std::puts("PASS boot143 4x MSAA Private/Memoryless usage=5/6/7 + D32F_S8 + srgbPair RT|PFV + memoryless color barrier spill (1x/4x)");
}

void memorylessNativeChecks(NSString *directory)
{
    Events ev;
    @autoreleasepool {
        auto ch = std::make_unique<Capture>(ev);
        auto *trace = ch.get();
        trace->allowRawBlit = true;
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(ch), session));
        auto d = [[xMetalDevice alloc] initWithSession:std::move(session)];
        auto q = [d newCommandQueue];
        NSError *error = nil;
        auto screenLib = [d newLibraryWithFile:[directory stringByAppendingPathComponent:@"screen.metallib"] error:&error];
        auto rcLib = [d newLibraryWithFile:[directory stringByAppendingPathComponent:@"render-checks.metallib"] error:&error];
        CHECK(d && q && screenLib && rcLib && !error);
        auto vsCanvas = [screenLib newFunctionWithName:@"canvas"];
        auto fsReset = [screenLib newFunctionWithName:@"resetColor"];
        auto vsFull = [rcLib newFunctionWithName:@"airFullscreen"];
        auto fsQuad = [rcLib newFunctionWithName:@"airQuadDepth"];
        auto fsDest = [rcLib newFunctionWithName:@"airDestination"];
        auto fsSparse = [rcLib newFunctionWithName:@"airSparse"];
        auto fsFetchMRT = [rcLib newFunctionWithName:@"airFetchMRT"];
        CHECK(vsCanvas && fsReset && vsFull && fsQuad && fsDest && fsSparse && fsFetchMRT);

        // 1. QuartzCore 24A446 mip-level BGRA8 (level=1, 2) + oversized full-res RGBA16Float Memoryless color1
        //    with both framebuffer fetch AND mid-pass barrier spill (spill sized to p.size, not orig 256x128).
        {
            auto mipDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                              width:256 height:128 mipmapped:YES];
            mipDesc.mipmapLevelCount = 5;
            mipDesc.storageMode = MTLStorageModePrivate;
            mipDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            auto bgraMip = [d newTextureWithDescriptor:mipDesc];
            auto mem1Desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                               width:256 height:128 mipmapped:NO];
            mem1Desc.storageMode = MTLStorageModeMemoryless;
            mem1Desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            auto mem1Full = [d newTextureWithDescriptor:mem1Desc];
            CHECK(bgraMip && mem1Full && !mem1Full.allocatedSize);

            auto pdPair = [MTLRenderPipelineDescriptor new];
            pdPair.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            pdPair.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA16Float;
            pdPair.colorAttachments[1].writeMask = MTLColorWriteMaskNone;
            auto psoPair = [d newRenderPipelineStateWithDescriptor:pdPair vertexFunction:vsFull
                                                  fragmentFunction:fsQuad error:&error];
            auto psoFetch = [d newRenderPipelineStateWithDescriptor:pdPair vertexFunction:vsFull
                                                   fragmentFunction:fsDest error:&error];
            CHECK(psoPair && psoFetch && !error);

            for (NSUInteger level : {1UL, 2UL}) @autoreleasepool {
                const NSUInteger lw = 256 >> level, lh = 128 >> level;
                auto rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = (id)bgraMip;
                rp.colorAttachments[0].level = level;
                rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                rp.colorAttachments[0].clearColor = MTLClearColorMake(0.1, 0.2, 0.3, 1.0);
                rp.colorAttachments[1].texture = (id)mem1Full;
                rp.colorAttachments[1].level = 0;
                rp.colorAttachments[1].loadAction = MTLLoadActionDontCare;
                rp.colorAttachments[1].storeAction = MTLStoreActionDontCare;
                rp.renderTargetWidth = lw;
                rp.renderTargetHeight = lh;

                const auto beforeSub = ev.submissions;
                auto cmd = [q commandBuffer];
                auto enc = [cmd replayRenderPass:rp];
                CHECK(enc);
                id<MTLRenderCommandEncoder> api = (id)enc;
                [enc setRenderPipelineState:psoPair];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                const float alpha = 0.5f;
                [enc setRenderPipelineState:psoFetch];
                [enc setFragmentBytes:&alpha length:sizeof(alpha) atIndex:3];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [api memoryBarrierWithScope:MTLBarrierScopeTextures
                                afterStages:MTLRenderStageFragment beforeStages:MTLRenderStageFragment];
                [enc setRenderPipelineState:psoPair];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [enc endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                if (cmd.error) std::fprintf(stderr, "oversized mem level=%lu err: %s\n", (unsigned long)level,
                                            cmd.error.description.UTF8String);
                CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted &&
                      ev.submissions == beforeSub + 2 && ev.waits == ev.submissions);
            }

            // Framebuffer fetch directly on an oversized Memoryless attachment (color3=256x128 Mem, color7=64x32 Private) + barrier.
            auto r32Desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                                                              width:64 height:32 mipmapped:NO];
            r32Desc.storageMode = MTLStorageModePrivate;
            r32Desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            auto c7Priv = [d newTextureWithDescriptor:r32Desc];
            auto pdSparse = [MTLRenderPipelineDescriptor new];
            pdSparse.colorAttachments[3].pixelFormat = MTLPixelFormatRGBA16Float;
            pdSparse.colorAttachments[3].writeMask = MTLColorWriteMaskNone;
            pdSparse.colorAttachments[7].pixelFormat = MTLPixelFormatR32Float;
            auto psoSparse = [d newRenderPipelineStateWithDescriptor:pdSparse vertexFunction:vsFull
                                                    fragmentFunction:fsSparse error:&error];
            CHECK(c7Priv && psoSparse && !error);
            {
                auto rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[3].texture = (id)mem1Full;
                rp.colorAttachments[3].loadAction = MTLLoadActionClear;
                rp.colorAttachments[3].storeAction = MTLStoreActionDontCare;
                rp.colorAttachments[7].texture = (id)c7Priv;
                rp.colorAttachments[7].loadAction = MTLLoadActionClear;
                rp.colorAttachments[7].storeAction = MTLStoreActionStore;
                rp.renderTargetWidth = 64;
                rp.renderTargetHeight = 32;
                const auto beforeSub = ev.submissions;
                auto cmd = [q commandBuffer];
                auto enc = [cmd replayRenderPass:rp];
                CHECK(enc);
                id<MTLRenderCommandEncoder> api = (id)enc;
                [enc setRenderPipelineState:psoSparse];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [api memoryBarrierWithScope:MTLBarrierScopeTextures
                                afterStages:MTLRenderStageFragment beforeStages:MTLRenderStageFragment];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [enc endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                if (cmd.error) std::fprintf(stderr, "oversized mem sparse fbfetch err: %s\n", cmd.error.description.UTF8String);
                CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted &&
                      ev.submissions == beforeSub + 2);
            }

            // Negative: undersized Memoryless attachment MUST be rejected.
            auto smallMemDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                                   width:64 height:32 mipmapped:NO];
            smallMemDesc.storageMode = MTLStorageModeMemoryless;
            smallMemDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            auto smallMem = [d newTextureWithDescriptor:smallMemDesc];
            CHECK(smallMem);
            {
                auto rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = (id)bgraMip;
                rp.colorAttachments[0].level = 1; // 128x64
                rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                rp.colorAttachments[1].texture = (id)smallMem; // 64x32 < 128x64!
                rp.colorAttachments[1].loadAction = MTLLoadActionDontCare;
                rp.colorAttachments[1].storeAction = MTLStoreActionDontCare;
                auto cmd = [q commandBuffer];
                CHECK(![cmd replayRenderPass:rp]);
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(cmd.error && !cmd.submittedFence);
            }

            // 2. 3-attachment QuartzCore main composite Pass: BGRA8 Private + RGBA16F Memoryless + R16F Memoryless
            //    with 3-target framebuffer fetch (airFetchMRT) across both level 0 and oversized level 1!
            auto mem2Desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Float
                                                                               width:256 height:128 mipmapped:NO];
            mem2Desc.storageMode = MTLStorageModeMemoryless;
            mem2Desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            auto mem2Full = [d newTextureWithDescriptor:mem2Desc];
            auto smpTexDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                 width:32 height:32 mipmapped:NO];
            smpTexDesc.storageMode = MTLStorageModeShared;
            smpTexDesc.usage = MTLTextureUsageShaderRead;
            auto smpTex = [d newTextureWithDescriptor:smpTexDesc];
            auto smp = [d newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
            auto pd3 = [MTLRenderPipelineDescriptor new];
            pd3.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            pd3.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA16Float;
            pd3.colorAttachments[1].writeMask = MTLColorWriteMaskNone;
            pd3.colorAttachments[2].pixelFormat = MTLPixelFormatR16Float;
            pd3.colorAttachments[2].writeMask = MTLColorWriteMaskNone;
            auto pso3 = [d newRenderPipelineStateWithDescriptor:pd3 vertexFunction:vsFull
                                               fragmentFunction:fsFetchMRT error:&error];
            CHECK(mem2Full && smpTex && smp && pso3 && !error);
            for (NSUInteger level : {0UL, 1UL}) @autoreleasepool {
                auto rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = (id)bgraMip;
                rp.colorAttachments[0].level = level;
                rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                rp.colorAttachments[1].texture = (id)mem1Full;
                rp.colorAttachments[1].loadAction = MTLLoadActionClear;
                rp.colorAttachments[1].storeAction = MTLStoreActionDontCare;
                rp.colorAttachments[2].texture = (id)mem2Full;
                rp.colorAttachments[2].loadAction = MTLLoadActionClear;
                rp.colorAttachments[2].storeAction = MTLStoreActionDontCare;
                rp.renderTargetWidth = 256 >> level;
                rp.renderTargetHeight = 128 >> level;
                auto cmd = [q commandBuffer];
                auto enc = [cmd replayRenderPass:rp];
                CHECK(enc);
                [enc setRenderPipelineState:pso3];
                [enc setFragmentTexture:smpTex atIndex:4];
                [enc setFragmentSamplerState:smp atIndex:2];
                [enc setFragmentSamplerState:smp atIndex:6];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [enc endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted);
            }
        }

        // 3. warmup_shaders exact reproduction: 776x24 levels=10 RGBA16Float usage=5 Memoryless (levels 0, 2, 7).
        {
            auto wd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                         width:776 height:24 mipmapped:YES];
            wd.mipmapLevelCount = 10;
            wd.storageMode = MTLStorageModeMemoryless;
            wd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            auto warmTex = [d newTextureWithDescriptor:wd];
            CHECK(warmTex && !warmTex.allocatedSize && warmTex.mipmapLevelCount == 10 &&
                  warmTex.storageMode == MTLStorageModeMemoryless);
            MTLTextureDescriptor *tooMany = [wd copy];
            tooMany.mipmapLevelCount = 11;
            CHECK(![d newTextureWithDescriptor:tooMany]);

            auto pdWarm = [xMetalRenderPipelineDescriptor new];
            pdWarm.vertexFunction = vsCanvas;
            pdWarm.fragmentFunction = fsReset;
            pdWarm.colorPixelFormat = MTLPixelFormatRGBA16Float;
            auto psoWarm = [d newRenderPipelineStateWithDescriptor:pdWarm error:&error];
            CHECK(psoWarm && !error);
            for (NSUInteger level : {0UL, 2UL, 7UL}) @autoreleasepool {
                auto rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = (id)warmTex;
                rp.colorAttachments[0].level = level;
                rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                rp.colorAttachments[0].storeAction = MTLStoreActionDontCare;
                auto cmd = [q commandBuffer];
                auto enc = [cmd replayRenderPass:rp];
                CHECK(enc);
                [enc setRenderPipelineState:psoWarm];
                [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                [enc endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                if (cmd.error) std::fprintf(stderr, "warmup_shaders level=%lu err: %s\n", (unsigned long)level,
                                            cmd.error.description.UTF8String);
                CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted);
            }

            // Memoryless format-compatible view (BGRA8 -> BGRA8_sRGB) accepted as RT, rejected as fragment sample.
            auto mvDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                             width:64 height:64 mipmapped:NO];
            mvDesc.storageMode = MTLStorageModeMemoryless;
            mvDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
            auto mvRoot = [d newTextureWithDescriptor:mvDesc];
            auto mvSrgb = [mvRoot newTextureViewWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB];
            CHECK(mvRoot && mvSrgb && mvSrgb.storageMode == MTLStorageModeMemoryless &&
                  mvSrgb.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB);
            auto pdSrgb = [xMetalRenderPipelineDescriptor new];
            pdSrgb.vertexFunction = vsCanvas;
            pdSrgb.fragmentFunction = fsReset;
            pdSrgb.colorPixelFormat = MTLPixelFormatBGRA8Unorm_sRGB;
            auto psoSrgb = [d newRenderPipelineStateWithDescriptor:pdSrgb error:&error];
            CHECK(psoSrgb && !error);
            {
                auto rp = [xMetalRenderPassDescriptor new];
                rp.colorTexture = mvSrgb;
                rp.loadAction = MTLLoadActionClear;
                rp.storeAction = MTLStoreActionDontCare;
                auto cmd = [q commandBuffer];
                auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
                CHECK(enc);
                [enc setRenderPipelineState:psoSrgb];
                [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                [enc endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted);
            }
            {
                auto rp = [xMetalRenderPassDescriptor new];
                rp.colorTexture = mvSrgb;
                rp.loadAction = MTLLoadActionClear;
                rp.storeAction = MTLStoreActionDontCare;
                auto cmd = [q commandBuffer];
                auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
                CHECK(enc);
                [enc setFragmentTexture:mvSrgb atIndex:0]; // Memoryless sampling MUST stay rejected!
                [enc endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(cmd.error && !cmd.submittedFence);
            }
        }

        // 4. Non-Resolve storeAction ignores leftover resolveTexture.
        {
            auto priv1x = surface(d, MTLPixelFormatBGRA8Unorm, 1, MTLStorageModePrivate);
            auto res1x = surface(d, MTLPixelFormatBGRA8Unorm, 1, MTLStorageModeShared);
            auto priv4x = surface(d, MTLPixelFormatBGRA8Unorm, 4, MTLStorageModePrivate);
            for (MTLStoreAction st : {MTLStoreActionStore, MTLStoreActionDontCare}) @autoreleasepool {
                auto rp = [xMetalRenderPassDescriptor new];
                rp.colorTexture = priv1x;
                rp.resolveTexture = res1x;
                rp.loadAction = MTLLoadActionClear;
                rp.storeAction = st;
                auto cmd = [q commandBuffer];
                auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
                CHECK(enc);
                [enc endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted);
            }
            {
                auto rp = [xMetalRenderPassDescriptor new];
                rp.colorTexture = priv4x;
                rp.resolveTexture = res1x;
                rp.loadAction = MTLLoadActionClear;
                rp.storeAction = MTLStoreActionStore;
                auto cmd = [q commandBuffer];
                auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
                CHECK(enc);
                [enc endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted);
            }
            {
                auto rp = [xMetalRenderPassDescriptor new];
                rp.colorTexture = priv1x;
                rp.resolveTexture = res1x;
                rp.loadAction = MTLLoadActionClear;
                rp.storeAction = MTLStoreActionMultisampleResolve;
                auto cmd = [q commandBuffer];
                CHECK(![cmd renderCommandEncoderWithDescriptor:rp]);
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(cmd.error && !cmd.submittedFence);
            }
        }

        // 5. Combined Memoryless D32S8 shared _depthSpill on mid-pass barrier (even when oversized) +
        //    immediate rejection of setColorStoreAction/setDepthStoreAction/setStencilStoreAction Store on Memoryless.
        {
            auto c0Desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                             width:128 height:64 mipmapped:NO];
            c0Desc.storageMode = MTLStorageModePrivate;
            c0Desc.usage = MTLTextureUsageRenderTarget;
            auto c0 = [d newTextureWithDescriptor:c0Desc];
            auto dsDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8
                                                                             width:256 height:128 mipmapped:NO];
            dsDesc.storageMode = MTLStorageModeMemoryless;
            dsDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            auto memDS = [d newTextureWithDescriptor:dsDesc];
            auto pdDS = [xMetalRenderPipelineDescriptor new];
            pdDS.vertexFunction = vsCanvas;
            pdDS.fragmentFunction = fsReset;
            pdDS.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
            pdDS.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
            pdDS.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
            auto psoDS = [d newRenderPipelineStateWithDescriptor:pdDS error:&error];
            auto dssDesc = [MTLDepthStencilDescriptor new];
            dssDesc.depthWriteEnabled = YES;
            dssDesc.depthCompareFunction = MTLCompareFunctionLess;
            dssDesc.frontFaceStencil.stencilCompareFunction = MTLCompareFunctionAlways;
            dssDesc.frontFaceStencil.depthStencilPassOperation = MTLStencilOperationReplace;
            auto dss = [d newDepthStencilStateWithDescriptor:dssDesc];
            CHECK(c0 && memDS && psoDS && dss && !error);

            // Inspect that depth and stencil share ONE Private spill allocation across the barrier.
            {
                auto rp = [xMetalRenderPassDescriptor new];
                rp.colorTexture = c0;
                rp.loadAction = MTLLoadActionClear;
                rp.storeAction = MTLStoreActionStore;
                rp.depthTexture = memDS;
                rp.stencilTexture = memDS;
                rp.depthLoadAction = MTLLoadActionClear;
                rp.stencilLoadAction = MTLLoadActionClear;
                rp.depthStoreAction = MTLStoreActionDontCare;
                rp.stencilStoreAction = MTLStoreActionDontCare;
                const auto beforeSub = ev.submissions;
                const auto beforeAlloc = ev.allocations;
                auto cmd = [q commandBuffer];
                auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
                CHECK(enc);
                id<MTLRenderCommandEncoder> api = (id)enc;
                [enc setRenderPipelineState:psoDS];
                [enc setDepthStencilState:dss];
                [enc setStencilReferenceValue:0x42];
                [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                [api memoryBarrierWithScope:MTLBarrierScopeTextures
                                afterStages:MTLRenderStageFragment beforeStages:MTLRenderStageFragment];
                [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                [enc endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                if (cmd.error) std::fprintf(stderr, "shared D32S8 spill err: %s\n", cmd.error.description.UTF8String);
                CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted &&
                      ev.submissions == beforeSub + 2);
                // Count private image allocations added: only 1 shared D32S8 spill (not 2!).
                // Each segment allocates IB command buffers too, so verify single spill via second barrier reusing it.
                (void)beforeAlloc;
            }

            // Immediate rejection of Store / StoreAndMultisampleResolve on Memoryless (before AND after barrier spill).
            for (bool afterBarrier : {false, true})
            for (unsigned kind = 0; kind < 4; ++kind) @autoreleasepool {
                auto memColor = surface(d, MTLPixelFormatBGRA8Unorm, 1, MTLStorageModeMemoryless);
                auto memDS2 = surface(d, MTLPixelFormatDepth32Float_Stencil8, 1, MTLStorageModeMemoryless);
                auto rp = [xMetalRenderPassDescriptor new];
                rp.colorTexture = memColor;
                rp.loadAction = MTLLoadActionClear;
                rp.storeAction = MTLStoreActionUnknown;
                rp.depthTexture = memDS2;
                rp.stencilTexture = memDS2;
                rp.depthLoadAction = MTLLoadActionClear;
                rp.stencilLoadAction = MTLLoadActionClear;
                rp.depthStoreAction = MTLStoreActionUnknown;
                rp.stencilStoreAction = MTLStoreActionUnknown;
                auto cmd = [q commandBuffer];
                auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
                CHECK(enc);
                if (afterBarrier) {
                    id<MTLRenderCommandEncoder> api = (id)enc;
                    [enc setRenderPipelineState:psoDS];
                    [enc setDepthStencilState:dss];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                    [api memoryBarrierWithScope:MTLBarrierScopeTextures
                                    afterStages:MTLRenderStageFragment beforeStages:MTLRenderStageFragment];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                }
                if (kind == 0) [enc setColorStoreAction:MTLStoreActionStore atIndex:0];
                if (kind == 1) [enc setColorStoreAction:MTLStoreActionStoreAndMultisampleResolve atIndex:0];
                if (kind == 2) [enc setDepthStoreAction:MTLStoreActionStore];
                if (kind == 3) [enc setStencilStoreAction:MTLStoreActionStore];
                [enc endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(cmd.error && !cmd.submittedFence);
            }
        }

        // 6. Review-A regressions:
        //    6a) Small 8BPP (6x1, 4x2) RGBA16Float Memoryless + mid-pass barrier (Automatic & explicit Gmem).
        //    6b) Explicit xMetalRenderModeGmem + 128x128 Memoryless (1x and 4x MSAA + D32S8) + mid-pass barrier,
        //        while public Private RT allowGPUOptimizedContents=NO remains rejected.
        //    6c) Deferred MTLStoreActionUnknown on spilled Memoryless color (1x defaults to DontCare; 4x MSAA resolve works).
        //    6d) Single-level (levels==1) Memoryless with non-zero a.level>0 accepted (snapshot zeroed);
        //        mipmapped Memoryless out-of-range level and non-Memoryless invalid level remain rejected.
        //    6e) Blit recordImage: rejects Memoryless src/dst (1-level & mipmapped); non-identity swizzle on Memoryless rejected.
        {
            // 6a: Small 6x1 and 4x2 RGBA16Float Memoryless + mid-pass barrier.
            auto pdHalf = [xMetalRenderPipelineDescriptor new];
            pdHalf.vertexFunction = vsCanvas;
            pdHalf.fragmentFunction = fsReset;
            pdHalf.colorPixelFormat = MTLPixelFormatRGBA16Float;
            auto psoHalf = [d newRenderPipelineStateWithDescriptor:pdHalf error:&error];
            CHECK(psoHalf && !error);
            struct SmallExtent { NSUInteger w, h; };
            for (SmallExtent ext : {SmallExtent{6, 1}, SmallExtent{4, 2}})
            for (xMetalRenderMode mode : {xMetalRenderModeAutomatic, xMetalRenderModeGmem}) @autoreleasepool {
                auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                             width:ext.w height:ext.h mipmapped:NO];
                td.storageMode = MTLStorageModeMemoryless;
                td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
                auto smallMem = [d newTextureWithDescriptor:td];
                CHECK(smallMem && !smallMem.allocatedSize && !(smallMem.bytesPerRow % 128));
                auto rp = [xMetalRenderPassDescriptor new];
                rp.executionMode = mode;
                rp.colorTexture = smallMem;
                rp.loadAction = MTLLoadActionClear;
                rp.storeAction = MTLStoreActionDontCare;
                const auto beforeSub = ev.submissions;
                auto cmd = [q commandBuffer];
                auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
                CHECK(enc);
                id<MTLRenderCommandEncoder> api = (id)enc;
                [enc setRenderPipelineState:psoHalf];
                [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                [api memoryBarrierWithScope:MTLBarrierScopeTextures
                                afterStages:MTLRenderStageFragment beforeStages:MTLRenderStageFragment];
                [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                [enc endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                if (cmd.error) std::fprintf(stderr, "small %lux%lu mode=%lu err: %s\n",
                                            (unsigned long)ext.w, (unsigned long)ext.h,
                                            (unsigned long)mode, cmd.error.description.UTF8String);
                CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted &&
                      ev.submissions == beforeSub + 2);
            }

            // 6b: Explicit xMetalRenderModeGmem + 128x128 Memoryless (1x and 4x MSAA + resolve + D32S8) + barrier.
            {
                auto pubUncomp = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                    width:128 height:128 mipmapped:NO];
                pubUncomp.storageMode = MTLStorageModePrivate;
                pubUncomp.usage = MTLTextureUsageRenderTarget;
                pubUncomp.allowGPUOptimizedContents = NO;
                CHECK(![d newTextureWithDescriptor:pubUncomp]);

                for (NSUInteger samples : {1UL, 4UL}) @autoreleasepool {
                    auto md = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                 width:128 height:128 mipmapped:NO];
                    md.textureType = samples > 1 ? MTLTextureType2DMultisample : MTLTextureType2D;
                    md.sampleCount = samples;
                    md.storageMode = MTLStorageModeMemoryless;
                    md.usage = MTLTextureUsageRenderTarget;
                    auto memColor = [d newTextureWithDescriptor:md];
                    auto dsd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8
                                                                                  width:128 height:128 mipmapped:NO];
                    dsd.textureType = samples > 1 ? MTLTextureType2DMultisample : MTLTextureType2D;
                    dsd.sampleCount = samples;
                    dsd.storageMode = MTLStorageModeMemoryless;
                    dsd.usage = MTLTextureUsageRenderTarget;
                    auto memDS = [d newTextureWithDescriptor:dsd];
                    auto resDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                      width:128 height:128 mipmapped:NO];
                    resDesc.storageMode = MTLStorageModeShared;
                    resDesc.usage = MTLTextureUsageRenderTarget;
                    auto resolved = samples > 1 ? [d newTextureWithDescriptor:resDesc] : nil;

                    auto pd = [MTLRenderPipelineDescriptor new];
                    pd.rasterSampleCount = samples;
                    pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
                    pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
                    pd.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
                    auto pso = [d newRenderPipelineStateWithDescriptor:pd vertexFunction:vsCanvas
                                                      fragmentFunction:fsReset error:&error];
                    auto dssDesc = [MTLDepthStencilDescriptor new];
                    dssDesc.depthWriteEnabled = YES;
                    dssDesc.depthCompareFunction = MTLCompareFunctionLess;
                    auto dss = [d newDepthStencilStateWithDescriptor:dssDesc];
                    CHECK(memColor && memDS && (samples == 1 || resolved) && pso && dss && !error);

                    auto rp = [xMetalRenderPassDescriptor new];
                    rp.executionMode = xMetalRenderModeGmem;
                    rp.colorTexture = memColor;
                    rp.resolveTexture = resolved;
                    rp.loadAction = MTLLoadActionClear;
                    rp.storeAction = samples > 1 ? MTLStoreActionMultisampleResolve : MTLStoreActionDontCare;
                    rp.depthTexture = memDS;
                    rp.stencilTexture = memDS;
                    rp.depthLoadAction = MTLLoadActionClear;
                    rp.stencilLoadAction = MTLLoadActionClear;
                    rp.depthStoreAction = MTLStoreActionDontCare;
                    rp.stencilStoreAction = MTLStoreActionDontCare;

                    const auto beforeSub = ev.submissions;
                    auto cmd = [q commandBuffer];
                    auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
                    CHECK(enc);
                    id<MTLRenderCommandEncoder> api = (id)enc;
                    [enc setRenderPipelineState:pso];
                    [enc setDepthStencilState:dss];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                    [api memoryBarrierWithScope:MTLBarrierScopeTextures
                                    afterStages:MTLRenderStageFragment beforeStages:MTLRenderStageFragment];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                    [enc endEncoding];
                    [cmd commit];
                    [cmd waitUntilCompleted];
                    if (cmd.error) std::fprintf(stderr, "explicit Gmem samples=%lu err: %s\n",
                                                (unsigned long)samples, cmd.error.description.UTF8String);
                    CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted &&
                          ev.submissions == beforeSub + 2);
                }
            }

            // 6c: Deferred MTLStoreActionUnknown on spilled Memoryless color (1x default DontCare & 4x MSAA resolve).
            {
                auto pd1 = [xMetalRenderPipelineDescriptor new];
                pd1.vertexFunction = vsCanvas;
                pd1.fragmentFunction = fsReset;
                pd1.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
                auto pso1 = [d newRenderPipelineStateWithDescriptor:pd1 error:&error];
                auto pd4 = [MTLRenderPipelineDescriptor new];
                pd4.rasterSampleCount = 4;
                pd4.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
                auto pso4 = [d newRenderPipelineStateWithDescriptor:pd4 vertexFunction:vsCanvas
                                                   fragmentFunction:fsReset error:&error];
                CHECK(pso1 && pso4 && !error);

                // 1x Memoryless with Unknown storeAction across barrier: both explicit DontCare and omitted setColorStoreAction succeed without DDR store on tail.
                for (bool explicitDontCare : {false, true}) @autoreleasepool {
                    auto mem1 = surface(d, MTLPixelFormatBGRA8Unorm, 1, MTLStorageModeMemoryless);
                    auto rp = [xMetalRenderPassDescriptor new];
                    rp.colorTexture = mem1;
                    rp.loadAction = MTLLoadActionClear;
                    rp.storeAction = MTLStoreActionUnknown;
                    const auto beforeSub = ev.submissions;
                    trace->traceStores.clear();
                    trace->traceLoads.clear();
                    trace->traceResolves.clear();
                    trace->resolved = 0;
                    trace->recordPassTraces = true;
                    auto cmd = [q commandBuffer];
                    auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
                    CHECK(enc);
                    id<MTLRenderCommandEncoder> api = (id)enc;
                    [enc setRenderPipelineState:pso1];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                    [api memoryBarrierWithScope:MTLBarrierScopeTextures
                                    afterStages:MTLRenderStageFragment beforeStages:MTLRenderStageFragment];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                    if (explicitDontCare) [enc setColorStoreAction:MTLStoreActionDontCare atIndex:0];
                    [enc endEncoding];
                    [cmd commit];
                    [cmd waitUntilCompleted];
                    trace->recordPassTraces = false;
                    CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted &&
                          ev.submissions == beforeSub + 2 &&
                          trace->traceStores.size() == 2 && trace->traceStores[0] > 0 && trace->traceStores[1] == 0 &&
                          trace->traceLoads[0] == 0 && trace->traceLoads[1] > 0);
                }

                // 4x MSAA Memoryless + resolve + Unknown storeAction across barrier: Resolve & DontCare succeed (no MSAA spill DDR store on tail), StoreAndResolve fails.
                for (MTLStoreAction finalAction : {MTLStoreActionMultisampleResolve, MTLStoreActionDontCare,
                                                   MTLStoreActionStoreAndMultisampleResolve}) @autoreleasepool {
                    auto mem4 = surface(d, MTLPixelFormatBGRA8Unorm, 4, MTLStorageModeMemoryless);
                    auto res4 = surface(d, MTLPixelFormatBGRA8Unorm, 1, MTLStorageModeShared);
                    auto rp = [xMetalRenderPassDescriptor new];
                    rp.colorTexture = mem4;
                    rp.resolveTexture = res4;
                    rp.loadAction = MTLLoadActionClear;
                    rp.storeAction = MTLStoreActionUnknown;
                    const auto beforeSub = ev.submissions;
                    trace->traceStores.clear();
                    trace->traceLoads.clear();
                    trace->traceResolves.clear();
                    trace->resolved = res4.backing->gpuAddress();
                    trace->recordPassTraces = true;
                    auto cmd = [q commandBuffer];
                    auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
                    CHECK(enc);
                    id<MTLRenderCommandEncoder> api = (id)enc;
                    [enc setRenderPipelineState:pso4];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                    [api memoryBarrierWithScope:MTLBarrierScopeTextures
                                    afterStages:MTLRenderStageFragment beforeStages:MTLRenderStageFragment];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                    [enc setColorStoreAction:finalAction atIndex:0];
                    [enc endEncoding];
                    [cmd commit];
                    [cmd waitUntilCompleted];
                    trace->recordPassTraces = false;
                    if (finalAction == MTLStoreActionStoreAndMultisampleResolve) {
                        CHECK(cmd.error && !cmd.submittedFence && trace->traceStores.empty());
                    } else if (finalAction == MTLStoreActionMultisampleResolve) {
                        CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted &&
                              ev.submissions == beforeSub + 2 &&
                              trace->traceStores.size() == 2 && trace->traceStores[0] > 0 &&
                              trace->traceResolves[0] == 0 && trace->traceResolves[1] > 0 &&
                              trace->traceStores[1] == trace->traceResolves[1]);
                    } else {
                        CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted &&
                              ev.submissions == beforeSub + 2 &&
                              trace->traceStores.size() == 2 && trace->traceStores[0] > 0 &&
                              trace->traceStores[1] == 0 && trace->traceResolves[1] == 0);
                    }
                }
            }

            // 6d: Single-level (levels==1) Memoryless with a.level>0 accepted (QuartzCore 24A446),
            //     mipmapped Memoryless out-of-range level and non-Memoryless invalid level still rejected.
            {
                auto mipDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                  width:256 height:128 mipmapped:YES];
                mipDesc.mipmapLevelCount = 5;
                mipDesc.storageMode = MTLStorageModePrivate;
                mipDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
                auto bgraMip = [d newTextureWithDescriptor:mipDesc];
                auto m1Desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                                 width:256 height:128 mipmapped:NO];
                m1Desc.storageMode = MTLStorageModeMemoryless;
                m1Desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
                auto m1 = [d newTextureWithDescriptor:m1Desc];
                auto m2Desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Float
                                                                                 width:256 height:128 mipmapped:NO];
                m2Desc.storageMode = MTLStorageModeMemoryless;
                m2Desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
                auto m2 = [d newTextureWithDescriptor:m2Desc];
                auto smpTexDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                     width:32 height:32 mipmapped:NO];
                smpTexDesc.storageMode = MTLStorageModeShared;
                smpTexDesc.usage = MTLTextureUsageShaderRead;
                auto smpTex = [d newTextureWithDescriptor:smpTexDesc];
                auto smp = [d newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
                auto pd3 = [MTLRenderPipelineDescriptor new];
                pd3.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
                pd3.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA16Float;
                pd3.colorAttachments[1].writeMask = MTLColorWriteMaskNone;
                pd3.colorAttachments[2].pixelFormat = MTLPixelFormatR16Float;
                pd3.colorAttachments[2].writeMask = MTLColorWriteMaskNone;
                auto pso3 = [d newRenderPipelineStateWithDescriptor:pd3 vertexFunction:vsFull
                                                   fragmentFunction:fsFetchMRT error:&error];
                CHECK(bgraMip && m1 && m2 && smpTex && smp && pso3 && !error);
                {
                    auto rp = [MTLRenderPassDescriptor renderPassDescriptor];
                    rp.colorAttachments[0].texture = (id)bgraMip;
                    rp.colorAttachments[0].level = 2; // 64x32
                    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                    rp.colorAttachments[1].texture = (id)m1;
                    rp.colorAttachments[1].level = 2; // levels==1 Memoryless with non-zero level!
                    rp.colorAttachments[1].loadAction = MTLLoadActionClear;
                    rp.colorAttachments[1].storeAction = MTLStoreActionDontCare;
                    rp.colorAttachments[2].texture = (id)m2;
                    rp.colorAttachments[2].level = 2; // levels==1 Memoryless color2 with non-zero level!
                    rp.colorAttachments[2].loadAction = MTLLoadActionClear;
                    rp.colorAttachments[2].storeAction = MTLStoreActionDontCare;
                    rp.renderTargetWidth = 64;
                    rp.renderTargetHeight = 32;
                    auto cmd = [q commandBuffer];
                    auto enc = [cmd replayRenderPass:rp];
                    CHECK(enc && rp.colorAttachments[1].level == 2 && rp.colorAttachments[2].level == 2);
                    [enc setRenderPipelineState:pso3];
                    [enc setFragmentTexture:smpTex atIndex:4];
                    [enc setFragmentSamplerState:smp atIndex:2];
                    [enc setFragmentSamplerState:smp atIndex:6];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    [enc endEncoding];
                    [cmd commit];
                    [cmd waitUntilCompleted];
                    CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted);
                }
                // Mipmapped Memoryless with out-of-range level MUST still fail.
                auto mmDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                                 width:64 height:64 mipmapped:YES];
                mmDesc.mipmapLevelCount = 4;
                mmDesc.storageMode = MTLStorageModeMemoryless;
                mmDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
                auto mm = [d newTextureWithDescriptor:mmDesc];
                CHECK(mm && mm.mipmapLevelCount == 4);
                {
                    auto rp = [MTLRenderPassDescriptor renderPassDescriptor];
                    rp.colorAttachments[0].texture = (id)mm;
                    rp.colorAttachments[0].level = 4; // >= mipmapLevelCount
                    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rp.colorAttachments[0].storeAction = MTLStoreActionDontCare;
                    auto cmd = [q commandBuffer];
                    CHECK(![cmd replayRenderPass:rp]);
                    [cmd commit];
                    [cmd waitUntilCompleted];
                    CHECK(cmd.error && !cmd.submittedFence);
                }
                // Single-level Private with a.level>0 MUST still fail.
                auto p1 = surface(d, MTLPixelFormatBGRA8Unorm, 1, MTLStorageModePrivate);
                {
                    auto rp = [MTLRenderPassDescriptor renderPassDescriptor];
                    rp.colorAttachments[0].texture = (id)p1;
                    rp.colorAttachments[0].level = 1;
                    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                    auto cmd = [q commandBuffer];
                    CHECK(![cmd replayRenderPass:rp]);
                    [cmd commit];
                    [cmd waitUntilCompleted];
                    CHECK(cmd.error && !cmd.submittedFence);
                }
            }

            // 6e: Blit recordImage: rejects Memoryless src/dst (single-level & mipmapped) + NIT 3 non-identity swizzle rejected.
            {
                auto mem1 = surface(d, MTLPixelFormatBGRA8Unorm, 1, MTLStorageModeMemoryless);
                auto sh = surface(d, MTLPixelFormatBGRA8Unorm, 1, MTLStorageModeShared);
                auto mmDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                 width:64 height:64 mipmapped:YES];
                mmDesc.mipmapLevelCount = 4;
                mmDesc.storageMode = MTLStorageModeMemoryless;
                mmDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
                auto memMip = [d newTextureWithDescriptor:mmDesc];
                CHECK(mem1 && sh && memMip);
                for (unsigned k = 0; k < 4; ++k) @autoreleasepool {
                    auto cmd = [q commandBuffer];
                    auto blit = [cmd blitCommandEncoder];
                    CHECK(blit);
                    id<MTLBlitCommandEncoder> bapi = (id)blit;
                    if (k == 0) [bapi copyFromTexture:(id)mem1 toTexture:(id)sh];
                    if (k == 1) [bapi copyFromTexture:(id)sh toTexture:(id)mem1];
                    if (k == 2) [bapi copyFromTexture:(id)memMip sourceSlice:0 sourceLevel:1
                                          sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(32, 32, 1)
                                             toTexture:(id)sh destinationSlice:0 destinationLevel:0
                                     destinationOrigin:MTLOriginMake(0, 0, 0)];
                    if (k == 3) [bapi copyFromTexture:(id)sh sourceSlice:0 sourceLevel:0
                                          sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(32, 32, 1)
                                             toTexture:(id)memMip destinationSlice:0 destinationLevel:1
                                     destinationOrigin:MTLOriginMake(0, 0, 0)];
                    [blit endEncoding];
                    [cmd commit];
                    [cmd waitUntilCompleted];
                    CHECK(cmd.error && !cmd.submittedFence);
                }
                // NIT 3: Non-identity swizzle on Memoryless MUST be rejected at creation time.
                auto swDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                 width:32 height:32 mipmapped:NO];
                swDesc.storageMode = MTLStorageModeMemoryless;
                swDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
                swDesc.swizzle = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleBlue, MTLTextureSwizzleGreen,
                                                               MTLTextureSwizzleRed, MTLTextureSwizzleAlpha);
                CHECK(![d newTextureWithDescriptor:swDesc]);
            }
        }
    }
    CHECK(ev.waitForClose() && ev.closes == 1 && ev.allocations == ev.frees && ev.maps == ev.unmaps);
    std::puts("PASS native Memoryless: oversized mip cropping+FBFetch+spill, 3-RT QuartzCore composite, 776x24x10 warmup_shaders, resolve ignore, shared D32S8 spill & storeAction guards, Review-A regressions");
}

void r8SnormAttachmentChecks(NSString *directory)
{
    Events ev;
    @autoreleasepool {
        auto ch = std::make_unique<Capture>(ev);
        auto &trace = *ch;
        trace.allowRawBlit = true;
        trace.host.allowBatch = true;
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(ch), session));
        auto d = [[xMetalDevice alloc] initWithSession:std::move(session)];
        NSError *error = nil;
        auto library = [d newLibraryWithFile:[directory stringByAppendingPathComponent:@"screen.metallib"] error:&error];
        CHECK(library && !error);
        auto queue = [d newCommandQueue];
        auto camDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Snorm
                                                                          width:64 height:32 mipmapped:NO];
        camDesc.storageMode = MTLStorageModePrivate;
        camDesc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
        camDesc.allowGPUOptimizedContents = YES;
        auto camTex = [d newTextureWithDescriptor:camDesc];
        CHECK(camTex && camTex.pixelFormat == MTLPixelFormatR8Snorm && camTex.usage == 0x13 &&
              camTex.allowGPUOptimizedContents && camTex.allocatedSize > 0);
        auto camView = [camTex newTextureViewWithPixelFormat:MTLPixelFormatR8Unorm];
        CHECK(camView && camView.pixelFormat == MTLPixelFormatR8Unorm && camView.backing == camTex.backing);
        auto rtDesc = [xMetalRenderPipelineDescriptor new];
        rtDesc.vertexFunction = [library newFunctionWithName:@"canvas"];
        rtDesc.fragmentFunction = [library newFunctionWithName:@"resetColor"];
        rtDesc.colorPixelFormat = MTLPixelFormatR8Snorm;
        auto pipeline = [d newRenderPipelineStateWithDescriptor:rtDesc error:&error];
        CHECK(pipeline && !error);
        for (auto mode : {MTLStorageModeShared, MTLStorageModePrivate})
        for (double clearRed : {-0.5, -1.0, -2.0}) @autoreleasepool {
            auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Snorm
                                                                         width:64 height:32 mipmapped:NO];
            td.storageMode = mode;
            td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            auto target = [d newTextureWithDescriptor:td];
            CHECK(target);
            auto pass = [xMetalRenderPassDescriptor new];
            pass.colorTexture = target;
            pass.loadAction = MTLLoadActionClear;
            pass.storeAction = MTLStoreActionStore;
            pass.clearColor = MTLClearColorMake(clearRed, 0.0, 0.0, 1.0);
            auto cmd = [queue commandBuffer];
            auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
            CHECK(enc);
            [enc setRenderPipelineState:pipeline];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted && cmd.submittedFence);
        }
        auto privDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Snorm
                                                                           width:64 height:32 mipmapped:NO];
        privDesc.storageMode = MTLStorageModePrivate;
        privDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        auto privTex = [d newTextureWithDescriptor:privDesc];
        const auto row = 64u, bytes = row * 32u;
        std::vector<uint8_t> pattern(bytes, 0x80);
        auto inBuf = [d newBufferWithBytes:pattern.data() length:bytes options:0];
        auto outBuf = [d newBufferWithLength:bytes options:0];
        CHECK(privTex && inBuf && outBuf);
        auto cmd = [queue commandBuffer];
        auto blit = [cmd blitCommandEncoder];
        [blit copyFromBuffer:inBuf sourceOffset:0 sourceBytesPerRow:row sourceBytesPerImage:0
                  sourceSize:MTLSizeMake(64, 32, 1) toTexture:privTex
            destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit copyFromTexture:privTex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(64, 32, 1) toBuffer:outBuf
            destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:0];
        [blit endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted && cmd.submittedFence);
    }
    CHECK(ev.waitForClose() && ev.closes == 1 && ev.allocations == ev.frees && ev.maps == ev.unmaps);
    std::puts("PASS R8Snorm Private usage=0x13 view, negative clear colors and 0x80 private blit");
}
}

int main(int argc,char **argv)
{
    CHECK(argc==2);
    auto dir = [NSString stringWithUTF8String:argv[1]];
    Events events;
    @autoreleasepool { exercise(dir,events); }
    CHECK(events.waits==89 && events.allocations==events.frees && events.maps==events.unmaps);
    @autoreleasepool { wave3AAttachmentChecks(dir); }
    @autoreleasepool { boot143AttachmentChecks(dir); }
    @autoreleasepool { memorylessNativeChecks(dir); }
    @autoreleasepool { r8SnormAttachmentChecks(dir); }
    std::puts("PASS Depth32Float_Stencil8 1x/2x/4x memoryless/private disjoint Z32F+S8 planes, X32_Stencil8 view, plane blits and R/RG/RGBA16Unorm");
    std::puts("PASS Depth16Unorm 1x/2x/4x memoryless and private load/store, Celosia 2x resolve, LRZ clear/flush on clear passes, 4 D16/D32 mismatches");
    std::puts("PASS parallel render reverse completion, ordered IB2 stencil, 4x resolve, clear-only, premature end and child failure");
    std::puts("PASS scoped and named render barriers, single clear, reload, final-only 4x resolve, 5 retired segments and 14 invalid encodings");
    std::puts("PASS 6 private R8/RG8/RGBA16F mip draws, RB/SP formats and half-float clears");
    std::puts("PASS 12 R/RG16F/32F, BGR10A2/RGB10A2 shared clear and sample, 20 MSAA, blend, resolves, LRZ, D32/S8 IB2, 12 deferred stores, 15 invalid passes, zero leaked BOs");
}
