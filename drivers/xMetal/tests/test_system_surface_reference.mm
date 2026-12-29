// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "system_surface_fixture.hpp"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>
#define CHECK(x) do { if (!(x)) { std::fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); std::abort(); } } while (0)

#include "texture_cpu_contract.hpp"

// Apple Metal on the Mac is an independent shared-storage contract check.
static void exercise(id<MTLDevice> dev, NSUInteger w, NSUInteger h, NSUInteger pitch,
                     bool compositor = false, bool tenBit = false)
{
    const size_t total = pitch * h;
    IOSurfaceRef s = makeImage(w, h, pitch, total, 0, tenBit ? 0x6c313072 : 0x42475241, false, compositor);
    CHECK(s && !IOSurfaceGetPlaneCount(s) && IOSurfaceGetAllocSize(s) == total);
    CHECK(!IOSurfaceLock(s, 0, nullptr));
    std::memset(IOSurfaceGetBaseAddress(s), 0x9d, total);
    CHECK(!IOSurfaceUnlock(s, 0, nullptr));
    int32_t before = IOSurfaceGetUseCount(s), live = -1;
    size_t padding = 0;
    @autoreleasepool {
        auto desc = targetDescriptor(w, h);
        if (tenBit) desc.pixelFormat = MTLPixelFormatBGR10A2Unorm;
        if (compositor || tenBit) desc.usage |= MTLTextureUsageShaderRead;
        auto texture = [dev newTextureWithDescriptor:desc iosurface:s plane:0];
        CHECK(texture && texture.iosurface && CFEqual(texture.iosurface, s) &&
              !texture.iosurfacePlane && texture.storageMode == MTLStorageModeShared);
        live = IOSurfaceGetUseCount(s);
        std::vector<uint8_t> readback(w * h * 4);
        [texture getBytes:readback.data() bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
        for (uint8_t v : readback) CHECK(v == 0x9d);
        auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = texture;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        pass.colorAttachments[0].clearColor = tenBit ? MTLClearColorMake(1,0.5,0,2.0/3) : MTLClearColorMake(1,0,0,1);
        auto queue = [dev newCommandQueue];
        auto cmd = [queue commandBuffer];
        auto render = [cmd renderCommandEncoderWithDescriptor:pass];
        CHECK(queue && cmd && render);
        [render endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
        uint32_t seed = 0, after = 0;
        CHECK(!IOSurfaceLock(s, kIOSurfaceLockReadOnly, &seed));
        auto *pixels = static_cast<const uint8_t *>(IOSurfaceGetBaseAddress(s));
        size_t mismatches = 0;
        for (size_t y = 0; y < h; ++y) {
            const auto *row = reinterpret_cast<const uint32_t *>(pixels + y*pitch);
            for (size_t x = 0; x < w; ++x)
                mismatches += row[x] != (tenBit ? 0xbff80000u : 0xffff0000u);
            for (size_t x = w * 4; x < pitch; ++x)
                padding += pixels[y * pitch + x] != 0x9d;
        }
        CHECK(!IOSurfaceUnlock(s, kIOSurfaceLockReadOnly, &after));
        CHECK(!mismatches && seed == after);
        if (tenBit && !compositor) {
            MTLTextureDescriptor *sampleDesc = [desc copy];
            sampleDesc.usage = MTLTextureUsageShaderRead;
            auto sample = [dev newTextureWithDescriptor:sampleDesc iosurface:s plane:0];
            CHECK(sample && sample.iosurface && CFEqual(sample.iosurface,s));
            std::vector<uint32_t> view(w*h);
            [sample getBytes:view.data() bytesPerRow:w*4 fromRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:0];
            for (auto v:view) CHECK(v==0xbff80000u);
        }
    }
    std::printf("Apple Metal CPU->texture and render->IOSurface %s WC=%d %zux%zu pitch=%zu visible=%zu "
                "paddingChanged=%zu useCount=%d/%d/%d\n",
                tenBit ? "l10r" : "BGRA", compositor, size_t(w), size_t(h), size_t(pitch),
                size_t(w*h*4), padding, before, live, IOSurfaceGetUseCount(s));
    CFRelease(s);
}

@protocol SurfaceFramebufferReference
- (void)setFramebufferOnly:(BOOL)value;
@end

static void alias(id<MTLDevice> dev, NSUInteger w, NSUInteger h, NSUInteger pitch,
                  bool bgra = false, uint32_t cache = kIOSurfaceMapDefaultCache, bool framebufferOnly = false)
{
    const size_t pixel = bgra ? 4 : 8;
    const bool wc = cache == kIOSurfaceMapWriteCombineCache;
    const size_t bytes = wc ? (pitch*h + 4095) & ~size_t(4095) : pitch*h;
    auto s=makeImage(w,h,pitch,bytes,0,bgra ? 0x42475241 : 0x52476841,false,false,pixel,cache);
    CHECK(s && IOSurfaceGetCacheMode(s)==cache && IOSurfaceGetAllocSize(s)==bytes && IOSurfaceGetBytesPerRow(s)==pitch);
    if (wc) {
        CHECK(!IOSurfaceLock(s,0,nullptr));
        std::memset(IOSurfaceGetBaseAddress(s),0x6d,bytes);
        CHECK(!IOSurfaceUnlock(s,0,nullptr));
    }
    auto buffer=[dev newBufferWithLength:4096 options:MTLResourceStorageModePrivate];
    auto d=targetDescriptor(w,h);
    if (!bgra) d.pixelFormat=MTLPixelFormatRGBA16Float;
    d.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
    if (framebufferOnly) [(id<SurfaceFramebufferReference>)d setFramebufferOnly:YES];
    auto target=[dev newTextureWithDescriptor:d iosurface:s plane:0];
    if (wc) CHECK(target && target.cpuCacheMode==MTLCPUCacheModeDefaultCache && target.usage==d.usage &&
                  target.hazardTrackingMode==MTLHazardTrackingModeTracked && target.isFramebufferOnly==framebufferOnly);
    auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture=target;
    pass.colorAttachments[0].loadAction=MTLLoadActionClear;
    pass.colorAttachments[0].storeAction=MTLStoreActionStore;
    pass.colorAttachments[0].clearColor=bgra ? MTLClearColorMake(1,0,0,1) : MTLClearColorMake(0.25,0.5,0.75,1);
    auto queue=[dev newCommandQueue];
    auto producer=[queue commandBuffer];
    auto render=[producer renderCommandEncoderWithDescriptor:pass];
    CHECK(target && render);
    [render endEncoding];
    [producer commit];
    if (framebufferOnly) [(id<SurfaceFramebufferReference>)d setFramebufferOnly:NO];
    d.usage=MTLTextureUsageShaderRead;
    auto sample=[dev newTextureWithDescriptor:d iosurface:s plane:0];
    auto result=[dev newTextureWithDescriptor:d];
    auto consumer=[queue commandBuffer];
    auto blit=[consumer blitCommandEncoder];
    CHECK(sample && sample!=target && CFEqual(sample.iosurface,s) && result && blit);
    [blit copyFromTexture:sample toTexture:result];
    [blit endEncoding];
    [consumer commit];
    [consumer waitUntilCompleted];
    CHECK(producer.status==MTLCommandBufferStatusCompleted && consumer.status==MTLCommandBufferStatusCompleted);
    CHECK(buffer.length==4096 && buffer.storageMode==MTLStorageModePrivate);
    const uint64_t expected = bgra ? UINT64_C(0xffff0000ffff0000) : UINT64_C(0x3c003a0038003400);
    std::vector<uint64_t> pixels(w*h*pixel/8);
    [result getBytes:pixels.data() bytesPerRow:w*pixel fromRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:0];
    for(auto p:pixels) CHECK(p==expected);
    if (wc) {
        CHECK(!sample.isFramebufferOnly && !IOSurfaceLock(s,kIOSurfaceLockReadOnly,nullptr));
        const auto *base = static_cast<const uint8_t *>(IOSurfaceGetBaseAddress(s));
        for (size_t y=0;y<h;++y) {
            CHECK(!std::memcmp(base+y*pitch,pixels.data()+y*w*pixel/8,w*pixel));
            for (size_t i=w*pixel;i<pitch;++i) CHECK(base[y*pitch+i]==0x6d);
        }
        for (size_t i=pitch*h;i<bytes;++i) CHECK(base[i]==0x6d);
        CHECK(!IOSurfaceUnlock(s,kIOSurfaceLockReadOnly,nullptr));
    }
    CFRelease(s);
    std::printf("Apple Metal %s %zux%zu cache=%x STORE -> sample alias -> blit, %zu pixels exact\n",
                bgra ? "BGRA" : "RGhA",size_t(w),size_t(h),cache,size_t(w*h));
}

int main()
{
    @autoreleasepool {
        auto dev = MTLCreateSystemDefaultDevice();
        CHECK(dev);
        texture_test::owned(dev);
        texture_test::bufferViews(dev);
        texture_test::surfaces([&](IOSurfaceRef surface, MTLTextureDescriptor *d) {
            auto t=[dev newTextureWithDescriptor:d iosurface:surface plane:0];
            CHECK(t && t.iosurface && CFEqual(surface,t.iosurface));
            texture_test::shared(t,d);
        });
        auto s = makeImage(61, 64, 256, 16384);
        CHECK(s);
        for (bool optimize : {false, true}) @autoreleasepool {
            auto d = targetDescriptor(61, 64);
            d.allowGPUOptimizedContents = optimize;
            auto t = [dev newTextureWithDescriptor:d iosurface:s plane:0];
            CHECK(t && t.iosurface && CFEqual(t.iosurface, s));
            texture_test::shared(t, d);
        }
        CFRelease(s);
        exercise(dev, 61, 64, 256);
        exercise(dev, 1272, 2772, 5120);
        exercise(dev, 1272, 2772, 5120, true);
        exercise(dev, 105, 105, 448, false, true);
        exercise(dev, 1272, 2772, 5120, false, true);
        exercise(dev, 1272, 2772, 5120, true, true);
        alias(dev,184,184,1472);
        alias(dev,765,300,6144);
        alias(dev,1120,1152,4608,true);
        alias(dev,1272,2772,10240,false,kIOMapRealTimeCache);
        for (bool fb : {false,true}) {
            alias(dev,518,518,2304,true,kIOSurfaceMapWriteCombineCache,fb);
            alias(dev,1100,1146,4608,true,kIOSurfaceMapWriteCombineCache,fb);
        }
    }
    return 0;
}
