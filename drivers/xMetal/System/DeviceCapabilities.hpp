// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import <Metal/Metal.h>
#include <cstddef>

namespace xmetal::driver::capabilities {
// iOS application limit for distinct live argument-buffer sampler configurations.
// A single stage has a separate, smaller set of hardware sampler slots.
constexpr std::size_t argumentBufferSamplerCount = 96;
constexpr MTLTextureUsage caSurfaceUsage = MTLTextureUsage(0x10000 | MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
constexpr bool caSurface(MTLStorageMode mode, MTLPixelFormat format, NSUInteger samples, MTLTextureUsage usage) {
    // QuartzCore marks both formats with BlockWritesOnly. Preserve that
    // hint on the texture while keeping the normal STORE and sampling barriers.
    return usage == caSurfaceUsage &&
           (mode == MTLStorageModePrivate || mode == MTLStorageModeMemoryless) && samples == 1 &&
           (format == MTLPixelFormatRGBA16Float || format == MTLPixelFormatBGRA8Unorm);
}
constexpr bool drawableView(MTLTextureUsage usage, MTLPixelFormat format) {
    constexpr auto read = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
    if (usage != read && usage != (read | MTLTextureUsageShaderWrite)) return false;
    return format == MTLPixelFormatBGRA8Unorm || format == MTLPixelFormatRGBA8Unorm ||
           (usage == read && (format == MTLPixelFormatBGRA8Unorm_sRGB || format == MTLPixelFormatRGBA8Unorm_sRGB));
}
constexpr bool sampleCount(std::size_t count) {
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    return count == 1 || count == 2 || count == 4;
#else
    return count == 1;
#endif
}
constexpr bool vertexAmplificationCount(std::size_t count) { return count == 1; }
} // namespace xmetal::driver::capabilities
