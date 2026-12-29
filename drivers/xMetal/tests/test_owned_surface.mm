// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "../OwnedSurface.hpp"
#include "../NativeSession.hpp"
#if !TARGET_OS_OSX || !defined(XMETAL_OWNED_SURFACE_HOST_TEST)
#error This reference is for the Mac's own Metal GPU only
#endif
#import <Metal/Metal.h>
#include <CommonCrypto/CommonDigest.h>
#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <thread>
#include <type_traits>

#define CHECK(x) do { if (!(x)) { std::fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); std::abort(); } } while (0)

namespace xmetal::driver {
static_assert(!std::is_copy_constructible_v<OwnedSurface> && !std::is_move_constructible_v<OwnedSurface>);
static_assert(!std::is_default_constructible_v<OwnedSurface>);

struct OwnedSurfaceHostTest {
    using Digest = OwnedSurface::Digest;

    static void unreadable(const OwnedSurface &s)
    {
        Digest out;
        out.fill(0x93);
        CHECK(!s.readbackPixelSHA256(out) && out == Digest{});
        out.fill(0x7d);
        CHECK(!s.readbackSHA256(out) && out == Digest{});
    }

    static void lifetime()
    {
        auto a = OwnedSurface::create(), b = OwnedSurface::create();
        CHECK(a && b && a->base() && b->base() && a->base() != b->base());
        CHECK(a->verifyLayout() && b->verifyLayout());
        CHECK(a->bytes() == 14192640 && a->bytes() % 4096 == 0);
        CHECK(reinterpret_cast<uintptr_t>(a->base()) % 4096 == 0);
        CHECK(!a->markRetired({}));
        unreadable(*a);
        void *base = a->address_;
        a->address_ = static_cast<uint8_t *>(base) + 4096;
        CHECK(!a->verifyLayout() && !a->base());
        a->address_ = base;
        CHECK(a->verifyLayout());
        // A test-only retain makes both sides of the use-count transition
        // observable. No IOSurface lookup, ID, port, global or external owner.
        IOSurfaceRef observed = a->surface_;
        CFRetain(observed);
        CHECK(IOSurfaceIsInUse(observed) && IOSurfaceGetUseCount(observed) == 1);
        a.reset();
        CHECK(!IOSurfaceIsInUse(observed) && IOSurfaceGetUseCount(observed) == 0);
        CFRelease(observed);
        CHECK(b->verifyLayout() && b->base());
    }

    // Real Mac-side fill and upload using a private Metal buffer. This never
    // opens an A840 session or synthesizes a completed device submission.
    static void transfer(OwnedSurface &s, id<MTLDevice> device, uint8_t byte)
    {
        auto queue = [device newCommandQueue];
        auto event = [device newSharedEvent];
        auto source = [device newBufferWithLength:s.bytes() options:MTLResourceStorageModePrivate];
        auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                      width:s.width height:s.height mipmapped:NO];
        desc.storageMode = MTLStorageModeShared;
        desc.usage = MTLTextureUsageUnknown;
        desc.allowGPUOptimizedContents = NO;
        auto texture = [device newTextureWithDescriptor:desc iosurface:s.surface_ plane:0];
        CHECK(queue && event && !event.signaledValue && source && texture);
        auto cmd = [queue commandBuffer];
        auto blit = [cmd blitCommandEncoder];
        CHECK(cmd && blit);
        [blit fillBuffer:source range:NSMakeRange(0, s.bytes()) value:byte];
        [blit copyFromBuffer:source sourceOffset:0 sourceBytesPerRow:s.pitch sourceBytesPerImage:0
                 sourceSize:MTLSizeMake(s.width, s.height, 1) toTexture:texture destinationSlice:0
            destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit endEncoding];
        [cmd encodeSignalEvent:event value:1];
        [cmd commit];
        unreadable(s);
        [cmd waitUntilCompleted];
        Completion observed{};
        observed.fence = event.signaledValue;
        observed.retired = cmd.status == MTLCommandBufferStatusCompleted && !cmd.error;
        CHECK(observed.retired && observed.fence == 1);
        unreadable(s); // Even the actual GPU wait alone cannot open the gate.
        Completion missing = observed;
        missing.fence = 0;
        CHECK(!s.markRetired(missing));
        missing = observed;
        missing.retired = false;
        CHECK(!s.markRetired(missing));
        unreadable(s);
        CHECK(s.markRetired(observed));
        CHECK(!s.markRetired(observed) && !s.base() && s.verifyLayout());
    }

