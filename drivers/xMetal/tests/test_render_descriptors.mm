// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalRender.h"
#import "../RecordedWork.hpp"
#import "../NativeRenderScope.hpp"
#import "../xMetal4.h"
#include "TimelineChannel.hpp"
#include "IB2Oracle.hpp"
#include "A840Blend.hpp"
#include "A840Context.hpp"
#include "xMetalAir.hpp"
#include <xMetal/tests/A8xxRenderOracle.hpp>
#include <algorithm>
#include <array>

using namespace xmetal::driver;
using namespace xmetal::driver::test;

@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalCommandBuffer (RenderDescriptorTest)
- (xMetalRenderCommandEncoder *)replayRenderPass:(MTLRenderPassDescriptor *)pass;
@end
@interface xMetalRenderPipelineState (Testing)
- (xmetal::a8xx::BlendState)blend;
- (const xmetal::air::Shader *)fragment;
- (id<MTLFunctionHandle>)functionHandleWithName:(NSString *)name stage:(MTLRenderStages)stage;
@end

// Unknown objects must be rejected before even asking for a copy.
@interface UnrelatedState : NSObject <NSCopying>
@end
@implementation UnrelatedState
- (id)copyWithZone:(NSZone *)zone { (void)zone; std::abort(); }
@end

namespace {
using Image = std::array<std::vector<uint8_t>, 3>;
struct Trace {
    Events events;
    std::vector<Image> images;
};

void verifyDisabled(const std::vector<uint8_t> &bytes, uint32_t reg, uint32_t n)
{
    CHECK(!(bytes.size() & 3));
    std::vector<uint32_t> words(bytes.size() / 4);
    std::memcpy(words.data(), bytes.data(), bytes.size());
    const auto header = 0x40000000u | (uint32_t(!__builtin_parity(reg)) << 27) |
                        (reg << 8) | (uint32_t(!__builtin_parity(n)) << 7) | n;
    const auto pos = std::find(words.begin(), words.end(), header);
    CHECK(words.end() - pos > n && std::count(words.begin(), words.end(), header) == 1);
    CHECK(std::all_of(pos + 1, pos + n + 1, [](uint32_t word) { return word == 0; }));
}

// Collect the two native shader allocations and exact IB at the fence.
// No test transport interprets shader instructions or produces pixels.
struct Inspect final : Channel {
    HostChannel host;
    Trace &trace;
    explicit Inspect(Trace &t) : host(t.events), trace(t) {}
    IOReturn map(uint32_t t, void **a, uint64_t *n) override { return host.map(t,a,n); }
    IOReturn unmap(uint32_t t, void *a) override { return host.unmap(t,a); }
    IOReturn close() override { return host.close(); }
    IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t bytes) override
    {
        if (method != NativeAdrenoMethodWaitFence) return host.call(method,in,n,out,bytes);
        NativeAdrenoAbiWaitFence wait{};
        CHECK(host.busy && in && n == sizeof(wait) && !out && !bytes);
        std::memcpy(&wait,in,n);
        CHECK(wait.fence == trace.events.submissions && wait.timeout_ns >= 1000);
        const auto &ib = host.ib;
        CHECK(ib.handle >= 3 && ib.bytes && ib.iova == host.bo(ib.handle).va);
        Image image;
        for (unsigned i = 0; i < 3; ++i) {
            auto &bo = i == 2 ? host.bo(ib.handle) : host.program(ib, i ? 0xa982 : 0xa81b);
            const auto size = i == 2 ? ib.bytes : bo.bytes;
            CHECK(bo.leased == (i == 2) && bo.mapped == (i == 2) && bo.permissions == 1 && bo.bytes >= size);
            const auto *begin = static_cast<const uint8_t *>(bo.data);
            image[i].assign(begin, begin + size);
            CHECK(std::any_of(image[i].begin(), image[i].end(), [](uint8_t b){return b != 0;}));
        }
        verifyDisabled(image[2], 0x8870, 8);
        verifyDisabled(image[2], 0x8880, 2);
        trace.images.emplace_back(std::move(image));
        ++trace.events.waits;
        host.busy = false;
        return kIOReturnSuccess;
    }
};

