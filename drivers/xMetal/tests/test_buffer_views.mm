// SPDX-License-Identifier: BSD-2-Clause-Patent
// Build a separate public Metal executable with XMETAL_APPLE_REFERENCE.
#import <Metal/Metal.h>
#include <algorithm>
#include <array>
#include <vector>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#ifndef XMETAL_APPLE_REFERENCE
#include <fcntl.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <mach/vm_statistics.h>
#include <sys/mman.h>
#include <unistd.h>
#import <IOSurface/IOSurfaceObjC.h>
#endif
#ifdef XMETAL_APPLE_REFERENCE
#define CHECK(x) do { if (!(x)) { std::fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); std::abort(); } } while (0)
#else
#import "../xMetalIOSurface.h"
#import "HostChannel.hpp"
#ifdef XMETAL_FDL
#include "../NativeImage.hpp"
#include "A840RenderPass.hpp"
#endif
using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
#endif

static MTLTextureDescriptor *descriptor(MTLPixelFormat f, bool multi)
{
    auto *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f
                                  width:32 height:(multi ? 3 : 1) mipmapped:NO];
    d.storageMode = MTLStorageModeShared;
    d.usage = MTLTextureUsageUnknown;
    d.allowGPUOptimizedContents = NO;
    return d;
}

#if defined(XMETAL_FDL) || defined(XMETAL_APPLE_REFERENCE)
// Explicit channel selection on a linear buffer mask must affect samples
// without reordering CPU-visible bytes, changing row pitch or losing offset.
template<class Device>
static void readOnlyMaskViews(Device device)
{
    const auto Z = MTLTextureSwizzleZero, O = MTLTextureSwizzleOne;
    const auto R = MTLTextureSwizzleRed, A = MTLTextureSwizzleAlpha;
    const auto one = NSMakeRange(0,1);
    for (auto f : {MTLPixelFormatR8Unorm, MTLPixelFormatA8Unorm}) @autoreleasepool {
        const auto sw = f == MTLPixelFormatR8Unorm ?
            MTLTextureSwizzleChannelsMake(Z,Z,Z,R) : MTLTextureSwizzleChannelsMake(A,Z,Z,O);
        auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:82 height:70 mipmapped:NO];
        d.storageMode = MTLStorageModeShared;
        d.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
        const auto alignment = std::max<NSUInteger>(64, [device minimumLinearTextureAlignmentForPixelFormat:f]);
        const auto pitch = (d.width + alignment - 1) & ~(alignment - 1);
        const auto offset = 3 * alignment, length = offset + d.height * pitch;
        auto b = [device newBufferWithLength:length options:MTLResourceStorageModeShared];
        CHECK(b && b.contents);
        auto bytes = static_cast<uint8_t *>(b.contents);
        for (NSUInteger i = 0; i < length; ++i) bytes[i] = uint8_t(i * 29 + i / 256);
        auto base = [b newTextureWithDescriptor:d offset:offset bytesPerRow:pitch];
        CHECK(base);
        auto child = [base newTextureViewWithPixelFormat:f textureType:MTLTextureType2D
                                                 levels:one slices:one swizzle:sw];
        CHECK(child && child.parentTexture == base);
        auto leaf = [child newTextureViewWithPixelFormat:f];
        CHECK(leaf && leaf.parentTexture == child);
        d.swizzle = sw;
        auto root = [b newTextureWithDescriptor:d offset:offset bytesPerRow:pitch];
        CHECK(root);
        for (auto t : {child, leaf, root}) {
            CHECK(t.buffer == b && t.bufferBytesPerRow == pitch && t.bufferOffset == offset);
            auto s = t.swizzle;
            CHECK(s.red == sw.red && s.green == sw.green && s.blue == sw.blue && s.alpha == sw.alpha);
            std::array<uint8_t, 82> line{};
            [t getBytes:line.data() bytesPerRow:line.size() fromRegion:MTLRegionMake2D(0,69,82,1) mipmapLevel:0];
            CHECK(!std::memcmp(bytes + offset + 69 * pitch, line.data(), line.size()));
        }
#ifndef XMETAL_APPLE_REFERENCE
        CHECK(![b newTextureWithDescriptor:d offset:offset+1 bytesPerRow:pitch]);
        CHECK(![b newTextureWithDescriptor:d offset:offset bytesPerRow:pitch-1]);
        auto small = [device newBufferWithLength:length-1 options:0];
        CHECK(![small newTextureWithDescriptor:d offset:offset bytesPerRow:pitch]);
        auto standalone = [device newTextureWithDescriptor:d];
        CHECK(standalone && standalone.swizzle.alpha == sw.alpha);
        auto invalid = sw;
        invalid.alpha = MTLTextureSwizzle(0xff);
        CHECK(![base newTextureViewWithPixelFormat:f textureType:MTLTextureType2D
                                             levels:one slices:one swizzle:invalid]);
        CHECK(![base newTextureViewWithPixelFormat:f textureType:MTLTextureType2D
                                             levels:NSMakeRange(1,1) slices:one swizzle:sw]);
        CHECK(![base newTextureViewWithPixelFormat:f textureType:MTLTextureType2D
                                             levels:one slices:NSMakeRange(1,1) swizzle:sw]);
        auto rw = [device newBufferWithLength:d.height * pitch options:0];
        d.usage |= MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
        CHECK(![rw newTextureWithDescriptor:d offset:0 bytesPerRow:pitch]);
        if (f == MTLPixelFormatR8Unorm) {
            d.swizzle = MTLTextureSwizzleChannelsMake(R,MTLTextureSwizzleGreen,MTLTextureSwizzleBlue,A);
            auto normal = [rw newTextureWithDescriptor:d offset:0 bytesPerRow:pitch];
            auto swView = [normal newTextureViewWithPixelFormat:f textureType:MTLTextureType2D
                                                         levels:one slices:one swizzle:sw];
            xmetal::a8xx::ImageSpec spec{};
            xmetal::a8xx::ImageLayout layout{};
            CHECK(normal && swView && swView.swizzle.alpha == sw.alpha &&
                  attachmentSurface(normal, spec, layout) && !attachmentSurface(swView, spec, layout));
        }
#endif
    }
    std::puts("PASS explicit channels on shared R8/A8 linear masks, parent views and offset rows");
}

