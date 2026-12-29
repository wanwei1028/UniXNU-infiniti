// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import "RecordedWork.hpp"
#include "A840ImageLayout.hpp"
#include "System/DeviceCapabilities.hpp"
#include "System/Video420.hpp"
#include <algorithm>

@interface xMetalTexture (DepthStencilPlane)
@property(nonatomic, readonly) NSUInteger stencilOffset, stencilBytes, stencilRowBytes;
@property(nonatomic, readonly) BOOL isIOSurfaceBacked;
@end

@interface xMetalBuffer (UbwcCompanion)
@property(atomic, readonly) xMetalBuffer *ubwcCompanion;
@property(atomic, readonly) BOOL ubwcEligible;
- (void)attachUbwcCompanion:(xMetalBuffer *)companion;
- (void)markUbwcEligible;
@end

@interface xMetalTexture (UbwcCompanion)
@property(atomic, readonly) xMetalBuffer *ubwcCompanion;
@property(nonatomic, readonly) xMetalBuffer *ubwcStorage;
@property(nonatomic, readonly) BOOL ubwcDrawable;
- (void)attachUbwcCompanion:(xMetalBuffer *)companion;
- (xMetalBuffer *)prepareUbwcCompanion;
- (xmetal::driver::Buffer *)anchorBacking;
- (std::shared_ptr<xmetal::driver::Buffer>)pinAnchorBacking;
@end