xMetalDevice *device(Trace &trace)
{
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::make_unique<Inspect>(trace),session));
    return [[xMetalDevice alloc] initWithSession:std::move(session)];
}
xMetalLibrary *library(xMetalDevice *d, NSString *path)
{
    auto data = [NSData dataWithContentsOfFile:path];
    CHECK(data.length);
    auto blob = dispatch_data_create(data.bytes,data.length,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    NSError *error = nil;
    auto lib = [d newLibraryWithData:blob error:&error];
    CHECK(lib && !error);
    return lib;
}
MTLRenderPipelineDescriptor *pipeline(MTLPixelFormat format)
{
    auto p = [MTLRenderPipelineDescriptor new];
    auto layout = [MTLVertexDescriptor vertexDescriptor];
    for (NSUInteger i = 0; i < 2; ++i) {
        layout.attributes[i].format = MTLVertexFormatFloat4;
        layout.attributes[i].offset = i * 16;
        layout.attributes[i].bufferIndex = 0;
    }
    layout.layouts[0].stride = 32;
    p.vertexDescriptor = layout;
    p.colorAttachments[0].pixelFormat = format;
    return p;
}
MTLRenderPassDescriptor *pass()
{
    auto p = [MTLRenderPassDescriptor renderPassDescriptor];
    p.colorAttachments[0].loadAction = MTLLoadActionLoad;
    p.colorAttachments[0].storeAction = MTLStoreActionStore;
    return p;
}
// Reusing a depth/stencil pass for a color draw leaves the previous
// clear values and actions on both descriptors after unbinding the texture.
void unusedAspects(MTLRenderPassDescriptor *p, bool reverse)
{
    auto depth = p.depthAttachment;
    auto stencil = p.stencilAttachment;
    CHECK(!depth.texture && !stencil.texture);
    depth.loadAction = reverse ? MTLLoadActionLoad : MTLLoadActionClear;
    depth.storeAction = MTLStoreActionStore;
    depth.clearDepth = 0.25;
    depth.depthResolveFilter = reverse ? MTLMultisampleDepthResolveFilterMax : MTLMultisampleDepthResolveFilterMin;
    stencil.loadAction = reverse ? MTLLoadActionDontCare : MTLLoadActionLoad;
    stencil.storeAction = MTLStoreActionStore;
    stencil.clearStencil = 1;
}
MTLTextureDescriptor *target(MTLPixelFormat format)
{
    auto t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:65 height:13 mipmapped:NO];
    t.storageMode = MTLStorageModeShared;
    t.usage = MTLTextureUsageRenderTarget;
    return t;
}
void imageblockResolveReservation(NSString *path)
{
    auto channel = std::make_unique<TimelineChannel>();
    auto *wire = channel.get();
    wire->host.device.va_size = 128u << 20;
    wire->host.params.max_bo_bytes = 32u << 20;
    wire->allow(3);
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(channel), session));
    auto d = [[xMetalDevice alloc] initWithSession:std::move(session)];
    auto queue = [d newCommandQueue];
    auto lib = library(d, path);
    auto vb = [d newBufferWithLength:96 options:MTLResourceStorageModeShared];
    const float vertices[] = {-1, -1, 0, 1, 1, 0, 0, 1,
                              1, -1, 0, 1, 0, 1, 0, 1,
                              0,  1, 0, 1, 0, 0, 1, 1};
    CHECK(vb);
    std::memcpy(vb.contents, vertices, sizeof(vertices));
    const auto format = MTLPixelFormatBGRA8Unorm;
    auto td = target(format);
    td.width = td.height = 64;
    auto dst = [d newTextureWithDescriptor:td];
    td.textureType = MTLTextureType2DMultisample;
    td.storageMode = MTLStorageModeMemoryless;
    td.sampleCount = 4;
    auto msaa = [d newTextureWithDescriptor:td];
    auto pd = pipeline(format);
    pd.rasterSampleCount = 4;
    NSError *error = nil;
    auto pso = [d newRenderPipelineStateWithDescriptor:pd
                    vertexFunction:[lib newFunctionWithName:@"passVertex"]
                  fragmentFunction:[lib newFunctionWithName:@"passFragment"] error:&error];
    CHECK(pso && !error && dst && msaa && !pso.fragment->interpolated().imageblockBytes);

    wire->inspect = [&](HostChannel &host, const NativeAdrenoAbiSubmitBuffer &ib) {
        const auto *words = reinterpret_cast<const uint32_t *>(host.translate(ib.iova, ib.bytes, 1));
        constexpr auto start = sm8850gpu::context::commonWords;
        a8xx_test::PassTrace pm4{};
        CHECK(ib.bytes > 4 * start && pm4.decode(words + start, ib.bytes / 4 - start));
        CHECK(pm4.starts && pm4.jumps && pm4.clears && pm4.msaa == 2);
        unsigned resolves = 0;
        for (auto op : pm4.transfers) {
            if ((op.operation & 3) || ((op.system >> 3) & 3)) continue;
            CHECK(op.base == dst.backing->gpuAddress());
            ++resolves;
        }
        CHECK(resolves == pm4.stores && resolves == pm4.jumps);
        const auto *draw = reinterpret_cast<const uint32_t *>(host.translate(pm4.child, pm4.childWords * 4, 1));
        unsigned draws = 0;
        CHECK(ib2_test::walk(draw, pm4.childWords, [&](size_t, bool reg, uint32_t key, const uint32_t *, uint32_t) {
            if (!reg && key == 0x38) ++draws;
            return true;
        }));
        CHECK(draws == 1);
    };

    enum Case { Baseline, Maps, ExplicitTile, OverBudget, BadTile, BadResolve, TileDispatch };
    for (const auto mode : {Baseline, Maps, ExplicitTile, OverBudget, BadTile, BadResolve, TileDispatch}) {
        auto rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.imageblockSampleLength = mode == Baseline ? 0 : mode == OverBudget ? 65536 : 32;
        if (mode == ExplicitTile || mode == BadTile) {
            rp.tileWidth = 32;
            rp.tileHeight = mode == BadTile ? 16 : 32;
        }
        rp.colorAttachments[0].texture = (id)msaa;
        rp.colorAttachments[0].resolveTexture = (id)(mode == BadResolve ? msaa : dst);
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
        if (mode == Maps || mode == ExplicitTile) unusedAspects(rp, mode == Maps);
        auto cmd = [queue commandBuffer];
        auto enc = [cmd replayRenderPass:rp];
        const bool draw = mode <= ExplicitTile;
        if (bool(enc) != (draw || mode == TileDispatch))
            std::fprintf(stderr, "Unexpected imageblock pass disposition for case %u\n", unsigned(mode));
        CHECK(bool(enc) == (draw || mode == TileDispatch));
        if (draw) {
            if (mode == Maps) CHECK([(id<MTLRenderCommandEncoder>)enc tileWidth] == 16);
            [enc setRenderPipelineState:pso];
            [enc setVertexBuffer:vb offset:0 atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        } else if (mode == TileDispatch) {
            [(id<MTLRenderCommandEncoder>)enc dispatchThreadsPerTile:MTLSizeMake(16, 16, 1)];
        }
        [enc endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        if (draw && cmd.error) NSLog(@"%@", cmd.error);
        CHECK(bool(cmd.submittedFence) == draw);
        CHECK(cmd.status == (draw ? MTLCommandBufferStatusCompleted : MTLCommandBufferStatusError));
    }
    CHECK(wire->snapshot().submissions == 3);
    puts("PASS 4x MSAA resolves to single-sample color with 32-byte imageblock reservation, implicit/explicit tiles and four invalid cases");
}
void record(Trace &trace, NSString *path)
{
    auto d = device(trace);
    auto queue = [d newCommandQueue];
    auto lib = library(d,path);
    auto vertex = [lib newFunctionWithName:@"passVertex"];
    auto fragment = [lib newFunctionWithName:@"passFragment"];
    for (auto format : {MTLPixelFormatRGBA8Unorm, MTLPixelFormatBGRA8Unorm}) {
        auto t = [d newTextureWithDescriptor:target(format)];
        auto vb = [d newBufferWithLength:140 options:MTLResourceStorageModeShared];
        CHECK(t && t.width == 65 && t.height == 13 && vb && vertex && fragment);
        CHECK(![d conformsToProtocol:@protocol(MTLDevice)] && ![t conformsToProtocol:@protocol(MTLTexture)]);
        CHECK(![vertex conformsToProtocol:@protocol(MTLFunction)] && ![fragment conformsToProtocol:@protocol(MTLFunction)]);
        const auto start = trace.images.size();
        for (unsigned variant = 0; variant < 3; ++variant) @autoreleasepool {
            auto p = pipeline(format);
            auto r = pass();
            auto cmd = [queue commandBuffer];
            xMetalRenderPipelineState *state;
            xMetalRenderCommandEncoder *enc;
            NSError *error = nil;
            if (!variant) {
                auto local = [xMetalRenderPipelineDescriptor new];
                local.vertexDescriptor = p.vertexDescriptor;
                local.colorPixelFormat = format;
                local.vertexFunction = vertex;
                local.fragmentFunction = fragment;
                state = [d newRenderPipelineStateWithDescriptor:local error:&error];
                auto native = [xMetalRenderPassDescriptor new];
                native.colorTexture = t;
                native.loadAction = MTLLoadActionLoad;
                native.storeAction = MTLStoreActionStore;
                enc = [cmd renderCommandEncoderWithDescriptor:native];
            } else {
                if (variant == 2) {
                    p.label = @"explicit triangle";
                    p.inputPrimitiveTopology = MTLPrimitiveTopologyClassTriangle;
                    r.renderTargetWidth = t.width;
                    r.renderTargetHeight = t.height;
                    r.renderTargetArrayLength = 1;
                    r.defaultRasterSampleCount = 1;
                }
                state = [d newRenderPipelineStateWithDescriptor:p vertexFunction:vertex
                                              fragmentFunction:fragment error:&error];
                unusedAspects(r, variant == 2);
                enc = [cmd renderCommandEncoderWithDescriptor:r colorTexture:t];
                CHECK(!p.vertexFunction && !p.fragmentFunction && !r.colorAttachments[0].texture);
                CHECK(r.depthAttachment.clearDepth == 0.25 && r.stencilAttachment.clearStencil == 1 &&
                      r.depthAttachment.storeAction == MTLStoreActionStore && r.stencilAttachment.storeAction == MTLStoreActionStore);
                p.vertexDescriptor = nil;
                p.colorAttachments[0].pixelFormat = MTLPixelFormatInvalid;
                r.colorAttachments[0].loadAction = MTLLoadActionClear;
            }
            if (error) std::fprintf(stderr, "%s\n", error.description.UTF8String);
            CHECK(state && !error && state.device == d && state.colorPixelFormat == format && enc);
            [enc setRenderPipelineState:state];
            if (variant) {
                MTLDepthStencilDescriptor *ds = [MTLDepthStencilDescriptor new];
                ds.label = @"disabled";
                ds.frontFaceStencil.readMask = 0x17;
                ds.backFaceStencil.writeMask = 0x42;
                auto bound = [d newDepthStencilStateWithDescriptor:ds];
                ds.depthWriteEnabled = YES;
                ds.frontFaceStencil.depthFailureOperation = MTLStencilOperationReplace;
                ds.label = @"changed";
                CHECK(bound && bound.device == d && [bound.label isEqualToString:@"disabled"] &&
                      ![bound conformsToProtocol:@protocol(MTLDepthStencilState)]);
                [enc setDepthStencilState:bound];
                if (variant == 2) [enc setDepthStencilState:nil];
            }
            [enc setVertexBuffer:vb offset:12 atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:1 vertexCount:3];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
            CHECK(trace.images.size() == start + variant + 1);
            CHECK(trace.images[start] == trace.images.back());
        }
    }
    CHECK(trace.events.submissions == 6 && trace.events.waits == 6);
    CHECK(trace.images[0][2] != trace.images[3][2]);
    std::puts("PASS unbound depth and stencil actions preserve color-only shader and command bytes");
}

static void visibilityReplay4(xMetalDevice *d,xMetalTexture *target,xMetalRenderPipelineState *state,
                              xMetalBuffer *vb,xMetalBuffer *result)
{
    auto q=[d newMTL4CommandQueue];
    auto layout=[MTL4ArgumentTableDescriptor new];
    layout.maxBufferBindCount=1;
    auto table=[d newArgumentTableWithDescriptor:layout error:nullptr];
    CHECK(q && table);
    [table setAddress:vb.gpuAddress atIndex:0];
    for (bool resident : {false,true}) @autoreleasepool {
        auto command=[d newCommandBuffer];
        auto allocator=[d newCommandAllocator];
        auto set=[(id<MTLDevice>)d newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nullptr];
        [set addAllocation:(id)target];
        [set addAllocation:(id)vb];
        if (resident) [set addAllocation:(id)result];
        [set commit];
        [command beginCommandBufferWithAllocator:allocator];
        [command useResidencySet:set];
        auto pass=[MTL4RenderPassDescriptor new];
        pass.colorAttachments[0].texture=(id)target;
        pass.colorAttachments[0].loadAction=MTLLoadActionLoad;
        pass.colorAttachments[0].storeAction=MTLStoreActionStore;
        pass.visibilityResultBuffer=(id)result;
        auto e=[command renderCommandEncoderWithDescriptor:pass];
        CHECK(e);
        [e setArgumentTable:table atStages:MTLRenderStageVertex];
        [e setRenderPipelineState:(id)state];
        [e setVisibilityResultMode:MTLVisibilityResultModeCounting offset:8];
        for (unsigned i=0; i<2; ++i)
            [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [e setVisibilityResultMode:MTLVisibilityResultModeBoolean offset:16];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [e endEncoding];
        [command endCommandBuffer];
        auto ready=dispatch_semaphore_create(0);
        auto options=[MTL4CommitOptions new];
        __block NSError *error=nil;
        [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
            error=feedback.error;
            dispatch_semaphore_signal(ready);
        }];
        __unsafe_unretained id<MTL4CommandBuffer> list[]={command};
        [q commit:list count:1 options:options];
        CHECK(!dispatch_semaphore_wait(ready,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC)));
        CHECK(bool(error)==!resident);
    }
    std::puts("PASS Metal 4 visibility replay and nonresident result refusal");
}

