// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalRender.h"
#import "../RecordedWork.hpp"
#import "../System/LibraryStorage.hpp"
#include "../NativePrograms.hpp"
#include "../NativeTransformed.hpp"
#include "HostChannel.hpp"
#include "A840Context.hpp"
#include <xMetal/tests/A8xxRenderOracle.hpp>
#include "xMetalAir2Nir.hpp"
#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <thread>
#include <unistd.h>

using namespace xmetal::air;
using namespace xmetal::driver;
using namespace xmetal::driver::test;

@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalRenderPipelineState (Testing)
- (BOOL)pinPrograms:(BorrowedResources::Programs &)programs;
- (LiveProgram)controlVariant:(const CapturedData (&)[31])bytes;
@end

struct Snapshot final : InlineData {
    uint32_t words[2];
    Snapshot(uint32_t a, uint32_t b, size_t n = 8) :
        InlineData(reinterpret_cast<const uint8_t *>(words), n), words{a, b} {}
};

static bool equalISA(const xMetalBinary &a, const xMetalBinary &b)
{
    return a.code_bytes && a.code_bytes == b.code_bytes && !std::memcmp(a.code, b.code, a.code_bytes);
}

static xMetalRenderPipelineState *pipeline(xMetalLibrary *lib, NSString *name, bool blend = false,
                                          NSUInteger stride = 32)
{
    auto pd = [xMetalRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"panel"];
    pd.fragmentFunction = [lib newFunctionWithName:name];
    pd.colorPixelFormat = MTLPixelFormatRGBA8Unorm;
    auto vd = [MTLVertexDescriptor vertexDescriptor];
    vd.attributes[0].format = vd.attributes[1].format = MTLVertexFormatFloat4;
    vd.attributes[1].offset = 16;
    vd.layouts[0].stride = stride;
    pd.vertexDescriptor = vd;
    NSError *failure = nil;
    xMetalRenderPipelineState *pso;
    if (blend) {
        auto sdk = [MTLRenderPipelineDescriptor new];
        sdk.vertexDescriptor = vd;
        auto c = sdk.colorAttachments[0];
        c.pixelFormat = pd.colorPixelFormat;
        c.blendingEnabled = YES;
        c.destinationRGBBlendFactor = c.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        pso = [lib.device newRenderPipelineStateWithDescriptor:sdk vertexFunction:pd.vertexFunction
                                         fragmentFunction:pd.fragmentFunction error:&failure];
    } else pso = [lib.device newRenderPipelineStateWithDescriptor:pd error:&failure];
    if (failure) std::fprintf(stderr,"%s\n",failure.description.UTF8String);
    CHECK(pso && !failure);
    return pso;
}

static LiveProgram fragment(xMetalRenderPipelineState *pso)
{
    BorrowedResources::Programs live;
    CHECK([pso pinPrograms:live] && live.size() == 2 && live[0]->directGraphics && live[1]->directGraphics);
    return live[1];
}

static LiveProgram awaitVariant(xMetalRenderPipelineState *pso, const CapturedData (&bytes)[31])
{
    using namespace std::chrono;
    const auto deadline = steady_clock::now() + seconds(5);
    LiveProgram hits[8];
    auto results = hits;
    auto snapshots = &bytes;
    auto request = ^(size_t i) {
        @autoreleasepool { results[i] = [pso controlVariant:*snapshots]; }
    };
    auto queue = dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0);
    dispatch_apply(std::size(hits), queue, request);
    LiveProgram variant;
    while (!(variant = [pso controlVariant:bytes]) && steady_clock::now() < deadline)
        std::this_thread::sleep_for(milliseconds(1));
    CHECK(variant && variant->primary && variant->directGraphics);
    for (auto &hit : hits) CHECK(!hit || hit == variant);
    dispatch_apply(std::size(hits), queue, request);
    for (auto &hit : hits) CHECK(hit == variant);
    return variant;
}

constexpr uint32_t gain = 0x3f845ab1, bias = 0x3d935aef;