    static void verify(OwnedSurface &s, uint8_t byte, const char *hex)
    {
        Digest pixels{}, full{}, whole{};
        CHECK(s.readbackPixelSHA256(pixels) && s.readbackSHA256(full));
        char result[65] = {};
        for (size_t i = 0; i < pixels.size(); ++i)
            std::snprintf(result + 2*i, 3, "%02x", unsigned(pixels[i]));
        CHECK(!std::strcmp(result, hex));
        CHECK(IOSurfaceLock(s.surface_, kIOSurfaceLockReadOnly, nullptr) == KERN_SUCCESS);
        auto p = static_cast<const uint8_t *>(IOSurfaceGetBaseAddress(s.surface_));
        CHECK(p);
        for (size_t y = 0; y < 2772; ++y) {
            const auto row = p + y * 5120;
            CHECK(std::all_of(row, row + 5088, [byte](uint8_t x){ return x == byte; }));
        }
        CHECK(CC_SHA256(p, 14192640, whole.data()));
        CHECK(IOSurfaceUnlock(s.surface_, kIOSurfaceLockReadOnly, nullptr) == KERN_SUCCESS);
        CHECK(whole == full && full != pixels);
        // Concurrent attempts either observe this exact digest or fail
        // without a partial result. The public code never takes nested locks.
        std::array<std::thread, 4> readers;
        std::atomic<unsigned> good{0};
        for (auto &thread : readers) thread = std::thread([&] {
            Digest check{};
            if (s.readbackPixelSHA256(check)) {
                CHECK(check == pixels);
                ++good;
            } else CHECK(check == Digest{});
        });
        for (auto &thread : readers) thread.join();
        CHECK(good && s.readbackSHA256(whole) && whole == full);
        std::printf("PASS host Metal byte %02x, 2772 rows, visible SHA-256 %s\n", unsigned(byte), result);
    }

    static void run(id<MTLDevice> device, uint8_t byte, const char *hex)
    {
        auto s = OwnedSurface::create();
        CHECK(s && s->verifyLayout() && s->base());
        @autoreleasepool { transfer(*s, device, byte); }
        verify(*s, byte, hex);
        // A layout that changed before lock must permanently close readback.
        void *base = s->address_;
        s->address_ = static_cast<uint8_t *>(base) + 4;
        CHECK(!s->verifyLayout());
        unreadable(*s);
        s->address_ = base;
        CHECK(s->verifyLayout());
        unreadable(*s);
    }
};
} // namespace xmetal::driver

int main()
{
    @autoreleasepool {
        using Test = xmetal::driver::OwnedSurfaceHostTest;
        Test::lifetime();
        auto device = MTLCreateSystemDefaultDevice();
        CHECK(device);
        std::printf("Host Metal on %s\n", device.name.UTF8String);
        // Independently computed SHA-256 of each byte repeated 5088 * 2772
        // times. Never depend on an allocator's initial padding contents.
        Test::run(device, 0xa5, "dfac21ec533d3c11f9e2a55c66526962be8329602a2362a56ca002433e280c3f");
        Test::run(device, 0x63, "08e8e1e679ac320e00a6a5119e2e4f2bfcbd62a4d54d3c2d5a0790298784b63f");
        std::puts("PASS ownership, completion gate and read-only hashes. No A840 submission or display.");
    }
}
