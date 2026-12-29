// SPDX-License-Identifier: BSD-2-Clause-Patent
// Host transport checks bytes and native descriptors; it does not execute a GPU.
#import "../xMetalIOSurface.h"
#import "../xMetalRender.h"
#import "../RecordedWork.hpp"
#import "../System/LibraryFiles.h"
#include "../NativeTextureFormat.hpp"
#include "HostChannel.hpp"
#include "A840Texture.hpp"
#include <array>
#include <vector>

using namespace xmetal::driver;
using namespace xmetal::driver::test;

@interface xMetalDevice (PosterASTCTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

struct Capture final : Channel {
    HostChannel host;
    bool sampling = false;
    std::array<uint32_t, 16> expected{};
    explicit Capture(Events &events) : host(events) {
        host.allowBatch = host.allowPrivateBuffers = true;
        host.device.va_size = 96u << 20;
        host.params.max_bo_bytes = 16u << 20;
    }
    IOReturn map(uint32_t t, void **p, uint64_t *n) override { return host.map(t, p, n); }
    IOReturn unmap(uint32_t t, void *p) override { return host.unmap(t, p); }
    IOReturn close() override { return host.close(); }
    IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t m) override {
        if (!sampling || method != NativeAdrenoMethodWaitFence) return host.call(method, in, n, out, m);
        NativeAdrenoAbiWaitFence wait{};
        CHECK(host.busy && in && n == sizeof(wait) && !out && !m);
        std::memcpy(&wait, in, n);
        CHECK(wait.fence == host.events.submissions && wait.timeout_ns >= 1000);
        if (wait.timeout_ns == 1000) return kIOReturnTimeout;
        // Inspect the live descriptor upload at native submission. No rendering
        // or ASTC decoding is emulated by this transport.
        unsigned found = 0;
        for (const auto &[handle, bo] : host.bos) {
            (void)handle;
            if (!bo.mapped || !bo.leased || bo.permissions != 1) continue;
            for (size_t offset = 0; offset + sizeof(expected) <= bo.bytes; offset += 64)
                found += !std::memcmp(static_cast<const uint8_t *>(bo.data) + offset,
                                      expected.data(), sizeof(expected));
        }
        CHECK(found == 1);
        ++host.events.waits;
        host.busy = sampling = false;
        return kIOReturnSuccess;
    }
};

static MTLTextureDescriptor *descriptor(MTLPixelFormat format, NSUInteger w, NSUInteger h)
{
    auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = MTLTextureUsageShaderRead;
    return d;
}

static void complete(xMetalCommandBuffer *cmd)
{
    [cmd commit];
    [cmd waitUntilCompleted];
    if (cmd.error) std::fprintf(stderr, "%s\n", cmd.error.description.UTF8String);
    CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
}