// A single red channel is converted on sampling only. Changing a view's
// transfer function must preserve the same byte, buffer offset and pitch.
template<class Device>
static void sampledRedGamma(Device device)
{
    const auto red = MTLPixelFormatR8Unorm, gamma = MTLPixelFormatR8Unorm_sRGB;
    for (auto f : {red, gamma}) @autoreleasepool {
        auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:82 height:70 mipmapped:NO];
        d.storageMode = MTLStorageModeShared;
        d.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
        const auto align = std::max<NSUInteger>(64, [device minimumLinearTextureAlignmentForPixelFormat:f]);
        const auto pitch = (d.width + align - 1) & ~(align - 1);
        const auto off = 3 * align, length = off + d.height * pitch;
        auto b = [device newBufferWithLength:length options:MTLResourceStorageModeShared];
        CHECK(b && b.contents);
        auto base = [b newTextureWithDescriptor:d offset:off bytesPerRow:pitch];
        CHECK(base);
        const auto target = f == red ? gamma : red;
        auto child = [base newTextureViewWithPixelFormat:target];
        CHECK(child && child.buffer == b && child.bufferOffset == off && child.bufferBytesPerRow == pitch);
        auto back = [child newTextureViewWithPixelFormat:f];
        CHECK(back && back.pixelFormat == f && back.parentTexture == child && back.buffer == b);
        const uint8_t mark = 128;
        const auto last = MTLRegionMake2D(81,69,1,1);
        [base replaceRegion:last mipmapLevel:0 withBytes:&mark bytesPerRow:1];
        for (auto t : {base, child, back}) {
            uint8_t got = 0;
            [t getBytes:&got bytesPerRow:1 fromRegion:last mipmapLevel:0];
            CHECK(got == mark);
        }
        MTLTextureDescriptor *readOnly = [d copy];
        readOnly.usage = MTLTextureUsageShaderRead;
        auto plain = [b newTextureWithDescriptor:readOnly offset:off bytesPerRow:pitch];
        auto plainView = [plain newTextureViewWithPixelFormat:target];
        CHECK(plain && plainView && plainView.pixelFormat == target && plainView.parentTexture == plain &&
              plainView.buffer == b && plainView.bufferOffset == off && plainView.bufferBytesPerRow == pitch);
#ifndef XMETAL_APPLE_REFERENCE
        CHECK(![b newTextureWithDescriptor:d offset:off+1 bytesPerRow:pitch]);
        CHECK(![b newTextureWithDescriptor:d offset:off bytesPerRow:pitch-1]);
        auto shortBuffer = [device newBufferWithLength:length-1 options:0];
        CHECK(![shortBuffer newTextureWithDescriptor:d offset:off bytesPerRow:pitch]);
        if (f == gamma) {
            auto standaloneGamma = [device newTextureWithDescriptor:d];
            CHECK(standaloneGamma && standaloneGamma.pixelFormat == gamma &&
                  standaloneGamma.usage == d.usage && !standaloneGamma.buffer);
            uint8_t srgbMark = 0x5c, srgbGot = 0;
            [standaloneGamma replaceRegion:last mipmapLevel:0 withBytes:&srgbMark bytesPerRow:1];
            [standaloneGamma getBytes:&srgbGot bytesPerRow:1 fromRegion:last mipmapLevel:0];
            CHECK(srgbGot == srgbMark);
            auto standaloneLinear = [standaloneGamma newTextureViewWithPixelFormat:red];
            CHECK(standaloneLinear && standaloneLinear.pixelFormat == red &&
                  standaloneLinear.parentTexture == standaloneGamma);
            CHECK(![base newTextureViewWithPixelFormat:MTLPixelFormatA8Unorm]);
            auto mask = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleZero, MTLTextureSwizzleZero,
                                                       MTLTextureSwizzleZero, MTLTextureSwizzleRed);
            auto badMask = mask;
            badMask.alpha = MTLTextureSwizzle(0xff);
            auto region = NSMakeRange(0,1);
            auto gammaView = [base newTextureViewWithPixelFormat:gamma textureType:MTLTextureType2D
                                levels:region slices:region swizzle:mask];
            CHECK(gammaView && gammaView.swizzle.red == MTLTextureSwizzleZero &&
                  gammaView.swizzle.alpha == MTLTextureSwizzleRed);
            auto childGamma = [child newTextureViewWithPixelFormat:gamma textureType:MTLTextureType2D
                                levels:region slices:region swizzle:mask];
            CHECK(childGamma && childGamma.swizzle.alpha == MTLTextureSwizzleRed);
            CHECK(![base newTextureViewWithPixelFormat:gamma textureType:MTLTextureType2D
                                levels:region slices:region swizzle:badMask]);
            auto unormMask = [child newTextureViewWithPixelFormat:red textureType:MTLTextureType2D
                                levels:region slices:region swizzle:mask];
            auto reGamma = [unormMask newTextureViewWithPixelFormat:gamma];
            CHECK(unormMask && reGamma && reGamma.swizzle.red == MTLTextureSwizzleZero &&
                  reGamma.swizzle.alpha == MTLTextureSwizzleRed);
            MTLTextureDescriptor *masked = [d copy];
            masked.swizzle = mask;
            auto maskedBase = [b newTextureWithDescriptor:masked offset:off bytesPerRow:pitch];
            CHECK(maskedBase && maskedBase.swizzle.red == MTLTextureSwizzleZero &&
                  maskedBase.swizzle.alpha == MTLTextureSwizzleRed);
            masked.swizzle = badMask;
            CHECK(![b newTextureWithDescriptor:masked offset:off bytesPerRow:pitch]);
            d.usage |= MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
            auto write = [device newBufferWithLength:pitch * d.height options:0];
            CHECK(![write newTextureWithDescriptor:d offset:0 bytesPerRow:pitch]);
            d.usage = MTLTextureUsageUnknown;
            CHECK(![b newTextureWithDescriptor:d offset:off bytesPerRow:pitch]);
        }
        using namespace xmetal::a8xx;
        const auto fmt = f == gamma ? Format::R8Unorm_sRGB : Format::R8Unorm;
        ImageSpec s{fmt,Placement::Linear,82,70,Sampled,1,uint32_t(pitch),off};
        std::array<uint32_t,16> words{};
        CHECK(bindLinearSample(s,0x1000000,length,words));
        CHECK((words[3] & 255) == 3 && ((words[4] >> 5) & 1) == unsigned(f == gamma));
        CHECK((words[3] >> 19 & 7) == 2 && words[6] == pitch * 8);
        if (f == gamma) {
            CHECK(!bindLinearSample(s,0x1000000,length-1,words));
            ImageLayout l{};
            CHECK(layoutImage(s,l) && l.rowBytes == pitch && l.pixelOffset == off);
            s.usage = Color;
            CHECK(layoutImage(s,l) && l.rowBytes == pitch && l.pixelOffset == off);
            s.usage = Storage;
            CHECK(!layoutImage(s,l));
        }
#endif
    }
#ifndef XMETAL_APPLE_REFERENCE
    @autoreleasepool {
        auto rgd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG8Unorm_sRGB
                                                                      width:41 height:17 mipmapped:NO];
        rgd.storageMode = MTLStorageModeShared;
        rgd.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
        auto rgSrgb = [device newTextureWithDescriptor:rgd];
        CHECK(rgSrgb && rgSrgb.pixelFormat == MTLPixelFormatRG8Unorm_sRGB);
        auto rgLin = [rgSrgb newTextureViewWithPixelFormat:MTLPixelFormatRG8Unorm];
        CHECK(rgLin && rgLin.pixelFormat == MTLPixelFormatRG8Unorm && rgLin.parentTexture == rgSrgb);
        const uint16_t samplePx = 0x91a4;
        uint16_t gotPx = 0;
        [rgSrgb replaceRegion:MTLRegionMake2D(40, 16, 1, 1) mipmapLevel:0 withBytes:&samplePx bytesPerRow:2];
        [rgLin getBytes:&gotPx bytesPerRow:2 fromRegion:MTLRegionMake2D(40, 16, 1, 1) mipmapLevel:0];
        CHECK(gotPx == samplePx);
    }
#endif
    std::puts("PASS linear read-only R8/RG8 sRGB views, encoded channels and transfer function");
}