// Decode the emitted command buffers at the host fence. Synthetic deltas
// exercise 64-bit result handling independently of actual rasterization.
void visibilityResults(NSString *path)
{
    auto channel = std::make_unique<TimelineChannel>();
    auto *wire = channel.get();
    wire->host.device.va_size = 128u << 20;
    wire->host.params.max_bo_bytes = 64u << 20;
    wire->host.allowPrivateBuffers = true;
    wire->allow(12);
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(channel),session));
    auto d = [[xMetalDevice alloc] initWithSession:std::move(session)];
    auto q = [d newCommandQueue];
    auto lib = library(d,path);
    auto format = MTLPixelFormatBGRA8Unorm;
    auto state = [d newRenderPipelineStateWithDescriptor:pipeline(format)
                   vertexFunction:[lib newFunctionWithName:@"passVertex"]
                   fragmentFunction:[lib newFunctionWithName:@"passFragment"] error:nullptr];
    auto vb = [d newBufferWithLength:96 options:0];
    auto small = [d newTextureWithDescriptor:target(format)];
    auto largeDesc = target(format);
    largeDesc.width = 3072;
    largeDesc.height = 2048;
    auto large = [d newTextureWithDescriptor:largeDesc];
    auto result = [d newBufferWithLength:64 options:0];
    CHECK(vb && small && large && state && result);
    auto priv = [d newBufferWithLength:64 options:MTLResourceStorageModePrivate];
    CHECK(priv && !priv.contents);
    auto *values = static_cast<uint64_t *>(result.contents);
    for (unsigned scenario = 0; scenario < 6; ++scenario) @autoreleasepool {
        const auto output = scenario == 5 ? priv : result;
        const auto base = output.gpuAddress;
        for (unsigned i = 0; i < 8; ++i) values[i] = 10+i;
        const bool active = scenario == 1 || scenario == 2 || scenario >= 4, tiled = scenario == 2;
        unsigned replays = 0, writes = 0, conditional = 0, pairs = 0, copies = 0;
        uint64_t slots[2]{};
        wire->inspect = [&](HostChannel &h,const NativeAdrenoAbiSubmitBuffer &ib) {
            auto root = reinterpret_cast<const uint32_t *>(h.translate(ib.iova,ib.bytes,1));
            if (ib.bytes == 28 && root[0] == 0x70758005) {
                if (scenario == 5) {
                    CHECK(root[1]==4 && ib2_test::address(root+2)==base+8 &&
                          ib2_test::address(root+4)==result.gpuAddress+8);
                } else CHECK(scenario == 3 && root[1] == 2 && ib2_test::address(root+4)==base+8);
                h.replay(ib);
                ++copies;
                return;
            }
            auto at = [&](uint64_t addr) { return reinterpret_cast<uint64_t *>(h.translate(addr,8,3)); };
            CHECK(ib2_test::walk(root,ib.bytes/4,[&](size_t,bool reg,uint32_t key,const uint32_t *p,uint32_t n) {
                if (reg) return true;
                if (key == 0x3f) {
                    CHECK(n==3 && !writes);
                    const auto body = reinterpret_cast<const uint32_t *>(h.translate(ib2_test::address(p),4*p[2],1));
                    unsigned local=0,draws=0;
                    uint64_t selected=0;
                    bool armed=false;
                    CHECK(ib2_test::walk(body,p[2],[&](size_t,bool r,uint32_t k,const uint32_t *a,uint32_t length) {
                        if (r && k == 0x8891) { CHECK(length==1 && a[0]==2); armed=true; }
                        if (!r && k == 0x38 && selected) ++draws;
                        if (!r && k == 70 && length==3 && (a[0]&0xff)==21) {
                            CHECK(armed && local<2);
                            armed=false;
                            auto slot=ib2_test::address(a+1);
                            CHECK(slot && !(slot&63) && (slot>=base+64 || slot+64<=base));
                            if (!selected) {
                                CHECK(a[0]==0x1015 && !draws);
                                if (!replays) { slots[local]=slot; CHECK(!*at(slot+8) && !*at(slot+24)); }
                                CHECK(slots[local]==slot && (!local || slots[0]!=slot));
                                selected=slot;
                            } else {
                                CHECK(a[0]==0x7015 && slot==selected && draws==(local?1u:2u));
                                *at(slot+8) += local ? (1ull<<32) : 256ull*draws;
                                ++local; ++pairs;
                                selected=0; draws=0;
                            }
                        }
                        return true;
                    }));
                    CHECK(!selected && local==(active?2u:0u));
                    ++replays;
                } else if (key==69) {
                    CHECK(n==8 && p[0]==0x114 && p[3]==0 && p[4]==UINT32_MAX && p[7]==1);
                    auto src=ib2_test::address(p+1),dst=ib2_test::address(p+5);
                    CHECK(conditional<2 && src==slots[1]+8+4*conditional && dst==slots[1]+24);
                    if (*reinterpret_cast<uint32_t *>(h.translate(src,4,3))) *at(dst)=1;
                    ++conditional;
                } else if (key==115) {
                    CHECK(active && writes<2 && n==(tiled?7u:5u) && p[0]==0x20000000);
                    const auto dst=ib2_test::address(p+1),src=ib2_test::address(p+3);
                    CHECK(dst==base+8+8*writes && src==slots[writes]+(writes?24:8));
                    if (tiled) CHECK(ib2_test::address(p+5)==dst);
                    *at(dst)=*at(src)+(tiled?*at(dst):0);
                    ++writes;
                }
                return true;
            }));
        };
        if (scenario == 4) visibilityReplay4(d,small,state,vb,result);
        else {
            auto cmd=[q commandBufferWithUnretainedReferences];
            auto desc=pass();
            desc.visibilityResultBuffer=(id)output;
            xMetalRenderCommandEncoder *e=nil;
            if (tiled) {
                auto native=[xMetalRenderPassDescriptor new];
                native.colorTexture=large;
                native.loadAction=MTLLoadActionClear;
                native.storeAction=MTLStoreActionStore;
                native.visibilityBuffer=result;
                native.visibilityAccumulate=YES;
                native.executionMode=xMetalRenderModeGmem;
                e=[cmd renderCommandEncoderWithDescriptor:native];
            } else e=[cmd renderCommandEncoderWithDescriptor:desc colorTexture:small];
            CHECK(e);
            desc.visibilityResultBuffer=nil;
            auto enc=(id<MTLRenderCommandEncoder>)e;
            [e setRenderPipelineState:state];
            [e setVertexBuffer:vb offset:0 atIndex:0];
            auto draw=[&] { [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; };
            if (scenario) [enc setVisibilityResultMode:MTLVisibilityResultModeCounting offset:8];
            if (scenario!=3) draw();
            if (active) {
                draw();
                [enc setVisibilityResultMode:MTLVisibilityResultModeBoolean offset:16];
                draw();
                [enc setVisibilityResultMode:MTLVisibilityResultModeDisabled offset:0];
                draw();
            }
            [e endEncoding];
            if (scenario == 5) {
                auto blit=cmd.blitCommandEncoder;
                [blit copyFromBuffer:priv sourceOffset:8 toBuffer:result destinationOffset:8 size:16];
                [blit endEncoding];
            }
            [cmd commit]; [cmd waitUntilCompleted];
            CHECK(!cmd.error && cmd.submittedFence && cmd.status==MTLCommandBufferStatusCompleted);
        }
        if (active) CHECK((tiled ? replays>1 : replays==1) && writes==2 && pairs==2*replays && conditional==2);
        else CHECK(!writes && !pairs && !conditional && copies==(scenario==3));
        CHECK(values[1]==(active?512*replays+(tiled?11:0):scenario==3?0:11));
        CHECK(values[2]==(active?(tiled?13:1):12));
        for (unsigned i : {0,3,4,5,6,7}) CHECK(values[i]==10+i);
        std::printf("PASS visibility case %u, %u tile replays, %u ZPASS pairs, %u result copies\n",scenario,replays,pairs,writes+copies);
        wire->inspect=nullptr;
    }
    static Trace other;
    auto foreign=[device(other) newBufferWithLength:64 options:0];
    auto shortBuffer=[d newBufferWithLength:7 options:0];
    for (int k=0; k<8; ++k) @autoreleasepool {
        auto cmd=q.commandBuffer;
        auto p=pass();
        p.visibilityResultBuffer=k==0?nil:(id)(k==1?foreign:k==2?shortBuffer:result);
        auto e=[cmd renderCommandEncoderWithDescriptor:p colorTexture:small];
        CHECK(bool(e)==(k!=1 && k!=2));
        if (e) {
            auto enc=(id<MTLRenderCommandEncoder>)e;
            auto mode=k==6?MTLVisibilityResultMode(99):MTLVisibilityResultModeBoolean;
            [enc setVisibilityResultMode:mode offset:k==3?1:k==4?64:k==5?NSUIntegerMax-7:8];
            if (k==7) [enc setVisibilityResultMode:MTLVisibilityResultModeCounting offset:8];
            [e endEncoding];
        }
        [cmd commit]; [cmd waitUntilCompleted];
        CHECK(!cmd.submittedFence && cmd.error && cmd.status==MTLCommandBufferStatusError);
    }
    CHECK(wire->snapshot().submissions==7);
    std::puts("PASS visibility foreign, missing, short, alignment, bounds, mode, duplicate and overflow rejections");
}

void constrainedPass(NSString *path)
{
    auto channel = std::make_unique<TimelineChannel>();
    auto *wire = channel.get();
    wire->allow(2);
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(channel),session));
    auto d = [[xMetalDevice alloc] initWithSession:std::move(session)];
    auto q = [d newCommandQueue];
    auto lib = library(d,path);
    const auto format = MTLPixelFormatRGBA8Unorm;
    auto t = [d newTextureWithDescriptor:target(format)];
    auto vb = [d newBufferWithLength:96 options:0];
    auto p = pipeline(format);
    p.colorAttachments[0].blendingEnabled = YES;
    p.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    auto state = [d newRenderPipelineStateWithDescriptor:p vertexFunction:[lib newFunctionWithName:@"passVertex"]
                              fragmentFunction:[lib newFunctionWithName:@"passFragment"] error:nullptr];
    CHECK(state && t && vb);
    for (bool clear : {false,true}) @autoreleasepool {
        const uint32_t width = clear ? 48 : 57, height = clear ? 8 : 11;
        const auto last = (width-1) | ((height-1)<<16);
        wire->inspect = [=](HostChannel &h,const NativeAdrenoAbiSubmitBuffer &ib) {
            const auto root = reinterpret_cast<const uint32_t *>(h.translate(ib.iova,ib.bytes,1));
            unsigned draws=0, clips=0, viewports=0, blends=0, stores=0;
            CHECK(ib2_test::walk(root,ib.bytes/4,[&](size_t,bool reg,uint32_t key,const uint32_t *v,uint32_t n) {
                if (reg && key==0x88d1 && n==2) { CHECK(!v[0] && v[1]==last); ++stores; }
                if (reg || key!=0x3f) return true;
                CHECK(n==3);
                const auto body = reinterpret_cast<const uint32_t *>(h.translate(ib2_test::address(v),4*v[2],1));
                return ib2_test::walk(body,v[2],[&](size_t,bool r,uint32_t k,const uint32_t *a,uint32_t len) {
                    if (r && k==0x8270) { CHECK(len==2 && !a[0] && a[1]==last); ++viewports; }
                    if (r && k==0x8240) { CHECK(len==2 && !a[0] && a[1]==last); ++clips; }
                    if (r && k==0xa989 && (a[0]&1)) ++blends;
                    if (!r && k==0x38) ++draws;
                    return true;
                });
            }));
            CHECK(draws==1 && clips==1 && viewports==1 && blends==1 && stores==unsigned(clear));
        };
        auto r = pass();
        r.renderTargetWidth = width;
        r.renderTargetHeight = height;
        if (clear) r.colorAttachments[0].loadAction = MTLLoadActionClear;
        auto cmd = [q commandBuffer];
        auto enc = [cmd renderCommandEncoderWithDescriptor:r colorTexture:t];
        CHECK(enc);
        r.renderTargetWidth = 65;
        [enc setRenderPipelineState:state];
        [enc setVertexBuffer:vb offset:0 atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence);
    }
    auto cmd = [q commandBuffer];
    auto r = pass();
    r.renderTargetWidth = 42;
    auto enc = [cmd renderCommandEncoderWithDescriptor:r colorTexture:t];
    CHECK(enc);
    [enc setScissorRect:MTLScissorRect{1,0,42,1}];
    [enc endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(cmd.status==MTLCommandBufferStatusError && !cmd.submittedFence);
    CHECK(wire->snapshot().waits==2);
    std::puts("PASS constrained SDK viewport, scissor, blend and clipped GMEM clear/store");
}

