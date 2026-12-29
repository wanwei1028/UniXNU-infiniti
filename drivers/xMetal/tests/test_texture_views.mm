// SPDX-License-Identifier: BSD-2-Clause-Patent
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <algorithm>
#include <array>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

#if defined(XMETAL_APPLE_REFERENCE)
#define CHECK(x) do { if (!(x)) { std::fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); std::abort(); } } while (0)
using Texture = id<MTLTexture>;
using Device = id<MTLDevice>;
#else
#import "../xMetalIOSurface.h"
#import "HostChannel.hpp"
#if defined(XMETAL_FDL)
#include "A840Context.hpp"
#include "A840GeneralCompute.hpp"
#include "A840Texture.hpp"
#import "../NativeImage.hpp"
#import "../NativeTextureFormat.hpp"
#import "../System/Drawable.hpp"
#import "../xMetalLibrary.h"
#import "../xMetalRender.h"
#import <IOSurface/IOSurface.h>
@protocol PrivateMipDescriptor
- (void)setFramebufferOnly:(BOOL)flag;
- (void)setRotation:(NSUInteger)rotation;
@end
#endif
using namespace xmetal::driver;
using namespace xmetal::driver::test;
using Device = xMetalDevice *;
using Texture = xMetalTexture *;
@interface xMetalDevice (ViewTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface UnrelatedView : NSObject <NSCopying>
@end
@implementation UnrelatedView
- (id)copyWithZone:(NSZone *)zone { (void)zone; std::abort(); }
@end
#endif

namespace {
constexpr NSUInteger width = 13, height = 9, row = 256, offset = 256, bytes = 4096;
const NSRange all = NSMakeRange(0, 1);
const auto identity = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleGreen,
                                                    MTLTextureSwizzleBlue, MTLTextureSwizzleAlpha);

void check(Texture child, Texture parent)
{
    CHECK(child && child != parent && child.parentTexture == parent);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CHECK(child.rootResource == parent);
#pragma clang diagnostic pop
    CHECK(!child.parentRelativeLevel && !child.parentRelativeSlice && child.device == parent.device);
    CHECK(child.width == width && child.height == height && child.depth == 1 && child.sampleCount == 1);
    CHECK(child.textureType == MTLTextureType2D && child.pixelFormat == parent.pixelFormat);
    CHECK(child.usage == parent.usage && child.buffer == parent.buffer &&
          child.bufferOffset == parent.bufferOffset && child.bufferBytesPerRow == parent.bufferBytesPerRow);
    CHECK(child.storageMode == parent.storageMode && child.cpuCacheMode == parent.cpuCacheMode &&
          child.hazardTrackingMode == parent.hazardTrackingMode && child.compressionType == parent.compressionType);
    CHECK(child.swizzle.red == identity.red && child.swizzle.green == identity.green &&
          child.swizzle.blue == identity.blue && child.swizzle.alpha == identity.alpha);
#if !defined(XMETAL_APPLE_REFERENCE)
    CHECK(child.allocatedSize == parent.allocatedSize && ![child conformsToProtocol:@protocol(MTLTexture)]);
#endif
}

void verify(Device d, MTLPixelFormat format, bool buffered)
{
    const size_t pixel = format == MTLPixelFormatRGBA32Float ? 16 : 4;
    auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
        width:width height:height mipmapped:NO];
    desc.storageMode = MTLStorageModeShared;
    desc.usage = buffered ? MTLTextureUsageUnknown : MTLTextureUsageShaderRead;
    desc.allowGPUOptimizedContents = NO;
    std::array<uint8_t, bytes> data, store;
    for (size_t i = 0; i < data.size(); ++i) data[i] = uint8_t(i * 73 + (i >> 8));
    store.fill(0x8b);
    const auto region = MTLRegionMake2D(0, 0, width, height);
    __weak Texture root;
    __weak Texture ancestor;
    @autoreleasepool {
        Texture leaf;
        @autoreleasepool {
            auto b = buffered ? [d newBufferWithLength:bytes options:MTLResourceStorageModeShared] : nil;
            if (b) {
                std::memcpy(b.contents, store.data(), bytes);
                if (@available(macOS 26.0, iOS 26.0, *)) CHECK(b.sparseBufferTier == MTLBufferSparseTierNone);
            }
            auto a = buffered ? [b newTextureWithDescriptor:desc offset:offset bytesPerRow:row] :
                                 [d newTextureWithDescriptor:desc];
            CHECK(a && !a.parentTexture && a.buffer == b);
            root = a;
#if !defined(XMETAL_APPLE_REFERENCE)
            const auto allocated = d.currentAllocatedSize;
#endif
            auto one = [a newTextureViewWithPixelFormat:format];
            auto two = [one newTextureViewWithPixelFormat:format textureType:MTLTextureType2D levels:all slices:all];
            auto three = [two newTextureViewWithPixelFormat:format textureType:MTLTextureType2D
                                                   levels:all slices:all swizzle:identity];
            check(one, a);
            check(two, one);
            check(three, two);
            ancestor = one;
            if (@available(macOS 26.0, iOS 26.0, *)) {
                auto view = [MTLTextureViewDescriptor new];
                view.pixelFormat = format;
                view.textureType = MTLTextureType2D;
                view.levelRange = all;
                view.sliceRange = all;
                view.swizzle = identity;
                leaf = [three newTextureViewWithDescriptor:view];
                view.sliceRange = NSMakeRange(1, 1);
                view.pixelFormat = MTLPixelFormatInvalid;
                check(leaf, three);
            } else leaf = three;
#if !defined(XMETAL_APPLE_REFERENCE)
            CHECK(allocated == d.currentAllocatedSize);
#endif
        }
        Texture base = root;
        CHECK(ancestor && base && leaf);
        [leaf replaceRegion:region mipmapLevel:0 withBytes:data.data() bytesPerRow:row];
        [base getBytes:store.data() bytesPerRow:row fromRegion:region mipmapLevel:0];
        for (size_t y = 0; y < height; ++y) CHECK(!std::memcmp(store.data() + row*y, data.data() + row*y, pixel*width));
        if (buffered) {
            const auto *raw = static_cast<const uint8_t *>(leaf.buffer.contents);
            for (size_t j = 0; j < bytes; ++j) {
                const bool active = j >= offset && j < offset + height * row && (j-offset) % row < pixel*width;
                CHECK(raw[j] == (active ? data[j-offset] : 0x8b));
            }
        }
        auto queue = [d newCommandQueue];
        auto cmd = [queue commandBuffer];
        auto output = [d newBufferWithLength:bytes options:MTLResourceStorageModeShared];
        auto encoder = [cmd blitCommandEncoder];
        [encoder copyFromTexture:leaf sourceSlice:0 sourceLevel:0 sourceOrigin:region.origin sourceSize:region.size
            toBuffer:output destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:0];
        [encoder endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
        for (size_t y = 0; y < height; ++y)
            CHECK(!std::memcmp(static_cast<const uint8_t *>(output.contents) + row*y, data.data() + row*y, pixel*width));
#if !defined(XMETAL_APPLE_REFERENCE)
        // Distinct public objects still refer to the very same BO.
        auto bad = [queue commandBuffer];
        auto alias = [bad blitCommandEncoder];
        [alias copyFromTexture:base toTexture:leaf];
        [alias endEncoding];
        [bad commit];
        [bad waitUntilCompleted];
        CHECK(bad.status == MTLCommandBufferStatusError && bad.error && !bad.submittedFence);
#endif
    }
#if !defined(XMETAL_APPLE_REFERENCE)
    CHECK(!root && !ancestor);
#endif
}

#if defined(XMETAL_APPLE_REFERENCE) || defined(XMETAL_FDL)
void colorSpaceViews(Device d)
{
    const struct {
        MTLPixelFormat linear, srgb;
        NSUInteger texelBytes;
    } pairs[] = {
        {MTLPixelFormatR8Unorm, MTLPixelFormatR8Unorm_sRGB, 1},
        {MTLPixelFormatRG8Unorm, MTLPixelFormatRG8Unorm_sRGB, 2},
        {MTLPixelFormatRGBA8Unorm, MTLPixelFormatRGBA8Unorm_sRGB, 4},
        {MTLPixelFormatBGRA8Unorm, MTLPixelFormatBGRA8Unorm_sRGB, 4},
    };
    for (auto pair : pairs) for (auto mode : {MTLStorageModeShared, MTLStorageModePrivate}) @autoreleasepool {
        if (mode == MTLStorageModePrivate && pair.texelBytes < 4) continue;
        auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pair.linear
                                                                      width:32 height:16 mipmapped:NO];
        desc.usage = MTLTextureUsageShaderRead;
        desc.storageMode = mode;
        auto base = [d newTextureWithDescriptor:desc];
        auto encoded = [base newTextureViewWithPixelFormat:pair.srgb];
        auto linear = [encoded newTextureViewWithPixelFormat:pair.linear];
        CHECK(base && encoded && linear && encoded.parentTexture == base && linear.parentTexture == encoded);
        CHECK(encoded.pixelFormat == pair.srgb && linear.pixelFormat == pair.linear);
        CHECK(encoded.usage == desc.usage && linear.usage == desc.usage);
        CHECK(encoded.storageMode == mode && linear.storageMode == mode);
        if (mode == MTLStorageModeShared) {
            const auto region = MTLRegionMake2D(7, 3, 1, 1);
            const uint8_t source[] = {0x40,0x80,0xc0,0xff};
            uint8_t actual[sizeof(source)]{};
            [base replaceRegion:region mipmapLevel:0 withBytes:source bytesPerRow:pair.texelBytes];
            [encoded getBytes:actual bytesPerRow:pair.texelBytes fromRegion:region mipmapLevel:0];
            CHECK(!std::memcmp(source, actual, pair.texelBytes));
#if !defined(XMETAL_APPLE_REFERENCE)
            if (pair.linear == MTLPixelFormatR8Unorm)
                CHECK(![base newTextureViewWithPixelFormat:MTLPixelFormatA8Unorm]);
#endif
        }
    }
    std::puts("PASS linear and sRGB texture views with shader-read usage");
}