// IconRendering 24A446 computes the stride using both alignment queries.
// Its temporary surface occupies the whole shared buffer. Validate both
// the public alias contract and the resulting A8xx attachment.
template<class Device>
static void writableRows(Device device)
{
    constexpr auto rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
    unsigned checked = 0;
    for (auto f : {MTLPixelFormatBGRA8Unorm, MTLPixelFormatRGBA8Unorm, MTLPixelFormatR8Unorm,
                   MTLPixelFormatR8Snorm, MTLPixelFormatRGB10A2Unorm, MTLPixelFormatRGBA16Float})
    for (bool view : {false, true}) @autoreleasepool {
        MTLTextureDescriptor *d = [MTLTextureDescriptor new];
        d.width = 82;
        d.height = 70;
        d.pixelFormat = f;
        d.textureType = MTLTextureType2D;
        d.mipmapLevelCount = 1;
        d.usage = view ? rw | MTLTextureUsagePixelFormatView : rw;
        d.resourceOptions = MTLResourceStorageModeShared;
        const auto align = std::max([device minimumLinearTextureAlignmentForPixelFormat:f],
                                    [device minimumTextureBufferAlignmentForPixelFormat:f]);
        const NSUInteger cpp = (f==MTLPixelFormatR8Unorm || f==MTLPixelFormatR8Snorm) ? 1 : f==MTLPixelFormatRGBA16Float ? 8 : 4;
        const auto pitch = (cpp*d.width + align-1) & ~(align-1);
        const auto length = pitch*d.height;
        auto b = [device newBufferWithLength:length options:MTLResourceStorageModeShared];
        CHECK(b && [b length]==length);
        auto t = [b newTextureWithDescriptor:d offset:0 bytesPerRow:pitch];
        CHECK(t && [t buffer]==b && ![t bufferOffset] && [t bufferBytesPerRow]==pitch);
        CHECK([t usage]==d.usage && [t pixelFormat]==f && [t height]==70 && [t width]==82);
        const auto last = MTLRegionMake2D(81,69,1,1);
        const uint64_t word = 0x123456789abcdef0ULL;
        uint64_t result = 0;
        std::memset([b contents],0x5a,length);
        [t replaceRegion:last mipmapLevel:0 withBytes:&word bytesPerRow:cpp];
        [t getBytes:&result bytesPerRow:cpp fromRegion:last mipmapLevel:0];
        CHECK(!std::memcmp(&result,&word,cpp));
        std::vector<uint8_t> expected(length,0x5a);
        std::memcpy(expected.data()+69*pitch+81*cpp,&word,cpp);
        CHECK(!std::memcmp([b contents],expected.data(),length));
        if (view && (f==MTLPixelFormatR8Unorm || f==MTLPixelFormatR8Snorm)) {
            auto alt = f==MTLPixelFormatR8Unorm ? MTLPixelFormatA8Unorm : MTLPixelFormatR8Unorm;
            auto a=[t newTextureViewWithPixelFormat:alt];
            CHECK(a && [a parentTexture]==t && [a buffer]==b);
            result=0;
            [a getBytes:&result bytesPerRow:cpp fromRegion:last mipmapLevel:0];
            CHECK(!std::memcmp(&result,&word,cpp));
            if (f==MTLPixelFormatR8Snorm) {
                const uint8_t snormMin = 0x80;
                uint8_t gotMin = 0;
                [t replaceRegion:last mipmapLevel:0 withBytes:&snormMin bytesPerRow:1];
                [a getBytes:&gotMin bytesPerRow:1 fromRegion:last mipmapLevel:0];
                CHECK(gotMin == 0x80);
            }
        }
#ifndef XMETAL_APPLE_REFERENCE
        using namespace xmetal::a8xx;
        ImageSpec s{};
        ImageLayout l{};
        CHECK(attachmentSurface(t,s,l) && s.usage==Color && l.rowBytes==pitch && l.bytes<=b.allocatedSize);
        CHECK(![b newTextureWithDescriptor:d offset:align bytesPerRow:pitch]);
        auto shortBuffer=[device newBufferWithLength:length-1 options:0];
        CHECK(![shortBuffer newTextureWithDescriptor:d offset:0 bytesPerRow:pitch]);
        auto oversized=[device newBufferWithLength:length+align options:0];
        CHECK(![oversized newTextureWithDescriptor:d offset:0 bytesPerRow:pitch]);
        CHECK(![oversized newTextureWithDescriptor:d offset:align bytesPerRow:pitch]);
        d.usage |= MTLTextureUsageShaderAtomic;
        CHECK(![b newTextureWithDescriptor:d offset:0 bytesPerRow:pitch]);
#endif
        ++checked;
    }
    std::printf("PASS %u whole-buffer read/write render textures, channel aliases and row guards\n",checked);
}

template<class Device>
static void sampledRGB10A2(Device device)
{
    const NSUInteger align = [device minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatRGB10A2Unorm];
#ifdef XMETAL_APPLE_REFERENCE
    CHECK(align >= 4 && align <= 512 && !(align & (align - 1)));
#else
    CHECK(align == 64);
#endif
    auto *d = descriptor(MTLPixelFormatRGB10A2Unorm, true);
    d.width = 82;
    d.usage = MTLTextureUsageShaderRead;
    const NSUInteger pitch = ((82 * 4) + align - 1) & ~(align - 1);
    const NSUInteger offset = align;
    const NSUInteger length = offset + 3 * pitch;
    auto b = [device newBufferWithLength:length options:MTLResourceStorageModeShared];
    CHECK(b && [b length] == length);
    const auto allocated = [device currentAllocatedSize];
    for (NSUInteger start : {NSUInteger(0), offset}) @autoreleasepool {
        auto t = [b newTextureWithDescriptor:d offset:start bytesPerRow:pitch];
        CHECK(t && [t buffer] == b && [t bufferOffset] == start && [t bufferBytesPerRow] == pitch);
        CHECK([t pixelFormat] == MTLPixelFormatRGB10A2Unorm && [t width] == 82 && [t height] == 3);
        std::memset([b contents], 0xda, length);
        uint32_t pixel = 0x800803ffu, result = 0;
        auto last = MTLRegionMake2D(81, 2, 1, 1);
        [t replaceRegion:last mipmapLevel:0 withBytes:&pixel bytesPerRow:4];
        [t getBytes:&result bytesPerRow:4 fromRegion:last mipmapLevel:0];
        CHECK(result == pixel);
        std::array<unsigned char, 4096> expected;
        CHECK(length <= expected.size());
        expected.fill(0xda);
        std::memcpy(expected.data() + start + 2 * pitch + 81 * 4, &pixel, 4);
        CHECK(!std::memcmp([b contents], expected.data(), length));
    }
    CHECK([device currentAllocatedSize] == allocated);
#ifndef XMETAL_APPLE_REFERENCE
    auto shortBuffer = [device newBufferWithLength:length - 1 options:MTLResourceStorageModeShared];
    CHECK(shortBuffer && ![shortBuffer newTextureWithDescriptor:d offset:offset bytesPerRow:pitch]);
    CHECK(![b newTextureWithDescriptor:d offset:16 bytesPerRow:pitch]);
    CHECK(![b newTextureWithDescriptor:d offset:offset bytesPerRow:336]);
    CHECK([b newLinearTextureWithDescriptor:d offset:offset bytesPerRow:pitch bytesPerImage:2 * pitch + 82 * 4]);
    CHECK(![b newLinearTextureWithDescriptor:d offset:offset bytesPerRow:pitch bytesPerImage:2 * pitch + 82 * 4 - 4]);
#endif
    d.width = 84;
    d.height = 70;
    const auto bufferAlign = [device minimumTextureBufferAlignmentForPixelFormat:d.pixelFormat];
    CHECK(bufferAlign && !(bufferAlign & (bufferAlign - 1)));
    const auto row = (d.width * 4 + align - 1) & ~(align - 1);
    auto icon = [device newBufferWithLength:d.height * row options:MTLResourceStorageModeShared];
    auto image = [icon newTextureWithDescriptor:d offset:0 bytesPerRow:row];
    CHECK(image && [image width] == 84 && [image height] == 70 && [image bufferBytesPerRow] == row);
    std::printf("PASS sampled RGB10A2Unorm buffer views, alignment=%lu and invalid rejects\n",
                (unsigned long)align);
}
#endif