void negativeViewportOrigins(NSString *path)
{
    auto channel = std::make_unique<TimelineChannel>();
    auto *wire = channel.get();
    wire->allow(1);
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(channel),session));
    auto d = [[xMetalDevice alloc] initWithSession:std::move(session)];
    auto q = [d newCommandQueue];
    auto lib = library(d,path);
    const auto format = MTLPixelFormatRGBA8Unorm;
    auto t = [d newTextureWithDescriptor:target(format)];
    auto vb = [d newBufferWithLength:96 options:0];
    auto state = [d newRenderPipelineStateWithDescriptor:pipeline(format)
                  vertexFunction:[lib newFunctionWithName:@"passVertex"]
                  fragmentFunction:[lib newFunctionWithName:@"passFragment"] error:nullptr];
    CHECK(state && t && vb);
    auto fbits = [](float v) { uint32_t u = 0; std::memcpy(&u, &v, 4); return u; };
    wire->inspect = [=](HostChannel &h, const NativeAdrenoAbiSubmitBuffer &ib) {
        const auto root = reinterpret_cast<const uint32_t *>(h.translate(ib.iova,ib.bytes,1));
        unsigned vpCount = 0, scCount = 0;
        CHECK(ib2_test::walk(root,ib.bytes/4,[&](size_t,bool reg,uint32_t key,const uint32_t *v,uint32_t) {
            if (reg || key!=0x3f) return true;
            const auto body = reinterpret_cast<const uint32_t *>(h.translate(ib2_test::address(v),4*v[2],1));
            return ib2_test::walk(body,v[2],[&](size_t,bool r,uint32_t k,const uint32_t *a,uint32_t len) {
                if (r && k==0x82d0 && len==6) {
                    // origin (-10, -5), size (100, 40) -> ox=40, sx=50, oy=15, -sy=-20
                    CHECK(a[0]==fbits(40.f) && a[1]==fbits(50.f) && a[2]==fbits(15.f) && a[3]==fbits(-20.f));
                    ++vpCount;
                }
                if (r && k==0x8270 && len==2) {
                    // clamped to [0, 64] x [0, 12] for 65x13 target
                    CHECK(a[0]==0u && a[1]==(64u | (12u<<16)));
                    ++scCount;
                }
                return true;
            });
        }));
        CHECK(vpCount==1 && scCount==1);
    };
    auto cmd = [q commandBuffer];
    auto enc = [cmd renderCommandEncoderWithDescriptor:pass() colorTexture:t];
    CHECK(enc);
    [enc setRenderPipelineState:state];
    [enc setVertexBuffer:vb offset:0 atIndex:0];
    [(id<MTLRenderCommandEncoder>)enc setViewport:MTLViewport{-10.0, -5.0, 100.0, 40.0, 0.0, 1.0}];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(cmd.status==MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
    CHECK(wire->snapshot().waits==1);
    std::puts("PASS negative MTLViewport origin preserves exact (ox,sx,oy,-sy) and clamps 0x8270 scissor to [0,size-1]");
}

void clippedTargets(NSString *path)
{
    auto channel=std::make_unique<TimelineChannel>();
    auto *wire=channel.get();
    wire->allow(32);
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(channel),session));
    auto d=[[xMetalDevice alloc] initWithSession:std::move(session)];
    auto q=[d newCommandQueue];
    auto lib=library(d,path);
    auto vb=[d newBufferWithLength:96 options:0];
    struct Case { MTLPixelFormat format; double red,green; uint64_t packed; unsigned ifmt; };
    const Case cases[]{
        {MTLPixelFormatRG16Uint,1272,2772,0x0ad404f8,6},
        {MTLPixelFormatRG16Uint,-1,65536,0xffff0000,6},
        {MTLPixelFormatRG32Uint,16777217,4294967295,0xffffffff01000001ull,7},
        {MTLPixelFormatRG32Uint,2.6,127.9,0x7f00000002ull,7},
        {MTLPixelFormatRGBA16Float,1,0.5,0x38003c00,3},
        {MTLPixelFormatBGRA8Unorm,2,0.5,0x80ff,0}
    };
    for (const auto &c:cases) for (bool privateImage:{false,true}) @autoreleasepool {
        auto desc=target(c.format);
        desc.width=256;
        desc.height=128;
        if (privateImage) {
            desc.storageMode=MTLStorageModePrivate;
            desc.allowGPUOptimizedContents=YES;
        }
        auto t=[d newTextureWithDescriptor:desc];
        CHECK(t);
        const auto base=t.backing->gpuAddress();
        const bool draws=c.format==MTLPixelFormatBGRA8Unorm;
        enum Operation { FullClear, ClippedClear, ClippedLoad };
        for (auto op:{FullClear,ClippedClear,ClippedLoad}) {
            const bool load=op==ClippedLoad, clipped=op!=FullClear;
            if (!clipped && c.ifmt<6) continue;
            if (load && !(draws && privateImage)) continue;
            wire->inspect=[=](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
                const auto root=reinterpret_cast<const uint32_t *>(host.translate(ib.iova,ib.bytes,1));
                std::array<uint32_t,0xb400> reg{};
                unsigned blits=0, stores=0, clears=0, loads=0, jumps=0;
                CHECK(ib2_test::walk(root,ib.bytes/4,[&](size_t,bool r,uint32_t key,const uint32_t *v,uint32_t n) {
                    if (r) {
                        CHECK(key+n<=reg.size());
                        std::copy_n(v,n,reg.data()+key);
                    } else if (key==0x46 && (v[0]&255)==0x1e) {
                        if (!(reg[0x88e3]&3)) { CHECK(!clipped); ++stores; }
                        else if ((reg[0x88e3]&3)==2) {
                            CHECK(!load && ib2_test::address(&reg[0x88df])==c.packed);
                            ++clears;
                        } else { CHECK(load && (reg[0x88e3]&3)==3); ++loads; }
                    } else if (key==0x3f) ++jumps;
                    else if (key==0x2c) {
                        CHECK(n==1 && v[0]==3 && (reg[0x8500]&reg[0x8c00]&0x10000));
                        CHECK(!reg[0x8505] && !reg[0x8507] && reg[0x8506]==(56u|(10u<<16)) && reg[0x8508]==reg[0x8506]);
                        CHECK(((reg[0x8c00]>>24)&7)==c.ifmt);
                        CHECK(((reg[0xa9bf]>>1)&3)==(c.ifmt>=6 ? 2u : 0u));
                        CHECK(bool(reg[0xb2c0]&0x40000)==(c.ifmt<6));
                        if (privateImage) {
                            CHECK((reg[0x8c17]&0x1000) && ib2_test::address(&reg[0x8c20])==base && reg[0x8c22]);
                            CHECK(ib2_test::address(&reg[0x8c18])>base);
                        } else CHECK(!(reg[0x8c17]&0x1000) && ib2_test::address(&reg[0x8c18])==base);
                        ++blits;
                    }
                    return true;
                }));
                CHECK(clears==unsigned(!load) && loads==unsigned(load) && jumps==unsigned(draws));
                CHECK(blits==unsigned(clipped) && stores==unsigned(!clipped));
            };
            auto r=pass();
            if (clipped) { r.renderTargetWidth=57; r.renderTargetHeight=11; }
            r.colorAttachments[0].loadAction=load ? MTLLoadActionLoad : MTLLoadActionClear;
            if (!load) r.colorAttachments[0].clearColor=MTLClearColorMake(c.red,c.green,0,0);
            auto cmd=[q commandBuffer];
            auto enc=[cmd renderCommandEncoderWithDescriptor:r colorTexture:t];
            CHECK(enc);
            if (draws) {
                auto state=[d newRenderPipelineStateWithDescriptor:pipeline(c.format)
                    vertexFunction:[lib newFunctionWithName:@"passVertex"]
                    fragmentFunction:[lib newFunctionWithName:@"passFragment"] error:nullptr];
                CHECK(state);
                [enc setRenderPipelineState:state];
                [enc setVertexBuffer:vb offset:0 atIndex:0];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            }
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence);
        }
    }
    CHECK(wire->snapshot().waits==21);
    std::puts("PASS 8 full and 13 clipped SDK stores, exact RG16Uint/RG32Uint clear, shared and UBWC geometry");
}

void snapshotLifetime(Trace &trace, NSString *path)
{
    auto d = device(trace);
    const auto start = d.currentAllocatedSize;
    __weak xMetalTexture *image;
    __weak xMetalFunction *function;
    @autoreleasepool {
        xMetalRenderPipelineDescriptor *savedPipeline;
        xMetalRenderPassDescriptor *savedPass;
        @autoreleasepool {
            auto lib = library(d, path);
            const auto format = MTLPixelFormatBGRA8Unorm;
            auto p = [xMetalRenderPipelineDescriptor new];
            p.vertexDescriptor = pipeline(format).vertexDescriptor;
            p.vertexFunction = [lib newFunctionWithName:@"passVertex"];
            p.fragmentFunction = [lib newFunctionWithName:@"passFragment"];
            p.colorPixelFormat = format;
            auto r = [xMetalRenderPassDescriptor new];
            r.colorTexture = [d newTextureWithDescriptor:target(format)];
            r.loadAction = MTLLoadActionLoad;
            r.storeAction = MTLStoreActionStore;
            image = r.colorTexture;
            function = p.vertexFunction;
            savedPipeline = [p copy];
            savedPass = [r copy];
            p.vertexFunction = nil;
            p.vertexDescriptor.layouts[0].stride = 64;
            r.colorTexture = nil;
            r.loadAction = MTLLoadActionClear;
        }
        CHECK(function && image && image == savedPass.colorTexture && function == savedPipeline.vertexFunction);
        CHECK(savedPass.loadAction == MTLLoadActionLoad && savedPipeline.vertexDescriptor.layouts[0].stride == 32);
        CHECK(d.currentAllocatedSize > start);
    }
    CHECK(!function && !image && d.currentAllocatedSize == start && !trace.events.submissions);
    std::puts("PASS descriptor snapshot retained resources, isolated mutable state and released backing");
}