void privateColorViews(Device d)
{
    for (auto f : {MTLPixelFormatRGBA16Float, MTLPixelFormatBGRA8Unorm, MTLPixelFormatRGBA8Unorm}) @autoreleasepool {
        auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:width height:height mipmapped:NO];
        desc.storageMode=MTLStorageModePrivate;
        desc.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
        auto t=[d newTextureWithDescriptor:desc];
        CHECK(t && t.mipmapLevelCount==1);
        auto v=[t newTextureViewWithPixelFormat:f textureType:MTLTextureType2D levels:all slices:all];
        check(v,t);
        auto leaf=[v newTextureViewWithPixelFormat:f];
        check(leaf,v);
#if defined(XMETAL_FDL)
        CHECK(leaf.backing==t.backing && !leaf.mipRoot && !leaf.backing->contents() && leaf.bytesPerRow==t.bytesPerRow);
        CHECK(![t newTextureViewWithPixelFormat:MTLPixelFormatR8Unorm]);
        CHECK(![t newTextureViewWithPixelFormat:f textureType:MTLTextureType2D levels:NSMakeRange(1,1) slices:all]);
        CHECK(![t newTextureViewWithPixelFormat:f textureType:MTLTextureType2D levels:all slices:NSMakeRange(0,2)]);
#endif
    }
    std::puts("PASS three private single-level color view chains");
}
#endif

#if defined(XMETAL_FDL)
void privateMips(Device d)
{
    using namespace xmetal::a8xx;
    const auto before=d.currentAllocatedSize;
    __weak Texture owner;
    struct Case { MTLPixelFormat format; unsigned width,height,levels,pixels; };
    constexpr Case cases[]={{MTLPixelFormatBGRA8Unorm,776,24,10,184320},{MTLPixelFormatRG8Unorm,776,24,10,131072},
        {MTLPixelFormatR8Unorm,776,24,10,81920},{MTLPixelFormatRGBA16Float,64,64,4,65536},
        {MTLPixelFormatRGBA16Float,128,64,4,98304}};
    for (auto [f,w,h,levels,pixels]:cases)
    for (bool optimized : {true,false}) @autoreleasepool {
        const bool compressed=optimized && f!=MTLPixelFormatR8Unorm;
        auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:YES];
        const auto maxLevels=desc.mipmapLevelCount;
        desc.mipmapLevelCount=levels;
        desc.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
        desc.storageMode=MTLStorageModePrivate;
        CHECK(desc.resourceOptions==0x20 && desc.allowGPUOptimizedContents && DrawableFlags{}.read([desc copy]));
        MTLTextureDescriptor *bad=[desc copy];
        [(id<PrivateMipDescriptor>)bad setFramebufferOnly:YES];
        CHECK(!std::strcmp(DrawableFlags{}.error([bad copy]),"framebuffer-only") && ![d newTextureWithDescriptor:bad]);
        [(id<PrivateMipDescriptor>)bad setRotation:1];
        CHECK(!std::strcmp(DrawableFlags{}.error([bad copy]),"rotation") && ![d newTextureWithDescriptor:bad]);
        if (!optimized) desc.allowGPUOptimizedContents=NO;
        auto t=[d newTextureWithDescriptor:desc];
        desc.allowGPUOptimizedContents=YES;
        CHECK(t && t.mipmapLevelCount==levels && t.storageMode==MTLStorageModePrivate && t.mipRoot==t);
        CHECK(t.resourceOptions==(MTLResourceStorageModePrivate|MTLResourceHazardTrackingModeTracked) && t.usage==desc.usage);
        CHECK(t.allowGPUOptimizedContents==optimized && !t.backing->contents() &&
              t.backing->length()==pixels+(compressed ? 4096*levels : 0u));
        owner=t;
        const auto allocated=d.currentAllocatedSize;
        const auto base=t.backing->gpuAddress();
        CHECK(base && allocated==before+t.allocatedSize && ![t newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm]);
        using sm8850gpu::compute::texture_detail::fragmentView;
        xmetal::air::TextureBinding b{0,storageFormat(f),1,w,h,levels,1,1,
            1,base,t.allocatedSize,0,t.bytesPerRow,false,{uint16_t(w),uint16_t(h),uint8_t(levels),0,!optimized}};
        std::array<uint32_t,16> words{};
        CHECK(fragmentView(words.data(),b,t.backing->length(),true));
        b.chain.uncompressedPrivate=optimized;
        if (f==MTLPixelFormatR8Unorm) {
            auto original=words;
            CHECK(fragmentView(words.data(),b,t.backing->length(),true) && words==original);
        } else CHECK(!fragmentView(words.data(),b,t.backing->length(),true));
        b.chain.uncompressedPrivate=!optimized;
        for (unsigned i=0; i<levels; ++i) {
            auto v=[t newTextureViewWithPixelFormat:f textureType:MTLTextureType2D levels:NSMakeRange(i,1) slices:all];
            CHECK(v && v.backing==t.backing && v.mipRoot==t && v.mipBase==i && v.mipmapLevelCount==1 &&
                  v.width==(w>>i) && v.height==std::max(1u,h>>i) && !v.bufferOffset);
            CHECK(![v newTextureViewWithPixelFormat:f textureType:MTLTextureType2D levels:NSMakeRange(0,2) slices:all]);
            ImageSpec image{};
            ImageLayout layout{};
            NSUInteger off,pitch;
            CHECK(colorSurface(v,image,layout) && image.baseLevel==i && image.levels==levels && image.viewLevels==1);
            CHECK([t mip:i offset:&off pitch:&pitch] && off==layout.pixelOffset && pitch==v.bytesPerRow);
            CHECK([v mip:0 offset:&off pitch:&pitch] && off==layout.pixelOffset && pitch==layout.rowBytes);
            ImageView sample{};
            CHECK(layout.bytes==t.backing->length() && bindImage(mipImage(v),base,layout.bytes,sample) && sample.pixels==base+off &&
                  sample.metadata==(compressed ? base+4096*i : 0) && sample.layout.compressed==compressed);
            b.width=uint32_t(v.width);
            b.height=uint32_t(v.height);
            b.levels=1;
            b.bytesPerRow=pitch;
            b.chain.base=uint8_t(i);
            b.offset=0;
            CHECK(fragmentView(words.data(),b,layout.bytes,true) && words==sample.sampled);
            CHECK(!fragmentView(words.data(),b,layout.bytes-1,true));
            b.offset=off ? off : 64;
            CHECK(!fragmentView(words.data(),b,layout.bytes,true));
        }
        CHECK(allocated==d.currentAllocatedSize);
        desc.mipmapLevelCount=maxLevels+1;
        CHECK(![d newTextureWithDescriptor:desc]);
        desc.mipmapLevelCount=levels;
        desc.usage|=MTLTextureUsageShaderWrite;
        CHECK(![d newTextureWithDescriptor:desc]);
        desc.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
        desc.pixelFormat=MTLPixelFormatA8Unorm;
        @autoreleasepool {
            auto a8Mip = [d newTextureWithDescriptor:desc];
            CHECK(a8Mip && a8Mip.pixelFormat == MTLPixelFormatA8Unorm &&
                  a8Mip.mipmapLevelCount == levels && a8Mip.storageMode == MTLStorageModePrivate);
        }
        desc.pixelFormat=MTLPixelFormatRGBA32Float;
        CHECK(![d newTextureWithDescriptor:desc]);
    }
    CHECK(!owner && d.currentAllocatedSize==before);
    std::puts("PASS QuartzCore private BGRA8/RG8/R8 and 64x64/128x64 RGBA16F: 76 render and sample views, UBWC policy and BO release");
}

void maskViews(Device d)
{
    using namespace xmetal::a8xx;
    std::array<uint32_t,16> red{};
    for (auto format : {MTLPixelFormatR8Unorm,MTLPixelFormatA8Unorm,MTLPixelFormatRG8Unorm}) @autoreleasepool {
        const auto f = format == MTLPixelFormatR8Unorm ? Format::R8Unorm :
                       format == MTLPixelFormatA8Unorm ? Format::A8Unorm : Format::RG8Unorm;
        const auto cpp = f == Format::RG8Unorm ? 2u : 1u;
        auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:67 height:19 mipmapped:YES];
        desc.storageMode = MTLStorageModeShared;
        desc.usage = MTLTextureUsageShaderRead;
        if (f == Format::R8Unorm) desc.usage |= MTLTextureUsagePixelFormatView;
        auto t = [d newTextureWithDescriptor:desc];
        CHECK(t && t.mipmapLevelCount == 7);
        auto mask = f == Format::R8Unorm ? [t newTextureViewWithPixelFormat:MTLPixelFormatA8Unorm] : t;
        CHECK(mask && mask.backing == t.backing && mask.mipmapLevelCount == t.mipmapLevelCount);
        if (f != Format::R8Unorm) CHECK(![t newTextureViewWithPixelFormat:MTLPixelFormatR8Unorm]);
        for (unsigned level = 0; level < 7; ++level) {
            unsigned w = 67u >> level, h = std::max(1u,19u >> level), stride = (w + 3) * cpp;
            auto region = MTLRegionMake2D(0,0,w,h);
            std::vector<uint8_t> expected(stride*h,0x39), output(expected);
            for (unsigned y=0;y<h;++y) for (unsigned x=0;x<w*cpp;++x)
                expected[y*stride+x] = uint8_t(level*7+y*13+x);
            [t replaceRegion:region mipmapLevel:level slice:0 withBytes:expected.data() bytesPerRow:stride bytesPerImage:0];
            [mask getBytes:output.data() bytesPerRow:stride fromRegion:region mipmapLevel:level];
            CHECK(expected == output);
        }
        ImageSpec spec{f,Placement::Linear,67,19,Sampled};
        spec.levels = spec.viewLevels = 7;
        ImageView view{};
        constexpr uint64_t base = 0x10000000;
        CHECK(bindImage(spec,base,t.allocatedSize,view) && view.layout.rowBytes == t.bytesPerRow);
        if (f == Format::R8Unorm) red = view.sampled;
        else CHECK(red != view.sampled);
        uint32_t words[1024]{}, used=0;
        CHECK(emitMipmaps(spec,base,view.layout.bytes,words,1024,used) && used);
        desc.usage |= MTLTextureUsageShaderWrite;
        CHECK(![d newTextureWithDescriptor:desc]);
    }
    std::puts("PASS QuartzCore R8 to A8 view, A8/R8/RG8 upload and 21 mip levels, native descriptors and mip packets");
}
#endif

