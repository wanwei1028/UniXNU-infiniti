// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <array>
#include <cstdio>
#include <cstring>
#include <vector>

// Exercise the same public calls on Apple's Metal implementation and
// xMetal independently. Input/output are application bytes, no rasterizer.
namespace texture_test {
constexpr auto colors = std::array{MTLPixelFormatBGRA8Unorm, MTLPixelFormatRGBA8Unorm, MTLPixelFormatRGBA32Float,
    MTLPixelFormatRGBA8Unorm_sRGB, MTLPixelFormatBGRA8Unorm_sRGB, MTLPixelFormatRGBA16Float,
    MTLPixelFormatBGR10A2Unorm};

constexpr size_t colorBytes(MTLPixelFormat f)
{
    return f==MTLPixelFormatRGBA32Float ? 16 : f==MTLPixelFormatRGBA16Float ? 8 : 4;
}

template<class F>
void surfaces(F bind)
{
    for (auto format : colors) {
        if (format==MTLPixelFormatRGBA32Float) continue;
        const size_t pixel=colorBytes(format), row=64*pixel;
        const uint32_t tag=format==MTLPixelFormatRGBA16Float ? 0x52476841 :
            format==MTLPixelFormatBGR10A2Unorm ? 0x6c313072 :
            format==MTLPixelFormatBGRA8Unorm || format==MTLPixelFormatBGRA8Unorm_sRGB ? 0x42475241 : 0x52474241;
        for (auto usage : std::array<MTLTextureUsage,2>{MTLTextureUsageShaderRead,
                                                      MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead})
            @autoreleasepool {
                auto image=makeImage(61,64,row,row*64,0,tag,false,false,pixel);
                CHECK(image);
                auto d=targetDescriptor(61,64);
                d.pixelFormat=format;
                d.usage=usage;
                bind(image,d);
                CFRelease(image);
            }
    }
    std::puts("PASS 12 IOSurface format and usage contracts");
}

template<class Texture>
void shared(Texture texture, MTLTextureDescriptor *d)
{
    const size_t w = d.width, h = d.height;
    const size_t pixel = colorBytes(d.pixelFormat);
    CHECK(w == 61 && h == 64 && texture.width == w && texture.height == h);
    CHECK(texture.pixelFormat == d.pixelFormat);
    // The Apple driver expands Unknown according to its own hardware.
    // xMetal intentionally leaves its packed blit-only textures Unknown.
    if (d.usage != MTLTextureUsageUnknown) CHECK(texture.usage == d.usage);
    CHECK(texture.storageMode == MTLStorageModeShared && texture.cpuCacheMode == MTLCPUCacheModeDefaultCache);
    CHECK(texture.hazardTrackingMode == MTLHazardTrackingModeTracked);
    CHECK(texture.resourceOptions == (MTLResourceStorageModeShared | MTLResourceHazardTrackingModeTracked));
    CHECK(!texture.heap && !texture.heapOffset && !texture.isAliasable);
    CHECK(!texture.parentTexture && !texture.parentRelativeLevel && !texture.parentRelativeSlice);
    CHECK(!texture.buffer && !texture.bufferOffset && !texture.bufferBytesPerRow);
    CHECK(!texture.shareable && !texture.framebufferOnly && !texture.isSparse);
    // The first tail index is layout-specific, even for ordinary textures.
    CHECK(!texture.tailSizeInBytes);
    if (@available(macOS 26.0, *)) CHECK(texture.sparseTextureTier == MTLTextureSparseTierNone);
    CHECK(texture.allowGPUOptimizedContents == d.allowGPUOptimizedContents &&
          texture.compressionType == MTLTextureCompressionTypeLossless);
    const auto sw = texture.swizzle;
    CHECK(sw.red == MTLTextureSwizzleRed && sw.green == MTLTextureSwizzleGreen &&
          sw.blue == MTLTextureSwizzleBlue && sw.alpha == MTLTextureSwizzleAlpha);
    const auto all = MTLRegionMake2D(0, 0, w, h);
    std::vector<uint8_t> expected(w * h * pixel, 0x93);
    [texture replaceRegion:all mipmapLevel:0 withBytes:expected.data() bytesPerRow:w * pixel];

    constexpr size_t x = 3, y = 5, columns = 54, rows = 59;
    const size_t n = columns * pixel, in = n + 2 * pixel, out = n + 3 * pixel;
    const auto part = MTLRegionMake2D(x, y, columns, rows);
    // No trailing padding after the last visible row. The sanitizer checks
    // the exact allocation, and sentinel bytes check the inter-row gaps.
    std::vector<uint8_t> src((rows-1)*in + n, 0x99), dst((rows-1)*out + n, 0xd7), want(dst);
    for (size_t r = 0; r < rows; ++r)
        for (size_t i = 0; i < n; ++i)
            want[r*out+i] = expected[((y+r)*w+x)*pixel+i] = src[r*in+i] = uint8_t((r*73+i*59) ^ (i >> 4));
    [texture replaceRegion:part mipmapLevel:0 slice:0 withBytes:src.data() bytesPerRow:in bytesPerImage:0];
    [texture getBytes:dst.data() bytesPerRow:out bytesPerImage:0 fromRegion:part mipmapLevel:0 slice:0];
    CHECK(dst == want);
    std::array<uint8_t, 16> tail{}, read{};
    for (size_t i = 0; i < pixel; ++i) tail[i] = uint8_t(0x40+i);
    const auto edge = MTLRegionMake2D(w-1, h-1, 1, 1);
    [texture replaceRegion:edge mipmapLevel:0 withBytes:tail.data() bytesPerRow:0];
    [texture getBytes:read.data() bytesPerRow:0 fromRegion:edge mipmapLevel:0];
    CHECK(tail == read);
    std::memcpy(&expected[expected.size()-pixel], tail.data(), pixel);
    dst.assign(expected.size(), 0);
    [texture getBytes:dst.data() bytesPerRow:w*pixel fromRegion:all mipmapLevel:0];
    CHECK(dst == expected);
}

template<class Device>
void owned(Device dev)
{
    for (auto format : colors)
        for (auto usage : std::array<MTLTextureUsage, 5>{MTLTextureUsageUnknown, MTLTextureUsageShaderRead, MTLTextureUsageShaderWrite,
                           MTLTextureUsageRenderTarget, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite}) {
            if (format == MTLPixelFormatRGBA32Float &&
                (usage == MTLTextureUsageUnknown || usage == MTLTextureUsageRenderTarget)) continue;
            if ((usage & MTLTextureUsageShaderWrite) && format != MTLPixelFormatRGBA8Unorm &&
                format != MTLPixelFormatBGRA8Unorm && format != MTLPixelFormatRGBA32Float &&
                format != MTLPixelFormatRGBA16Float) continue;
            for (bool optimize : {false, true}) @autoreleasepool {
                auto d = targetDescriptor(61, 64);
                d.pixelFormat = format;
                d.usage = usage;
                d.allowGPUOptimizedContents = optimize;
                if (optimize) d.hazardTrackingMode = MTLHazardTrackingModeTracked;
                auto t = [dev newTextureWithDescriptor:d];
                CHECK(t && !t.iosurface && !t.iosurfacePlane);
                shared(t, d);
                d.allowGPUOptimizedContents = !optimize;
                CHECK(t.allowGPUOptimizedContents == optimize);
            }
        }
    std::puts("PASS 54 owned texture contracts, 4 transfer selectors");
}
// The four immediate methods on one-row and multi-row linear views.
// A nonzero base, distinct source/destination strides and a padded view
// expose a mistaken use of the underlying BO's byte zero or page tail.
template<class Device>
void bufferViews(Device dev)
{
    for (auto format : colors)
        for (bool multi : {true, false})
            for (bool optimize : {false, true}) @autoreleasepool {
                const size_t pixel = colorBytes(format);
                const size_t unit = [dev minimumLinearTextureAlignmentForPixelFormat:format];
                CHECK(unit >= pixel && unit <= 512 && (unit & (unit-1)) == 0);
                const size_t width = 32, height = multi ? 4 : 1;
                const size_t offset = unit * 3, pitch = ((width*pixel + unit-1) & ~(unit-1)) + (multi ? unit : 0);
                const size_t length = offset + pitch*height;
                auto b = [dev newBufferWithLength:length options:MTLResourceStorageModeShared];
                CHECK(b && b.contents);
                std::vector<uint8_t> expected(length, 0xa6);
                std::memset(b.contents, 0xa6, length);
                auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                          width:width height:height mipmapped:NO];
                d.storageMode = MTLStorageModeShared;
                d.usage = MTLTextureUsageUnknown;
                d.allowGPUOptimizedContents = optimize;
                auto t = [b newTextureWithDescriptor:d offset:offset bytesPerRow:pitch];
                CHECK(t && t.buffer == b && t.bufferOffset == offset && t.bufferBytesPerRow == pitch);
                CHECK(t.textureType == d.textureType && t.width == width && t.height == height);
                CHECK(!t.iosurface && !t.iosurfacePlane && !t.parentTexture && !t.heap && !t.isAliasable);
                CHECK(t.compressionType == MTLTextureCompressionTypeLossless && t.allowGPUOptimizedContents == optimize);
                const auto sw = t.swizzle;
                CHECK(sw.red == MTLTextureSwizzleRed && sw.green == MTLTextureSwizzleGreen &&
                      sw.blue == MTLTextureSwizzleBlue && sw.alpha == MTLTextureSwizzleAlpha);
                d.allowGPUOptimizedContents = !optimize;
                const size_t x = 3, y = multi ? 1 : 0, rows = height - y, columns = width - x;
                const size_t n = columns*pixel, in = n+pixel, out = n+2*pixel;
                std::vector<uint8_t> src((rows-1)*in+n, 0xd4), dst((rows-1)*out+n, 0x8d), want(dst);
                for (size_t row = 0; row < rows; ++row)
                    for (size_t i = 0; i < n; ++i)
                        expected[offset+(row+y)*pitch+x*pixel+i] = want[row*out+i] = src[row*in+i] =
                            uint8_t((row*91+i*173) ^ (i >> 2));
                const auto part = MTLRegionMake2D(x,y,columns,rows);
                [t replaceRegion:part mipmapLevel:0 slice:0 withBytes:src.data() bytesPerRow:in bytesPerImage:0];
                [t getBytes:dst.data() bytesPerRow:out bytesPerImage:0 fromRegion:part mipmapLevel:0 slice:0];
                CHECK(dst == want && !std::memcmp(b.contents, expected.data(), length));
                std::array<uint8_t,16> corner{}, result{};
                const auto edge = MTLRegionMake2D(width-1,height-1,1,1);
                for (size_t i = 0; i < pixel; ++i) corner[i] = uint8_t(0x71+i);
                [t replaceRegion:edge mipmapLevel:0 withBytes:corner.data() bytesPerRow:0];
                [t getBytes:result.data() bytesPerRow:0 fromRegion:edge mipmapLevel:0];
                std::memcpy(expected.data()+offset+(height-1)*pitch+(width-1)*pixel, corner.data(), pixel);
                CHECK(corner == result && !std::memcmp(b.contents, expected.data(), length));
            }
    std::puts("PASS 28 buffer-backed CPU view contracts, 4 transfer selectors");
}
} // namespace texture_test