void colorReference(id<MTLDevice> apple, id<MTLRenderPipelineState> pipelineState, id<MTLTexture> texture)
{
    const float vertices[][8] = {
        {-1,-1,0,1,1,0,0,1}, {3,-1,0,1,1,0,0,1}, {-1,3,0,1,1,0,0,1}
    };
    auto ds = [MTLDepthStencilDescriptor new];
    ds.label = @"no tests";
    auto disabled = [apple newDepthStencilStateWithDescriptor:ds];
    CHECK(disabled && disabled.device == apple && [disabled.label isEqualToString:ds.label]);
    auto queue = [apple newCommandQueue];
    const auto w = texture.width, h = texture.height;
    std::vector<uint8_t> pixels(w * h * 4);
    for (unsigned i = 0; i < 3; ++i) {
        std::fill(pixels.begin(), pixels.end(), 0);
        const auto region = MTLRegionMake2D(0, 0, w, h);
        [texture replaceRegion:region mipmapLevel:0 withBytes:pixels.data() bytesPerRow:4*w];
        auto descriptor = pass();
        descriptor.colorAttachments[0].texture = texture;
        if (i) unusedAspects(descriptor, i == 2);
        auto command = [queue commandBuffer];
        auto encoder = [command renderCommandEncoderWithDescriptor:descriptor];
        [encoder setRenderPipelineState:pipelineState];
        if (i) [encoder setDepthStencilState:disabled];
        if (i == 2) [encoder setDepthStencilState:nil];
        [encoder setVertexBytes:vertices length:sizeof(vertices) atIndex:0];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [encoder endEncoding];
        [command commit];
        [command waitUntilCompleted];
        CHECK(command.status == MTLCommandBufferStatusCompleted && !command.error);
        [texture getBytes:pixels.data() bytesPerRow:4*w fromRegion:region mipmapLevel:0];
        for (size_t k = 0; k < pixels.size(); k += 4)
            CHECK(pixels[k] == 255 && !pixels[k+1] && !pixels[k+2] && pixels[k+3] == 255);
    }
    std::printf("PASS Apple color-only default, depth-disabled and reset, %zu RGBA pixels\n", 3*w*h);
}

