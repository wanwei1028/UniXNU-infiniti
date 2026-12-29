// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "xMetalRender.h"
#import "RecordedWork.hpp"
#include "NativePrograms.hpp"
#include "NativeRenderScope.hpp"
#include "HostChannel.hpp"
#include "A840Context.hpp"
#include "IB2Oracle.hpp"
#include <optional>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
namespace testib = xmetal::driver::ib2_test;
namespace gpu = xmetal::a8xx;

@interface xMetalDevice (IB2Test)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalRenderPipelineState (IB2Test)
- (BOOL)pinPrograms:(BorrowedResources::Programs &)programs;
@end

namespace {
struct Capture final : Channel {
    HostChannel host;
    testib::Expected e{};
    gpu::Allocation target{};
    unsigned corruptions = 0;
    explicit Capture(Events &events) : host(events)
    {
        host.device.va_size = 128u << 20;
        host.params.max_bo_bytes = 64u << 20;
    }
    IOReturn map(uint32_t t, void **a, uint64_t *n) override { return host.map(t, a, n); }
    IOReturn unmap(uint32_t t, void *a) override { return host.unmap(t, a); }
    IOReturn close() override { return host.close(); }
    uint64_t match(const xMetalBinary &image)
    {
        uint64_t found = 0;
        CHECK(image.code && image.code_bytes);
        for (const auto &[_, b] : host.bos) {
            if (b.permissions != 1 || b.leased || b.mapped || b.bytes < image.code_bytes ||
                !b.data || std::memcmp(b.data, image.code, image.code_bytes)) continue;
            CHECK(!found);
            found = b.va;
        }
        CHECK(found);
        return found;
    }
    IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t size) override
    {
        if (method != NativeAdrenoMethodWaitFence) return host.call(method, in, n, out, size);
        NativeAdrenoAbiWaitFence wait{};
        CHECK(in && n == sizeof(wait) && !out && !size && host.busy && host.batch.buffer_count == 1);
        std::memcpy(&wait, in, n);
        CHECK(wait.fence == host.events.submissions && wait.timeout_ns >= 1000);
        const auto &ib = host.ib;
        const auto &bo = host.bo(ib.handle);
        const auto words = static_cast<const uint32_t *>(bo.data);
        const size_t count = ib.bytes / 4;
        constexpr auto common = sm8850gpu::context::commonWords;
        CHECK(words && bo.leased && bo.mapped && bo.permissions == 1 && bo.va == ib.iova);
        CHECK(ib.bytes <= bo.bytes && count > common);
        CHECK(std::equal(words, words + common, sm8850gpu::context::prefix.begin()));
        testib::Trace t{};
        CHECK(testib::decode(words, bo.va, bo.bytes, count, e, t));
        const bool reset = e.leadingDefault && t.replays > 1;
        CHECK(t.clips == e.draws - e.leadingDefault + unsigned(reset));
        CHECK(e.draws == 1 ? t.stream.bodyWords == 207 + 3 * t.clips :
              (t.stream.bodyWords > 207 + 3 * t.clips && t.stream.bodyWords < 207 * e.draws + 3 * t.clips));
        CHECK(bo.bytes == ((uint64_t(t.stream.rootCapacity + 210 * e.draws) * 4 + 4095) & ~4095ull));
        if (e.leadingDefault) {
            const auto *child = words + t.stream.rootCapacity;
            if (reset) {
                CHECK(child[1] == 0);
                CHECK(child[2] == ((e.pass.size.width - 1) | ((e.pass.size.height - 1) << 16)));
            }
            const auto last = testib::clip(e.draws - 1);
            CHECK(t.scissor < t.command && child[t.scissor+1] == (last.x | (last.y << 16)));
            CHECK(child[t.scissor+2] == ((last.x + last.width - 1) | ((last.y + last.height - 1) << 16)));
        }
        if (e.pass.mode != gpu::RenderMode::Sysmem) {
            a8xx_test::PassTrace root;
            CHECK(root.decode(words + common, count - common, false, 1));
            CHECK(root.jumps == t.replays && root.starts == t.replays && root.waits == 1 + t.replays);
            CHECK(root.loads == t.replays && root.stores == t.replays && !root.clears);
            CHECK(root.compressed == (e.pass.mode == gpu::RenderMode::GmemCompressed ? 2*t.replays : 0));
        }
        auto &d = host.device;
        CHECK(testib::audit(e.pass, target, t, e.draws, {d.va_start, d.va_size, host.params.max_bo_bytes}, words));
        // Only the copy is corrupted. No changed word can reach the channel.
        std::vector<uint32_t> copy(words, words + bo.bytes / 4);
        auto reject = [&](size_t index, uint32_t bits) {
            CHECK(index < copy.size());
            copy[index] ^= bits;
            testib::Trace bad{};
            CHECK(!testib::decode(copy.data(), bo.va, bo.bytes, count, e, bad));
            copy[index] ^= bits;
            ++corruptions;
        };
        reject(t.start, 1u << 15);
        reject(t.start + 1, 1);
        reject(t.start + 2, 0x80);
        reject(t.start + 3, 0x100000);
        const size_t child = t.stream.rootCapacity;
        reject(child + t.command, 1u << 23);
        reject(child + t.command + 1, 0x100); // VIS_CULL
        reject(child + t.command + 2, 1);
        reject(child + t.command + 3, 1);
        reject(child + t.scissor + 1, 1);
        reject(child + t.mode + 1, 1);
        if (reset) reject(child + 2, 1);
        std::printf("mode=%u %ux%u draws=%u one root=%zu words, one child=%u words, %u replay(s), BO=%llu bytes\n",
                    unsigned(e.pass.mode), e.pass.size.width, e.pass.size.height, e.draws, count,
                    t.stream.bodyWords, t.replays, (unsigned long long)bo.bytes);
        ++host.events.waits;
        host.busy = false;
        return kIOReturnSuccess;
    }
};

