// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import <Metal/Metal.h>
#include "xMetalTextures.hpp"
#include "System/DeviceCapabilities.hpp"
#include "System/Video420.hpp"

namespace xmetal::driver {
inline air::TextureFormat storageFormat(MTLPixelFormat format)
{
    if (astcBlock(format)) return static_cast<air::TextureFormat>(format);
    switch (format) {
        case MTLPixelFormatRGBA8Unorm: return air::TextureFormat::RGBA8Unorm;
        case MTLPixelFormatBGRA8Unorm: return air::TextureFormat::BGRA8Unorm;
        case MTLPixelFormatRGBA8Unorm_sRGB: return air::TextureFormat::RGBA8Unorm_sRGB;
        case MTLPixelFormatBGRA8Unorm_sRGB: return air::TextureFormat::BGRA8Unorm_sRGB;
        case MTLPixelFormatRGB10A2Unorm: return air::TextureFormat::RGB10A2Unorm;
        case MTLPixelFormatRG11B10Float: return air::TextureFormat::RG11B10Float;
        case MTLPixelFormatBGR10A2Unorm: return air::TextureFormat::BGR10A2Unorm;
        case MTLPixelFormatRGBA16Float: return air::TextureFormat::RGBA16Float;
        case MTLPixelFormatR32Float: return air::TextureFormat::R32Float;
        case MTLPixelFormatR16Float: return air::TextureFormat::R16Float;
        case MTLPixelFormatR16Uint: return air::TextureFormat::R16Uint;
        case MTLPixelFormatA8Unorm: return air::TextureFormat::A8Unorm;
        case MTLPixelFormatR8Unorm: return air::TextureFormat::R8Unorm;
        case MTLPixelFormatR8Snorm: return air::TextureFormat::R8Snorm;
        case MTLPixelFormatR8Unorm_sRGB: return air::TextureFormat::R8Unorm_sRGB;
        case MTLPixelFormatRG8Unorm: return air::TextureFormat::RG8Unorm;
        case MTLPixelFormatRG8Unorm_sRGB: return air::TextureFormat::RG8Unorm_sRGB;
        case MTLPixelFormatR16Unorm: return air::TextureFormat::R16Unorm;
        case MTLPixelFormatRG16Unorm: return air::TextureFormat::RG16Unorm;
        case MTLPixelFormatRGBA16Unorm: return air::TextureFormat::RGBA16Unorm;
        case MTLPixelFormatRG16Float: return air::TextureFormat::RG16Float;
        case MTLPixelFormatRG16Uint: return air::TextureFormat::RG16Uint;
        case MTLPixelFormatRG32Uint: return air::TextureFormat::RG32Uint;
        case MTLPixelFormatRG32Float: return air::TextureFormat::RG32Float;
        case MTLPixelFormatRGBA32Float: return air::TextureFormat::RGBA32Float;
        case MTLPixelFormatRGBA32Uint: return air::TextureFormat::RGBA32Uint;
        default: return air::TextureFormat::Invalid;
    }
}

inline air::TextureFormat renderFormat(MTLPixelFormat format)
{
    if (format==video420::rgb10Format) return air::TextureFormat::RGB10A2Unorm;
    if (format==video420::rgb8Format) return air::TextureFormat::RGBA8Unorm;
    return storageFormat(format);
}

// A depth attachment can be sampled but must not pass a color-storage check.
inline air::TextureFormat sampledFormat(MTLPixelFormat format)
{
    if (video420::combinedSamplingFormat(format)) return air::TextureFormat::RGBA16Float;
    if (format==MTLPixelFormatB5G6R5Unorm) return air::TextureFormat::B5G6R5Unorm;
    if (format==MTLPixelFormatDepth16Unorm) return air::TextureFormat::Depth16Unorm;
    if (format==MTLPixelFormatDepth32Float) return air::TextureFormat::Depth32Float;
    return renderFormat(format);
}

inline std::array<a8xx::Swizzle, 4> sampledSwizzle(MTLTextureSwizzleChannels s)
{
    // Metal lists zero and one before the four color channels. A8xx's
    // descriptor builder composes this with the underlying texel format.
    const auto channel = [](MTLTextureSwizzle v) {
        using a8xx::Swizzle;
        switch (v) {
        case MTLTextureSwizzleZero: return Swizzle::Zero;
        case MTLTextureSwizzleOne: return Swizzle::One;
        case MTLTextureSwizzleRed: return Swizzle::Red;
        case MTLTextureSwizzleGreen: return Swizzle::Green;
        case MTLTextureSwizzleBlue: return Swizzle::Blue;
        case MTLTextureSwizzleAlpha: return Swizzle::Alpha;
        }
        return Swizzle(UINT8_MAX); // rejected by image layout validation
    };
    return {channel(s.red), channel(s.green), channel(s.blue), channel(s.alpha)};
}

inline uint32_t shaderUsage(MTLTextureUsage usage)
{
    if (usage == capabilities::caSurfaceUsage) return 1u;
    if (usage & ~(MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite |
                  MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView)) return 0;
    return (usage & MTLTextureUsageShaderRead ? 1u : 0u) | (usage & MTLTextureUsageShaderWrite ? 2u : 0u);
}
} // namespace xmetal::driver