#if defined(XMETAL_FDL) || defined(XMETAL_APPLE_REFERENCE)
template<class Device>
static void sampledRows(Device device)
{
    // Three complete rows fit at the end of this buffer. A sampler has no
    // fourth row or second layer, even when the hardware layer stride is 4 KiB.
    auto *d = descriptor(MTLPixelFormatBGRA8Unorm, true);
    d.usage = MTLTextureUsageShaderRead;
    constexpr NSUInteger offset = 128, pitch = 128, length = offset + 3 * pitch;
    auto b = [device newBufferWithLength:length options:MTLResourceStorageModeShared];
    CHECK(b && [b length] == length);
    const auto allocated = [device currentAllocatedSize];
    for (NSUInteger start : {0ul, offset}) @autoreleasepool {
        auto t = [b newTextureWithDescriptor:d offset:start bytesPerRow:pitch];
        CHECK(t && [t buffer] == b && [t bufferOffset] == start && [t bufferBytesPerRow] == pitch);
        CHECK([t usage] == MTLTextureUsageShaderRead && [t width] == 32 && [t height] == 3);
        std::memset([b contents], 0xda, length);
        uint32_t pixel = 0x13243546, result = 0;
        auto last = MTLRegionMake2D(31, 2, 1, 1);
        [t replaceRegion:last mipmapLevel:0 withBytes:&pixel bytesPerRow:4];
        [t getBytes:&result bytesPerRow:4 fromRegion:last mipmapLevel:0];
        CHECK(result == pixel);
        std::array<unsigned char, length> expected;
        expected.fill(0xda);
        std::memcpy(expected.data() + start + 3 * pitch - 4, &pixel, 4);
        CHECK(!std::memcmp([b contents], expected.data(), length));
    }
    CHECK([device currentAllocatedSize] == allocated);
#ifndef XMETAL_APPLE_REFERENCE
    auto shortBuffer = [device newBufferWithLength:length-1 options:MTLResourceStorageModeShared];
    CHECK(shortBuffer && ![shortBuffer newTextureWithDescriptor:d offset:offset bytesPerRow:pitch]);
    CHECK(![b newTextureWithDescriptor:d offset:4 bytesPerRow:pitch]);
    CHECK(![b newTextureWithDescriptor:d offset:offset bytesPerRow:pitch+64]);
    CHECK(![b newLinearTextureWithDescriptor:d offset:offset bytesPerRow:pitch bytesPerImage:3*pitch-4]);
#endif
    const NSUInteger align = [device minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatBGRA8Unorm];
#ifdef XMETAL_APPLE_REFERENCE
    CHECK(align >= 4 && align <= 512 && !(align & (align - 1)));
#else
    CHECK(align == 64);
    CHECK([device minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatRGBA8Unorm] == 64);
    CHECK([device minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB] == 64);
    CHECK([device minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatRGBA16Float] == 64);
    CHECK([device minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatRG32Float] == 128);
    CHECK([device minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatRG32Uint] == 128);
    CHECK([device minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatRGBA32Float] == 256);
    CHECK([device minimumLinearTextureAlignmentForPixelFormat:(MTLPixelFormat)500] == 64);
    CHECK([device minimumLinearTextureAlignmentForPixelFormat:(MTLPixelFormat)540] == 64);
    CHECK([device minimumLinearTextureAlignmentForPixelFormat:(MTLPixelFormat)543] == 64);
    CHECK([device minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatBGR10_XR] == 64);
    CHECK([device minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatBGRA10_XR] == 128);
    CHECK([device minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatR32Uint] == 64);
    CHECK([device minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatRG11B10Float] == 64);
    CHECK([device minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatRGBA16Uint] == 128);
    CHECK([device minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatRGBA32Uint] == 256);
#endif
    const NSUInteger squarePitch = ((204 * 4) + align - 1) & ~(align - 1);
#ifndef XMETAL_APPLE_REFERENCE
    CHECK(squarePitch == 832);
#endif
    auto *squareDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                          width:204 height:204 mipmapped:NO];
    squareDesc.storageMode = MTLStorageModeShared;
    squareDesc.usage = MTLTextureUsageShaderRead;
    squareDesc.allowGPUOptimizedContents = NO;
    auto squareBuf = [device newBufferWithLength:204 * squarePitch options:MTLResourceStorageModeShared];
    CHECK(squareBuf);
    auto squareTex = [squareBuf newTextureWithDescriptor:squareDesc offset:0 bytesPerRow:squarePitch];
    CHECK(squareTex && [squareTex buffer] == squareBuf && [squareTex bufferBytesPerRow] == squarePitch &&
          [squareTex width] == 204 && [squareTex height] == 204);
    squareDesc.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
    auto squareView = [squareBuf newTextureWithDescriptor:squareDesc offset:0 bytesPerRow:squarePitch];
    CHECK(squareView && [squareView usage] == squareDesc.usage);
#ifndef XMETAL_APPLE_REFERENCE
    CHECK(![squareBuf newTextureWithDescriptor:squareDesc offset:0 bytesPerRow:204 * 4]);
    auto *iconDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGB10A2Unorm
                                                                        width:64 height:64 mipmapped:NO];
    iconDesc.storageMode = MTLStorageModeShared;
    iconDesc.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
    auto iconBuf = [device newBufferWithLength:64 * 256 options:MTLResourceStorageModeShared];
    auto iconTex = [iconBuf newTextureWithDescriptor:iconDesc offset:0 bytesPerRow:256];
    CHECK(iconTex && [iconTex usage] == iconDesc.usage);
#endif
    std::puts("PASS sampled BGRA8 buffer views, [204,204] 64B alignment, PixelFormatView and surrounding guards");
}
#endif