[[maybe_unused]] void mipViews(Device d)
{
    for (auto f : {MTLPixelFormatRGBA8Unorm,MTLPixelFormatBGRA8Unorm,MTLPixelFormatRGBA8Unorm_sRGB,
                   MTLPixelFormatBGRA8Unorm_sRGB,MTLPixelFormatRGBA16Float}) @autoreleasepool {
        const size_t cpp = f == MTLPixelFormatRGBA16Float ? 8 : 4;
        auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:67 height:19 mipmapped:YES];
        desc.storageMode = MTLStorageModeShared;
        desc.usage = MTLTextureUsageShaderRead;
        auto root = [d newTextureWithDescriptor:desc];
        CHECK(root && root.mipmapLevelCount == 7);
        std::array<std::vector<uint8_t>,7> expected;
        for (unsigned i = 0; i < 7; ++i) {
            const auto w = 67u >> i, h = std::max(1u,19u >> i);
            expected[i].assign(cpp*w*h,uint8_t(i+11));
            [root replaceRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:i withBytes:expected[i].data() bytesPerRow:w*cpp];
        }
        auto mid = [root newTextureViewWithPixelFormat:f textureType:MTLTextureType2D levels:NSMakeRange(1,4) slices:all];
        auto leaf = [mid newTextureViewWithPixelFormat:f textureType:MTLTextureType2D levels:NSMakeRange(1,2) slices:all];
        CHECK(mid && mid.width == 33 && mid.height == 9 && mid.mipmapLevelCount == 4);
        CHECK(leaf && leaf.width == 16 && leaf.height == 4 && leaf.mipmapLevelCount == 2 &&
              leaf.parentRelativeLevel == 1 && leaf.parentTexture == mid && !leaf.bufferOffset && !leaf.buffer);
        uint64_t mark = UINT64_MAX;
        [leaf replaceRegion:MTLRegionMake2D(7,1,1,1) mipmapLevel:1 withBytes:&mark bytesPerRow:cpp];
        std::memset(expected[3].data()+15*cpp,255,cpp);
#if !defined(XMETAL_APPLE_REFERENCE)
        CHECK(![mid newTextureViewWithPixelFormat:f textureType:MTLTextureType2D levels:NSMakeRange(2,3) slices:all]);
        CHECK(![mid newTextureViewWithPixelFormat:f textureType:MTLTextureType2D levels:NSMakeRange(1,NSUIntegerMax) slices:all]);
        desc.mipmapLevelCount = 8;
        CHECK(![d newTextureWithDescriptor:desc]);
        desc.mipmapLevelCount = 7;
        desc.usage = MTLTextureUsageShaderWrite;
        CHECK(![d newTextureWithDescriptor:desc]);
        desc.usage = MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite;
        auto storage = [d newTextureWithDescriptor:desc];
        if (f==MTLPixelFormatRGBA8Unorm_sRGB || f==MTLPixelFormatBGRA8Unorm_sRGB) CHECK(!storage);
        else {
            CHECK(storage && storage.mipmapLevelCount==7);
            for (unsigned i=0;i<7;++i) {
                unsigned w=67u>>i,h=std::max(1u,19u>>i);
                [storage replaceRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:i withBytes:expected[i].data() bytesPerRow:w*cpp];
            }
            for (unsigned i=0;i<7;++i) {
                unsigned w=67u>>i,h=std::max(1u,19u>>i);
                std::vector<uint8_t> data(w*h*cpp);
                [storage getBytes:data.data() bytesPerRow:w*cpp fromRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:i];
                CHECK(data==expected[i]);
            }
        }
#endif
        for (unsigned i = 0; i < 7; ++i) {
            const auto w = 67u >> i, h = std::max(1u,19u >> i);
            const size_t stride = cpp*(w+4);
            std::vector<uint8_t> read(stride*(h+2),0xac), guarded = read;
            for (unsigned y = 0; y < h; ++y)
                std::memcpy(guarded.data()+stride*(y+1),expected[i].data()+y*w*cpp,w*cpp);
            [root getBytes:read.data()+stride bytesPerRow:stride fromRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:i];
            CHECK(read == guarded);
        }
    }
    std::puts("PASS 35 mip levels, five nested views, isolated subregions and row guards");
}

#if !defined(XMETAL_APPLE_REFERENCE)
void reject(Device d)
{
    const auto format = MTLPixelFormatBGRA8Unorm;
    auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
    desc.storageMode = MTLStorageModeShared;
    auto t = [d newTextureWithDescriptor:desc];
    CHECK(t);
    CHECK(![t newTextureViewWithPixelFormat:MTLPixelFormatInvalid]);
    CHECK(![t newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm]);
    CHECK(![t newTextureViewWithPixelFormat:format textureType:MTLTextureType2DArray levels:all slices:all]);
    for (NSRange range : {NSMakeRange(0,0), NSMakeRange(1,1), NSMakeRange(0,2), NSMakeRange(NSUIntegerMax,2)}) {
        CHECK(![t newTextureViewWithPixelFormat:format textureType:MTLTextureType2D levels:range slices:all]);
        CHECK(![t newTextureViewWithPixelFormat:format textureType:MTLTextureType2D levels:all slices:range]);
    }
    auto swapped = identity;
    swapped.red = MTLTextureSwizzleBlue;
    auto swView = [t newTextureViewWithPixelFormat:format textureType:MTLTextureType2D levels:all slices:all swizzle:swapped];
    CHECK(swView && swView.parentTexture == t && swView.swizzle.red == MTLTextureSwizzleBlue);
    auto invalid = swapped;
    invalid.alpha = MTLTextureSwizzle(0xff);
    CHECK(![t newTextureViewWithPixelFormat:format textureType:MTLTextureType2D levels:all slices:all swizzle:invalid]);
    auto rtOnlyDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
    rtOnlyDesc.storageMode = MTLStorageModeShared;
    rtOnlyDesc.usage = MTLTextureUsageRenderTarget;
    auto rtOnly = [d newTextureWithDescriptor:rtOnlyDesc];
    CHECK(rtOnly && ![rtOnly newTextureViewWithPixelFormat:format textureType:MTLTextureType2D
                                                    levels:all slices:all swizzle:swapped]);
    if (@available(macOS 26.0, iOS 26.0, *)) {
        CHECK(![t newTextureViewWithDescriptor:(id)[UnrelatedView new]]);
        auto view = [MTLTextureViewDescriptor new];
        view.pixelFormat = format;
        view.swizzle = swapped;
        auto descSwView = [t newTextureViewWithDescriptor:view];
        CHECK(descSwView && descSwView.swizzle.red == MTLTextureSwizzleBlue);
        view.swizzle = invalid;
        CHECK(![t newTextureViewWithDescriptor:view]);
        if (@available(macOS 27.0, iOS 27.0, *)) {
            if ([view respondsToSelector:@selector(setMinLOD:)]) {
                view.swizzle = identity;
                view.minLOD = 0.5f;
                CHECK(![t newTextureViewWithDescriptor:view]);
            }
        }
    }
#if defined(XMETAL_FDL)
    {
        auto rtSampleDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
        rtSampleDesc.storageMode = MTLStorageModeShared;
        rtSampleDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        auto rtSample = [d newTextureWithDescriptor:rtSampleDesc];
        CHECK(rtSample);
        auto swRtView = [rtSample newTextureViewWithPixelFormat:format textureType:MTLTextureType2D
                                                         levels:all slices:all swizzle:swapped];
        CHECK(swRtView && swRtView.swizzle.red == MTLTextureSwizzleBlue &&
              swRtView.usage == MTLTextureUsageShaderRead);
        xmetal::a8xx::ImageSpec spec{};
        xmetal::a8xx::ImageLayout layout{};
        CHECK(attachmentSurface(rtSample, spec, layout));
        CHECK(!attachmentSurface(swRtView, spec, layout));
    }
    {
        auto dsDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8
                                                                         width:64 height:64 mipmapped:NO];
        dsDesc.storageMode = MTLStorageModePrivate;
        dsDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        auto ds = [d newTextureWithDescriptor:dsDesc];
        CHECK(ds && ds.stencilOffset >= 4096 && !(ds.stencilOffset & 4095) && ds.stencilBytes && ds.stencilRowBytes);
        auto x32 = [ds newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
        CHECK(x32 && x32.parentTexture == ds && x32.pixelFormat == MTLPixelFormatX32_Stencil8 &&
              x32.usage == MTLTextureUsageShaderRead && x32.stencilOffset == ds.stencilOffset &&
              x32.bytesPerRow == ds.stencilRowBytes);
        xmetal::a8xx::ImageSpec spec{};
        xmetal::a8xx::ImageLayout layout{};
        CHECK(!attachmentSurface(x32, spec, layout));
        auto swX32 = [ds newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8 textureType:MTLTextureType2D
                                                levels:all slices:all
                                               swizzle:MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleZero,
                                                                                     MTLTextureSwizzleZero, MTLTextureSwizzleOne)];
        CHECK(swX32 && swX32.usage == MTLTextureUsageShaderRead && swX32.swizzle.alpha == MTLTextureSwizzleOne);
        dsDesc.usage = MTLTextureUsageRenderTarget;
        auto dsNoRead = [d newTextureWithDescriptor:dsDesc];
        CHECK(dsNoRead && ![dsNoRead newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8]);
        dsDesc.storageMode = MTLStorageModeMemoryless;
        auto dsMem = [d newTextureWithDescriptor:dsDesc];
        CHECK(dsMem && ![dsMem newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8]);
    }
    for (MTLTextureUsage usage : {MTLTextureUsage(MTLTextureUsageUnknown),
                                  MTLTextureUsage(MTLTextureUsageShaderRead),
                                  MTLTextureUsage(MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite)}) {
        for (BOOL opt : {YES, NO}) {
            auto pd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                         width:1 height:1 mipmapped:NO];
            pd.storageMode = MTLStorageModePrivate;
            pd.usage = usage;
            pd.allowGPUOptimizedContents = opt;
            auto pt = [d newTextureWithDescriptor:pd];
            CHECK(pt && pt.storageMode == MTLStorageModePrivate && pt.usage == usage && pt.allocatedSize);
            if (usage == MTLTextureUsageShaderRead) {
                auto pv = [pt newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm textureType:MTLTextureType2D
                                                     levels:all slices:all swizzle:swapped];
                CHECK(pv && pv.parentTexture == pt && pv.swizzle.red == MTLTextureSwizzleBlue);
            }
        }
    }