static void roundtrip(xMetalDevice *device, xMetalTexture *texture)
{
    const auto block = xmetal::astcBlock(texture.pixelFormat);
    const auto row = block.rowBytes(uint32_t(texture.width)), rows = block.rows(uint32_t(texture.height));
    const NSUInteger offset = 64, stride = row + 32, span = stride * rows;
    std::vector<uint8_t> input(offset + span + 64), expected(input.size(), 0xc7);
    for (size_t i = 0; i < input.size(); ++i) input[i] = uint8_t(i * 137 + i / 251);
    auto src = [device newBufferWithBytes:input.data() length:input.size() options:0];
    auto dst = [device newBufferWithBytes:expected.data() length:expected.size() options:0];
    CHECK(src && dst);
    auto d = descriptor(texture.pixelFormat, texture.width, texture.height);
    auto other = [device newTextureWithDescriptor:d];
    d.storageMode = MTLStorageModeShared;
    auto shared = [device newTextureWithDescriptor:d];
    CHECK(other && shared);
    auto queue = [device newCommandQueue];
    auto cmd = [queue commandBuffer];
    auto blit = [cmd blitCommandEncoder];
    const auto origin = MTLOriginMake(0, 0, 0);
    const auto size = MTLSizeMake(texture.width, texture.height, 1);
    [blit copyFromBuffer:src sourceOffset:offset sourceBytesPerRow:stride sourceBytesPerImage:span
             sourceSize:size toTexture:texture destinationSlice:0 destinationLevel:0 destinationOrigin:origin];
    [blit copyFromTexture:texture toTexture:other];
    [blit copyFromTexture:other toTexture:shared];
    [blit copyFromTexture:shared toTexture:other];
    [blit copyFromTexture:other sourceSlice:0 sourceLevel:0 sourceOrigin:origin sourceSize:size
                toBuffer:dst destinationOffset:offset destinationBytesPerRow:stride destinationBytesPerImage:span];
    [blit endEncoding];
    complete(cmd);
    for (size_t y = 0; y < rows; ++y)
        std::memcpy(expected.data() + offset + y * stride, input.data() + offset + y * stride, row);
    CHECK(!std::memcmp(dst.contents, expected.data(), expected.size()));
    CHECK(!texture.backing->contents() && !other.backing->contents());

    // A misaligned interior block must fail without submitting any work.
    cmd = [queue commandBuffer];
    blit = [cmd blitCommandEncoder];
    [blit copyFromBuffer:src sourceOffset:offset sourceBytesPerRow:stride sourceBytesPerImage:span
             sourceSize:MTLSizeMake(block.width, block.height, 1) toTexture:texture
       destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(1, 0, 0)];
    [blit endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(cmd.status == MTLCommandBufferStatusError && cmd.error);
}

static std::array<uint32_t, 16> nativeDescriptor(xMetalTexture *t)
{
    auto b = t.backing;
    CHECK(b && !b->contents() && !b->privateImageLayout());
    const xmetal::air::TextureBinding binding{0, storageFormat(t.pixelFormat), 1,
        uint32_t(t.width), uint32_t(t.height), 1, 1, 1, 1,
        b->gpuAddress(), b->allocatedSize(), 0, t.bytesPerRow, true};
    uint32_t words[16]{};
    CHECK(sm8850gpu::compute::texture_detail::fragmentView(words, binding, b->length(), false));
    CHECK(words[2] == (t.width | (t.height << 15)) && (words[4] & 0x20));
    std::array<uint32_t, 16> result{};
    std::copy_n(words, result.size(), result.begin());
    CHECK(!sm8850gpu::compute::texture_detail::fragmentView(words, binding, b->length() - 1, false));
    return result;
}

static void sample(xMetalDevice *device, xMetalTexture *texture, xMetalRenderPipelineState *pipeline, Capture &capture)
{
    auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                              width:64 height:64 mipmapped:NO];
    d.storageMode = MTLStorageModeShared;
    d.usage = MTLTextureUsageRenderTarget;
    auto target = [device newTextureWithDescriptor:d];
    CHECK(target);
    auto pass = [xMetalRenderPassDescriptor new];
    pass.colorTexture = target;
    pass.loadAction = MTLLoadActionDontCare;
    pass.storeAction = MTLStoreActionStore;
    auto queue = [device newCommandQueue];
    auto cmd = [queue commandBuffer];
    auto render = [cmd renderCommandEncoderWithDescriptor:pass];
    CHECK(render);
    [render setRenderPipelineState:pipeline];
    [render setFragmentTexture:texture atIndex:0];
    [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [render endEncoding];
    capture.expected = nativeDescriptor(texture);
    capture.sampling = true;
    complete(cmd);
    CHECK(!capture.sampling);
}

int main(int argc, const char **argv)
{
    CHECK(argc == 1 || argc == 2);
    Events events;
    @autoreleasepool {
        auto ch = std::make_unique<Capture>(events);
        auto *capture = ch.get();
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(ch), session));
        auto device = [[xMetalDevice alloc] initWithSession:std::move(session)];
        NSError *error = nil;
        xMetalRenderPipelineState *pipeline = nil;
        if (argc == 2) {
            auto library = [device newLibraryWithFile:@(argv[1]) error:&error];
            CHECK(library && !error);
            auto pd = [MTLRenderPipelineDescriptor new];
            pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            pipeline = [device newRenderPipelineStateWithDescriptor:pd
                vertexFunction:[library newFunctionWithName:@"cube_probe_vertex"]
                fragmentFunction:[library newFunctionWithName:@"cube_face_probe_fragment"] error:&error];
            if (error) std::fprintf(stderr, "%s\n", error.description.UTF8String);
            CHECK(pipeline && !error);
        }
        struct Shape { MTLPixelFormat format; NSUInteger w, h; };
        for (auto shape : {Shape{MTLPixelFormatASTC_4x4_sRGB, 560, 276},
                           Shape{MTLPixelFormatASTC_4x4_sRGB, 840, 560},
                           Shape{MTLPixelFormatASTC_6x6_sRGB, 1560, 696}}) {
            for (bool optimized : {true, false}) {
                @autoreleasepool {
                    auto d = descriptor(shape.format, shape.w, shape.h);
                    d.allowGPUOptimizedContents = optimized;
                    auto t = [device newTextureWithDescriptor:d];
                    CHECK(t && t.storageMode == MTLStorageModePrivate && !t.buffer);
                    nativeDescriptor(t);
                    roundtrip(device, t);
                    if (pipeline) sample(device, t, pipeline, *capture);
                    // Automatic and placement heaps must retain linear backing too.
                    const auto plan = [device heapTextureSizeAndAlignWithDescriptor:d];
                    CHECK(plan.size && plan.align);
                    for (auto type : {MTLHeapTypeAutomatic, MTLHeapTypePlacement}) {
                        auto hd = [MTLHeapDescriptor new];
                        hd.storageMode = MTLStorageModePrivate;
                        hd.type = type;
                        hd.size = plan.size;
                        auto heap = [device newHeapWithDescriptor:hd];
                        CHECK(heap);
                        auto ht = type == MTLHeapTypeAutomatic ? [heap newTextureWithDescriptor:d]
                                                              : [heap newTextureWithDescriptor:d offset:0];
                        CHECK(ht && ht.heap == heap);
                        nativeDescriptor(ht);
                        roundtrip(device, ht);
                        if (pipeline) sample(device, ht, pipeline, *capture);
                    }
                }
            }
        }
        auto good = descriptor(MTLPixelFormatASTC_4x4_sRGB, 560, 276);
        for (unsigned i = 0; i < 10; ++i) {
            MTLTextureDescriptor *bad = [good copy];
            switch (i) {
            case 0: bad.usage |= MTLTextureUsageShaderWrite; break;
            case 1: bad.usage |= MTLTextureUsageRenderTarget; break;
            case 2: bad.mipmapLevelCount = 2; break;
            case 3: bad.storageMode = MTLStorageModeMemoryless; break;
            case 4: bad.sampleCount = 2; break;
            case 5: bad.arrayLength = 2; break;
            case 6: bad.width = 16385; break;
            case 7: bad.compressionType = MTLTextureCompressionTypeLossy; break;
            case 8: bad.swizzle = MTLTextureSwizzleChannelsMake(MTLTextureSwizzle(99), MTLTextureSwizzleGreen,
                                                              MTLTextureSwizzleBlue, MTLTextureSwizzleAlpha); break;
            case 9: bad.resourceOptions |= MTLResourceOptions(1u << 24); break;
            }
            const auto allocations = events.allocations;
            CHECK(![device newTextureWithDescriptor:bad] && events.allocations == allocations);
        }
        // CollectionsPoster pixel=123 is RGBA32Uint, not a BGRA8 alias.
        static_assert(MTLPixelFormatRGBA32Uint == 123);
        auto surface = IOSurfaceCreate((__bridge CFDictionaryRef)@{
            (id)kIOSurfaceWidth:@512, (id)kIOSurfaceHeight:@512, (id)kIOSurfaceBytesPerRow:@2048,
            (id)kIOSurfaceBytesPerElement:@4, (id)kIOSurfaceAllocSize:@1048576,
            (id)kIOSurfacePixelFormat:@(0x42475241u)});
        CHECK(surface);
        auto invalid = descriptor(MTLPixelFormatRGBA32Uint, 512, 512);
        invalid.storageMode = MTLStorageModeShared;
        invalid.usage = MTLTextureUsageShaderWrite;
        const auto allocations = events.allocations;
        CHECK(![device newTextureWithDescriptor:invalid iosurface:surface plane:0]);
        CHECK(events.allocations == allocations && !IOSurfaceGetUseCount(surface));
        CFRelease(surface);
    }
    CHECK(events.waitForClose());
    std::puts("PASS poster private ASTC: 3 observed sizes, optimized on/off, device/automatic/placement allocations,");
    std::puts("     native descriptors, guarded block roundtrip, mixed copies and invalid-input/IOSurface rejection");
    std::puts(argc == 2 ? "PASS sampled draw submissions/descriptors (18 cases)" : "Shader loading/draw submission omitted in driver-only mode");
}