template<class Device>
static void views(Device device, MTLPixelFormat format, bool multi, bool textureBuffer = false)
{
    const NSUInteger pixel = format == MTLPixelFormatR8Unorm || format == MTLPixelFormatR8Snorm || format == MTLPixelFormatA8Unorm ? 1 :
        format == MTLPixelFormatRG8Unorm || format == MTLPixelFormatR16Uint ||
        format == MTLPixelFormatR16Float || format == MTLPixelFormatR16Unorm ? 2 :
        format == MTLPixelFormatRGBA16Float || format == MTLPixelFormatRGBA16Unorm ||
        format == MTLPixelFormatRG32Float || format == MTLPixelFormatRG32Uint ? 8 :
        format == MTLPixelFormatRGBA32Float ? 16 : 4;
    const NSUInteger align = textureBuffer ? [device minimumTextureBufferAlignmentForPixelFormat:format] :
                                             [device minimumLinearTextureAlignmentForPixelFormat:format];
    CHECK(align >= pixel && align <= 512 && !(align & (align - 1)));
    auto *desc = textureBuffer ? [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:format
            width:32 resourceOptions:MTLResourceStorageModeShared usage:MTLTextureUsageShaderRead] :
            descriptor(format, multi);
    CHECK(desc && (!textureBuffer || (desc.height == 1 && !multi)));
    const NSUInteger rows = desc.height, row = desc.width * pixel;
    const NSUInteger aligned = (row + align - 1) & ~(align - 1);
    const NSUInteger pitch1 = aligned + (multi ? align : 0);
    const NSUInteger pitch2 = aligned + (multi ? 3 * align : 0);
    const NSUInteger off1 = align, off2 = 3 * align;
    constexpr NSUInteger bytes = 8192, start = 256, stride = 512;
    CHECK(off1 + pitch1 * rows <= bytes && off2 + pitch2 * rows <= bytes);
    std::array<unsigned char, bytes> input, guard;
    for (NSUInteger i = 0; i < bytes; ++i) input[i] = (i * 13 + i / 16 + i / 256) & 0x7f;
    guard.fill(0xda);
    auto buffer = [&](auto &v) {
        return [device newBufferWithBytes:v.data() length:bytes options:MTLResourceStorageModeShared];
    };
    auto src = buffer(input), left = buffer(guard), right = buffer(guard), dst = buffer(guard);
    CHECK(src && left && right && dst);
    auto first = [left newTextureWithDescriptor:desc offset:off1 bytesPerRow:pitch1];
    auto second = [right newTextureWithDescriptor:desc offset:off2 bytesPerRow:pitch2];
    CHECK(first && second && [first buffer] == left && [second buffer] == right);
    CHECK([first bufferOffset] == off1 && [second bufferOffset] == off2);
    CHECK([first bufferBytesPerRow] == pitch1 && [second bufferBytesPerRow] == pitch2);
    CHECK([first allocatedSize] == [left allocatedSize] && [second allocatedSize] == [right allocatedSize]);
    CHECK([first textureType] == desc.textureType && [first pixelFormat] == format);
#ifndef XMETAL_APPLE_REFERENCE
    if (textureBuffer) {
        CHECK(![left newTextureWithDescriptor:desc offset:off1 - 1 bytesPerRow:pitch1]);
        CHECK(![left newTextureWithDescriptor:desc offset:off1 bytesPerRow:pitch1 - 1]);
        CHECK(![left newTextureWithDescriptor:desc offset:bytes - align bytesPerRow:pitch1]);
    }
#endif
    desc.width = 1;
    CHECK([first width] == 32 && [second width] == 32 && [first height] == rows);
    auto q = [device newCommandQueue];
    auto cmd = [q commandBuffer];
    auto blit = [cmd blitCommandEncoder];
    CHECK(blit);
    const auto zero = MTLOriginMake(0, 0, 0);
    const auto size = MTLSizeMake(32, rows, 1);
    [blit copyFromBuffer:src sourceOffset:start sourceBytesPerRow:stride sourceBytesPerImage:0
              sourceSize:size toTexture:first destinationSlice:0 destinationLevel:0 destinationOrigin:zero];
    [blit copyFromTexture:first toTexture:second];
    if (multi) {
        [blit copyFromTexture:first sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(5, 1, 0)
                  sourceSize:MTLSizeMake(8, 2, 1) toTexture:second destinationSlice:0 destinationLevel:0
           destinationOrigin:MTLOriginMake(2, 0, 0)];
    }
    [blit copyFromTexture:second sourceSlice:0 sourceLevel:0 sourceOrigin:zero sourceSize:size
                 toBuffer:dst destinationOffset:start destinationBytesPerRow:stride destinationBytesPerImage:0];
    [blit endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK([cmd status] == MTLCommandBufferStatusCompleted && ![cmd error]);
    // Validate the complete buffers including every guard byte after retirement.
    auto a = guard, b = guard, c = guard;
    for (NSUInteger i = 0; i < rows; ++i) {
        std::memcpy(a.data() + off1 + i * pitch1, input.data() + start + i * stride, row);
        std::memcpy(b.data() + off2 + i * pitch2, input.data() + start + i * stride, row);
        if (multi && i < 2) std::memcpy(b.data() + off2 + i * pitch2 + 2 * pixel,
                                          input.data() + start + (i + 1) * stride + 5 * pixel, 8 * pixel);
        std::memcpy(c.data() + start + i * stride, b.data() + off2 + i * pitch2, row);
    }
    CHECK(!std::memcmp([src contents], input.data(), bytes));
    CHECK(!std::memcmp([left contents], a.data(), bytes));
    CHECK(!std::memcmp([right contents], b.data(), bytes));
    CHECK(!std::memcmp([dst contents], c.data(), bytes));
    std::printf("PASS format=%lu type=%lu alignment=%lu pitch=%lu/%lu\n",
                (unsigned long)format, (unsigned long)[first textureType], align, pitch1, pitch2);
}

#ifndef XMETAL_APPLE_REFERENCE
static Events events;
static xMetalDevice *testDevice()
{
    auto wire = std::make_unique<HostChannel>(events);
    std::shared_ptr<Session> core;
    CHECK(Session::open(std::move(wire), core) == kIOReturnSuccess);
    return [[xMetalDevice alloc] initWithSession:std::move(core)];
}

static void rejected(xMetalDevice *device)
{
    for (auto f : {MTLPixelFormatInvalid, MTLPixelFormatDepth32Float, MTLPixelFormatDepth16Unorm, MTLPixelFormatStencil8}) {
        bool bad2D = false;
        @try { (void)[device minimumLinearTextureAlignmentForPixelFormat:f]; }
        @catch (NSException *e) { bad2D = [e.name isEqualToString:NSInvalidArgumentException]; }
        CHECK(bad2D);
        bool badBuffer = false;
        @try { (void)[device minimumTextureBufferAlignmentForPixelFormat:f]; }
        @catch (NSException *e) { badBuffer = [e.name isEqualToString:NSInvalidArgumentException]; }
        CHECK(badBuffer);
    }
    auto *d = descriptor(MTLPixelFormatBGRA8Unorm, true);
    auto *dedicated = [device newTextureWithDescriptor:d];
    CHECK(dedicated && !dedicated.buffer && !dedicated.bufferOffset && !dedicated.bufferBytesPerRow);
    auto *b = [device newBufferWithLength:512 options:0];
    const auto allocated = device.currentAllocatedSize;
    auto *v = [b newTextureWithDescriptor:d offset:128 bytesPerRow:128];
    CHECK(v && v.buffer == b && device.currentAllocatedSize == allocated);
    CHECK(![b newTextureWithDescriptor:d offset:132 bytesPerRow:128]);
    CHECK(![b newTextureWithDescriptor:d offset:0 bytesPerRow:124]);
    CHECK(![b newTextureWithDescriptor:d offset:0 bytesPerRow:0]);
    CHECK(![b newTextureWithDescriptor:d offset:NSUIntegerMax - 3 bytesPerRow:128]);
    CHECK(![b newTextureWithDescriptor:d offset:0 bytesPerRow:NSUIntegerMax - 3]);
    auto reject = [&](auto change) {
        auto *bad = descriptor(MTLPixelFormatBGRA8Unorm, true);
        change(bad);
        CHECK(![b newTextureWithDescriptor:bad offset:0 bytesPerRow:128]);
    };
    reject([](auto *x) { x.width = 0; });
    reject([](auto *x) { x.height = 0; });
    reject([](auto *x) { x.width = NSUIntegerMax; });
    reject([](auto *x) { x.height = NSUIntegerMax; });
#if !defined(XMETAL_FDL)
    reject([](auto *x) { x.usage = MTLTextureUsageShaderRead; });
#endif
    reject([](auto *x) { x.usage = MTLTextureUsageShaderWrite; });
    reject([](auto *x) { x.usage = MTLTextureUsageRenderTarget; });
    reject([](auto *x) { x.textureType = MTLTextureTypeTextureBuffer; });
    reject([](auto *x) { x.textureType = MTLTextureType3D; });
    reject([](auto *x) { x.arrayLength = 2; });
    reject([](auto *x) { x.mipmapLevelCount = 2; });
    reject([](auto *x) { x.sampleCount = 2; });
    reject([](auto *x) { x.depth = 2; });
    reject([](auto *x) { x.pixelFormat = MTLPixelFormatR8Unorm; });
    reject([](auto *x) { x.storageMode = MTLStorageModePrivate; });
    reject([](auto *x) { x.cpuCacheMode = MTLCPUCacheModeWriteCombined; });
    reject([](auto *x) { x.hazardTrackingMode = MTLHazardTrackingModeUntracked; });
    reject([](auto *x) { x.compressionType = MTLTextureCompressionTypeLossy; });
    reject([](auto *x) { x.placementSparsePageSize = MTLSparsePageSize16; });
    reject([](auto *x) {
        x.swizzle = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleBlue, MTLTextureSwizzleGreen,
                                                  MTLTextureSwizzleRed, MTLTextureSwizzleAlpha);
    });
    for (auto f : {MTLPixelFormatRGBA8Unorm, MTLPixelFormatBGRA8Unorm, MTLPixelFormatRGBA32Float}) {
        const NSUInteger unit = f == MTLPixelFormatRGBA32Float ? 16 : 4;
#if defined(XMETAL_FDL)
        const NSUInteger linearAlign = f == MTLPixelFormatRGBA32Float ? 256 : 64;
#else
        const NSUInteger linearAlign = unit;
#endif
        CHECK([device minimumLinearTextureAlignmentForPixelFormat:f] == linearAlign);
        auto *unsupported = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:f
                          width:8 resourceOptions:MTLResourceStorageModeShared usage:MTLTextureUsageShaderRead];
        CHECK([device minimumTextureBufferAlignmentForPixelFormat:f] == unit);
        CHECK([b newTextureWithDescriptor:unsupported offset:unit bytesPerRow:unit * 8]);
        for (NSUInteger i=1;i<unit;++i) {
            CHECK(![b newTextureWithDescriptor:unsupported offset:i bytesPerRow:unit * 8]);
            CHECK(![b newTextureWithDescriptor:unsupported offset:0 bytesPerRow:unit * 8 + i]);
        }
        CHECK(![b newTextureWithDescriptor:unsupported offset:0 bytesPerRow:unit * 7]);
        CHECK(![b newTextureWithDescriptor:unsupported offset:512 - unit * 7 bytesPerRow:unit * 8]);
        unsupported.usage = MTLTextureUsageRenderTarget;
        CHECK(![b newTextureWithDescriptor:unsupported offset:0 bytesPerRow:128]);
        unsupported.usage = MTLTextureUsageUnknown;
        CHECK(![b newTextureWithDescriptor:unsupported offset:0 bytesPerRow:128]);
        for (bool multi : {false, true}) {
            auto *p = descriptor(f, multi);
            p.width = 1;
            for (NSUInteger i = 1; i < unit; ++i) {
                CHECK(![b newTextureWithDescriptor:p offset:i bytesPerRow:unit]);
                CHECK(![b newTextureWithDescriptor:p offset:0 bytesPerRow:unit + i]);
            }
        }
    }
    CHECK(device.currentAllocatedSize == allocated);
    auto *other = [b newTextureWithDescriptor:d offset:0 bytesPerRow:128];
    CHECK(other);
    const auto before = events.submissions;
    auto *q = [device newCommandQueue];
    for (int i = 0; i < 3; ++i) {
        auto *cmd = [q commandBuffer];
        auto *blit = [cmd blitCommandEncoder];
        [blit fillBuffer:b range:NSMakeRange(0, 4) value:9];
        if (!i) [blit copyFromTexture:v toTexture:other];
        if (i == 1) [blit copyFromTexture:v sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
              sourceSize:MTLSizeMake(32,3,1) toBuffer:b destinationOffset:0
              destinationBytesPerRow:128 destinationBytesPerImage:0];
        if (i == 2) [blit copyFromBuffer:b sourceOffset:0 sourceBytesPerRow:128 sourceBytesPerImage:0
              sourceSize:MTLSizeMake(32,3,1) toTexture:v destinationSlice:0
              destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
        [blit endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(cmd.status == MTLCommandBufferStatusError && cmd.error && !cmd.submittedFence);
        CHECK(events.submissions == before);
    }
    __weak xMetalBuffer *weak;
    xMetalTexture *kept;
    @autoreleasepool {
        auto *fresh = [device newBufferWithLength:512 options:0];
        weak = fresh;
        kept = [fresh newTextureWithDescriptor:d offset:0 bytesPerRow:128];
    }
    // An autoreleased getter result may retain the buffer until pool drain.
    @autoreleasepool {
        CHECK(weak && kept.buffer == weak);
        kept = nil;
    }
    CHECK(!weak);
}
static void overlappingNoCopyViews(xMetalDevice *device, size_t &extraSubmissions)
{
    constexpr size_t k4K = 4096;
    const size_t allocBytes = std::max<size_t>(8192, size_t(getpagesize()));
    auto *mem = static_cast<uint8_t *>(mmap(nullptr, allocBytes, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0));
    CHECK(mem != MAP_FAILED);
    auto queue = [device newCommandQueue];

    // 1. Two simultaneous 4 KiB newBufferWithBytesNoCopy views on the exact same host page
    //    (QuartzCore 2x2048 B 256x1 RGBA16Float LUTs), tested in both FIFO and LIFO release orders.
    for (bool fifo : {true, false}) @autoreleasepool {
        for (size_t i = 0; i < 2048; ++i) {
            mem[i] = uint8_t((i * 5 + 1) & 0xffu);
            mem[2048 + i] = uint8_t((i * 11 + 0x33) & 0xffu);
        }
        auto b1 = [device newBufferWithBytesNoCopy:mem length:k4K options:0 deallocator:nil];
        auto b2 = [device newBufferWithBytesNoCopy:mem length:k4K options:0 deallocator:nil];
        CHECK(b1 && b2 && b1 != b2 && b1.contents == mem && b2.contents == mem);
#if defined(XMETAL_FDL)
        auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                     width:256 height:1 mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModeShared;
        auto t1 = [b1 newLinearTextureWithDescriptor:td offset:0 bytesPerRow:2048 bytesPerImage:2048];
        auto t2 = [b2 newLinearTextureWithDescriptor:td offset:2048 bytesPerRow:2048 bytesPerImage:2048];
        CHECK(t1 && t2 && t1.buffer == b1 && t2.buffer == b2);
        std::array<uint8_t, 2048> r1{}, r2{};
        auto row = MTLRegionMake2D(0, 0, 256, 1);
        [t1 getBytes:r1.data() bytesPerRow:2048 fromRegion:row mipmapLevel:0];
        [t2 getBytes:r2.data() bytesPerRow:2048 fromRegion:row mipmapLevel:0];
        CHECK(!std::memcmp(r1.data(), mem, 2048) && !std::memcmp(r2.data(), mem + 2048, 2048));
        t1 = nil;
        t2 = nil;
#endif
        auto src = [device newBufferWithLength:2048 options:0];
        auto out = [device newBufferWithLength:2048 options:0];
        std::memset(src.contents, 0x5c, 2048);
        auto cb1 = [queue commandBuffer];
        auto e1 = [cb1 blitCommandEncoder];
        [e1 copyFromBuffer:src sourceOffset:0 toBuffer:b1 destinationOffset:0 size:2048];
        [e1 endEncoding];
        [cb1 commit];
        [cb1 waitUntilCompleted];
        CHECK(cb1.status == MTLCommandBufferStatusCompleted && !cb1.error);
        ++extraSubmissions;
        auto cb2 = [queue commandBuffer];
        auto e2 = [cb2 blitCommandEncoder];
        [e2 copyFromBuffer:b2 sourceOffset:0 toBuffer:out destinationOffset:0 size:2048];
        [e2 endEncoding];
        [cb2 commit];
        [cb2 waitUntilCompleted];
        CHECK(cb2.status == MTLCommandBufferStatusCompleted && !cb2.error);
        ++extraSubmissions;
        CHECK(!std::memcmp(out.contents, src.contents, 2048));
        if (fifo) { b1 = nil; b2 = nil; } else { b2 = nil; b1 = nil; }
    }

    // 2. Partially overlapping [base, 8192] and [base+4096, 4096] ranges.
    for (bool fifo : {true, false}) @autoreleasepool {
        std::memset(mem, 0x1a, 8192);
        auto wide = [device newBufferWithBytesNoCopy:mem length:8192 options:0 deallocator:nil];
        auto tail = [device newBufferWithBytesNoCopy:mem + k4K length:k4K options:0 deallocator:nil];
        CHECK(wide && tail && wide.contents == mem && tail.contents == mem + k4K);
        auto src = [device newBufferWithLength:k4K options:0];
        auto out = [device newBufferWithLength:k4K options:0];
        std::memset(src.contents, 0x7e, k4K);
        auto cb1 = [queue commandBuffer];
        auto e1 = [cb1 blitCommandEncoder];
        [e1 copyFromBuffer:src sourceOffset:0 toBuffer:tail destinationOffset:0 size:k4K];
        [e1 endEncoding];
        [cb1 commit];
        [cb1 waitUntilCompleted];
        CHECK(cb1.status == MTLCommandBufferStatusCompleted && !cb1.error);
        ++extraSubmissions;
        auto cb2 = [queue commandBuffer];
        auto e2 = [cb2 blitCommandEncoder];
        [e2 copyFromBuffer:wide sourceOffset:k4K toBuffer:out destinationOffset:0 size:k4K];
        [e2 endEncoding];
        [cb2 commit];
        [cb2 waitUntilCompleted];
        CHECK(cb2.status == MTLCommandBufferStatusCompleted && !cb2.error);
        ++extraSubmissions;
        CHECK(!std::memcmp(out.contents, src.contents, k4K));
        if (fifo) { wide = nil; tail = nil; } else { tail = nil; wide = nil; }
    }

    // 3. IOSurface non-aliasing check remains enforced.
    {
        NSDictionary *props = @{
            (id)kIOSurfaceWidth: @64,
            (id)kIOSurfaceHeight: @64,
            (id)kIOSurfaceBytesPerElement: @4,
            (id)kIOSurfaceBytesPerRow: @256,
            (id)kIOSurfaceAllocSize: @16384,
            (id)kIOSurfacePixelFormat: @(0x42475241u),
        };
        IOSurfaceRef surface = IOSurfaceCreate((__bridge CFDictionaryRef)props);
        CHECK(surface);
        @autoreleasepool {
            auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                         width:64 height:64 mipmapped:NO];
            td.storageMode = MTLStorageModeShared;
            td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
            auto tex = [device newTextureWithDescriptor:td iosurface:surface plane:0];
            CHECK(tex);
            CHECK(![device newBufferWithBytesNoCopy:IOSurfaceGetBaseAddress(surface)
                                             length:k4K options:0 deallocator:nil]);
        }
        CFRelease(surface);
    }
    CHECK(!munmap(mem, allocBytes));
    std::puts("PASS overlapping NoCopy 4 KiB LUT & partial-overlap [0,8192]+[4096,4096] views with IOSurface guard");
}