#endif
}
#endif
#if defined(XMETAL_FDL)
void arraySliceViews(Device d)
{
    constexpr NSUInteger aw = 17, ah = 11, slices = 4;
    auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                   width:aw height:ah mipmapped:NO];
    desc.textureType = MTLTextureType2DArray;
    desc.arrayLength = slices;
    desc.storageMode = MTLStorageModeShared;
    desc.usage = MTLTextureUsageShaderRead;
    auto arr = [d newTextureWithDescriptor:desc];
    CHECK(arr && arr.textureType == MTLTextureType2DArray && arr.arrayLength == slices && !arr.parentRelativeSlice);
    const auto region = MTLRegionMake2D(0, 0, aw, ah);
    const size_t rowBytes = aw * 4;
    std::array<std::vector<uint8_t>, slices> expected;
    for (NSUInteger s = 0; s < slices; ++s) {
        expected[s].resize(rowBytes * ah);
        for (size_t i = 0; i < expected[s].size(); ++i)
            expected[s][i] = uint8_t(((s + 1) * 37 + i * 13) & 0xff);
        [arr replaceRegion:region mipmapLevel:0 slice:s withBytes:expected[s].data() bytesPerRow:rowBytes bytesPerImage:0];
    }
    auto v2 = [arr newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm textureType:MTLTextureType2D
                                          levels:all slices:NSMakeRange(2, 1)];
    CHECK(v2 && v2.textureType == MTLTextureType2D && v2.arrayLength == 1 &&
          v2.parentTexture == arr && v2.parentRelativeSlice == 2 && !v2.buffer && !v2.bufferOffset);
    std::vector<uint8_t> got(rowBytes * ah, 0);
    [v2 getBytes:got.data() bytesPerRow:rowBytes fromRegion:region mipmapLevel:0];
    CHECK(got == expected[2]);
    for (size_t i = 0; i < expected[2].size(); ++i) expected[2][i] = uint8_t((0xa5 ^ (i * 7)) & 0xff);
    [v2 replaceRegion:region mipmapLevel:0 withBytes:expected[2].data() bytesPerRow:rowBytes];
    for (NSUInteger s = 0; s < slices; ++s) {
        std::fill(got.begin(), got.end(), 0);
        [arr getBytes:got.data() bytesPerRow:rowBytes bytesPerImage:0 fromRegion:region mipmapLevel:0 slice:s];
        CHECK(got == expected[s]);
    }
    auto sub = [arr newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm textureType:MTLTextureType2DArray
                                           levels:all slices:NSMakeRange(1, 2)];
    CHECK(sub && sub.textureType == MTLTextureType2DArray && sub.arrayLength == 2 &&
          sub.parentTexture == arr && sub.parentRelativeSlice == 1);
    for (NSUInteger s = 0; s < 2; ++s) {
        std::fill(got.begin(), got.end(), 0);
        [sub getBytes:got.data() bytesPerRow:rowBytes bytesPerImage:0 fromRegion:region mipmapLevel:0 slice:s];
        CHECK(got == expected[1 + s]);
    }
    auto nested = [sub newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm textureType:MTLTextureType2D
                                              levels:all slices:NSMakeRange(1, 1)];
    CHECK(nested && nested.textureType == MTLTextureType2D && nested.parentTexture == sub &&
          nested.parentRelativeSlice == 1);
    std::fill(got.begin(), got.end(), 0);
    [nested getBytes:got.data() bytesPerRow:rowBytes fromRegion:region mipmapLevel:0];
    CHECK(got == expected[2]);
    CHECK(![arr newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm textureType:MTLTextureType2D
                                       levels:all slices:NSMakeRange(4, 1)]);
    CHECK(![arr newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm textureType:MTLTextureType2D
                                       levels:all slices:NSMakeRange(1, 2)]);
    CHECK(![arr newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm textureType:MTLTextureType2DArray
                                       levels:all slices:NSMakeRange(2, 3)]);
    std::puts("PASS 2DArray slice != 0 2D views, subrange array views and nested slice offsets");
}

void crossFormatAndWriteCombinedViews(Device d)
{
    @autoreleasepool {
        auto wcDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                         width:13 height:7 mipmapped:NO];
        wcDesc.storageMode = MTLStorageModeShared;
        wcDesc.cpuCacheMode = MTLCPUCacheModeWriteCombined;
        wcDesc.usage = MTLTextureUsageShaderRead;
        auto wc = [d newTextureWithDescriptor:wcDesc];
        CHECK(wc && wc.cpuCacheMode == MTLCPUCacheModeWriteCombined);
        std::vector<uint8_t> src(13 * 7 * 4), dst(13 * 7 * 4, 0);
        for (size_t i = 0; i < src.size(); ++i) src[i] = uint8_t((i * 19 + 5) & 0xff);
        [wc replaceRegion:MTLRegionMake2D(0, 0, 13, 7) mipmapLevel:0 withBytes:src.data() bytesPerRow:13 * 4];
        [wc getBytes:dst.data() bytesPerRow:13 * 4 fromRegion:MTLRegionMake2D(0, 0, 13, 7) mipmapLevel:0];
        CHECK(src == dst);
    }
    @autoreleasepool {
        auto a8Desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatA8Unorm
                                                                         width:19 height:9 mipmapped:NO];
        a8Desc.storageMode = MTLStorageModeShared;
        a8Desc.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
        auto a8 = [d newTextureWithDescriptor:a8Desc];
        CHECK(a8);
        auto r8 = [a8 newTextureViewWithPixelFormat:MTLPixelFormatR8Unorm];
        CHECK(r8 && r8.pixelFormat == MTLPixelFormatR8Unorm && r8.parentTexture == a8 && r8.backing == a8.backing);
        auto back = [r8 newTextureViewWithPixelFormat:MTLPixelFormatA8Unorm];
        CHECK(back && back.pixelFormat == MTLPixelFormatA8Unorm && back.parentTexture == r8);
        const uint8_t px = 0x7e;
        uint8_t readPx = 0;
        [a8 replaceRegion:MTLRegionMake2D(18, 8, 1, 1) mipmapLevel:0 withBytes:&px bytesPerRow:1];
        [r8 getBytes:&readPx bytesPerRow:1 fromRegion:MTLRegionMake2D(18, 8, 1, 1) mipmapLevel:0];
        CHECK(readPx == px);
        auto r8Srgb = [r8 newTextureViewWithPixelFormat:MTLPixelFormatR8Unorm_sRGB];
        CHECK(r8Srgb && r8Srgb.pixelFormat == MTLPixelFormatR8Unorm_sRGB);
        CHECK(![r8Srgb newTextureViewWithPixelFormat:MTLPixelFormatA8Unorm]);
    }
    @autoreleasepool {
        auto rgDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG8Unorm
                                                                         width:16 height:8 mipmapped:NO];
        rgDesc.storageMode = MTLStorageModeShared;
        rgDesc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
        auto rg = [d newTextureWithDescriptor:rgDesc];
        CHECK(rg);
        auto rgSrgb = [rg newTextureViewWithPixelFormat:MTLPixelFormatRG8Unorm_sRGB];
        CHECK(rgSrgb && rgSrgb.pixelFormat == MTLPixelFormatRG8Unorm_sRGB &&
              !(rgSrgb.usage & MTLTextureUsageShaderWrite));
        auto rgBack = [rgSrgb newTextureViewWithPixelFormat:MTLPixelFormatRG8Unorm];
        CHECK(rgBack && rgBack.pixelFormat == MTLPixelFormatRG8Unorm);
    }
    for (auto pair : {std::pair{MTLPixelFormatRGBA8Unorm, MTLPixelFormatRGBA8Unorm_sRGB},
                      std::pair{MTLPixelFormatBGRA8Unorm, MTLPixelFormatBGRA8Unorm_sRGB}}) @autoreleasepool {
        auto pd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pair.first
                                                                     width:32 height:16 mipmapped:NO];
        pd.storageMode = MTLStorageModePrivate;
        pd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
        auto pt = [d newTextureWithDescriptor:pd];
        CHECK(pt);
        auto pv = [pt newTextureViewWithPixelFormat:pair.second];
        CHECK(pv && pv.pixelFormat == pair.second && pv.parentTexture == pt && pv.backing == pt.backing);
        auto pb = [pv newTextureViewWithPixelFormat:pair.first];
        CHECK(pb && pb.pixelFormat == pair.first && pb.parentTexture == pv);
    }
    for (auto pair : {std::pair{MTLPixelFormatR8Unorm, MTLPixelFormatA8Unorm},
                      std::pair{MTLPixelFormatR8Unorm, MTLPixelFormatR8Unorm_sRGB},
                      std::pair{MTLPixelFormatR8Unorm, MTLPixelFormatR8Snorm},
                      std::pair{MTLPixelFormatR8Snorm, MTLPixelFormatR8Unorm},
                      std::pair{MTLPixelFormatR8Snorm, MTLPixelFormatA8Unorm},
                      std::pair{MTLPixelFormatR8Snorm, MTLPixelFormatR8Unorm_sRGB},
                      std::pair{MTLPixelFormatRG8Unorm, MTLPixelFormatRG8Unorm_sRGB}}) @autoreleasepool {
        auto pd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pair.first
                                                                     width:32 height:16 mipmapped:NO];
        pd.storageMode = MTLStorageModePrivate;
        pd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
        auto pt = [d newTextureWithDescriptor:pd];
        CHECK(pt);
        auto pv = [pt newTextureViewWithPixelFormat:pair.second];
        CHECK(pv && pv.pixelFormat == pair.second && pv.parentTexture == pt && pv.backing == pt.backing);
        auto pb = [pv newTextureViewWithPixelFormat:pair.first];
        CHECK(pb && pb.pixelFormat == pair.first && pb.parentTexture == pv);
    }
    @autoreleasepool {
        auto snDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Snorm
                                                                         width:32 height:16 mipmapped:NO];
        snDesc.storageMode = MTLStorageModePrivate;
        snDesc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
        snDesc.allowGPUOptimizedContents = YES;
        auto snPriv = [d newTextureWithDescriptor:snDesc];
        CHECK(snPriv && snPriv.pixelFormat == MTLPixelFormatR8Snorm && snPriv.usage == 0x13 &&
              snPriv.allowGPUOptimizedContents && snPriv.allocatedSize > 0);
        auto snAsUnorm = [snPriv newTextureViewWithPixelFormat:MTLPixelFormatR8Unorm];
        CHECK(snAsUnorm && snAsUnorm.pixelFormat == MTLPixelFormatR8Unorm &&
              snAsUnorm.parentTexture == snPriv && snAsUnorm.backing == snPriv.backing);
        snDesc.storageMode = MTLStorageModeShared;
        snDesc.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
        auto snShared = [d newTextureWithDescriptor:snDesc];
        CHECK(snShared);
        auto unormView = [snShared newTextureViewWithPixelFormat:MTLPixelFormatR8Unorm];
        CHECK(unormView && unormView.backing == snShared.backing);
        const uint8_t snormByte = 0x80;
        uint8_t outByte = 0;
        [snShared replaceRegion:MTLRegionMake2D(7, 3, 1, 1) mipmapLevel:0 withBytes:&snormByte bytesPerRow:1];
        [unormView getBytes:&outByte bytesPerRow:1 fromRegion:MTLRegionMake2D(7, 3, 1, 1) mipmapLevel:0];
        CHECK(outByte == 0x80);
        auto q = [d newCommandQueue];
        auto dstDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Snorm
                                                                          width:32 height:16 mipmapped:NO];
        dstDesc.storageMode = MTLStorageModeShared;
        dstDesc.usage = MTLTextureUsageShaderRead;
        auto snDst = [d newTextureWithDescriptor:dstDesc];
        CHECK(snDst);
        auto cmd = [q commandBuffer];
        auto blit = [cmd blitCommandEncoder];
        [blit copyFromTexture:snShared toTexture:snDst];
        [blit endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
        outByte = 0;
        [snDst getBytes:&outByte bytesPerRow:1 fromRegion:MTLRegionMake2D(7, 3, 1, 1) mipmapLevel:0];
        CHECK(outByte == 0x80);
    }
    std::puts("PASS WriteCombined CPU copy, R8<->A8/R8Snorm, R8/RG8 sRGB and Private cross-format views");
}