namespace xmetal::driver {
constexpr a8xx::Format colorImageFormat(MTLPixelFormat format)
{
    using a8xx::Format;
    switch (format) {
    case MTLPixelFormatRGBA8Unorm: return Format::RGBA8Unorm;
    case MTLPixelFormatBGRA8Unorm: return Format::BGRA8Unorm;
    case MTLPixelFormatRGBA8Unorm_sRGB: return Format::RGBA8Unorm_sRGB;
    case MTLPixelFormatBGRA8Unorm_sRGB: return Format::BGRA8Unorm_sRGB;
    case MTLPixelFormatRGB10A2Unorm: return Format::RGB10A2Unorm;
    case MTLPixelFormatRG11B10Float: return Format::RG11B10Float;
    case MTLPixelFormatBGR10A2Unorm: return Format::BGR10A2Unorm;
    case MTLPixelFormatRGBA16Float: return Format::RGBA16Float;
    case MTLPixelFormatR32Float: return Format::R32Float;
    case MTLPixelFormatR16Float: return Format::R16Float;
    case MTLPixelFormatA8Unorm: return Format::A8Unorm;
    case MTLPixelFormatR8Unorm: return Format::R8Unorm;
    case MTLPixelFormatR8Snorm: return Format::R8Snorm;
    case MTLPixelFormatR8Unorm_sRGB: return Format::R8Unorm_sRGB;
    case MTLPixelFormatRG8Unorm: return Format::RG8Unorm;
    case MTLPixelFormatRG8Unorm_sRGB: return Format::RG8Unorm_sRGB;
    case MTLPixelFormatR16Unorm: return Format::R16Unorm;
    case MTLPixelFormatRG16Unorm: return Format::RG16Unorm;
    case MTLPixelFormatRGBA16Unorm: return Format::RGBA16Unorm;
    case MTLPixelFormatRG16Float: return Format::RG16Float;
    case MTLPixelFormatRG16Uint: return Format::RG16Uint;
    case MTLPixelFormatRG32Uint: return Format::RG32Uint;
    case MTLPixelFormatRG32Float: return Format::RG32Float;
    default: return Format::Invalid;
    }
}

inline bool privateGeneralUsage(MTLStorageMode mode, MTLPixelFormat format, NSUInteger samples,
                                MTLTextureUsage usage)
{
    if (mode != MTLStorageModePrivate || samples != 1) return false;
    const bool writable = usage == MTLTextureUsageShaderWrite ||
                          usage == (MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    if (usage != MTLTextureUsageUnknown && usage != MTLTextureUsageShaderRead && !writable) return false;
    if (writable) {
        return format == MTLPixelFormatRGBA8Unorm || format == MTLPixelFormatBGRA8Unorm ||
               format == MTLPixelFormatRGBA16Float || format == MTLPixelFormatA8Unorm ||
               format == MTLPixelFormatR8Unorm || format == MTLPixelFormatR8Snorm ||
               format == MTLPixelFormatRG8Unorm ||
               format == MTLPixelFormatR16Float || format == MTLPixelFormatRG16Float ||
               format == MTLPixelFormatR32Float || format == MTLPixelFormatBGRA8Unorm_sRGB ||
               format == MTLPixelFormatRGBA32Float;
    }
    return format == MTLPixelFormatRGBA8Unorm || format == MTLPixelFormatBGRA8Unorm ||
           format == MTLPixelFormatRGBA8Unorm_sRGB || format == MTLPixelFormatBGRA8Unorm_sRGB ||
           format == MTLPixelFormatR8Unorm_sRGB || format == MTLPixelFormatRG8Unorm_sRGB ||
           format == MTLPixelFormatA8Unorm || format == MTLPixelFormatR8Unorm ||
           format == MTLPixelFormatR8Snorm || format == MTLPixelFormatRG8Unorm ||
           format == MTLPixelFormatRG11B10Float ||
           format == MTLPixelFormatRGBA16Float || format == MTLPixelFormatR32Float ||
           format == MTLPixelFormatR16Float || format == MTLPixelFormatRG16Float ||
           format == MTLPixelFormatRG32Float || format == MTLPixelFormatR16Unorm ||
           format == MTLPixelFormatRG16Unorm || format == MTLPixelFormatRGBA16Unorm;
}

inline bool privateAttachmentUsage(MTLStorageMode mode, MTLPixelFormat format, NSUInteger samples,
                                   MTLTextureUsage usage)
{
    const bool priv = mode == MTLStorageModePrivate;
    const bool mem = mode == MTLStorageModeMemoryless;
    if (!priv && !mem) return false;
    const bool srgbPair = format == MTLPixelFormatRGBA8Unorm || format == MTLPixelFormatBGRA8Unorm ||
                          format == MTLPixelFormatRGBA8Unorm_sRGB || format == MTLPixelFormatBGRA8Unorm_sRGB ||
                          format == MTLPixelFormatR8Unorm || format == MTLPixelFormatR8Snorm ||
                          format == MTLPixelFormatR8Unorm_sRGB ||
                          format == MTLPixelFormatA8Unorm || format == MTLPixelFormatRG8Unorm ||
                          format == MTLPixelFormatRG8Unorm_sRGB;
    const bool narrow = format == MTLPixelFormatA8Unorm || format == MTLPixelFormatR8Unorm ||
                        format == MTLPixelFormatR8Snorm ||
                        format == MTLPixelFormatRG8Unorm || format == MTLPixelFormatR8Unorm_sRGB ||
                        format == MTLPixelFormatRG8Unorm_sRGB;
    const bool integerColor = format == MTLPixelFormatRG16Uint || format == MTLPixelFormatRG32Uint;
    const bool writableColor = format == MTLPixelFormatRGBA8Unorm || format == MTLPixelFormatBGRA8Unorm ||
                               format == MTLPixelFormatRGBA16Float || format == MTLPixelFormatA8Unorm ||
                               format == MTLPixelFormatR8Unorm || format == MTLPixelFormatR8Snorm ||
                               format == MTLPixelFormatRG8Unorm ||
                               format == MTLPixelFormatR16Float || format == MTLPixelFormatRG16Float;
    const bool zsFormat = format == MTLPixelFormatDepth32Float || format == MTLPixelFormatDepth16Unorm ||
                          format == MTLPixelFormatStencil8 || format == MTLPixelFormatDepth32Float_Stencil8;
    const bool dsCombined = format == MTLPixelFormatDepth32Float_Stencil8 && priv && samples == 1;
    const bool msaa = samples == 2 || samples == 4;
    const bool msaaColor = msaa && !narrow && !integerColor &&
                           colorImageFormat(format) != a8xx::Format::Invalid;
    return usage == MTLTextureUsageRenderTarget || capabilities::caSurface(mode,format,samples,usage) ||
           (priv && samples==1 && (format==MTLPixelFormatDepth16Unorm || format==MTLPixelFormatDepth32Float) &&
            usage==(MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead)) ||
           ((mem || msaa) && zsFormat &&
            usage == (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead)) ||
           (dsCombined && (usage == (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead) ||
                           usage == (MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView) ||
                           usage == (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView))) ||
           (msaaColor && (usage == (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead) ||
                          (priv && writableColor &&
                           (usage == (MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite) ||
                            usage == (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite))))) ||
           (samples == 1 && colorImageFormat(format) != a8xx::Format::Invalid &&
            (usage == (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead) ||
             (srgbPair &&
              (usage == (MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView) ||
               usage == (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView))) ||
             (priv && writableColor &&
              (usage == (MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite) ||
               usage == (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite) ||
               (narrow &&
                usage == (MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView)) ||
               (srgbPair &&
                usage == (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead |
                          MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView))))));
}

struct DepthStencilLayout {
    a8xx::ImageSpec depthSpec{}, stencilSpec{};
    a8xx::ImageLayout depthLayout{}, stencilLayout{};
    uint64_t stencilOffset = 0;
    uint64_t totalBytes = 0;
};

inline bool layoutDepthStencil(MTLStorageMode mode, uint32_t width, uint32_t height,
                               uint32_t samples, DepthStencilLayout &out,
                               bool optimized = true) noexcept
{
    using namespace a8xx;
    if (mode != MTLStorageModePrivate && mode != MTLStorageModeMemoryless) return false;
    DepthStencilLayout r{};
    const auto depthPlacement = (mode == MTLStorageModePrivate && optimized)
        ? Placement::PreferCompressed : Placement::Tiled;
    r.depthSpec = ImageSpec{Format::Depth32Float, depthPlacement, width, height, Depth, samples};
    r.stencilSpec = ImageSpec{Format::Stencil8, Placement::Tiled, width, height, Stencil, samples};
    if (!layoutImage(r.depthSpec, r.depthLayout) || !layoutImage(r.stencilSpec, r.stencilLayout))
        return false;
    if (mode == MTLStorageModeMemoryless) {
        r.stencilOffset = 0;
        r.totalBytes = 0;
    } else {
        const uint64_t align = std::max<uint64_t>(4096u, r.stencilLayout.alignment);
        if (r.depthLayout.bytes > UINT64_MAX - (align - 1)) return false;
        r.stencilOffset = (r.depthLayout.bytes + align - 1) & ~(align - 1);
        if (r.stencilOffset > UINT32_MAX || r.stencilLayout.bytes > UINT32_MAX - r.stencilOffset)
            return false;
        r.totalBytes = r.stencilOffset + r.stencilLayout.bytes;
    }
    out = r;
    return true;
}

inline a8xx::ImageSpec attachmentImage(MTLPixelFormat format, MTLStorageMode mode, uint32_t width,
                                       uint32_t height, uint32_t samples, uint32_t rowBytes)
{
    using namespace a8xx;
    ImageSpec s{};
    s.width = width;
    s.height = height;
    s.samples = samples;
    s.usage = Color;
    switch (format) {
    case MTLPixelFormatDepth32Float: s.format = Format::Depth32Float; s.usage = Depth; break;
    case MTLPixelFormatDepth16Unorm: s.format = Format::Depth16Unorm; s.usage = Depth; break;
    case MTLPixelFormatStencil8: s.format = Format::Stencil8; s.usage = Stencil; break;
    default:
        s.format = colorImageFormat(format);
        if (s.format == Format::Invalid) return {};
    }
    if (mode == MTLStorageModeShared) s.rowBytes = rowBytes;
    else if (mode == MTLStorageModeMemoryless || (mode == MTLStorageModePrivate && s.usage == Stencil))
        s.placement = Placement::Tiled;
    else if (mode == MTLStorageModePrivate) s.placement = Placement::PreferCompressed;
    else return {};
    return s;
}

inline a8xx::ImageSpec mipImage(xMetalTexture *t)
{
    using namespace a8xx;
    auto root = t.mipRoot;
    ImageSpec s{colorImageFormat(t.pixelFormat),Placement::Linear,
                uint32_t(root.width),uint32_t(root.height),Sampled};
    if (root.usage & MTLTextureUsageShaderWrite) {
        if (t.usage & MTLTextureUsageShaderWrite) s.usage |= Storage;
    } else if (root.storageMode == MTLStorageModePrivate) {
        s.placement = root.allowGPUOptimizedContents ? Placement::PreferCompressed : Placement::Tiled;
        s.usage |= Color;
    }
    s.levels = uint32_t(root.mipmapLevelCount);
    s.baseLevel = uint32_t(t.mipBase);
    s.viewLevels = uint32_t(t.mipmapLevelCount);
    return s;
}

// A read/write render view can use the ordinary image encoders only
// when it covers the entire buffer. Never promote an offset, a subrange,
// a read-only sample, or a reinterpretation to a separate allocation.
constexpr bool linearRenderUsage(MTLTextureUsage usage)
{
    constexpr auto rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
    return usage == rw || usage == (rw | MTLTextureUsagePixelFormatView);
}

constexpr bool linearRenderFormat(MTLPixelFormat format)
{
    return format == MTLPixelFormatBGRA8Unorm || format == MTLPixelFormatRGBA8Unorm ||
           format == MTLPixelFormatRGBA16Float || format == MTLPixelFormatR8Unorm ||
           format == MTLPixelFormatR8Snorm ||
           format == MTLPixelFormatA8Unorm || format == MTLPixelFormatRG8Unorm ||
           format == MTLPixelFormatRGB10A2Unorm;
}

bool writableLinearStorage(const Buffer &) noexcept;
bool directIOSurfaceStorage(const Buffer &) noexcept;

inline bool wholeBufferTexture(xMetalTexture *t)
{
    const bool srgbWhole = t && t.parentTexture &&
        (t.pixelFormat == MTLPixelFormatR8Unorm_sRGB || t.pixelFormat == MTLPixelFormatRG8Unorm_sRGB ||
         t.pixelFormat == MTLPixelFormatRGBA8Unorm_sRGB || t.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB) &&
        linearRenderUsage(t.parentTexture.usage) &&
        t.usage == (t.parentTexture.usage & ~MTLTextureUsageShaderWrite);
    if (!t || (!linearRenderUsage(t.usage) && !srgbWhole) || t.textureType != MTLTextureType2D ||
        t.storageMode != MTLStorageModeShared || t.sampleCount != 1 || t.mipmapLevelCount != 1 ||
        t.bufferOffset || !t.bytesPerRow || t.bytesPerRow != t.bufferBytesPerRow || !t.height ||
        t.width > 16384 || t.height > 16384 || t.bytesPerRow > UINT32_MAX) return false;
    auto b = t.buffer;
    return b && b.backing == t.backing && b.length == t.bytesPerRow * t.height;
}

// The creation path selected the storage layout. A render pass or blit
// must reproduce it exactly and cannot opt a shared allocation into UBWC.
inline bool attachmentSurface(xMetalTexture *t, a8xx::ImageSpec &spec, a8xx::ImageLayout &layout)
{
    using namespace a8xx;
    if (!t || !t.backing || t.width > 16384 || t.height > 16384 || t.bytesPerRow > UINT32_MAX ||
        t.bufferOffset || !(t.usage & MTLTextureUsageRenderTarget)) return false;
    const auto sw = t.swizzle;
    const bool identitySwizzle = sw.red == MTLTextureSwizzleRed && sw.green == MTLTextureSwizzleGreen &&
                                 sw.blue == MTLTextureSwizzleBlue && sw.alpha == MTLTextureSwizzleAlpha;
    if (!identitySwizzle && (t.parentTexture || !(t.usage & MTLTextureUsageShaderRead) ||
                             (t.usage & MTLTextureUsageShaderWrite) ||
                             unsigned(sw.red) > MTLTextureSwizzleAlpha ||
                             unsigned(sw.green) > MTLTextureSwizzleAlpha ||
                             unsigned(sw.blue) > MTLTextureSwizzleAlpha ||
                             unsigned(sw.alpha) > MTLTextureSwizzleAlpha))
        return false;
    if (t.bufferBytesPerRow && !wholeBufferTexture(t)) return false;
    const auto mode = t.storageMode;
    const bool rgb10 = t.pixelFormat == video420::rgb10Format;
    const bool rgb8 = t.pixelFormat == video420::rgb8Format;
    if ((rgb10 || rgb8) && (!t.isIOSurfaceBacked || mode != MTLStorageModeShared || t.sampleCount != 1)) return false;
    auto s = attachmentImage(rgb10 ? MTLPixelFormatRGB10A2Unorm : rgb8 ? MTLPixelFormatRGBA8Unorm : t.pixelFormat,
                             mode,uint32_t(t.width),uint32_t(t.height),
                             uint32_t(t.sampleCount),uint32_t(t.bytesPerRow));
    s.wholeBuffer = t.bufferBytesPerRow != 0;
    if (mode == MTLStorageModeShared && s.usage == Color && t.isIOSurfaceBacked && !t.isFramebufferOnly)
        s.preserveLinearPadding = directIOSurfaceStorage(*t.backing);
    if (mode == MTLStorageModeMemoryless) {
        if (!t.allowGPUOptimizedContents || !privateAttachmentUsage(mode, t.pixelFormat, t.sampleCount, t.usage))
            return false;
        if (t.mipRoot) {
            if (t.sampleCount != 1 || t.mipBase >= 15 ||
                t.width != std::max<NSUInteger>(1, t.mipRoot.width >> t.mipBase) ||
                t.height != std::max<NSUInteger>(1, t.mipRoot.height >> t.mipBase))
                return false;
        }
        s.placement = Placement::Tiled;
        s.levels = 1;
        s.baseLevel = 0;
        s.viewLevels = 0;
        s.width = uint32_t(t.width);
        s.height = uint32_t(t.height);
    } else if (mode != MTLStorageModeShared) {
        const bool depthFormat = t.pixelFormat == MTLPixelFormatDepth16Unorm ||
                                 t.pixelFormat == MTLPixelFormatDepth32Float;
        const bool uncompressedTarget = mode == MTLStorageModePrivate && !t.mipRoot &&
            !t.allowGPUOptimizedContents && t.usage == MTLTextureUsageRenderTarget &&
            (colorImageFormat(t.pixelFormat) != Format::Invalid || depthFormat);
        if ((!t.allowGPUOptimizedContents && !t.mipRoot && !uncompressedTarget) ||
            !privateAttachmentUsage(mode, t.pixelFormat, t.sampleCount, t.usage))
            return false;
        if (uncompressedTarget) s.placement = Placement::Tiled;
        if (t.mipRoot) {
            if (mode != MTLStorageModePrivate || t.sampleCount != 1) return false;
            s = mipImage(t);
            if (s.baseLevel >= 15 || t.width != std::max(1u, s.width >> s.baseLevel) ||
                t.height != std::max(1u, s.height >> s.baseLevel)) return false;
            s.usage = Color;
            s.viewLevels = 1;
        }
    } else if (t.mipRoot) {
        return false;
    }
    if (!layoutImage(s,layout) || layout.rowBytes != t.bytesPerRow ||
        (mode == MTLStorageModeMemoryless ? t.allocatedSize != 0 : layout.bytes > t.allocatedSize)) {
        if (mode == MTLStorageModeShared && !s.wholeBuffer && !t.mipRoot && t.isIOSurfaceBacked &&
            s.usage == Color && s.samples == 1 && s.rowBytes &&
            !(t.usage & MTLTextureUsageShaderWrite) && (t.height & 3)) {
            s.exactLinearHeight = true;
            if (!layoutImage(s,layout) || layout.rowBytes != t.bytesPerRow || layout.bytes > t.allocatedSize)
                return false;
        } else {
            return false;
        }
    }
    spec = s;
    return true;
}

// Resolve destinations are separate from render attachments. Metal permits
// an owned sampled image here without granting it general MRT write access.
inline bool resolveSurface(xMetalTexture *t,a8xx::ImageSpec &spec,a8xx::ImageLayout &layout)
{
    using namespace a8xx;
    if (t.usage & MTLTextureUsageRenderTarget) return attachmentSurface(t,spec,layout);
    if (!t.backing || t.storageMode!=MTLStorageModeShared || t.textureType!=MTLTextureType2D ||
        t.pixelFormat!=MTLPixelFormatBGRA8Unorm_sRGB || t.sampleCount!=1 ||
        (t.usage!=MTLTextureUsageUnknown && t.usage!=MTLTextureUsageShaderRead) ||
        t.isIOSurfaceBacked || t.isFramebufferOnly || t.parentTexture || t.buffer || t.bufferOffset ||
        t.bufferBytesPerRow || t.mipRoot || t.mipmapLevelCount!=1 || t.arrayLength!=1 || t.depth!=1 ||
        !t.width || !t.height || t.width>16384 || t.height>16384 || !t.bytesPerRow ||
        t.bytesPerRow>UINT32_MAX || !writableLinearStorage(*t.backing)) return false;
    const auto sw=t.swizzle;
    if (sw.red!=MTLTextureSwizzleRed || sw.green!=MTLTextureSwizzleGreen ||
        sw.blue!=MTLTextureSwizzleBlue || sw.alpha!=MTLTextureSwizzleAlpha) return false;
    ImageSpec s{Format::BGRA8Unorm_sRGB,Placement::Linear,uint32_t(t.width),uint32_t(t.height),Color,1,
                uint32_t(t.bytesPerRow)};
    if (!layoutImage(s,layout) || layout.rowBytes!=t.bytesPerRow || layout.bytes>t.allocatedSize ||
        layout.bytes>t.backing->length()) return false;
    spec=s;
    return true;
}

inline bool depthStencilSurface(xMetalTexture *t, a8xx::Usage usage, a8xx::ImageSpec &spec, a8xx::ImageLayout &layout)
{
    using namespace a8xx;
    if (!t || (usage != Depth && usage != Stencil)) return false;
    if (t.pixelFormat != MTLPixelFormatDepth32Float_Stencil8)
        return attachmentSurface(t, spec, layout) && spec.usage == usage;
    if (!t.backing || t.width > 16384 || t.height > 16384 || t.bytesPerRow > UINT32_MAX ||
        t.bufferOffset || t.bufferBytesPerRow || t.mipRoot || !(t.usage & MTLTextureUsageRenderTarget))
        return false;
    const auto sw = t.swizzle;
    if (sw.red != MTLTextureSwizzleRed || sw.green != MTLTextureSwizzleGreen ||
        sw.blue != MTLTextureSwizzleBlue || sw.alpha != MTLTextureSwizzleAlpha) return false;
    const auto mode = t.storageMode;
    const bool uncompressedTarget = mode == MTLStorageModePrivate &&
        !t.allowGPUOptimizedContents && t.usage == MTLTextureUsageRenderTarget;
    if ((mode != MTLStorageModePrivate && mode != MTLStorageModeMemoryless) ||
        (!t.allowGPUOptimizedContents && !uncompressedTarget) ||
        !privateAttachmentUsage(mode, t.pixelFormat, t.sampleCount, t.usage)) return false;
    DepthStencilLayout ds{};
    if (!layoutDepthStencil(mode, uint32_t(t.width), uint32_t(t.height), uint32_t(t.sampleCount),
                            ds, t.allowGPUOptimizedContents))
        return false;
    if (ds.depthLayout.rowBytes != t.bytesPerRow || ds.stencilLayout.rowBytes != t.stencilRowBytes)
        return false;
    if (mode == MTLStorageModeMemoryless) {
        if (t.allocatedSize != 0 || t.stencilOffset != 0 || t.stencilBytes != 0) return false;
    } else if (ds.totalBytes > t.allocatedSize || t.stencilOffset != ds.stencilOffset ||
               t.stencilBytes != ds.stencilLayout.bytes) {
        return false;
    }
    spec = usage == Stencil ? ds.stencilSpec : ds.depthSpec;
    layout = usage == Stencil ? ds.stencilLayout : ds.depthLayout;
    return true;
}

inline bool colorSurface(xMetalTexture *t, a8xx::ImageSpec &s, a8xx::ImageLayout &layout)
{
    return attachmentSurface(t,s,layout) && s.usage == a8xx::Color && s.samples == 1 &&
           t.storageMode != MTLStorageModeMemoryless;
}
} // namespace xmetal::driver
