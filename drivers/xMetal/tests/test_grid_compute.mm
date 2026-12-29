// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalLibrary.h"
#import "../RecordedWork.hpp"
#include "../NativeCompute.hpp"
#include "A840Texture.hpp"
#include "HostChannel.hpp"

using namespace xmetal::driver;
using namespace xmetal::driver::test;
namespace air = xmetal::air;
namespace cs = sm8850gpu::compute;
@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
namespace xmetal::driver {
IOReturn openDevice(std::shared_ptr<Session> &) { std::abort(); }
}

namespace {
struct View { uint32_t index, w, h; };
struct Kernel { const char *name; uint32_t count; View views[3]; };
constexpr Kernel kernels[] = {
    {"tileCorners", 2, {{3, 121, 185}, {6, 16, 24}, {}}},
    {"rectangular", 2, {{9, 61, 47}, {2, 16, 24}, {}}},
    {"twoScales", 3, {{4, 61, 24}, {1, 31, 185}, {7, 16, 24}}}
};
constexpr MTLPixelFormat formats[] = {MTLPixelFormatRGBA8Unorm, MTLPixelFormatBGRA8Unorm,
                                      MTLPixelFormatRGBA32Float};
constexpr air::TextureFormat storage[] = {air::TextureFormat::RGBA8Unorm, air::TextureFormat::BGRA8Unorm,
                                          air::TextureFormat::RGBA32Float};

// Inspect a valid dispatch at its wait. Never run or emulate the shader.
struct Inspect final : Channel {
    HostChannel host;
    const Kernel *kernel = nullptr;
    uint32_t x = 16, y = 24;
    explicit Inspect(Events &events) : host(events) {}
    IOReturn map(uint32_t t, void **p, uint64_t *n) override { return host.map(t, p, n); }
    IOReturn unmap(uint32_t t, void *p) override { return host.unmap(t, p); }
    IOReturn close() override { return host.close(); }
    IOReturn call(uint32_t id, const void *in, size_t len, void *out, size_t size) override
    {
        if (id != NativeAdrenoMethodWaitFence) return host.call(id, in, len, out, size);
        NativeAdrenoAbiWaitFence w{};
        CHECK(in && len == sizeof(w) && !out && !size && kernel && host.busy);
        std::memcpy(&w, in, len);
        CHECK(w.fence == host.events.submissions && w.timeout_ns >= 1000);
        CHECK(host.ib.bytes == sizeof(cs::TextureImage::commands));
        auto *desc = static_cast<uint32_t *>(host.bo(host.ib.handle - 1).data);
        for (unsigned i = 0; i < kernel->count; ++i) {
            const auto &v = kernel->views[i];
            CHECK(desc[(i + 1 == kernel->count ? 2 : i) * 16 + 2] == (v.w | (v.h << 15)));
        }
        if (kernel->count == 1)
            for (unsigned n = 0; n < cs::textureDescriptorWords; ++n)
                if (n < 32 || n >= 48) CHECK(!desc[n]);
        auto *ib = static_cast<uint32_t *>(host.bo(host.ib.handle).data);
        const auto words = host.ib.bytes / 4;
        auto *range = std::find(ib, ib + words, cs::detail::pkt4(0xa9d4, 12));
        CHECK(range < ib + words - 12 && range[2] == x && range[4] == y &&
              range[9] == x / 8 && range[10] == y / 8);
        ++host.events.waits;
        host.busy = false;
        return kIOReturnSuccess;
    }
};

void run(const Kernel &k, unsigned fmt, std::shared_ptr<Session> &session, Events &events,
         xMetalLibrary *lib, const air::Library &catalog)
{
    std::string why;
    auto shader = catalog.compileTextures(cs::targetChip, k.name, storage[fmt], why);
    CHECK(shader && NativeCompute::supportsTextures(*shader));
    auto q = [lib.device newCommandQueue];
    auto fn = [lib newFunctionWithName:[NSString stringWithUTF8String:k.name]];
    NSError *error = nil;
    auto state = [lib.device newComputePipelineStateWithFunction:fn error:&error];
    CHECK(state && !error);
    const auto limits=lib.device.maxThreadsPerThreadgroup;
    CHECK(limits.width==256 && limits.height==32 && limits.depth==1 &&
          state.maxTotalThreadsPerThreadgroup==64 && !state.staticThreadgroupMemoryLength);
    for (unsigned test = 0; test <= k.count * 2; ++test) @autoreleasepool {
        const auto before = events.submissions;
        const bool valid = !test;
        auto cmd = [q commandBuffer];
        __weak xMetalTexture *observed = nil;
        unsigned allocations;
        @autoreleasepool {
            NativeCompute::TextureView native[3]{};
            auto encoder = [cmd computeCommandEncoder];
            [encoder setComputePipelineState:state];
            for (unsigned i = 0; i < k.count; ++i) {
                auto v = k.views[i];
                if (test == 2 * i + 1) --v.w;
                if (test == 2 * i + 2) --v.h;
                auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:formats[fmt]
                            width:v.w height:v.h mipmapped:NO];
                const bool write = i + 1 == k.count;
                d.storageMode = MTLStorageModeShared;
                d.usage = write ? MTLTextureUsageShaderWrite : MTLTextureUsageShaderRead;
                auto t = [lib.device newTextureWithDescriptor:d];
                CHECK(t);
                if (!i) observed = t;
                [encoder setTexture:t atIndex:v.index];
                native[k.count - 1 - i] = {t.backing, storage[fmt], v.index, write ? 2u : 1u,
                                           v.w, v.h, t.bytesPerRow};
            }
            allocations = events.allocations;
            // Reverse native order. An invalid view must poison the batch at
            // append, before any executable, descriptor or IB allocation.
            Session::Batch batch(*session);
            const auto status = NativeCompute::appendTextures(batch, *shader, native, k.count, 2, 3);
            CHECK(status == (valid ? kIOReturnSuccess : kIOReturnBadArgument));
            if (!valid) {
                Completion done{};
                CHECK(batch.execute(1000000, done) == kIOReturnBadArgument && !done.fence && !done.retired);
            }
            if (test & 1) [encoder dispatchThreads:MTLSizeMake(16, 24, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            else [encoder dispatchThreadgroups:MTLSizeMake(2, 3, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [encoder endEncoding];
        }
        // Only a successfully recorded operation may retain the input.
        CHECK((observed != nil) == valid && events.allocations == allocations && events.submissions == before);
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(events.submissions == before + unsigned(valid) && events.waits == events.submissions);
        if (valid) CHECK(!cmd.error && cmd.submittedFence == before + 1 && cmd.status == MTLCommandBufferStatusCompleted);
        else CHECK(cmd.error && !cmd.submittedFence && cmd.status == MTLCommandBufferStatusError &&
                   events.allocations == allocations);
    }
}

unsigned bounded(Inspect &capture, unsigned fmt, std::shared_ptr<Session> &session,
                 xMetalLibrary *lib, const air::Library &catalog)
{
    const char *name = "partialTiles";
    std::string why;
    auto shader = catalog.compileTextures(cs::targetChip, name, storage[fmt], why);
    CHECK(shader && shader->textures().sourceBounds && shader->textures().halfTexel);
    auto q = [lib.device newCommandQueue];
    auto fn = [lib newFunctionWithName:[NSString stringWithUTF8String:name]];
    NSError *error = nil;
    auto state = [lib.device newComputePipelineStateWithFunction:fn error:&error];
    CHECK(state && !error);
    struct Test {
        uint32_t sw, sh, dw, dh, x, y;
        bool groups, native, valid;
    };
    constexpr Test tests[] = {
        {13, 19, 13, 19, 13, 19, false, true, true},
        {13, 19, 13, 19, 16, 24, true, true, true},
        {13, 19, 12, 19, 16, 24, true, false, false},
        {13, 19, 13, 18, 13, 19, false, false, false},
        {13, 19, 13, 19, 12, 19, false, true, false},
        {13, 19, 13, 19, 13, 18, false, true, false},
        {13, 19, 8, 19, 8, 19, false, true, true},
        {13, 19, 13, 8, 13, 8, false, true, true},
        {1, 1, 1, 1, 1, 1, false, true, true},
        {1, 1, 1, 1, 0, 1, false, false, false},
        {1, 1, 1, 1, 16385, 1, false, false, false}
    };
    auto &events = capture.host.events;
    unsigned accepted = 0;
    for (const auto &t : tests) @autoreleasepool {
        const Kernel k{name, 2, {{2, t.sw, t.sh}, {9, t.dw, t.dh}, {}}};
        capture.kernel = &k;
        capture.x = (t.x + 7) & ~7u;
        capture.y = (t.y + 7) & ~7u;
        auto cmd = [q commandBuffer];
        const auto before = events.submissions;
        unsigned allocations;
        __weak xMetalTexture *observed = nil;
        @autoreleasepool {
            NativeCompute::TextureView native[2]{};
            auto encoder = [cmd computeCommandEncoder];
            [encoder setComputePipelineState:state];
            for (unsigned i = 0; i < k.count; ++i) {
                const auto v = k.views[i];
                auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:formats[fmt]
                            width:v.w height:v.h mipmapped:NO];
                d.storageMode = MTLStorageModeShared;
                d.usage = i ? MTLTextureUsageShaderWrite : MTLTextureUsageShaderRead;
                auto texture = [lib.device newTextureWithDescriptor:d];
                CHECK(texture);
                if (!i) observed = texture;
                [encoder setTexture:texture atIndex:v.index];
                native[1 - i] = {texture.backing, storage[fmt], v.index, i + 1, v.w, v.h, texture.bytesPerRow};
            }
            allocations = events.allocations;
            Session::Batch batch(*session);
            const auto status = NativeCompute::appendTextures(batch, *shader, native, 2, capture.x / 8, capture.y / 8);
            CHECK(status == (t.native ? kIOReturnSuccess : kIOReturnBadArgument));
            if (t.groups)
                [encoder dispatchThreadgroups:MTLSizeMake(t.x / 8, t.y / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            else
                [encoder dispatchThreads:MTLSizeMake(t.x, t.y, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [encoder endEncoding];
        }
        CHECK((observed != nil) == t.valid && events.allocations == allocations);
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(events.submissions == before + unsigned(t.valid) && events.waits == events.submissions);
        if (t.valid) {
            CHECK(!cmd.error && cmd.submittedFence == before + 1 && cmd.status == MTLCommandBufferStatusCompleted);
            ++accepted;
        } else CHECK(cmd.error && !cmd.submittedFence && cmd.status == MTLCommandBufferStatusError &&
                     events.allocations == allocations);
    }
    capture.kernel = nullptr;
    return accepted;
}
unsigned imageblock(Inspect &capture, unsigned fmt, std::shared_ptr<Session> &session,
                    xMetalLibrary *lib, const air::Library &catalog, bool reordered)
{
    auto &events = capture.host.events;
    const uint32_t index = reordered ? 0 : 3;
    const char *name = reordered ? "resetReordered" : "resetSurface";
    const Kernel k{name, 1, {{index, 31, 26}, {}, {}}};
    capture.kernel = &k;
    capture.x = 16;
    capture.y = 24;
    std::string why;
    auto shader = catalog.compileTextures(cs::targetChip, name, storage[fmt], why);
    CHECK(shader && shader->textures().imageblockClear());
    auto q = [lib.device newCommandQueue];
    auto fn = [lib newFunctionWithName:[NSString stringWithUTF8String:name]];
    NSError *error = nil;
    auto state = [lib.device newComputePipelineStateWithFunction:fn error:&error];
    CHECK(state && !error && !state.staticThreadgroupMemoryLength &&
          [state imageblockMemoryLengthForDimensions:MTLSizeMake(8, 8, 1)] == 512 &&
          [state imageblockMemoryLengthForDimensions:MTLSizeMake(16, 8, 1)] == 1024 &&
          [state imageblockMemoryLengthForDimensions:MTLSizeMake(32, 32, 1)] == 8192);
    for (auto dims : {MTLSizeMake(NSUIntegerMax, 8, 1), MTLSizeMake(16, NSUIntegerMax, 1),
                      MTLSizeMake(8, 8, 2), MTLSizeMake(8, 0, 1)}) {
        bool rejected = false;
        @try { (void)[state imageblockMemoryLengthForDimensions:dims]; }
        @catch (NSException *e) { rejected = [e.name isEqualToString:NSInvalidArgumentException]; }
        CHECK(rejected);
    }
    unsigned accepted = 0;
    for (unsigned test = 0; test < 13; ++test) @autoreleasepool {
        const bool valid = test < 2;
        const auto before = events.submissions;
        auto cmd = [q commandBuffer];
        unsigned allocations;
        __weak xMetalTexture *observed = nil;
        @autoreleasepool {
            auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:formats[fmt]
                        width:test == 7 ? 15 : 31 height:test == 8 ? 23 : 26 mipmapped:NO];
            d.storageMode = MTLStorageModeShared;
            d.usage = test == 9 ? MTLTextureUsageShaderRead : MTLTextureUsageShaderWrite;
            auto texture = [lib.device newTextureWithDescriptor:d];
            CHECK(texture);
            observed = texture;
            allocations = events.allocations;
            const uint32_t slot = test == 10 ? index + 1 : index;
            NativeCompute::TextureView native{texture.backing, storage[fmt], slot, test == 9 ? 1u : 2u,
                                              uint32_t(texture.width), uint32_t(texture.height), texture.bytesPerRow};
            auto encoder = [cmd computeCommandEncoder];
            if (test != 1) [encoder setComputePipelineState:state];
            if (test != 2) [encoder setImageblockWidth:test == 3 ? 16 : test == 4 ? (NSUInteger(1) << 32) + 8 : 8
                                                  height:test == 5 ? 4 : 8];
            if (test == 1) [encoder setComputePipelineState:state];
            if (test != 6) [encoder setTexture:texture atIndex:slot];
            if (test == 11) [encoder setTexture:texture atIndex:index + 1];
            Session::Batch batch(*session);
            const auto status = NativeCompute::appendTextures(batch, *shader, &native,
                test == 6 ? 0 : 1, 2, 3, test == 2 ? 0 : test == 3 ? 16 : 8, test == 5 ? 4 : 8);
            CHECK(status == ((valid || test == 4 || test == 11 || test == 12) ?
                  kIOReturnSuccess : kIOReturnBadArgument));
            if (test == 0)
                [encoder dispatchThreadgroups:MTLSizeMake(2, 3, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            else
                [encoder dispatchThreads:MTLSizeMake(test == 12 ? 15 : 16, 24, 1)
                   threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [encoder endEncoding];
        }
        CHECK((observed != nil) == valid && events.allocations == allocations && events.submissions == before);
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(events.submissions == before + unsigned(valid) && events.waits == events.submissions);
        if (valid) {
            CHECK(!cmd.error && cmd.submittedFence == before + 1 && cmd.status == MTLCommandBufferStatusCompleted);
            ++accepted;
        } else CHECK(cmd.error && !cmd.submittedFence && cmd.status == MTLCommandBufferStatusError &&
                     events.allocations == allocations);
    }
    capture.kernel = nullptr;
    return accepted;
}
} // namespace

int main(int argc, char **argv)
{
    if (argc != 2) return 2;
    static Events events;
    @autoreleasepool {
        auto channel = std::make_unique<Inspect>(events);
        auto *capture = channel.get();
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel), session));
        auto device = [[xMetalDevice alloc] initWithSession:session];
        auto bytes = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:argv[1]]];
        CHECK(bytes.length);
        std::string why;
        auto catalog = air::Library::open(static_cast<const uint8_t *>(bytes.bytes), bytes.length, why);
        auto data = dispatch_data_create(bytes.bytes, bytes.length, nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        NSError *error = nil;
        auto lib = [device newLibraryWithData:data error:&error];
        CHECK(catalog && lib && !error);
        for (auto &k : kernels) {
            capture->kernel = &k;
            for (unsigned fmt = 0; fmt < std::size(formats); ++fmt) run(k, fmt, session, events, lib, *catalog);
        }
        unsigned accepted = std::size(kernels) * std::size(formats);
        CHECK(events.submissions == accepted);
        for (unsigned fmt = 0; fmt < std::size(formats); ++fmt)
            accepted += bounded(*capture, fmt, session, lib, *catalog);
        CHECK(accepted == 24 && events.submissions == accepted);
        for (unsigned fmt = 0; fmt < std::size(formats); ++fmt)
            for (bool reordered : {false, true})
                accepted += imageblock(*capture, fmt, session, lib, *catalog, reordered);
        CHECK(accepted == 36 && events.submissions == accepted);
    }
    std::puts("PASS grid reads, guarded tails and explicit imageblocks, 36 host submissions, no invalid work retained or staged");
}