struct FlexCapture final : Channel {
    HostChannel host;
    struct Imported {
        uint64_t va = 0, bytes = 0;
        void *base = nullptr;
        uint32_t permissions = 0;
    };
    std::map<uint64_t, Imported> imported;
    uint64_t nextImport = 0x100000100ULL;
    std::vector<uint32_t> lastIBWords;
    std::vector<uint32_t> lastDescWords;
    uint64_t lastDescVA = 0;
    explicit FlexCapture(Events &e) : host(e)
    {
        host.params.flags |= NativeAdrenoParamsHostImport | NativeAdrenoParamsOwnedCoherent |
                             NativeAdrenoParamsImportRwCoherent | NativeAdrenoParamsImportUncachedProbe;
        host.params.max_bo_bytes = 16u << 20;
        host.device.va_size = 64u << 20;
        host.allowPrivateBuffers = true;
    }
    IOReturn map(uint32_t token, void **ptr, uint64_t *n) override { return host.map(token, ptr, n); }
    IOReturn unmap(uint32_t token, void *ptr) override { return host.unmap(token, ptr); }
    IOReturn close() override { imported.clear(); return host.close(); }
    IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t m) override
    {
        if (method == NativeAdrenoMethodBoImport) {
            NativeAdrenoAbiBoImport req{};
            CHECK(in && n == sizeof(req) && out && m == sizeof(NativeAdrenoAbiBoAllocReply));
            std::memcpy(&req, in, n);
            const uint64_t handle = nextImport++;
            imported[handle] = {0, req.bytes, reinterpret_cast<void *>(uintptr_t(req.address)), 0};
            NativeAdrenoAbiBoAllocReply reply{handle};
            std::memcpy(out, &reply, m);
            return kIOReturnSuccess;
        }
        if (method == NativeAdrenoMethodBoMap) {
            NativeAdrenoAbiBoMap req{};
            CHECK(in && n == sizeof(req));
            std::memcpy(&req, in, n);
            auto it = imported.find(req.handle);
            if (it != imported.end()) {
                it->second.va = req.iova;
                it->second.permissions = req.permissions;
                NativeAdrenoAbiBoMapReply reply{req.iova};
                CHECK(out && m == sizeof(reply));
                std::memcpy(out, &reply, m);
                return kIOReturnSuccess;
            }
            return host.call(method, in, n, out, m);
        }
        if (method == NativeAdrenoMethodBoFree) {
            NativeAdrenoAbiBoFree req{};
            CHECK(in && n == sizeof(req));
            std::memcpy(&req, in, n);
            if (imported.erase(req.handle)) return kIOReturnSuccess;
            return host.call(method, in, n, out, m);
        }
        if (method == NativeAdrenoMethodWaitFence) {
            NativeAdrenoAbiWaitFence w{};
            CHECK(in && n == sizeof(w) && !out && !m && host.busy);
            std::memcpy(&w, in, n);
            CHECK(w.fence == host.events.submissions && w.timeout_ns > 0);
            const auto &ibBO = host.bo(host.ib.handle);
            lastIBWords.resize(host.ib.bytes / 4);
            std::memcpy(lastIBWords.data(), ibBO.data, host.ib.bytes);
            lastDescWords.clear();
            lastDescVA = 0;
            // Capture descriptor BO referenced by A840 GeneralCompute UAV load (0xa9f8) or texture base (0xa9e6).
            for (size_t i = 0; i + 2 < lastIBWords.size(); ++i) {
                const uint32_t masked = lastIBWords[i] & 0xf7ffff7fu;
                if (masked == (0x40000002u | (0xa9e6u << 8)) || masked == (0x40000002u | (0xa9f8u << 8))) {
                    const uint64_t addr = lastIBWords[i + 1] | (uint64_t(lastIBWords[i + 2]) << 32);
                    for (const auto &[hid, bo] : host.bos) {
                        if (bo.va && addr >= bo.va && addr < bo.va + bo.bytes) {
                            lastDescVA = bo.va;
                            lastDescWords.resize(bo.bytes / 4);
                            std::memcpy(lastDescWords.data(), bo.data, bo.bytes);
                            break;
                        }
                    }
                    if (!lastDescWords.empty()) break;
                }
            }
            ++host.events.waits;
            host.busy = false;
            return kIOReturnSuccess;
        }
        return host.call(method, in, n, out, m);
    }
};

IOSurfaceRef makeTestIOSurface(size_t w, size_t h, size_t bpe, uint32_t fourcc)
{
    const size_t align = std::max<size_t>(64, 16 * bpe);
    const size_t pitch = (w * bpe + align - 1) & ~(align - 1);
    const size_t alloc = (pitch * h + 4095) & ~size_t(4095);
    NSDictionary *props = @{
        (__bridge NSString *)kIOSurfaceWidth: @(w),
        (__bridge NSString *)kIOSurfaceHeight: @(h),
        (__bridge NSString *)kIOSurfaceBytesPerElement: @(bpe),
        (__bridge NSString *)kIOSurfaceBytesPerRow: @(pitch),
        (__bridge NSString *)kIOSurfaceAllocSize: @(alloc),
        (__bridge NSString *)kIOSurfacePixelFormat: @(fourcc),
    };
    return IOSurfaceCreate((__bridge CFDictionaryRef)props);
}