struct Inspect final : Channel {
    HostChannel host;
    const xmetal::air::Shader *expected = nullptr;
    std::vector<LiveProgram> sequence;
    bool rebound = false;
    unsigned expectSplits = 0;
    uint64_t source[2]{};
    xmetal::a8xx::ImageView image{};
    explicit Inspect(Events &events) : host(events) { host.allowBatch = true; }
    void verifyImages()
    {
        const bool blend = image.pixels != 0;
        CHECK(host.batch.buffer_count == 1u + blend);
        const auto &ib = host.batch.buffers[blend];
        auto *root = reinterpret_cast<const uint32_t *>(host.translate(ib.iova,ib.bytes,1));
        if (blend) {
            constexpr auto prefix = sm8850gpu::context::commonWords;
            auto &first = host.batch.buffers[0];
            auto *p = reinterpret_cast<const uint32_t *>(host.translate(first.iova,first.bytes,1));
            a8xx_test::PassTrace trace{};
            CHECK(first.bytes > prefix*4 && trace.decode(p+prefix,first.bytes/4-prefix));
            CHECK(trace.jumps && trace.stores == trace.compressed && trace.stores && !trace.loads);
            CHECK(trace.transfers.back().base == image.pixels);
            const uint32_t invalidate[]{sm8850gpu::pkt7(0x46,1),0x21,
                sm8850gpu::pkt7(0x46,1),0x20,sm8850gpu::pkt7(0x46,1),0x19,
                sm8850gpu::pkt7(0x46,1),0x18,sm8850gpu::pkt7(0x46,1),0x28,
                sm8850gpu::pkt7(0x46,1),0x33,sm8850gpu::cpWaitForIdle};
            CHECK(ib.bytes > prefix*4 && std::search(root,root+prefix,std::begin(invalidate),
                                                      std::end(invalidate)) != root+prefix);
        }
        auto va = [](const uint32_t *p) { return p[0] | uint64_t(p[1]) << 32; };
        CHECK(ib.bytes > 40);
        auto *jump = root + ib.bytes/4 - 9;
        CHECK(jump[0] == 0x70bf8003 && jump[3]);
        auto *p = reinterpret_cast<const uint32_t *>(host.translate(va(jump+1),4ull*jump[3],1));
        auto *end = p + jump[3];
        // The driver can skip redundant SP register writes within one IB2.
        // Recheck the effective state, including the shader bytes, at every draw.
        uint64_t previous = 0, shader = 0, texture = 0, sampler = 0;
        uint32_t counts = UINT32_MAX, size = UINT32_MAX;
        bool blended = false;
        for (const auto &program : sequence) {
            const auto &f = program->primary->binary();
            const auto &layout = program->primary->interpolated();
            const auto slots = layout.sampleCount();
            uint64_t vertices = 0;
            unsigned loads = 0;
            for (;;) {
                CHECK(p < end);
                const auto h = *p++, type = h>>28, n = h & (type == 4 ? 127 : 16383);
                CHECK((type == 4 || type == 7) && end-p >= n);
                if (type == 4) {
                    switch ((h>>8)&0x3ffff) {
                    case 0xa010: CHECK(n == 4 && p[3] == 32); vertices = va(p); break;
                    case 0xa982: CHECK(n == 3); shader = va(p+1); break;
                    case 0xab04: CHECK(n == 1); counts = p[0]; break;
                    case 0xa9a7: CHECK(n == 1); size = p[0]; break;
                    case 0xa9e0: CHECK(n == 2); sampler = va(p); break;
                    case 0xa9e4: CHECK(n == 2); texture = va(p); break;
                    case 0xa989: CHECK(n == 1); blended = p[0]&1; break;
                    }
                } else if (((h>>16)&127) == 0x34 && n == 3 && ((p[0]>>18)&15) == 4) {
                    const unsigned side = (p[0]>>14)&1;
                    CHECK((p[0]>>22) == slots && va(p+1) == (side ? texture : sampler));
                    loads |= 1u << side;
                } else if (((h>>16)&127) == 0x38) {
                    CHECK(n == 3 && p[2] == 3);
                    p += n;
                    break;
                }
                p += n;
            }
            bool code = false;
            for (auto &[id,b] : host.bos) if (id && b.va == shader)
                code = !b.leased && b.permissions == 1 && f.code_bytes <= b.bytes &&
                       !std::memcmp(b.data,f.code,f.code_bytes);
            CHECK(code && counts == (0x100 | slots<<9 | slots<<17) && size == slots && blended == blend);
            CHECK(loads == 3 && texture && sampler == texture+64*slots);
            CHECK(vertices && (!previous || (previous != vertices) == rebound));
            const auto *vbo = reinterpret_cast<const float *>(host.translate(vertices,96,1));
            CHECK(vbo[0] == (rebound && previous ? 0.5f : -1.0f));
            previous = vertices;
            auto *table = reinterpret_cast<const uint32_t *>(host.translate(texture,80*slots,1));
            for (unsigned j=0; j<slots; ++j) {
                const auto t = layout.sample(j).textureIndex-3;
                CHECK(t < 2 && table[16*slots+4*j]);
                if (blend && !t) CHECK(!std::memcmp(table+16*j,image.sampled.data(),64));
                else CHECK(table[16*j] == uint32_t(source[t]));
            }
        }
        CHECK(p == end);
        sequence.clear();
    }
    IOReturn map(uint32_t t, void **a, uint64_t *n) override { return host.map(t, a, n); }
    IOReturn unmap(uint32_t t, void *a) override { return host.unmap(t, a); }
    IOReturn close() override { return host.close(); }
    IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t size) override
    {
        if (method != NativeAdrenoMethodWaitFence) return host.call(method, in, n, out, size);
        NativeAdrenoAbiWaitFence wait{};
        CHECK(in && n == sizeof(wait) && !size && !out && host.busy &&
              (expected || !sequence.empty() || expectSplits));
        std::memcpy(&wait, in, n);
        CHECK(wait.fence == host.events.submissions);
        if (expectSplits) {
            CHECK(host.batch.buffer_count == 1);
            --expectSplits;
            ++host.events.waits;
            host.busy = false;
            return kIOReturnSuccess;
        }
        if (!sequence.empty()) {
            verifyImages();
            ++host.events.waits;
            host.busy = false;
            return kIOReturnSuccess;
        }
        CHECK(host.batch.buffer_count == 1);
        const auto &bin = expected->binary();
        auto &fs = host.program(host.ib, 0xa982);
        CHECK(bin.code_bytes && bin.code_bytes <= fs.bytes && !std::memcmp(fs.data, bin.code, bin.code_bytes));
        auto words = static_cast<const uint32_t *>(host.bo(host.ib.handle).data);
        const auto &slots = expected->interpolated().buffers;
        for (unsigned index : {7u, 19u}) {
            const bool live = std::any_of(slots.begin(), slots.end(), [&](auto &u){ return u.index == index; });
            CHECK(std::count(words, words + host.ib.bytes/4, index == 7 ? gain : bias) == int(live));
        }
        expected = nullptr;
        ++host.events.waits;
        host.busy = false;
        return kIOReturnSuccess;
    }
};