void reject(Trace &trace, Trace &foreign, NSString *path, NSString *applePath)
{
    const auto format = MTLPixelFormatRGBA8Unorm;
    auto d = device(trace), other = device(foreign);
    auto queue = [d newCommandQueue];
    auto lib = library(d,path), wrong = library(other,path);
    auto vertex = [lib newFunctionWithName:@"passVertex"];
    auto fragment = [lib newFunctionWithName:@"passFragment"];
    auto t = [d newTextureWithDescriptor:target(format)];
    CHECK(t && vertex && fragment);
    auto apple = applePath ? MTLCreateSystemDefaultDevice() : nil;
    NSError *error = nil;
    auto mac = applePath ? [apple newLibraryWithURL:[NSURL fileURLWithPath:applePath] error:&error] : nil;
    auto v = [mac newFunctionWithName:@"passVertex"];
    auto f = [mac newFunctionWithName:@"passFragment"];
    auto rt = [apple newTextureWithDescriptor:target(format)];
    auto visibility = [apple newBufferWithLength:256 options:MTLResourceStorageModeShared];
    if (applePath) CHECK(apple && mac && !error && v && f && rt && visibility);

    unsigned pipelines = 0, passes = 0;
    unsigned directPipelines = 0, directPasses = 0;
    auto rejectPipeline = [&](NSObject<NSCopying> *p) {
        NSError *problem = nil;
        CHECK(![d newRenderPipelineStateWithDescriptor:p error:&problem]);
        CHECK(problem && [problem.domain isEqual:MTLLibraryErrorDomain] && problem.code == MTLLibraryErrorUnsupported);
        CHECK(![d newRenderPipelineStateWithDescriptor:p error:nullptr]);
        ++directPipelines;
    };
    auto rejectPass = [&](NSObject<NSCopying> *p) {
        auto cmd = [queue commandBuffer];
        CHECK(![cmd renderCommandEncoderWithDescriptor:p]);
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(cmd.status == MTLCommandBufferStatusError && cmd.error && !cmd.submittedFence);
        ++directPasses;
    };
    rejectPipeline(pipeline(format));
    rejectPipeline(pass());
    rejectPipeline([UnrelatedState new]);
    rejectPass(pass());
    rejectPass(pipeline(format));
    rejectPass([UnrelatedState new]);
    auto badPipe = [&](MTLRenderPipelineDescriptor *desc, xMetalFunction *vs, xMetalFunction *fs, int line) {
        NSError *failure = nil;
        auto state = [d newRenderPipelineStateWithDescriptor:desc vertexFunction:vs
                                            fragmentFunction:fs error:&failure];
        if (state || !failure) std::fprintf(stderr, "Unexpected pipeline acceptance at line %d\n",line);
        CHECK(!state && failure && [failure.domain isEqual:MTLLibraryErrorDomain]);
        ++pipelines;
    };
    if (applePath) {
        auto reference = pipeline(format);
        reference.vertexFunction = v;
        reference.fragmentFunction = f;
        auto pipelineState = [apple newRenderPipelineStateWithDescriptor:reference error:&error];
        CHECK(pipelineState && !error);
        colorReference(apple, pipelineState, rt);
        badPipe(reference,vertex,fragment,__LINE__);
        // The system's real functions and texture are valid for their
        // own device. Neither duplicate names nor equal formats authorize
        // their use by an unrelated session.
        rejectPipeline(reference);
        CHECK(reference.vertexFunction == v && reference.fragmentFunction == f);
        reference.fragmentFunction = nil;
        rejectPipeline(reference);
        reference.fragmentFunction = f;
        reference.vertexFunction = nil;
        rejectPipeline(reference);
        auto r = pass();
        r.colorAttachments[0].texture = rt;
        auto macCommand = [[apple newCommandQueue] commandBuffer];
        auto macEncoder = [macCommand renderCommandEncoderWithDescriptor:r];
        CHECK(macEncoder);
        [macEncoder endEncoding];
        rejectPass(r);
        CHECK(r.colorAttachments[0].texture == rt && r.colorAttachments[0].loadAction == MTLLoadActionLoad);
        r.colorAttachments[0].texture = nil;
        r.colorAttachments[7].texture = rt;
        rejectPass(r);
    }
    badPipe(pipeline(format),fragment,vertex,__LINE__);
    badPipe(pipeline(format),[wrong newFunctionWithName:@"passVertex"],fragment,__LINE__);
    badPipe(pipeline(format),vertex,[wrong newFunctionWithName:@"passFragment"],__LINE__);
#define BAD_PIPE(...) do { auto p = pipeline(format); __VA_ARGS__; badPipe(p,vertex,fragment,__LINE__); } while (0)
    if (applePath) {
        BAD_PIPE(p.vertexFunction = v);
        BAD_PIPE(p.fragmentFunction = f);
        BAD_PIPE(p.vertexLinkedFunctions.functions = @[v]);
        BAD_PIPE(p.fragmentLinkedFunctions.privateFunctions = @[f]);
    }
    BAD_PIPE(p.vertexDescriptor = nil);
    BAD_PIPE(p.vertexDescriptor.attributes[0].format = MTLVertexFormatInt);
    BAD_PIPE(p.vertexDescriptor.attributes[1].offset = 20);
    BAD_PIPE(p.vertexDescriptor.attributes[1].bufferIndex = 1);
    BAD_PIPE(p.vertexDescriptor.attributes[30].format = MTLVertexFormatFloat);
    BAD_PIPE(p.vertexDescriptor.attributes[30].offset = 4);
    BAD_PIPE(p.vertexDescriptor.layouts[0].stride = 28);
    BAD_PIPE(p.vertexDescriptor.layouts[0].stepRate = 2);
    BAD_PIPE(p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Uint);
    BAD_PIPE(p.colorAttachments[0].pixelFormat = MTLPixelFormatInvalid);
    BAD_PIPE(p.colorAttachments[0].blendingEnabled = YES; p.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSource1Alpha);
    BAD_PIPE(p.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactor(19));
    BAD_PIPE(p.colorAttachments[0].writeMask = MTLColorWriteMask(31));
    BAD_PIPE(p.colorAttachments[0].alphaBlendOperation = MTLBlendOperation(6));
    BAD_PIPE(p.depthAttachmentPixelFormat = MTLPixelFormatX32_Stencil8);
    BAD_PIPE(p.stencilAttachmentPixelFormat = MTLPixelFormatX32_Stencil8);
    BAD_PIPE(p.alphaToCoverageEnabled = YES);
    BAD_PIPE(p.alphaToOneEnabled = YES);
    BAD_PIPE(p.rasterizationEnabled = NO);
    BAD_PIPE(p.rasterSampleCount = 8);
    BAD_PIPE(p.inputPrimitiveTopology = MTLPrimitiveTopologyClassLine);
    BAD_PIPE(p.maxVertexAmplificationCount = 2);
    BAD_PIPE(p.tessellationFactorScaleEnabled = YES);
    BAD_PIPE(p.maxTessellationFactor = 2);
    BAD_PIPE(p.supportAddingVertexBinaryFunctions = YES);
    BAD_PIPE(p.maxFragmentCallStackDepth = 2);
    if (@available(macOS 15.0, *)) {
        auto disabled = pipeline(format);
        disabled.shaderValidation = MTLShaderValidationDisabled;
        NSError *failure = nil;
        auto state = [d newRenderPipelineStateWithDescriptor:disabled
                                 vertexFunction:vertex fragmentFunction:fragment error:&failure];
        CHECK(state && !failure && disabled.shaderValidation == MTLShaderValidationDisabled);
        BAD_PIPE(p.shaderValidation = MTLShaderValidationEnabled);
    }
#undef BAD_PIPE
    auto badPass = [&](MTLRenderPassDescriptor *desc, xMetalTexture *tex, int line) {
        auto cmd = [queue commandBuffer];
        auto encoder = [cmd renderCommandEncoderWithDescriptor:desc colorTexture:tex];
        if (encoder) std::fprintf(stderr,"Unexpected pass acceptance at line %d\n", line);
        CHECK(!encoder);
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(cmd.status == MTLCommandBufferStatusError && cmd.error && !cmd.submittedFence);
        ++passes;
    };
    auto onlyBlit = target(format);
    onlyBlit.usage = MTLTextureUsageUnknown;
    auto noRender = [d newTextureWithDescriptor:onlyBlit], wrongDevice = [other newTextureWithDescriptor:target(format)];
    CHECK(noRender && wrongDevice);
    badPass(pass(),noRender,__LINE__);
    badPass(pass(),wrongDevice,__LINE__);
#define BAD_PASS(...) do { auto p = pass(); __VA_ARGS__; badPass(p,t,__LINE__); } while (0)
    if (applePath) {
        BAD_PASS(p.colorAttachments[0].texture = rt);
        BAD_PASS(p.colorAttachments[7].texture = rt);
        BAD_PASS(p.colorAttachments[0].resolveTexture = rt);
        BAD_PASS(p.depthAttachment.texture = rt);
        BAD_PASS(p.stencilAttachment.resolveTexture = rt);
        BAD_PASS(p.visibilityResultBuffer = visibility);
        if (apple.counterSets.count) {
            auto desc = [MTLCounterSampleBufferDescriptor new];
            desc.counterSet = apple.counterSets.firstObject;
            desc.storageMode = MTLStorageModeShared;
            desc.sampleCount = 4;
            auto counters = [apple newCounterSampleBufferWithDescriptor:desc error:&error];
            CHECK(counters && !error);
            BAD_PASS(p.sampleBufferAttachments[0].sampleBuffer = counters);
        }
    }
    BAD_PASS(p.colorAttachments[0].level = 1);
    BAD_PASS(p.colorAttachments[0].slice = 1);
    BAD_PASS(p.colorAttachments[0].depthPlane = 1);
    BAD_PASS(p.colorAttachments[7].resolveLevel = 1);
    BAD_PASS(p.colorAttachments[7].resolveSlice = 1);
    BAD_PASS(p.colorAttachments[7].resolveDepthPlane = 1);
    BAD_PASS(p.colorAttachments[0].loadAction = MTLLoadAction(99));
    BAD_PASS(p.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve);
    BAD_PASS(p.colorAttachments[7].loadAction = MTLLoadActionLoad);
    BAD_PASS(p.colorAttachments[0].clearColor = MTLClearColorMake(1,0,0,1));
    BAD_PASS(p.depthAttachment.clearDepth = -0.25);
    BAD_PASS(p.depthAttachment.clearDepth = 1.25);
    BAD_PASS(p.depthAttachment.loadAction = MTLLoadAction(99));
    BAD_PASS(p.stencilAttachment.storeAction = MTLStoreAction(99));
    BAD_PASS(p.depthAttachment.storeAction = MTLStoreActionMultisampleResolve);
    BAD_PASS(p.depthAttachment.depthResolveFilter = MTLMultisampleDepthResolveFilter(99));
    BAD_PASS(p.stencilAttachment.stencilResolveFilter = MTLMultisampleStencilResolveFilterDepthResolvedSample);
    BAD_PASS(p.renderTargetWidth = t.width+1);
    BAD_PASS(p.renderTargetHeight = t.height+1);
    BAD_PASS(p.renderTargetArrayLength = 2);
    BAD_PASS(p.defaultRasterSampleCount = 4);
    BAD_PASS(p.imageblockSampleLength = 4);
    BAD_PASS(p.threadgroupMemoryLength = 256);
    BAD_PASS(p.tileWidth = 16);
    BAD_PASS(p.tileHeight = 16);
    BAD_PASS(MTLSamplePosition xy[2] = {{0.25f,0.75f},{0.75f,0.25f}}; [p setSamplePositions:xy count:2]);
    BAD_PASS(p.sampleBufferAttachments[0].startOfVertexSampleIndex = 0);
    BAD_PASS(p.sampleBufferAttachments[0].endOfVertexSampleIndex = 1);
    BAD_PASS(p.sampleBufferAttachments[0].startOfFragmentSampleIndex = 2);
    BAD_PASS(p.sampleBufferAttachments[0].endOfFragmentSampleIndex = 3);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    BAD_PASS(p.colorAttachments[0].storeActionOptions = MTLStoreActionOptionCustomSamplePositions);
#pragma clang diagnostic pop
    if (@available(macOS 26.0, *)) {
        BAD_PASS(p.visibilityResultType = MTLVisibilityResultTypeAccumulate);
        auto mapping=pass();
        mapping.supportColorAttachmentMapping=YES;
        auto cmd=[queue commandBuffer];
        auto render=[cmd renderCommandEncoderWithDescriptor:mapping colorTexture:t];
        CHECK(render);
        [render setColorAttachmentMap:[MTLLogicalToPhysicalColorAttachmentMap new]];
        [render setColorAttachmentMap:nil];
        [render endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(!cmd.error && !cmd.submittedFence);
    }
#undef BAD_PASS
    for (NSUInteger i = MTLCompareFunctionNever; i < MTLCompareFunctionAlways; ++i) {
        MTLDepthStencilDescriptor *ds = [MTLDepthStencilDescriptor new];
        ds.depthCompareFunction = MTLCompareFunction(i);
        CHECK([d newDepthStencilStateWithDescriptor:ds]);
    }
    for (unsigned i = 0; i < 8; ++i) {
        MTLDepthStencilDescriptor *ds = [MTLDepthStencilDescriptor new];
        auto face = (i & 1) ? ds.frontFaceStencil : ds.backFaceStencil;
        switch (i / 2) {
            case 0: face.stencilCompareFunction = MTLCompareFunctionLess; break;
            case 1: face.stencilFailureOperation = MTLStencilOperationZero; break;
            case 2: face.depthFailureOperation = MTLStencilOperationReplace; break;
            case 3: face.depthStencilPassOperation = MTLStencilOperationInvert; break;
        }
        CHECK([d newDepthStencilStateWithDescriptor:ds]);
    }
    auto write = [MTLDepthStencilDescriptor new];
    write.depthWriteEnabled = YES;
    CHECK([d newDepthStencilStateWithDescriptor:write]);
    write.depthCompareFunction = MTLCompareFunction(9);
    CHECK(![d newDepthStencilStateWithDescriptor:write]);
    CHECK(![d newDepthStencilStateWithDescriptor:(id)[UnrelatedState new]]);
    auto foreignState = [other newDepthStencilStateWithDescriptor:[MTLDepthStencilDescriptor new]];
    CHECK(foreignState && foreignState.device == other);
    // Invalidating a later pass also discards a fully recorded earlier draw.
    for (unsigned i = 0; i < 4; ++i) @autoreleasepool {
        auto cmd = [queue commandBuffer];
        auto state = [d newRenderPipelineStateWithDescriptor:pipeline(format) vertexFunction:vertex
                                        fragmentFunction:fragment error:&error];
        auto enc = [cmd renderCommandEncoderWithDescriptor:pass() colorTexture:t];
        auto vb = [d newBufferWithLength:96 options:MTLResourceStorageModeShared];
        CHECK(enc && vb && state && !error);
        [enc setRenderPipelineState:state];
        [enc setVertexBuffer:vb offset:0 atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc endEncoding];
        auto late = pass();
        if (!i) {
            late.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
            CHECK(![cmd renderCommandEncoderWithDescriptor:late colorTexture:t]);
        } else if (i == 1) {
            late.colorAttachments[0].texture = rt;
            CHECK(![cmd renderCommandEncoderWithDescriptor:late]);
        } else {
            auto invalid = [cmd renderCommandEncoderWithDescriptor:late colorTexture:t];
            CHECK(invalid);
            if (i == 2) [invalid setDepthStencilState:foreignState];
            else [invalid setDepthStencilState:(id)[UnrelatedState new]];
            [invalid setDepthStencilState:nil];
            [invalid endEncoding];
        }
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(cmd.status == MTLCommandBufferStatusError && cmd.error && !cmd.submittedFence);
    }
    CHECK(directPipelines == (applePath ? 6u : 3u) && directPasses == (applePath ? 5u : 3u));
    std::printf("PASS standard selectors rejected %u pipelines and %u passes, four late errors, no submissions\n",
                directPipelines, directPasses);
    CHECK(!trace.events.submissions && !foreign.events.submissions && trace.images.empty());
    std::printf("PASS %u pipeline and %u pass rejections, no submissions%s\n",
                pipelines, passes, applePath ? " (including real Apple resources)" : "");
}
void depth16Pipelines(NSString *path)
{
    Trace trace;
    @autoreleasepool {
    auto d = device(trace);
    auto lib = library(d, path);
    auto vertex = [lib newFunctionWithName:@"passVertex"];
    auto fragment = [lib newFunctionWithName:@"passFragment"];
    CHECK(vertex && fragment);
    for (NSUInteger samples : {1ul, 2ul, 4ul})
    for (bool stencil : {false, true}) @autoreleasepool {
        auto p = pipeline(MTLPixelFormatBGRA8Unorm);
        p.depthAttachmentPixelFormat = MTLPixelFormatDepth16Unorm;
        p.stencilAttachmentPixelFormat = stencil ? MTLPixelFormatStencil8 : MTLPixelFormatInvalid;
        p.rasterSampleCount = samples;
        NSError *error = nil;
        auto state = [d newRenderPipelineStateWithDescriptor:p vertexFunction:vertex
                                            fragmentFunction:fragment error:&error];
        if (error) std::fprintf(stderr, "%s\n", error.description.UTF8String);
        CHECK(state && !error && state.depthAttachmentPixelFormat == MTLPixelFormatDepth16Unorm &&
              state.stencilAttachmentPixelFormat == p.stencilAttachmentPixelFormat &&
              state.rasterSampleCount == samples);
        auto local = [xMetalRenderPipelineDescriptor new];
        local.vertexDescriptor = p.vertexDescriptor;
        local.vertexFunction = vertex;
        local.fragmentFunction = fragment;
        local.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
        local.depthAttachmentPixelFormat = MTLPixelFormatDepth16Unorm;
        local.stencilAttachmentPixelFormat = p.stencilAttachmentPixelFormat;
        local.rasterSampleCount = samples;
        auto nativeState = [d newRenderPipelineStateWithDescriptor:local error:&error];
        CHECK(nativeState && !error && nativeState.depthAttachmentPixelFormat == MTLPixelFormatDepth16Unorm &&
              nativeState.rasterSampleCount == samples);
    }
    }
    CHECK(!trace.events.submissions);
    std::puts("PASS Depth16Unorm 1x/2x/4x SDK and native render pipeline creation");
}
void depth32Stencil8Pipelines(NSString *path)
{
    Trace trace;
    @autoreleasepool {
    auto d = device(trace);
    auto lib = library(d, path);
    auto vertex = [lib newFunctionWithName:@"passVertex"];
    auto fragment = [lib newFunctionWithName:@"passFragment"];
    CHECK(vertex && fragment);
    for (NSUInteger samples : {1ul, 2ul, 4ul})
    for (unsigned mode = 0; mode < 3; ++mode) @autoreleasepool {
        const auto depthFmt = mode == 1 ? MTLPixelFormatInvalid : MTLPixelFormatDepth32Float_Stencil8;
        const auto stencilFmt = mode == 0 ? MTLPixelFormatInvalid : MTLPixelFormatDepth32Float_Stencil8;
        auto p = pipeline(MTLPixelFormatBGRA8Unorm);
        p.depthAttachmentPixelFormat = depthFmt;
        p.stencilAttachmentPixelFormat = stencilFmt;
        p.rasterSampleCount = samples;
        NSError *error = nil;
        auto state = [d newRenderPipelineStateWithDescriptor:p vertexFunction:vertex
                                            fragmentFunction:fragment error:&error];
        if (error) std::fprintf(stderr, "%s\n", error.description.UTF8String);
        CHECK(state && !error && state.depthAttachmentPixelFormat == depthFmt &&
              state.stencilAttachmentPixelFormat == stencilFmt && state.rasterSampleCount == samples);
        auto local = [xMetalRenderPipelineDescriptor new];
        local.vertexDescriptor = p.vertexDescriptor;
        local.vertexFunction = vertex;
        local.fragmentFunction = fragment;
        local.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
        local.depthAttachmentPixelFormat = depthFmt;
        local.stencilAttachmentPixelFormat = stencilFmt;
        local.rasterSampleCount = samples;
        auto nativeState = [d newRenderPipelineStateWithDescriptor:local error:&error];
        CHECK(nativeState && !error && nativeState.depthAttachmentPixelFormat == depthFmt &&
              nativeState.stencilAttachmentPixelFormat == stencilFmt && nativeState.rasterSampleCount == samples);
    }
    }
    CHECK(!trace.events.submissions);
    std::puts("PASS Depth32Float_Stencil8 1x/2x/4x depth-only, stencil-only and combined pipelines");
}
void nullFragmentStencilPipeline(NSString *path)
{
    auto channel = std::make_unique<TimelineChannel>();
    auto *wire = channel.get();
    wire->allow(4);
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(channel), session));
    auto d = [[xMetalDevice alloc] initWithSession:std::move(session)];
    auto q = [d newCommandQueue];
    auto lib = library(d, path);
    auto vertex = [lib newFunctionWithName:@"passVertex"];
    xMetalFunction *noFragment = nil;
    CHECK(vertex);

    auto p = pipeline(MTLPixelFormatRGBA16Float);
    p.colorAttachments[0].writeMask = MTLColorWriteMask(0x3);
    p.colorAttachments[0].blendingEnabled = YES;
    p.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    p.stencilAttachmentPixelFormat = MTLPixelFormatStencil8;
    p.rasterizationEnabled = YES;
    NSError *error = nil;
    auto state = [d newRenderPipelineStateWithDescriptor:p vertexFunction:vertex
                                        fragmentFunction:noFragment error:&error];
    if (error) std::fprintf(stderr, "%s\n", error.description.UTF8String);
    CHECK(state && !error && state.device == d &&
          state.colorPixelFormat == MTLPixelFormatRGBA16Float &&
          state.stencilAttachmentPixelFormat == MTLPixelFormatStencil8);
    const auto blend = state.blend;
    CHECK(!blend.coverage && !blend.alphaOne &&
          blend.targets[0].mask == 0 && !blend.targets[0].enabled);
    CHECK(state.fragment && state.fragment->interpolated().emptyFragment);

    auto multi = pipeline(MTLPixelFormatRGBA16Float);
    multi.colorAttachments[0].writeMask = MTLColorWriteMask(0x3);
    multi.colorAttachments[0].blendingEnabled = YES;
    multi.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA16Float;
    multi.colorAttachments[1].writeMask = MTLColorWriteMaskAll;
    multi.colorAttachments[1].blendingEnabled = YES;
    multi.stencilAttachmentPixelFormat = MTLPixelFormatStencil8;
    multi.rasterizationEnabled = YES;
    auto multiState = [d newRenderPipelineStateWithDescriptor:multi vertexFunction:vertex
                                             fragmentFunction:noFragment error:&error];
    if (error) std::fprintf(stderr, "%s\n", error.description.UTF8String);
    CHECK(multiState && !error && multiState.fragment == state.fragment);
    const auto multiBlend = multiState.blend;
    CHECK(!multiBlend.coverage && !multiBlend.alphaOne &&
          multiBlend.targets[0].mask == 0 && !multiBlend.targets[0].enabled &&
          multiBlend.targets[1].mask == 0 && !multiBlend.targets[1].enabled);

    auto noDS = pipeline(MTLPixelFormatRGBA16Float);
    CHECK(![d newRenderPipelineStateWithDescriptor:noDS vertexFunction:vertex
                                  fragmentFunction:noFragment error:&error] && error);
    auto noRaster = pipeline(MTLPixelFormatRGBA16Float);
    noRaster.stencilAttachmentPixelFormat = MTLPixelFormatStencil8;
    noRaster.rasterizationEnabled = NO;
    CHECK(![d newRenderPipelineStateWithDescriptor:noRaster vertexFunction:vertex
                                  fragmentFunction:noFragment error:&error] && error);

    auto colorTex = [d newTextureWithDescriptor:target(MTLPixelFormatRGBA16Float)];
    auto stencilDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatStencil8
                                                                          width:65 height:13 mipmapped:NO];
    stencilDesc.storageMode = MTLStorageModePrivate;
    stencilDesc.usage = MTLTextureUsageRenderTarget;
    stencilDesc.allowGPUOptimizedContents = YES;
    auto stencilTex = [d newTextureWithDescriptor:stencilDesc];
    auto vb = [d newBufferWithLength:96 options:0];
    auto ds = [MTLDepthStencilDescriptor new];
    ds.frontFaceStencil.stencilCompareFunction = MTLCompareFunctionAlways;
    ds.frontFaceStencil.depthStencilPassOperation = MTLStencilOperationReplace;
    ds.frontFaceStencil.writeMask = 0xff;
    auto dsState = [d newDepthStencilStateWithDescriptor:ds];
    CHECK(colorTex && stencilTex && vb && dsState);

    wire->inspect = [](HostChannel &h, const NativeAdrenoAbiSubmitBuffer &ib) {
        const auto root = reinterpret_cast<const uint32_t *>(h.translate(ib.iova, ib.bytes, 1));
        unsigned draws = 0;
        CHECK(ib2_test::walk(root, ib.bytes / 4, [&](size_t, bool reg, uint32_t key, const uint32_t *v, uint32_t n) {
            if (reg || key != 0x3f) return true;
            CHECK(n == 3);
            const auto body = reinterpret_cast<const uint32_t *>(h.translate(ib2_test::address(v), 4 * v[2], 1));
            return ib2_test::walk(body, v[2], [&](size_t, bool r, uint32_t k, const uint32_t *, uint32_t) {
                if (!r && k == 0x38) ++draws;
                return true;
            });
        }));
        CHECK(draws >= 1);
    };

    auto native = [xMetalRenderPassDescriptor new];
    native.colorTexture = colorTex;
    native.loadAction = MTLLoadActionLoad;
    native.storeAction = MTLStoreActionStore;
    native.stencilTexture = stencilTex;
    native.stencilLoadAction = MTLLoadActionClear;
    native.stencilStoreAction = MTLStoreActionStore;
    native.clearStencil = 0;
    auto cmd = [q commandBuffer];
    auto enc = [cmd renderCommandEncoderWithDescriptor:native];
    CHECK(enc);
    [enc setRenderPipelineState:state];
    [enc setDepthStencilState:dsState];
    [enc setStencilReferenceValue:1];
    [enc setVertexBuffer:vb offset:0 atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
    CHECK(wire->snapshot().waits == 1);
    std::puts("PASS null-FS stencil-only pipeline creation, zeroed color mask, caching and render encoding");
}