void iosurfaceShaderWriteAndPublish()
{
    Events e{};
    auto ch = std::make_unique<FlexCapture>(e);
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(ch), session));
    @autoreleasepool {
        auto *dev = [[xMetalDevice alloc] initWithSession:session];
        auto *queue = [dev newCommandQueue];
        struct FormatCase {
            uint32_t fourcc;
            size_t bpe;
            MTLPixelFormat pixel;
            bool testPublish;
        };
        constexpr FormatCase cases[] = {
            {0x42475241u, 4, MTLPixelFormatBGRA8Unorm, true},   // BGRA
            {0x52474241u, 4, MTLPixelFormatRGBA8Unorm, true},   // RGBA
            {0x6c313072u, 4, MTLPixelFormatBGR10A2Unorm, true}, // l10r
            {0x52476841u, 8, MTLPixelFormatRGBA16Float, true},  // RGhA
            {0x4c303038u, 1, MTLPixelFormatR8Unorm, true},      // L008 -> R8
            {0x4c303038u, 1, MTLPixelFormatA8Unorm, true},      // L008 -> A8
            {0x32433038u, 2, MTLPixelFormatRG8Unorm, true},     // 2C08 -> RG8
            {0x4c303068u, 2, MTLPixelFormatR16Float, true},     // L00h -> R16F
            {0x32433068u, 4, MTLPixelFormatRG16Float, true},    // 2C0h -> RG16F
        };
        for (const auto &c : cases) @autoreleasepool {
            IOSurfaceRef surf = makeTestIOSurface(64, 64, c.bpe, c.fourcc);
            CHECK(surf);
            auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:c.pixel
                                                                           width:64 height:64 mipmapped:NO];
            desc.storageMode = MTLStorageModeShared;
            desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
            auto tex = [dev newTextureWithDescriptor:desc iosurface:surf plane:0];
            CHECK(tex && tex.iosurface == surf && tex.pixelFormat == c.pixel && tex.usage == desc.usage);
            if (c.testPublish) {
                const uint32_t seedBefore = IOSurfaceGetSeed(surf);
                auto srcBuf = [dev newBufferWithLength:64 * c.bpe options:MTLResourceStorageModeShared];
                std::memset(srcBuf.contents, 0x33, srcBuf.length);
                auto cmd = [queue commandBuffer];
                auto blit = [cmd blitCommandEncoder];
                [blit copyFromBuffer:srcBuf sourceOffset:0 sourceBytesPerRow:64 * c.bpe sourceBytesPerImage:0
                          sourceSize:MTLSizeMake(64, 1, 1) toTexture:tex destinationSlice:0 destinationLevel:0
                   destinationOrigin:MTLOriginMake(0, 0, 0)];
                [blit endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
                CHECK(IOSurfaceGetSeed(surf) != seedBefore);
            }
            tex = nil;
            // Verify Untracked + ShaderWrite succeeds.
            desc.hazardTrackingMode = MTLHazardTrackingModeUntracked;
            desc.usage = MTLTextureUsageShaderWrite;
            auto utTex = [dev newTextureWithDescriptor:desc iosurface:surf plane:0];
            CHECK(utTex && utTex.hazardTrackingMode == MTLHazardTrackingModeUntracked &&
                  utTex.usage == MTLTextureUsageShaderWrite);
            utTex = nil;
            CFRelease(surf);
        }
        // Verify ShaderRead | RenderTarget | PixelFormatView with non-identity swizzle on IOSurface.
        @autoreleasepool {
            IOSurfaceRef bgraSurf = makeTestIOSurface(64, 64, 4, 0x42475241u);
            CHECK(bgraSurf);
            auto swDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                             width:64 height:64 mipmapped:NO];
            swDesc.storageMode = MTLStorageModeShared;
            swDesc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView;
            swDesc.swizzle = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleBlue, MTLTextureSwizzleGreen,
                                                           MTLTextureSwizzleRed, MTLTextureSwizzleAlpha);
            auto swTex = [dev newTextureWithDescriptor:swDesc iosurface:bgraSurf plane:0];
            CHECK(swTex && swTex.swizzle.red == MTLTextureSwizzleBlue);
            xmetal::a8xx::ImageSpec spec{};
            xmetal::a8xx::ImageLayout layout{};
            CHECK(attachmentSurface(swTex, spec, layout) && spec.swizzle == xmetal::a8xx::identitySwizzle);
            swTex = nil;
            CFRelease(bgraSurf);
        }
    }
    CHECK(!session->close());
    std::puts("PASS IOSurface ShaderWrite/Untracked/swizzle, L008/2C08/L00h/2C0h and publish() seed sync");
}