void exercise(NSString *file, Events &events)
{
    auto transport = std::make_unique<Capture>(events);
    auto &capture = *transport;
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(transport), session));
    auto device = [[xMetalDevice alloc] initWithSession:session];
    auto queue = [device newCommandQueue];
    auto data = [NSData dataWithContentsOfFile:file];
    CHECK(device && queue && data.length);
    auto blob = dispatch_data_create(data.bytes, data.length, nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    NSError *err = nil;
    auto lib = [device newLibraryWithData:blob error:&err];
    CHECK(lib && !err);
    auto desc = [xMetalRenderPipelineDescriptor new];
    desc.vertexFunction = [lib newFunctionWithName:@"passVertex"];
    desc.fragmentFunction = [lib newFunctionWithName:@"passFragment"];
    constexpr auto format = MTLPixelFormatBGRA8Unorm;
    desc.colorPixelFormat = format;
    auto layout = [MTLVertexDescriptor vertexDescriptor];
    for (unsigned i = 0; i < 2; ++i) {
        layout.attributes[i].format = MTLVertexFormatFloat4;
        layout.attributes[i].offset = i * 16;
        layout.attributes[i].bufferIndex = 0;
    }
    layout.layouts[0].stride = 32;
    desc.vertexDescriptor = layout;
    auto state = [device newRenderPipelineStateWithDescriptor:desc error:&err];
    if (err) std::fprintf(stderr, "%s\n", err.description.UTF8String);
    BorrowedResources::Programs live;
    CHECK(state && !err && [state pinPrograms:live] && live.size() == 2);
    auto &e = capture.e;
    e.vs = capture.match(live[0]->primary->binary());
    e.fs = capture.match(live[1]->primary->binary());
    constexpr uint32_t limit = NativeAdrenoAbiMaxBuffers;
    constexpr uint32_t manyDraws = 200;
    auto vb = [device newBufferWithLength:(maxCommandOperations + 4) * 32 options:0];
    CHECK(vb && vb.gpuAddress);
    e.vertex = vb.gpuAddress;
    using M = gpu::RenderMode;
    struct Case {
        M mode;
        gpu::Extent size;
        uint32_t draws;
        gpu::Rect area{};
        uint32_t defaults = 0;
        std::optional<uint64_t> estimate{};
        bool sampled = false;
    };
#if XMETAL_ESTIMATED_FRAGMENTS
    constexpr gpu::Extent display{1272, 2772};
    constexpr uint64_t full = display.width * display.height;
    constexpr uint64_t composite = [] {
        uint64_t covered = 0;
        for (unsigned i = 0; i < 4; ++i) covered += (1272 - 128*i) * (2772 - 256*i);
        return covered;
    }();
    CHECK(composite == 10480000);
    for (auto storage : {MTLStorageModeShared, MTLStorageModePrivate}) @autoreleasepool {
        auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                    width:display.width height:display.height mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget;
        td.storageMode = storage;
        td.allowGPUOptimizedContents = storage == MTLStorageModePrivate;
        auto pass = [xMetalRenderPassDescriptor new];
        pass.colorTexture = [device newTextureWithDescriptor:td];
        td.pixelFormat = MTLPixelFormatBGRA8Unorm;
        pass.secondaryColorTexture = [device newTextureWithDescriptor:td];
        pass.loadAction = MTLLoadActionLoad;
        pass.storeAction = MTLStoreActionStore;
        for (auto n : {full, composite}) {
            pass.estimatedFragments = n;
            auto scope = renderScope(pass);
            gpu::PassPlan plan{};
            CHECK(scope && scope->pass.count == 2 && gpu::planPass(scope->pass, plan));
            CHECK(plan.loadMask == 3 && plan.storeMask == 3 && plan.gmemBytes == 16 * full);
            if (storage == MTLStorageModePrivate)
                CHECK(plan.mode == M::GmemCompressed && plan.compressedMask == 3);
            else {
                CHECK(!plan.compressedMask && plan.sysmemBytes == 8 * n);
                CHECK(plan.mode == (n == full ? M::Sysmem : M::Gmem));
            }
        }
        pass.secondaryStoreAction = MTLStoreActionMultisampleResolve;
        CHECK(!renderScope(pass));
    }
#else
    CHECK(![xMetalRenderPassDescriptor instancesRespondToSelector:NSSelectorFromString(@"estimatedFragments")]);
#endif
    constexpr Case cases[] = {
#if XMETAL_ESTIMATED_FRAGMENTS
        {M::Sysmem, display, 4, {}, 0, 0},
        {M::Sysmem, display, 4, {}, 0, 320 * 384},
        {M::Sysmem, display, 4, {}, 0, full},
        {M::Sysmem, display, 4, {}, 0, 2 * full},
        {M::Gmem, display, 4, {}, 0, 2 * full + 1},
        {M::Gmem, display, 4, {}, 0, composite},
        {M::Gmem, display, 4, {}, 0, 1ull << 40},
        {M::Sysmem, display, 4, {}, 0, (1ull << 40) + 1},
        {M::Sysmem, display, 4, {}, 0, UINT64_MAX},
        {M::Sysmem, display, 4, {}, 0, composite, true},
        {M::GmemCompressed, display, 4, {}, 0, full},
        {M::Gmem, display, 4, {448, 1200, 320, 384}, 0, 320 * 384},
#endif
        {M::Sysmem, {1272, 2772}, 4},
        // Exercise the desktop batch size on both linear and compressed GMEM.
        {M::Gmem, {1272, 2772}, 68},
        {M::GmemCompressed, {1272, 2772}, 68},
        {M::Gmem, {1272, 2772}, 4},
        {M::GmemCompressed, {1272, 2772}, 4},
        {M::Gmem, {3072, 4096}, limit},
        {M::GmemCompressed, {3072, 4096}, 4},
        {M::GmemCompressed, {3072, 4096}, 4, {16, 8, 256, 128}},
        // Default then narrow. Replaying the last draw's scissor on the
        // next tile would wrongly clip the first draw. Exercise the limit,
        // a default run, partial damage across X and Y, and one-use IBs.
        {M::Gmem, {3072, 4096}, limit, {}, 1},
        {M::GmemCompressed, {3072, 4096}, 3, {}, 2},
        {M::Gmem, {3072, 4096}, 2, {2000, 8, 64, 128}, 1},
        {M::Gmem, {3072, 4096}, 2, {16, 2000, 64, 128}, 1},
        {M::GmemCompressed, {3072, 4096}, 3, {2048, 2048, 64, 128}, 2},
        {M::Sysmem, {1272, 2772}, 3, {}, 2},
        {M::Gmem, {3072, 4096}, limit + 1},
        {M::Gmem, {3072, 4096}, manyDraws},
        {M::Gmem, {3072, 4096}, uint32_t(maxCommandOperations + 1)}
    };
    for (auto sample : cases) @autoreleasepool {
        const auto [w, h] = sample.size;
        const bool compressed = sample.mode == M::GmemCompressed;
        auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h mipmapped:NO];
        td.storageMode = compressed ? MTLStorageModePrivate : MTLStorageModeShared;
        td.usage = MTLTextureUsageRenderTarget;
        if (sample.sampled) td.usage |= MTLTextureUsageShaderRead;
        td.allowGPUOptimizedContents = compressed;
        auto target = [device newTextureWithDescriptor:td];
        CHECK(target && target.backing);
        capture.target = {target.backing->gpuAddress(), target.backing->length()};
        e.draws = sample.draws;
        e.leadingDefault = sample.defaults;
        e.pass.size = sample.size;
        e.pass.area = sample.area;
        e.pass.mode = sample.mode;
        e.pass.count = 1;
        e.pass.attachments[0] = {{gpu::Format::BGRA8Unorm,
            compressed ? gpu::Placement::PreferCompressed : gpu::Placement::Linear,
            w, h, gpu::Color}, gpu::LoadOp::Load, gpu::StoreOp::Store};
        auto p = [xMetalRenderPassDescriptor new];
        p.colorTexture = target;
        p.loadAction = MTLLoadActionLoad;
        p.storeAction = MTLStoreActionStore;
        p.executionMode = compressed ? xMetalRenderModeGmemCompressed :
            sample.mode == M::Sysmem ? xMetalRenderModeSysmem : xMetalRenderModeGmem;
#if XMETAL_ESTIMATED_FRAGMENTS
        CHECK(!p.estimatedFragments);
        if (sample.estimate) p.executionMode = xMetalRenderModeAutomatic;
        p.estimatedFragments = sample.estimate.value_or(sample.mode == M::Sysmem ? composite : full);
#endif
        auto r = sample.area;
        if (r.width) p.renderArea = MTLRegionMake2D(r.x, r.y, r.width, r.height);
        auto cmd = sample.area.width ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
        auto enc = [cmd renderCommandEncoderWithDescriptor:p];
        CHECK(enc);
#if XMETAL_ESTIMATED_FRAGMENTS
        p.estimatedFragments = 0;
#endif
        [enc setRenderPipelineState:state];
        [enc setVertexBuffer:vb offset:0 atIndex:0];
        for (unsigned i = 0; i < e.draws; ++i) {
            const auto rect = testib::clip(sample.draws > maxCommandOperations ? (i % 256) : i);
            if (i >= e.leadingDefault)
                [enc setScissorRect:MTLScissorRect{rect.x, rect.y, rect.width, rect.height}];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:i vertexCount:3];
        }
        [enc endEncoding];
        const auto before = events.submissions, allocations = events.allocations;
        [cmd commit];
        [cmd waitUntilCompleted];
        if (sample.draws > maxCommandOperations) {
            CHECK(cmd.status == MTLCommandBufferStatusError && cmd.error && events.submissions == before);
        } else {
            if (cmd.error) std::fprintf(stderr, "%s\n", cmd.error.description.UTF8String);
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && events.submissions == before + 1);
            CHECK(events.allocations == allocations + 1); // One root BO, no per-draw or shader allocations.
        }
        CHECK(capture.match(live[0]->primary->binary()) == e.vs && capture.match(live[1]->primary->binary()) == e.fs);
    }
    constexpr auto submitted = std::size(cases) - 1;
    CHECK(events.submissions == submitted && events.waits == submitted);
    CHECK(capture.corruptions == 10 * submitted + 4);
    std::printf("IB2: %zu submissions, %u corruptions rejected\n", submitted, capture.corruptions);
}
} // namespace

int main(int argc, char **argv)
{
    CHECK(argc == 2);
    Events events;
    @autoreleasepool { exercise([NSString stringWithUTF8String:argv[1]], events); }
    CHECK(events.waitForClose());
    CHECK(events.closes == 1);
    CHECK(events.allocations == events.frees && events.maps == events.unmaps && !events.abandoned);
    std::puts("PASS real xMetal IB2 host encoding, no hardware execution");
}