void wave3ADescriptorChecks(NSString *path)
{
    NSString *fixturePath = [[path stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"wave3-render-descriptors.metallib"];
    NSData *fixture = [NSData dataWithContentsOfFile:fixturePath];
    if (!fixture) {
        std::puts("SKIP wave3-render-descriptors.metallib subtests (optional fixture unavailable)");
        return;
    }

    Trace trace;
    @autoreleasepool {
        auto d = device(trace);
        auto matLib = library(d, path);
        auto matVS = [matLib newFunctionWithName:@"passVertex"];
        auto matFS = [matLib newFunctionWithName:@"passFragment"];
        CHECK(matVS && matFS);

        auto blob = dispatch_data_create(fixture.bytes, fixture.length, nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        NSError *error = nil;
        auto lib = [d newLibraryWithData:blob error:&error];
        CHECK(lib && !error);
        auto quadVS = [lib newFunctionWithName:@"quadVS"];
        auto half2FS = [lib newFunctionWithName:@"half2OutFS"];
        auto dualFS = [lib newFunctionWithName:@"dualOutFS"];
        auto groupFS = [lib newFunctionWithName:@"groupLinkedFS"];
        CHECK(quadVS && half2FS && dualFS && groupFS);

        // 1. writeMask auto-clamping: half2 FS (mask=3) with writeMask=All clamps to 0x3;
        //    unreferenced color attachment slot 7 clamps to 0x0.
        {
            auto pd = [MTLRenderPipelineDescriptor new];
            pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            pd.colorAttachments[0].writeMask = MTLColorWriteMaskAll;
            auto pso = [d newRenderPipelineStateWithDescriptor:pd vertexFunction:quadVS
                                              fragmentFunction:half2FS error:&error];
            if (!pso) std::fprintf(stderr, "writeMask half2 err: %s\n", error.description.UTF8String);
            CHECK(pso && !error && pso.blend.targets[0].mask == 3u);

            auto pd2 = pipeline(MTLPixelFormatRGBA8Unorm);
            pd2.colorAttachments[7].pixelFormat = MTLPixelFormatRGBA8Unorm;
            pd2.colorAttachments[7].writeMask = MTLColorWriteMaskAll;
            auto pso2 = [d newRenderPipelineStateWithDescriptor:pd2 vertexFunction:matVS
                                               fragmentFunction:matFS error:&error];
            if (!pso2) std::fprintf(stderr, "writeMask extra slot err: %s\n", error.description.UTF8String);
            CHECK(pso2 && !error && pso2.blend.targets[0].mask == 15u && pso2.blend.targets[1].mask == 0u);
        }

        // 2. Inactive color attachment residual blend state ignored + buffer mutability accepted.
        {
            auto pd = pipeline(MTLPixelFormatRGBA8Unorm);
            pd.colorAttachments[7].pixelFormat = MTLPixelFormatInvalid;
            pd.colorAttachments[7].blendingEnabled = YES;
            pd.colorAttachments[7].writeMask = MTLColorWriteMaskNone;
            pd.colorAttachments[7].rgbBlendOperation = MTLBlendOperationSubtract;
            pd.colorAttachments[7].alphaBlendOperation = MTLBlendOperationReverseSubtract;
            pd.colorAttachments[7].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
            pd.vertexBuffers[0].mutability = MTLMutabilityImmutable;
            pd.vertexBuffers[30].mutability = MTLMutabilityMutable;
            pd.fragmentBuffers[0].mutability = MTLMutabilityImmutable;
            auto pso = [d newRenderPipelineStateWithDescriptor:pd vertexFunction:matVS
                                              fragmentFunction:matFS error:&error];
            if (!pso) std::fprintf(stderr, "inactive/mutability err: %s\n", error.description.UTF8String);
            CHECK(pso && !error);
        }

        // 3. Depth-only SDK pipeline (packed == 0, nil fragment).
        {
            auto pd = [MTLRenderPipelineDescriptor new];
            pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
            xMetalFunction *noFS = nil;
            auto pso = [d newRenderPipelineStateWithDescriptor:pd vertexFunction:quadVS
                                              fragmentFunction:noFS error:&error];
            if (!pso) std::fprintf(stderr, "depth-only sdk pipe err: %s\n", error.description.UTF8String);
            CHECK(pso && !error && pso.colorPixelFormat == MTLPixelFormatInvalid &&
                  pso.depthAttachmentPixelFormat == MTLPixelFormatDepth32Float);
        }

        // 4. Dual-source blending (SRC1) SDK pipeline acceptance & MRT>1 rejection.
        {
            auto pd = [MTLRenderPipelineDescriptor new];
            pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            pd.colorAttachments[0].blendingEnabled = YES;
            pd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne;
            pd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSource1Color;
            pd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorSource1Alpha;
            pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSource1Alpha;
            auto pso = [d newRenderPipelineStateWithDescriptor:pd vertexFunction:quadVS
                                              fragmentFunction:dualFS error:&error];
            if (!pso) std::fprintf(stderr, "dual-source sdk pipe err: %s\n", error.description.UTF8String);
            CHECK(pso && !error && pso.blend.dualSource());

            pd.colorAttachments[1].pixelFormat = MTLPixelFormatBGRA8Unorm;
            CHECK(![d newRenderPipelineStateWithDescriptor:pd vertexFunction:quadVS
                                          fragmentFunction:dualFS error:&error] && error);
        }

        // 5. linkedFunctions.groups parsing, export handle & deduplication.
        {
            auto fd = [MTLFunctionDescriptor functionDescriptor];
            fd.name = @"groupScale";
            fd.specializedName = @"groupScaleRef";
            auto vis = [lib newFunctionWithDescriptor:fd error:&error];
            CHECK(vis && !error && vis.functionType == MTLFunctionTypeVisible);

            // 5a. Only in groups.
            auto pd = [MTLRenderPipelineDescriptor new];
            pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            auto links = [MTLLinkedFunctions new];
            links.groups = @{@"math": @[(id<MTLFunction>)vis]};
            pd.fragmentLinkedFunctions = links;
            auto psoA = [d newRenderPipelineStateWithDescriptor:pd vertexFunction:quadVS
                                               fragmentFunction:groupFS error:&error];
            if (!psoA) std::fprintf(stderr, "linked groups err: %s\n", error.description.UTF8String);
            CHECK(psoA && !error);
            CHECK([psoA functionHandleWithName:@"groupScaleRef" stage:MTLRenderStageFragment] != nil);

            // 5b. Deduplicated across functions + groups.
            links.functions = @[(id<MTLFunction>)vis];
            pd.fragmentLinkedFunctions = links;
            auto psoB = [d newRenderPipelineStateWithDescriptor:pd vertexFunction:quadVS
                                               fragmentFunction:groupFS error:&error];
            CHECK(psoB && !error && [psoB functionHandleWithName:@"groupScaleRef" stage:MTLRenderStageFragment] != nil);

            // 5c. Empty group array falls back cleanly on non-linked FS.
            auto emptyLinks = [MTLLinkedFunctions new];
            emptyLinks.groups = @{@"empty": @[]};
            pd.fragmentLinkedFunctions = emptyLinks;
            auto psoC = [d newRenderPipelineStateWithDescriptor:pd vertexFunction:quadVS
                                               fragmentFunction:half2FS error:&error];
            CHECK(psoC && !error);

            // 5d. Non-visible function in groups rejected.
            auto badLinks = [MTLLinkedFunctions new];
            badLinks.groups = @{@"bad": @[(id<MTLFunction>)half2FS]};
            pd.fragmentLinkedFunctions = badLinks;
            CHECK(![d newRenderPipelineStateWithDescriptor:pd vertexFunction:quadVS
                                          fragmentFunction:groupFS error:&error] && error);
        }

        // 6. Full-featured sampler descriptor acceptance & invalid enum rejection.
        {
            auto s1 = [MTLSamplerDescriptor new];
            s1.normalizedCoordinates = NO;
            s1.sAddressMode = MTLSamplerAddressModeClampToZero;
            s1.tAddressMode = MTLSamplerAddressModeClampToZero;
            s1.borderColor = MTLSamplerBorderColorOpaqueWhite;
            CHECK([d newSamplerStateWithDescriptor:s1] != nil);

            auto s2 = [MTLSamplerDescriptor new];
            s2.normalizedCoordinates = NO;
            s2.sAddressMode = MTLSamplerAddressModeRepeat;
            s2.tAddressMode = MTLSamplerAddressModeMirrorRepeat;
            s2.borderColor = MTLSamplerBorderColorOpaqueBlack;
            CHECK([d newSamplerStateWithDescriptor:s2] != nil);

            auto s3 = [MTLSamplerDescriptor new];
            s3.normalizedCoordinates = YES;
            s3.compareFunction = MTLCompareFunctionLessEqual;
            if (@available(macOS 26.0, iOS 26.0, *))
                s3.reductionMode = MTLSamplerReductionModeMaximum;
            CHECK([d newSamplerStateWithDescriptor:s3] != nil);

            auto bad = [MTLSamplerDescriptor new];
            bad.sAddressMode = MTLSamplerAddressModeMirrorClampToEdge;
            CHECK([d newSamplerStateWithDescriptor:bad] == nil);
            auto badAniso = [MTLSamplerDescriptor new];
            badAniso.maxAnisotropy = 32;
            CHECK([d newSamplerStateWithDescriptor:badAniso] == nil);
        }
    }
    CHECK(!trace.events.submissions);
    std::puts("PASS Wave-3A writeMask clamping, inactive attachment ignore, mutability, depth-only, SRC1, linkedFunctions.groups, full sampler");
}
} // namespace

int main(int argc, char **argv)
{
    if (argc != 2 && argc != 3) return 2;
    static Trace valid, invalid, foreign, retained;
    @autoreleasepool {
        auto path = [NSString stringWithUTF8String:argv[1]];
        snapshotLifetime(retained,path);
        record(valid,path);
        imageblockResolveReservation(path);
        visibilityResults(path);
        constrainedPass(path);
        negativeViewportOrigins(path);
        clippedTargets(path);
        depth16Pipelines(path);
        depth32Stencil8Pipelines(path);
        nullFragmentStencilPipeline(path);
        wave3ADescriptorChecks(path);
        reject(invalid,foreign,path,argc == 3 ? [NSString stringWithUTF8String:argv[2]] : nil);
    }
    std::puts("PASS 4 SDK and 2 native recordings, byte-identical VS, FS and IB per format");
    std::puts("Host submission transport only. No A840 execution or pixel result.");
}