static void draw(Inspect &capture, xMetalRenderPipelineState *state, const LiveProgram &program,
                 uint32_t enable, uint32_t mode, bool liveBuffer = false)
{
    @autoreleasepool {
        auto device = state.device;
        auto queue = [device newCommandQueue];
        auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                    width:64 height:32 mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageRenderTarget;
        auto pass = [xMetalRenderPassDescriptor new];
        pass.colorTexture = [device newTextureWithDescriptor:td];
        pass.loadAction = MTLLoadActionLoad;
        pass.storeAction = MTLStoreActionStore;
        auto command = [queue commandBuffer];
        auto enc = [command renderCommandEncoderWithDescriptor:pass];
        CHECK(enc);
        float vertices[3][8] = {{-1,-1,0,1,1,0,0,1}, {1,-1,0,1,0,1,0,1}, {0,1,0,1,0,0,1,1}};
        float matrix[16] = {1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1};
        [enc setRenderPipelineState:state];
        [enc setVertexBytes:vertices length:sizeof(vertices) atIndex:0];
        [enc setVertexBytes:matrix length:sizeof(matrix) atIndex:2];
        uint32_t config[] = {gain,mode};
        [enc setFragmentBytes:config length:sizeof(config) atIndex:7];
        [enc setFragmentBytes:&bias length:sizeof(bias) atIndex:19];
        [enc setFragmentBytes:&enable length:sizeof(enable) atIndex:30];
        auto buffer = liveBuffer ? [device newBufferWithLength:sizeof(config) options:0] : nil;
        if (liveBuffer) {
            CHECK(buffer);
            [enc setFragmentBuffer:buffer offset:0 atIndex:7];
        }
        std::memset(config, 0, sizeof(config));
        enable ^= 1;
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc endEncoding];
        if (buffer) {
            const uint32_t latest[] = {gain, mode ^ 1};
            std::memcpy(buffer.contents, latest, sizeof(latest));
        }
        capture.expected = program->primary.get();
        [command commit];
        [command waitUntilCompleted];
        if (command.error) std::fprintf(stderr, "%s\n", command.error.description.UTF8String);
        CHECK(!capture.expected && command.status == MTLCommandBufferStatusCompleted && command.submittedFence);
    }
}