static NSData *generalSmokeMetallibData()
{
    static NSString *const kBase64 =
        @"TVRMQgEAAgAJAACCGwAAANITAAAAAAAAWAAAAAAAAACCAAAAAAAAAOIAAAAAAAAACAAAAAAAAADqAAAA"
        @"AAAAAAgAAAAAAAAA8gAAAAAAAADgEgAAAAAAAAEAAACCAAAATkFNRQ0AZ2VuZXJhbFNtb2tlAFRZUEUB"
        @"AAJIQVNIIABb/E4B8Wk0NS4Gbf2Sizz0+2R5E3pHEQhboP70mE9Z501EU1oIAOASAAAAAAAAT0ZGVBgA"
        @"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAVkVSUwgAAgAJAAQAAQBFTkRURU5EVAQAAABFTkRUBAAAAEVO"
        @"RFTewBcLAAAAABQAAADMEgAA/////0JDwN41FAAAAwAAAGIMMCSAEAXIFAAAACEMAAAyBAAACwIhAAIA"
        @"AAAWAAAAB4EjkUHIBEkGEDI5kgGEDCUFCBkeBItigBhFAkKSC0LEEDIUOAgYSwoyYohIcMQhI0QSh4wQ"
        @"QZICZMgIsRQgQ0aIIMkBMmKEGCooKpAxfLBckSDGyAAAAIkgAAArAAAAMiKICSBiRgAhKySYGCElJJgY"
        @"GScMhaSQYGJkXCAkZoJADEYA5gjAYBAhCIYRiGAQYRCQkqaIEib/n4hroiLit4d/GiMABhGKACNpiihh"
        @"8n8JYJ6FiP5pjAAYRDiEGYBBhGQYRhACowACYRiIsgQLMUYIEnKGEYjEGICxQEFAkSGAIAhoMkISUDVH"
        @"gBwBuoYRhGSOIDAKZiCZtmhJEtBmhGyhbiBABYI5AlAAAFEYAACgAAAAG+oj+P////8BWAPAFAAJ6AMi"
        @"HOABHuThHfChDcyhHtxhHNrAHOChDdohHOgBHQB6kId6KAeAMAd5CId2KIc2gId3SAd3oIdykAcgHNiB"
        @"HQCiHdLBHdqAHcrhHMKBHdrAHsphHOjhHeShDe4hHciBHtABiAM5wANgcId3aANxqId0YAd6SAd3mAeA"
        @"cId3aIN0cAdzmIc2MAd4aIN2CAd6QAeAHuShHsoBINzhHdrAHcLBHeahDcwBHtqgHcKBHtABoAd5qIdy"
        @"AAh3eIc2mId0OAd3KAdyaAN9KAd5eId5aANzgIc2aIdwoAd0AOhBHuqhHADCHd6hDehBHsIBHuAhHdzh"
        @"HNqgHcKBHtABoAd5qIdyAIh5oIdwGId1aAN4kId3oIdyGAd6eAd5aANxqAdzMIdykIc2mId00IdyAPAA"
        @"IOrBHeYhHMyhHNrAHOChDdohHOgBHQB6kId6KAdgQycEwAKQAkAHQzikgzy0gTjUgzmYQznIQxu4wzu0"
        @"QTiwQzqEwzwAG7pBABaAFIBqCId0kIc2EId6MAdzKAd5aAN3eIc2CAd2SIdwmAdgg0EUwAJUG7bCABaA"
        @"FIZwSAd5aANxqAdzMIdykIc2cId3aINwYId0CId5ADYQxgGQwgbiQABS2EAgCUAKG5zk/////wfAFAA/"
        @"AP4AkAAK6IMNivL/////A9AGgCkAEtAHG4glAJYNCvP/////A7AGgCkAEtAHG6Dm/////wegDYA1AEwB"
        @"8ANAAiqgDzYYTgAsQLXBeARgAaoNCPT/////AyABFNAHG5jo/////wegDYA1ACSgAvpgAyL9/////wCs"
        @"ASABfbABmf7///9/ANoAkIA+AAAAAEkYAAAJAAAAE5BAGIjCOJAJQTJBUJYJATNhaJxnQgBNGCLnmRBI"
        @"E4RpAQAAE7JwSAd5sAM6+AV7kIM8aINwgAd4YIdyaIN0eId5kIM7cAM4cAM42HAb5dAG8KAHdkAHemAH"
        @"dKAHdkAHbZAOcaAHeKAHeNAG6YAHeoAHeoAHbZAOcWAHehAHdqAHcWAHbZAOcyAHejAHcqAHcyAHbZAO"
        @"dkAHemAHdKAHdkAHbWAOcyAHejAHcqAHcyAHbWAOdkAHemAHdKAHdkAHbWAPcWAHehAHdqAHcWAHbWAP"
        @"ckAHejAHcqAHcyAHbWAPcyAHejAHcqAHcyAHbWAPdIAHemAHdKAHdkAHbWAPdkAHemAHdKAHdkAHbWAP"
        @"eWAHehAHcoAHehAHcoAHbWAPcSAHeKAHcSAHeKAHcSAHeNAG9hAHeSAHeiAHdWAHeiAHdWAHbWAPclAH"
        @"dqAHclAHdqAHclAHdtAG9lAHcSAHelAHcSAHelAHcSAHbWAPcQAHckAHehAHcCAHdKAHcQAHckAHbeAO"
        @"eKAHcWAHejAHcqARwpCMQTREBCws4yjEkApgGAAAAgAAAAEAAAAAAAYYUjGXAwSAAAAAIAAAAAAAwABD"
        @"qjHQIiAABgAAAAEAAAAAAAYYUvWBMwEBQAAAAAgAAAAAADDAkGoVrgoIAAEAAEAAAAAAAIABhlTisG1A"
        @"ABQAAAACAAAAAAAMMKTqh60DAkAAAAAQAAAAAABgAIkNAkVpCAAAskAADAAAADIemBQZEUyQjAkmR8YE"
        @"QwqKoAQKoRzKpwAFCqJASmIEoAxKoRgoHAEgcCxhGwAAALEYAAClAAAAMwiAHMThHGYUAT2IQziEw4xC"
        @"gAd5eAdzmHEM5gAP7RAO9IAOMwxCHsLBHc6hHGYwBT2IQziEgxvMAz3IQz2MAz3MeIx0cAd7CAd5SIdw"
        @"cAd6cAN2eIdwIIcZzBEO7JAO4TAPbjAP4/AO8FAOMxDEHd4hHNghHcJhHmYwiTu8gzvQQzm0Azy8gzyE"
        @"AzvM8BR2YAd7aAc3aIdyaAc3gIdwkIdwYAd2KAd2+AV2eId3gIdfCIdxGIdymId5mIEs7vAO7uAO9cAO"
        @"7DADYsihHOShHMyhHOShHNxhHMohHMSBHcphBtaQQznIQzmYQznIQzm4wziUQziIAzuUwy+8gzz8gjvU"
        @"AzuwwwzHaYdwWIdycIN0aAd4YId0GId0oIcZzlMP7gAP8lAO5JAO40AP4SAO7FAOMyAoHdzBHsJBHtIh"
        @"HNyBHtzgHOThHeoBHmYYUTiwQzqcgzvMUCR2YAd7aAc3YId3eAd4mFFM9JAP8FAOMx5qHsphHOghHd7B"
        @"HX4BHuShHMwhHfBhBlSFgzjMwzuwQz3QQzn8wjzkQzuIwzuww4zFCod5mId3GId0CAd6KAdymIFc4xAO"
        @"7MAO5VAO8zAjwdJBHuThF9jhHd4BHmZIGTuwgz20gxuEwziMQznMwzy4wTnIwzvUAzzMSLRxCAd2YAdx"
        @"CIdxWIcZ28YO7GAP7eAG8CAP5TAP5SAP9lAObhAO4zAO5TAP8+AG6eAO5FAO+DAj4uxhHMKBHdjhF+wh"
        @"HeYhHcQhHdghHeghH2YgnTu8Qz24AzmUgznMWLxwcAd3eAd6CAd6SId3cIcZzocO5RAO8BAO7MAO7zAO"
        @"85AO9FAOMygwCId0kAc3MId6cIdxoId0eAd3+IVzkId3qAd4mAcAAAAAeSAAADUBAAByHkggQ4gMGQly"
        @"MkggI4GMkZHRRKAQKGQ8MTJCjpAho+gGZCBbAAAAi9JY2AZt0BwUG0cGiuRE0RURjIEUxqJgRnIZyzEU"
        @"x1YM30AVU0RLIFZlcnNpb253Y2hhcl9zaXplZnJhbWUtcG9pbnRlcmFpci5tYXhfZGV2aWNlX2J1ZmZl"
        @"cnNhaXIubWF4X2NvbnN0YW50X2J1ZmZlcnNhaXIubWF4X3RocmVhZGdyb3VwX2J1ZmZlcnNhaXIubWF4"
        @"X3RleHR1cmVzYWlyLm1heF9yZWFkX3dyaXRlX3RleHR1cmVzYWlyLm1heF9zYW1wbGVyc0FwcGxlIG1l"
        @"dGFsIHZlcnNpb24gMzIwMjMuOTIyIChtZXRhbGZlLTMyMDIzLjkyMi40KU1ldGFsYWlyLmNvbXBpbGUu"
        @"ZGVub3Jtc19kaXNhYmxlYWlyLmNvbXBpbGUuZmFzdF9tYXRoX2VuYWJsZWFpci5jb21waWxlLmZyYW1l"
        @"YnVmZmVyX2ZldGNoX2VuYWJsZWFpci5idWZmZXJhaXIubG9jYXRpb25faW5kZXhhaXIucmVhZF93cml0"
        @"ZWFpci5hZGRyZXNzX3NwYWNlYWlyLmFyZ190eXBlX3NpemVhaXIuYXJnX3R5cGVfYWxpZ25fc2l6ZWFp"
        @"ci5hcmdfdHlwZV9uYW1ldWludGFpci5hcmdfbmFtZW91dEJ1ZmFpci5yZWFkdWludDRwYXJhbXNhaXIu"
        @"dGV4dHVyZWFpci5zYW1wbGV0ZXh0dXJlMmQ8ZmxvYXQsIHNhbXBsZT5zcmNUZXhhaXIud3JpdGV0ZXh0"
        @"dXJlMmQ8ZmxvYXQsIHdyaXRlPmRzdFRleGFpci5zYW1wbGVyc2FtcGxlcnNtcGZsb2F0c2NyYXRjaGFp"
        @"ci50aHJlYWRfcG9zaXRpb25faW5fZ3JpZHVpbnQyZ2lkYWlyLnRocmVhZF9pbmRleF9pbl90aHJlYWRn"
        @"cm91cGxpZGFpci50aHJlYWRzX3Blcl9ncmlkZ3NpemUAAMaKAAAAAAAAMIIQHCMIYFCNIATICEKQjCAE"
        @"yghCsIwgBMwIQtCMIATOCELwjCAE0AhCA4wgBNEIQiCNIATTDMMbBHAwwxAHghzMMMzB8AYzDHNA0MEM"
        @"wxwUdDDDMAcGHcwwzMFRBzMMc4DYwQzDHCR3MEOgzDC8AR7kwQzEIgdxkAczBMwMQTND4MwAzADlwQPl"
        @"QRxEUhxMckDJQWVd2AxQHDxQHMRBJr3BdAfUHVTatc2gvAEH5UEcdJV3fTMoe8BBcRAHYFCFwSUGMyRy"
        @"MAZQHsRBRQZXGcwA8cED5UEcRNIeTHJAyUFlBtcZzGD0ARpUaXCpwQzGHKxBZV1sMINhB21QpcHlBjMk"
        @"rvAKsBALsjALtFALtjDDoAetcAunBgAnBhzHcRzHcRzHcZwbuIEbuIEbuIEbuIEbWHSgB5ZlQTRBE74A"
        @"D+oAFqxgCqzADzISmKCM2Njs2lza3sjq2MpczNjCzuZGSfrAD/4AFEJBFEaBFEohFTY2uzaXNLIyN7pR"
        @"AlPIJSxNzsWuTG4u7c1tlOAUkgpLk3NhC3M7qws7K/uyK5ObS3tzGyVAhZzC0uRcxt7a4NLYyr7e4OjS"
        @"3tzmRhlSQRVWIZWwNDmXtTI5tzK2UYJbAACpGAAAJQAAAAsKciiHd4AHelhwmEM9uMM4sEM50MOC5hzG"
        @"oQ3oQR7CwR3mIR3oIR3ewR0WNONgDudQD+EgD+RAD+EgD+dQDvSwgIEHeSiHcGAHdniHcQgHeigHclhw"
        @"nMM4tAE7pIM9lMMCaxzYIRzc4RzcIBzkYRzcIBzogR7CYRzQoRzIYRzCgR3YYcEBD/QgD+FQD/SADgAA"
        @"AADREAAABgAAAAfMPKSDO5wDO5QDPaCDPJRDOJDDAQAAAGEgAACcAAAAEwRBLBAAAAAJAAAAtIwAkFYD"
        @"IwAUlgAlIwBjBCAI+ncYUDaWAIIgCH8gCILwBwAA8TAAAFQAAAAiR8iQUSZIXgAAAAAehlmW9TwDAGFp"
        @"ci1hbGlhcy1zY29wZXMoZ2VuZXJhbFNtb2tlKWFpci1hbGlhcy1zY29wZS1zYW1wbGVyc2Fpci1hbGlh"
        @"cy1zY29wZS10ZXh0dXJlc2Fpci1hbGlhcy1zY29wZS1hcmcoNSlhaXItYWxpYXMtc2NvcGUtYXJnKDEp"
        @"YWlyLWFsaWFzLXNjb3BlLWFyZygwKW9tbmlwb3RlbnQgY2hhclNpbXBsZSBDKysgVEJBQWludAAAABOE"
        @"MKBWCOOQCysGchgHXVgxlMM47MKKwRzGgRdWDOcwDr2wYkCHcfCFDUI5kMOGAR3OwRw2BOewgUCHciAH"
        @"c9gQgMOG4RfaQRw2DGbgDuKwYXiHdxCHDYE5bCDQ4RzKgRw2BOWwgUCHcyAHc9gwhIM7iMOGoR7qQRw2"
        @"BOiwgTiHciAHcwAAAAAjBoYRgmDhHx0YKBgI4D9iYBghCBb+0YmBgkJA/iMGzRGCYLCVgQQFypIchzaa"
        @"EABjCAFG1lDGEAJtxMAwQhAs/KNagwCJAPyTCqMnwhUMGxDBMAAjBgcSgmAwwQEbhMEaUJCMOYYkAIMR"
        @"gyQJQTCI5oDLgjJwAxQi8R8xKIwQBAOnDoIxBKU6IYAxhO4aQ+DM4AJBxhDAAA1OCCCDMHogpEEwbEAE"
        @"yABoQAwADQAAAFsK4kAHJB22FMehDsg6bDma4B0OeEDiYcvxBO9wwAMSD1uK6JAHZB62HF1QD4c9IPcA"
        @"AAAAAAAAcSAAAAMAAAAyDhAihACWBwAAAAAAAAAAZQwAAEMAAAASA5QgAgAAAAMAAACYAAAACwAAAEwA"
        @"AAABAAAAWAAAAAAAAABYAAAABwAAAAABAAAAAAAAowAAABkAAAAAAAAADAAAAAwAAAAAAAAAAAEAAAAA"
        @"AAAAAAAABwAAAAAAAAAAAAAADAAAAAAAAAAMAAAA/////wAkAAAMAAAAFwAAAAwAAAAXAAAA/////wgk"
        @"AAAjAAAAGgAAACMAAAAaAAAA/////wgkAAA9AAAADgAAAD0AAAAOAAAA/////wgkAABLAAAAFwAAAEsA"
        @"AAAXAAAA/////wgkAABiAAAAGwAAAGIAAAAbAAAA/////wgkAAB9AAAAGwAAAH0AAAAbAAAA/////wgk"
        @"AAAAAAAAXQwAADIAAAASA5R8AQAAAGdlbmVyYWxTbW9rZWFpci5jb252ZXJ0LnUuaTMyLmYuZjMyYWly"
        @"LndyaXRlX3RleHR1cmVfMmQudjRmMzJhaXIud2cuYmFycmllcmFpci5jb252ZXJ0LmYuZjMyLnUuaTMy"
        @"YWlyLnNhbXBsZV90ZXh0dXJlXzJkLnY0ZjMyYWlyLmNvbnZlcnQuZi52MmYzMi51LnYyaTMyMzIwMjMu"
        @"OTIyLjRhaXI2NF92MjktYXBwbGUtaW9zMjcuMC4wAAAAAA==";
    NSData *data = [[NSData alloc] initWithBase64EncodedString:kBase64 options:0];
    CHECK(data && data.length == 5074);
    return data;
}