static void readOnlyCowShmemNoCopy()
{
    // Reproduces backboardd CA::Render::Shmem (0x00500001 + mach_vm_map copy=TRUE, cur=RO, max=RO,
    // tag=VM_MEMORY_LAYERKIT) for 1272x2772 fullscreen BGRA8 snapshots (bpr=5120, bpi=14192608,
    // length=0xd89000 = 4 KiB aligned, NOT 16 KiB aligned) as well as file-backed COW Shmem, while
    // keeping O_RDONLY MAP_SHARED rejected.
    Events shmemEvents;
    @autoreleasepool {
        auto wire = std::make_unique<HostChannel>(shmemEvents);
        wire->params.max_bo_bytes = 32u << 20;
        wire->device.va_size = 128u << 20;
        std::shared_ptr<Session> core;
        CHECK(Session::open(std::move(wire), core) == kIOReturnSuccess);
        auto *device = [[xMetalDevice alloc] initWithSession:std::move(core)];
        CHECK(device);
        auto queue = [device newCommandQueue];

        constexpr size_t width = 1272, height = 2772, bpr = 5120;
        constexpr size_t bpi = (height - 1) * bpr + width * 4; // 14,192,608 (0xd88fe0)
        constexpr size_t length = (bpi + 4095) & ~size_t(4095); // 14,192,640 (0xd89000)
        const size_t osPage = size_t(getpagesize());
        const size_t mappedSize = (length + osPage - 1) & ~(osPage - 1);

        auto *src = static_cast<uint8_t *>(mmap(nullptr, mappedSize, PROT_READ | PROT_WRITE,
                                                MAP_ANON | MAP_PRIVATE, -1, 0));
        CHECK(src != MAP_FAILED);
        const uint32_t firstPixel = 0xff112233u;
        const uint32_t lastPixel = 0xffaabbccu;
        std::memcpy(src, &firstPixel, 4);
        std::memcpy(src + (height - 1) * bpr + (width - 1) * 4, &lastPixel, 4);

        // 1. Anonymous CA::Render::Shmem: SM_COW, external_pager=0, cur=RO, max=RO, tag=51
        memory_object_size_t entryLen = mappedSize;
        mach_port_t memPort = MACH_PORT_NULL;
        CHECK(mach_make_memory_entry_64(mach_task_self(), &entryLen,
                                        static_cast<memory_object_offset_t>(uintptr_t(src)),
                                        VM_PROT_READ | MAP_MEM_VM_COPY | MAP_MEM_USE_DATA_ADDR,
                                        &memPort, MACH_PORT_NULL) == KERN_SUCCESS);
        mach_vm_address_t shmemAddr = 0;
        CHECK(mach_vm_map(mach_task_self(), &shmemAddr, entryLen, 0,
                          VM_FLAGS_ANYWHERE | VM_MAKE_TAG(VM_MEMORY_LAYERKIT),
                          memPort, 0, TRUE, VM_PROT_READ, VM_PROT_READ,
                          VM_INHERIT_NONE) == KERN_SUCCESS);
        CHECK(mach_port_deallocate(mach_task_self(), memPort) == KERN_SUCCESS);

        @autoreleasepool {
            auto buf = [device newBufferWithBytesNoCopy:reinterpret_cast<void *>(shmemAddr)
                                                 length:length options:0 deallocator:nil];
            CHECK(buf && buf.contents == reinterpret_cast<void *>(shmemAddr) && buf.length == length);
#if defined(XMETAL_FDL)
            auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                         width:width height:height mipmapped:NO];
            td.usage = MTLTextureUsageShaderRead;
            td.storageMode = MTLStorageModeShared;
            auto tex = [buf newLinearTextureWithDescriptor:td offset:0 bytesPerRow:bpr bytesPerImage:bpi];
            CHECK(tex && tex.buffer == buf && tex.bufferBytesPerRow == bpr);
            uint32_t gotFirst = 0, gotLast = 0;
            [tex getBytes:&gotFirst bytesPerRow:4 fromRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0];
            [tex getBytes:&gotLast bytesPerRow:4 fromRegion:MTLRegionMake2D(width - 1, height - 1, 1, 1) mipmapLevel:0];
            CHECK(gotFirst == firstPixel && gotLast == lastPixel);
            // CPU write via replaceRegion must reject cleanly on read-only SM_COW backing.
            bool cpuWriteRejected = false;
            @try {
                [tex replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&lastPixel bytesPerRow:4];
            } @catch (NSException *e) {
                cpuWriteRejected = [e.name isEqualToString:NSInvalidArgumentException];
            }
            CHECK(cpuWriteRejected);
            // GPU read succeeds.
            auto out = [device newBufferWithLength:4 options:0];
            auto cb = [queue commandBuffer];
            auto enc = [cb blitCommandEncoder];
            [enc copyFromTexture:tex sourceSlice:0 sourceLevel:0
                    sourceOrigin:MTLOriginMake(width - 1, height - 1, 0) sourceSize:MTLSizeMake(1, 1, 1)
                        toBuffer:out destinationOffset:0 destinationBytesPerRow:4 destinationBytesPerImage:0];
            [enc endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            CHECK(cb.status == MTLCommandBufferStatusCompleted && !cb.error);
            CHECK(!std::memcmp(out.contents, &lastPixel, 4));
#endif
            // GPU write to read-only SM_COW NoCopy buffer must fail cleanly.
            auto wrSrc = [device newBufferWithLength:4096 options:0];
            std::memset(wrSrc.contents, 0xee, 4096);
            auto bad = [queue commandBuffer];
            auto badEnc = [bad blitCommandEncoder];
            [badEnc copyFromBuffer:wrSrc sourceOffset:0 toBuffer:buf destinationOffset:0 size:4096];
            [badEnc endEncoding];
            [bad commit];
            [bad waitUntilCompleted];
            CHECK(bad.status == MTLCommandBufferStatusError && bad.error);
        }
        CHECK(mach_vm_deallocate(mach_task_self(), shmemAddr, entryLen) == KERN_SUCCESS);
        CHECK(!munmap(src, mappedSize));

        // 2. File-backed MAP_PRIVATE via CA::Render::Shmem (SM_COW, external_pager=1, shadow_depth>0, max=RO)
        //    succeeds as read-only staged buffer, while direct O_RDONLY MAP_SHARED stays rejected.
        const char *tmp = std::getenv("TMPDIR");
        std::string path = std::string(tmp ? tmp : "/tmp") + "/xmetal-cow-shmem-XXXXXX";
        const int fd = mkstemp(path.data());
        CHECK(fd >= 0);
        const int ro = ::open(path.data(), O_RDONLY);
        CHECK(ro >= 0 && !unlink(path.data()));
        std::vector<uint8_t> fileData(osPage, 0x5c);
        CHECK(write(fd, fileData.data(), fileData.size()) == ssize_t(fileData.size()));
        CHECK(!close(fd));

        auto *fShared = static_cast<uint8_t *>(mmap(nullptr, osPage, PROT_READ, MAP_SHARED, ro, 0));
        CHECK(fShared != MAP_FAILED);
        CHECK(![device newBufferWithBytesNoCopy:fShared length:4096 options:0 deallocator:nil]);
        CHECK(!munmap(fShared, osPage));

        auto *fPriv = static_cast<uint8_t *>(mmap(nullptr, osPage, PROT_READ, MAP_PRIVATE, ro, 0));
        CHECK(fPriv != MAP_FAILED && !close(ro));
        memory_object_size_t fLen = osPage;
        mach_port_t fPort = MACH_PORT_NULL;
        CHECK(mach_make_memory_entry_64(mach_task_self(), &fLen,
                                        static_cast<memory_object_offset_t>(uintptr_t(fPriv)),
                                        VM_PROT_READ | MAP_MEM_VM_COPY | MAP_MEM_USE_DATA_ADDR,
                                        &fPort, MACH_PORT_NULL) == KERN_SUCCESS);
        mach_vm_address_t fShmem = 0;
        CHECK(mach_vm_map(mach_task_self(), &fShmem, fLen, 0,
                          VM_FLAGS_ANYWHERE | VM_MAKE_TAG(VM_MEMORY_LAYERKIT),
                          fPort, 0, TRUE, VM_PROT_READ, VM_PROT_READ,
                          VM_INHERIT_NONE) == KERN_SUCCESS);
        CHECK(mach_port_deallocate(mach_task_self(), fPort) == KERN_SUCCESS);
        @autoreleasepool {
            auto fBuf = [device newBufferWithBytesNoCopy:reinterpret_cast<void *>(fShmem)
                                                  length:4096 options:0 deallocator:nil];
            CHECK(fBuf && fBuf.contents == reinterpret_cast<void *>(fShmem) && fBuf.length == 4096);
            auto out = [device newBufferWithLength:4096 options:0];
            auto cb = [queue commandBuffer];
            auto enc = [cb blitCommandEncoder];
            [enc copyFromBuffer:fBuf sourceOffset:0 toBuffer:out destinationOffset:0 size:4096];
            [enc endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            CHECK(cb.status == MTLCommandBufferStatusCompleted && !cb.error);
            CHECK(!std::memcmp(out.contents, fileData.data(), 4096));
        }
        CHECK(mach_vm_deallocate(mach_task_self(), fShmem, fLen) == KERN_SUCCESS);
        CHECK(!munmap(fPriv, osPage));
    }
    CHECK(shmemEvents.waitForClose());
    std::puts("PASS read-only SM_COW CA::Render::Shmem 1272x2772 (0xd89000) NoCopy + O_RDONLY MAP_SHARED rejection");
}
#endif

int main()
{
    @autoreleasepool {
#ifdef XMETAL_APPLE_REFERENCE
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
#else
        auto *device = testDevice();
        rejected(device);
        size_t overlapSubmissions = 0;
        overlappingNoCopyViews(device, overlapSubmissions);
        readOnlyCowShmemNoCopy();
        auto expected = events.submissions + 9;
        (void)overlapSubmissions;
#endif
        CHECK(device);
#if defined(XMETAL_FDL) || defined(XMETAL_APPLE_REFERENCE)
        @autoreleasepool { readOnlyMaskViews(device); }
        @autoreleasepool { sampledRedGamma(device); }
        @autoreleasepool { sampledRows(device); }
        @autoreleasepool { sampledRGB10A2(device); }
        @autoreleasepool { writableRows(device); }
        for (auto f : {MTLPixelFormatBGR10A2Unorm, MTLPixelFormatRGBA8Unorm_sRGB, MTLPixelFormatBGRA8Unorm_sRGB}) {
            CHECK([device minimumLinearTextureAlignmentForPixelFormat:f]);
            CHECK([device minimumTextureBufferAlignmentForPixelFormat:f]);
#ifndef XMETAL_APPLE_REFERENCE
            auto d = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:f width:32
                         resourceOptions:MTLResourceStorageModeShared usage:MTLTextureUsageShaderRead];
            auto b = [device newBufferWithLength:128 options:MTLResourceStorageModeShared];
            CHECK(![b newTextureWithDescriptor:d offset:0 bytesPerRow:128]);
#endif
        }
        constexpr MTLPixelFormat extra[] = {MTLPixelFormatRGB10A2Unorm, MTLPixelFormatRGBA16Float,
            MTLPixelFormatR8Unorm, MTLPixelFormatR8Snorm, MTLPixelFormatRG8Unorm, MTLPixelFormatA8Unorm, MTLPixelFormatR16Float,
            MTLPixelFormatRG16Float, MTLPixelFormatR32Float, MTLPixelFormatRG32Float, MTLPixelFormatR16Uint,
            MTLPixelFormatRG16Uint, MTLPixelFormatRG32Uint,
            MTLPixelFormatR16Unorm, MTLPixelFormatRG16Unorm, MTLPixelFormatRGBA16Unorm};
        for (auto f : extra) @autoreleasepool {
            const auto align = [device minimumLinearTextureAlignmentForPixelFormat:f];
            CHECK(align && !(align & (align - 1)));
            views(device, f, false, true);
        }
#ifndef XMETAL_APPLE_REFERENCE
        expected += std::size(extra);
#endif
#endif
        for (auto f : {MTLPixelFormatRGBA8Unorm, MTLPixelFormatBGRA8Unorm, MTLPixelFormatRGBA32Float}) {
            for (bool multi : {true, false}) @autoreleasepool { views(device, f, multi); }
            @autoreleasepool { views(device, f, false, true); }
        }
#ifndef XMETAL_APPLE_REFERENCE
        CHECK(events.submissions == expected && events.waits == events.submissions);
        std::puts("PASS HostChannel guards, offset rows, aliases, retention and invalid layouts");
#else
        std::puts("PASS macOS native Metal buffer-backed blits");
#endif
    }
}