static void imageKeys(Inspect &capture, xMetalLibrary *lib)
{
    auto device = lib.device;
    auto queue = [device newCommandQueue];
    auto state = pipeline(lib,@"selectImage");
    auto generic = fragment(state);
    CHECK(generic->primary->interpolated().sampleCount() == 2);
    auto sampler = [device newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
    auto mode = [device newBufferWithLength:4 options:0];
    CHECK(mode && mode.contents);
    uint32_t zero = 0;
    std::memcpy(mode.contents,&zero,4);
    auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                width:256 height:128 mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageRenderTarget;
    auto target = [device newTextureWithDescriptor:td];
    td.usage = MTLTextureUsageShaderRead;
    auto a = [device newTextureWithDescriptor:td];
    capture.source[0] = capture.host.bo(capture.host.events.allocations).va;
    auto b = [device newTextureWithDescriptor:td];
    capture.source[1] = capture.host.bo(capture.host.events.allocations).va;
    CHECK(a && b && sampler && target);
    auto encode = [&](xMetalCommandBuffer *cmd, xMetalRenderPipelineState *pso,
                      xMetalTexture *dst, xMetalTexture *src, std::initializer_list<unsigned> keys,
                      unsigned scissor = 256, NSUInteger rebind = 0, xMetalRenderPipelineState *next = nil) {
        auto pass = [xMetalRenderPassDescriptor new];
        pass.colorTexture = dst;
        pass.loadAction = dst == target ? MTLLoadActionLoad : MTLLoadActionClear;
        pass.storeAction = MTLStoreActionStore;
        auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
        CHECK(enc);
        float vertices[4][8] = {{-1,-1,0,1,1,0,0,1},{1,-1,0,1,0,1,0,1},{0,1,0,1,0,0,1,1}};
        const float matrix[16] = {1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1};
        [enc setRenderPipelineState:pso];
        [enc setVertexBytes:vertices length:3*sizeof(vertices[0]) atIndex:0];
        [enc setVertexBytes:matrix length:sizeof(matrix) atIndex:2];
        [enc setFragmentTexture:src atIndex:3];
        [enc setFragmentTexture:b atIndex:4];
        [enc setFragmentSamplerState:sampler atIndex:0];
        if (dst != target) [enc setScissorRect:MTLScissorRect{0,0,scissor,128}];
        unsigned draw = 0;
        for (auto key : keys) {
            if (draw++ == 1) {
                if (next) [enc setRenderPipelineState:next];
                if (rebind == NSUIntegerMax) [enc setVertexBufferOffset:4 atIndex:0];
                else if (rebind) {
                    vertices[0][0] = 0.5f;
                    [enc setVertexBytes:vertices length:rebind atIndex:0];
                }
            }
            if (key == 2) [enc setFragmentBuffer:mode offset:0 atIndex:30];
            else [enc setFragmentBytes:&key length:sizeof(key) atIndex:30];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        }
        [enc endEncoding];
    };
    auto finish = [&](xMetalCommandBuffer *cmd, std::initializer_list<LiveProgram> shaders) {
        capture.sequence = shaders;
        const auto n = capture.host.events.submissions;
        [cmd commit];
        [cmd waitUntilCompleted];
        if (!shaders.size()) {
            CHECK(cmd.error && !cmd.submittedFence && capture.host.events.submissions == n);
            return;
        }
        if (cmd.error) std::fprintf(stderr,"after %u submits: %s\n",n,cmd.error.description.UTF8String);
        CHECK(!cmd.error && cmd.submittedFence == n+1 && capture.sequence.empty());
    };
    auto cold = [queue commandBuffer];
    encode(cold,state,target,a,{0,1});
    finish(cold,{generic,generic});
    LiveProgram hot[2];
    for (unsigned i : {0u,1u}) {
        CapturedData bytes[31]{};
        bytes[30] = std::make_shared<Snapshot>(i,0,4);
        hot[i] = awaitVariant(state,bytes);
        const auto &layout = hot[i]->primary->interpolated();
        CHECK(layout.sampleCount() == 1 && layout.sample(0).textureIndex == i+3);
    }
    const auto &events = capture.host.events;
    for (unsigned i = 0; i < 32; ++i) @autoreleasepool {
        const auto before = events;
        const unsigned k = i&1;
        auto warm = k ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
        encode(warm,state,target,a,{k,k^1,2,k});
        finish(warm,{hot[k],hot[k^1],generic,hot[k]});
        // One root, one captured vertex buffer and four descriptor tables.
        CHECK(events.allocations-before.allocations == 6 && events.frees-before.frees == 6 &&
              events.maps-before.maps == 6 && events.unmaps-before.unmaps == 6);
    }
    capture.rebound = true;
    for (NSUInteger bytes : {NSUInteger(96),NSUInteger(112)}) {
        auto cmd = [queue commandBuffer];
        encode(cmd,state,target,a,{0,1},256,bytes);
        finish(cmd,{hot[0],hot[1]});
    }
    capture.rebound = false;
    for (NSUInteger bytes : {NSUInteger(95),NSUIntegerMax}) {
        auto cmd = [queue commandBuffer];
        encode(cmd,state,target,a,{0,1},256,bytes);
        finish(cmd,{});
    }
    auto wider = pipeline(lib,@"selectImage",false,48);
    auto shortInput = [queue commandBuffer];
    encode(shortInput,state,target,a,{2,2},256,0,wider);
    finish(shortInput,{});
    for (auto missing : {0u,2u}) {
        auto invalid = [queue commandBuffer];
        encode(invalid,state,target,nil,{missing});
        finish(invalid,{});
    }
    auto blend = pipeline(lib,@"selectImage",true);
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.allowGPUOptimizedContents = YES;
    auto image = [device newTextureWithDescriptor:td];
    auto &bo = capture.host.bo(capture.host.events.allocations);
    using namespace xmetal::a8xx;
    ImageSpec spec{Format::RGBA8Unorm,Placement::PreferCompressed,256,128,Color | Sampled};
    CHECK(image && bindImage(spec,bo.va,bo.bytes,capture.image) && capture.image.layout.compressed);
    auto partial = [queue commandBuffer];
    encode(partial,state,image,a,{0},255);
    encode(partial,blend,target,image,{2});
    {
        const auto n = capture.host.events.submissions;
        capture.expectSplits = 2;
        [partial commit];
        [partial waitUntilCompleted];
        CHECK(!partial.error && !capture.expectSplits && capture.host.events.submissions == n + 2);
    }
    auto alias = [queue commandBuffer];
    encode(alias,state,image,a,{0});
    encode(alias,blend,image,image,{2});
    {
        const auto n = capture.host.events.submissions;
        capture.expectSplits = 4;
        [alias commit];
        [alias waitUntilCompleted];
        CHECK(!alias.error && !capture.expectSplits && capture.host.events.submissions == n + 4);
    }
    auto pass = [queue commandBuffer];
    encode(pass,state,image,a,{0});
    encode(pass,blend,target,image,{2});
    finish(pass,{fragment(blend)});
}

static void check(NSData *data, Events &events)
{
    std::shared_ptr<Session> session;
    auto transport = std::make_unique<Inspect>(events);
    auto &capture = *transport;
    CHECK(!Session::open(std::move(transport), session));
    auto device = [[xMetalDevice alloc] initWithSession:session];
    auto storage = dispatch_data_create(data.bytes, data.length, nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    auto lib = [device newLibraryWithData:storage error:nullptr];
    CHECK(lib);
    std::string error;
    v2::Options options;
    options.directGraphicsConstants = options.analyzeControls = true;
    auto compile = [&] {
        return v2::compile(static_cast<const uint8_t *>(data.bytes), data.length, "controlled", options, error);
    };
    auto state = pipeline(lib, @"controlled");
    auto base = fragment(state);
    auto probe = compile();
    CHECK(probe && equalISA(base->primary->binary(), probe->binary()));
    CHECK(probe->binary().uniform_count == 3 && !probe->stats().foldedLoads);
    const auto &mask = probe->stats().controls;
    CHECK(mask.size() == 8 && base->controlsAnalyzed && base->controls.size() == mask.size());
    auto noControls = fragment(pipeline(lib, @"disabled"));
    CHECK(noControls->controlsAnalyzed && noControls->controls.empty());
    for (unsigned i = 0; i < 4; ++i) {
        CHECK(mask[i].index == 7 && mask[i].offset == 4 + i);
        CHECK(mask[i+4].index == 30 && mask[i+4].offset == i);
    }
    CapturedData bytes[31]{};
    CHECK(![state controlVariant:bytes]);
    bytes[19] = std::make_shared<Snapshot>(bias, 0, 4);
    bool cold = true;
    for (uint32_t enable : {0u,1u}) for (uint32_t mode : {0x10203040u,0x10203041u}) {
        bytes[7] = std::make_shared<Snapshot>(0x3f800000, mode);
        bytes[30] = std::make_shared<Snapshot>(enable, 0, 4);
        CHECK(v2::captureControls(mask, bytes, options.controlBytes));
        if (cold) draw(capture, state, base, enable, mode);
        else CHECK(![state controlVariant:bytes]);
        cold = false;
        bytes[7] = std::make_shared<Snapshot>(gain, mode);
        auto variant = awaitVariant(state, bytes);
        bytes[7] = std::make_shared<Snapshot>(0, mode ^ 1);
        bytes[30].reset();
        CHECK(![state controlVariant:bytes]);
        auto folded = compile();
        auto reference = fragment(pipeline(lib, !enable ? @"disabled" : mode & 1 ? @"oddMode" : @"evenMode"));
        CHECK(folded && equalISA(folded->binary(), reference->primary->binary()));
        CHECK(variant != base && equalISA(variant->primary->binary(), reference->primary->binary()));
        const auto &slots = variant->primary->interpolated().buffers;
        const auto &ref = reference->primary->interpolated().buffers;
        CHECK(slots.size() == 1 && ref.size() == 1 && slots[0].index == ref[0].index &&
              slots[0].bytes == ref[0].bytes && slots[0].alignment == ref[0].alignment);
        CHECK(folded->stats().foldedLoads == 2);
        CHECK(geometry::uniforms(folded->binary(), reference->primary->interpolated()));
        CHECK(!geometry::uniforms(folded->binary(), base->primary->interpolated()));
        unsigned count = 0;
        for (auto &b : folded->bindings()) if (b.resource == v2::Resource::Buffer) {
            CHECK(b.slot == 0 && b.index == (enable ? 7u : 19u));
            CHECK(reference->primary->interpolated().buffers.at(b.slot).index == b.index);
            ++count;
        }
        CHECK(count == 1 && folded->binary().uniform_count == 1);
        draw(capture, state, variant, enable, mode);
        draw(capture, state, base, enable, mode, true);
        options.controlBytes.pop_back();
        CHECK(!compile() && !error.empty());
        CHECK(!v2::captureControls(mask, bytes, options.controlBytes) && options.controlBytes.empty());
    }
    bytes[30] = std::make_shared<Snapshot>(1, 0);
    for (unsigned n : {0u, 4u, 7u}) {
        bytes[7] = std::make_shared<Snapshot>(0, 1, n);
        CHECK(![state controlVariant:bytes]);
        options.controlBytes = mask;
        CHECK(!v2::captureControls(mask, bytes, options.controlBytes) && options.controlBytes.empty());
    }
    for (auto bad : {v2::ControlByte{31, 0, 0}, v2::ControlByte{30, 4096, 0}}) {
        CHECK(!v2::captureControls({bad}, bytes, options.controlBytes));
    }
    auto fallback = compile();
    CHECK(fallback && equalISA(base->primary->binary(), fallback->binary()));
    CHECK(fragment(state) == base && fragment(pipeline(lib, @"controlled")) == base);
    CHECK(events.submissions == 9 && events.waits == 9);
    imageKeys(capture,lib);
    CHECK(events.submissions == 51 && events.waits == 51);

    // Warm StageCache key unification + non-blocking async ControlVariants StageCache hit.
    char tmpl[] = "/tmp/xmetal-ctrl-warm-XXXXXX";
    char *cachePath = mkdtemp(tmpl);
    CHECK(cachePath);
    @autoreleasepool {
        std::string warmErr;
        auto warmLib = Library::open(static_cast<const uint8_t *>(data.bytes), data.length, warmErr);
        CHECK(warmLib && warmLib->enableGraphicsCache(cachePath, {}));
        auto warmPlain = warmLib->compileGraphics(XMETAL_A840_CHIP_ID, "controlled", Stage::Fragment, {}, warmErr);
        CHECK(warmPlain && warmLib->graphicsCacheHits() == 0);
        {
            const auto privatePath = std::filesystem::path(cachePath) / "private";
            auto reader = Library::open(static_cast<const uint8_t *>(data.bytes), data.length, warmErr);
            CHECK(reader && reader->enableGraphicsCache(privatePath.c_str(), {cachePath}));
            std::vector<v2::ControlByte> restored{{0,0,0}};
            bool analyzed = true;
            const auto before = Library::threadCacheStats();
            auto legacy = reader->compileBaseFragment(XMETAL_A840_CHIP_ID, "controlled", {}, restored, analyzed, warmErr);
            const auto hit = Library::threadCacheStats() - before;
            CHECK(legacy && equalISA(legacy->binary(), warmPlain->binary()) && !analyzed && restored.empty());
            CHECK(hit.probes == 1 && hit.fallbackHits == 1);
            // The worker must still reject the ordinary entry when it needs a mask.
            CHECK(!reader->lookupCachedControlledFragment(XMETAL_A840_CHIP_ID, "controlled", {}, {}, &restored));
            auto upgraded = reader->compileControlledFragment(XMETAL_A840_CHIP_ID, "controlled", {}, {}, restored, warmErr);
            CHECK(upgraded && restored.size() == 8 && equalISA(upgraded->binary(), legacy->binary()));
            restored.clear();
            const auto beforeUpgrade = Library::threadCacheStats();
            auto ready = reader->compileBaseFragment(XMETAL_A840_CHIP_ID, "controlled", {}, restored, analyzed, warmErr);
            const auto upgradedHit = Library::threadCacheStats() - beforeUpgrade;
            CHECK(ready && analyzed && restored.size() == 8 && equalISA(ready->binary(), upgraded->binary()));
            CHECK(upgradedHit.probes == 1 && upgradedHit.primaryHits == 1);
            CHECK(!reader->compileBaseFragment(XMETAL_A840_CHIP_ID, "panel", {}, restored, analyzed, warmErr));
            CHECK(!analyzed && restored.empty());
        }
        std::vector<v2::ControlByte> warmMask;
        auto warmCtrl = warmLib->compileControlledFragment(XMETAL_A840_CHIP_ID, "controlled", {}, {}, warmMask, warmErr);
        CHECK(warmCtrl && warmLib->graphicsCacheHits() == 0 && warmMask.size() == 8);
        auto warmUnified = warmLib->compileGraphics(XMETAL_A840_CHIP_ID, "controlled", Stage::Fragment, {}, warmErr);
        CHECK(warmUnified && warmLib->graphicsCacheHits() == 1);
        std::vector<v2::ControlByte> targetKey = warmMask, foldedMask;
        targetKey[0].value = 0x41; targetKey[1].value = 0x30; targetKey[2].value = 0x20; targetKey[3].value = 0x10;
        targetKey[4].value = 1; targetKey[5].value = 0; targetKey[6].value = 0; targetKey[7].value = 0;
        auto warmVariant = warmLib->compileControlledFragment(XMETAL_A840_CHIP_ID, "controlled", {}, targetKey, foldedMask, warmErr);
        CHECK(warmVariant);
        std::vector<v2::ControlByte> emptyMask{{0,0,0}};
        bool analyzed = false;
        const auto beforeCold = Library::threadCacheStats();
        auto disabled = warmLib->compileBaseFragment(XMETAL_A840_CHIP_ID, "disabled", {}, emptyMask, analyzed, warmErr);
        const auto cold = Library::threadCacheStats() - beforeCold;
        CHECK(disabled && analyzed && emptyMask.empty() && cold.probes == 1 && cold.misses() == 1);
        auto freshCat = Library::open(static_cast<const uint8_t *>(data.bytes), data.length, warmErr);
        CHECK(freshCat && freshCat->enableGraphicsCache(cachePath, {}));
        const auto *freshPtr = freshCat.get();
        auto cachedLib = [[xMetalLibrary alloc] initWithDevice:device catalog:std::move(freshCat) error:nullptr];
        CHECK(cachedLib);
        auto cachedState = pipeline(cachedLib, @"controlled");
        CHECK(freshPtr->graphicsCacheHits() == 1);
        const auto warmBase = fragment(cachedState);
        CHECK(warmBase->controlsAnalyzed && warmBase->controls.size() == warmMask.size());
        for (size_t i = 0; i < warmMask.size(); ++i) {
            const auto &a = warmMask[i], &b = warmBase->controls[i];
            CHECK(a.index == b.index && a.offset == b.offset && a.value == b.value);
        }
        const auto emptyBase = fragment(pipeline(cachedLib, @"disabled"));
        CHECK(emptyBase->controlsAnalyzed && emptyBase->controls.empty());
        CHECK(equalISA(emptyBase->primary->binary(), disabled->binary()));
        CHECK(freshPtr->graphicsCacheHits() == 2);
        CapturedData syncBytes[31]{};
        syncBytes[7] = std::make_shared<Snapshot>(gain, 0x10203041u);
        syncBytes[19] = std::make_shared<Snapshot>(bias, 0, 4);
        syncBytes[30] = std::make_shared<Snapshot>(1u, 0, 4);
        // First draw-thread lookup must never block on StageCache disk read or GPU program upload.
        CHECK(![cachedState controlVariant:syncBytes]);
        auto warmed = awaitVariant(cachedState, syncBytes);
        CHECK(warmed && warmed != fragment(cachedState));
        auto refOdd = fragment(pipeline(lib, @"oddMode"));
        CHECK(equalISA(warmed->primary->binary(), refOdd->primary->binary()));
        CHECK(freshPtr->graphicsCacheHits() == 3);
    }
    std::error_code ec;
    std::filesystem::remove_all(cachePath, ec);
}

int main(int argc, char **argv)
{
    Events events;
    @autoreleasepool {
        CHECK(argc == 2);
        auto data = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:argv[1]]];
        CHECK(data.length);
        check(data, events);
    }
    CHECK(events.waitForClose());
    CHECK(events.allocations && events.allocations == events.frees && events.closes == 1 && !events.abandoned);
    std::puts("PASS 4 async control keys, 8 concurrent readers, 4 specialized and 5 generic host draws, ISA + uniform slots");
    std::puts("PASS single probe restores analyzed empty and nonempty masks, old ordinary fallback and strict upgrade");
    std::puts("PASS cold + 32 mixed IB2 batches, slots 1/1/2/1, 192 temporary BOs freed, rebind, layout bounds, UBWC6 STORE to blended sampler");
}