void generalComputeHostTest()
{
    Events e{};
    auto ch = std::make_unique<FlexCapture>(e);
    auto *wire = ch.get();
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(ch), session));
    @autoreleasepool {
        auto *dev = [[xMetalDevice alloc] initWithSession:session];
        auto *queue = [dev newCommandQueue];
        NSData *blob = generalSmokeMetallibData();
        dispatch_data_t dd = dispatch_data_create(blob.bytes, blob.length, nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        NSError *err = nil;
        auto *lib = [dev newLibraryWithData:dd error:&err];
        CHECK(lib && !err);
        // Verify missing function returns MTLLibraryErrorFunctionNotFound.
        err = nil;
        auto *cv = [MTLFunctionConstantValues new];
        CHECK(![lib newFunctionWithName:@"nonexistentKernel" constantValues:cv error:&err]);
        CHECK(err && [err.domain isEqualToString:MTLLibraryErrorDomain] &&
              err.code == MTLLibraryErrorFunctionNotFound);
        auto *fn = [lib newFunctionWithName:@"generalSmoke"];
        CHECK(fn);
        auto *cpd = [MTLComputePipelineDescriptor new];
        cpd.computeFunction = (id<MTLFunction>)fn;
        cpd.maxTotalThreadsPerThreadgroup = 256;
        cpd.supportAddingBinaryFunctions = YES;
        cpd.threadGroupSizeIsMultipleOfThreadExecutionWidth = NO;
        err = nil;
        MTLComputePipelineReflection *refl = nil;
        auto *pso = [dev newComputePipelineStateWithDescriptor:cpd options:MTLPipelineOptionBindingInfo
                                                    reflection:&refl error:&err];
        CHECK(pso && !err && pso.maxTotalThreadsPerThreadgroup == 256 && pso.threadExecutionWidth == 64);

        auto *sd = [MTLSamplerDescriptor new];
        sd.minFilter = MTLSamplerMinMagFilterLinear;
        sd.magFilter = MTLSamplerMinMagFilterLinear;
        sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
        auto *sampler = [dev newSamplerStateWithDescriptor:sd];
        CHECK(sampler);

        auto *outBuf = [dev newBufferWithLength:1024 options:MTLResourceStorageModeShared];
        const uint32_t params[4] = {1u, 7u, 0u, 0u};
        auto *srcDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                           width:16 height:16 mipmapped:NO];
        srcDesc.storageMode = MTLStorageModeShared;
        srcDesc.usage = MTLTextureUsageShaderRead;
        auto *srcTex = [dev newTextureWithDescriptor:srcDesc];
        auto *a8Desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatA8Unorm
                                                                          width:16 height:16 mipmapped:NO];
        a8Desc.storageMode = MTLStorageModeShared;
        a8Desc.usage = MTLTextureUsageShaderWrite;
        auto *dstA8 = [dev newTextureWithDescriptor:a8Desc];
        auto *fp16Desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                            width:16 height:16 mipmapped:NO];
        fp16Desc.storageMode = MTLStorageModeShared;
        fp16Desc.usage = MTLTextureUsageShaderWrite;
        auto *dstFP16 = [dev newTextureWithDescriptor:fp16Desc];
        MTLTextureDescriptor *privFP16Desc = [fp16Desc copy];
        privFP16Desc.storageMode = MTLStorageModePrivate;
        auto *dstPrivFP16 = [dev newTextureWithDescriptor:privFP16Desc];
        CHECK(outBuf && srcTex && dstA8 && dstFP16 && dstPrivFP16);

        // Dispatch 1: A8Unorm storage + bound sampler + 4096B dynamic threadgroup + non-uniform 13x9x1 grid.
        {
            auto *cmd = [queue commandBuffer];
            auto *enc = [cmd computeCommandEncoder];
            [enc setComputePipelineState:pso];
            [enc setBuffer:outBuf offset:0 atIndex:0];
            [enc setBytes:params length:sizeof(params) atIndex:1];
            [enc setTexture:srcTex atIndex:0];
            [enc setTexture:dstA8 atIndex:1];
            [enc setSamplerState:sampler atIndex:0];
            [enc setThreadgroupMemoryLength:4096 atIndex:0];
            [enc dispatchThreads:MTLSizeMake(13, 9, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence == 1);
            // Verify SP_CS_CNTL_1 shared size == (4096-1)/1024 == 3 and CP_EXEC_CS groups == {2, 2, 1}.
            const auto &ib = wire->lastIBWords;
            const uint32_t spCsCntlHdr = sm8850gpu::compute::detail::pkt4(0xa9b0, 2);
            const uint32_t execCsHdr = sm8850gpu::pkt7(0x33, 4);
            bool foundShared = false, foundExec = false;
            for (size_t i = 0; i + 2 < ib.size(); ++i) {
                if (ib[i] == spCsCntlHdr) {
                    CHECK(ib[i + 2] == 3u);
                    foundShared = true;
                }
                if (i + 4 < ib.size() && ib[i] == execCsHdr) {
                    CHECK(ib[i + 2] == 2u && ib[i + 3] == 2u && ib[i + 4] == 1u);
                    foundExec = true;
                }
            }
            CHECK(foundShared && foundExec);
            // Verify non-uniform grid UBO 0 {13, 9, 1, 0} appears in descriptor BO.
            const uint32_t expectedGrid[4] = {13u, 9u, 1u, 0u};
            CHECK(std::search(wire->lastDescWords.begin(), wire->lastDescWords.end(),
                              std::begin(expectedGrid), std::end(expectedGrid)) != wire->lastDescWords.end());
        }
        // Dispatch 2: RGBA16Float storage + unretained command buffer (tests borrowResources:).
        for (xMetalTexture *target : @[dstFP16, dstPrivFP16]) {
            auto *cmd = [queue commandBufferWithUnretainedReferences];
            auto *enc = [cmd computeCommandEncoder];
            [enc setComputePipelineState:pso];
            [enc setBuffer:outBuf offset:0 atIndex:0];
            [enc setBytes:params length:sizeof(params) atIndex:1];
            [enc setTexture:srcTex atIndex:0];
            [enc setTexture:target atIndex:1];
            [enc setSamplerState:sampler atIndex:0];
            [enc setThreadgroupMemoryLength:256 atIndex:0];
            [enc dispatchThreads:MTLSizeMake(16, 16, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
        }
        // Negative: missing sampler or missing threadgroup memory must reject cleanly.
        for (int badCase = 0; badCase < 2; ++badCase) {
            auto *cmd = [queue commandBuffer];
            auto *enc = [cmd computeCommandEncoder];
            [enc setComputePipelineState:pso];
            [enc setBuffer:outBuf offset:0 atIndex:0];
            [enc setBytes:params length:sizeof(params) atIndex:1];
            [enc setTexture:srcTex atIndex:0];
            [enc setTexture:dstA8 atIndex:1];
            if (badCase != 0) [enc setSamplerState:sampler atIndex:0];
            if (badCase != 1) [enc setThreadgroupMemoryLength:256 atIndex:0];
            [enc dispatchThreads:MTLSizeMake(8, 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusError && !cmd.submittedFence);
        }
    }
    CHECK(!session->close());
    std::puts("PASS GeneralCompute bound sampler, dynamic threadgroup, non-uniform dispatchThreads, A8/RGBA16F storage");
}
#endif
} // namespace

int main()
{
    @autoreleasepool {
#if defined(XMETAL_APPLE_REFERENCE)
        auto d = MTLCreateSystemDefaultDevice();
#else
        static Events events{};
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::make_unique<HostChannel>(events), session));
        auto d = [[xMetalDevice alloc] initWithSession:std::move(session)];
        reject(d);
#if defined(XMETAL_FDL)
        maskViews(d);
        privateMips(d);
        arraySliceViews(d);
        crossFormatAndWriteCombinedViews(d);
        CHECK(events.submissions == 1 && events.waits == 1);
#endif
#endif
#if defined(XMETAL_APPLE_REFERENCE) || defined(XMETAL_FDL)
        colorSpaceViews(d);
        privateColorViews(d);
        mipViews(d);
#endif
#if !defined(XMETAL_APPLE_REFERENCE)
        const auto baseSubmissions = events.submissions, baseWaits = events.waits;
#endif
        for (auto format : {MTLPixelFormatRGBA8Unorm, MTLPixelFormatBGRA8Unorm, MTLPixelFormatRGBA32Float})
            for (bool buffered : {false, true}) @autoreleasepool { verify(d, format, buffered); }
#if !defined(XMETAL_APPLE_REFERENCE)
        CHECK(events.submissions == baseSubmissions + 6 && events.waits == baseWaits + 6);
#if defined(XMETAL_FDL)
        iosurfaceShaderWriteAndPublish();
        generalComputeHostTest();
#endif
#endif
        std::puts("PASS six texture view chains, shared bytes, parent and backing identities");
    }
}
