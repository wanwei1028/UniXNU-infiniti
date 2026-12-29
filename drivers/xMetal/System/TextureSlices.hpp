// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <cstddef>
#include <limits>
#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

namespace xmetal::driver {
#ifdef __OBJC__
constexpr bool cubeTextureType(MTLTextureType type) noexcept
{
    return type==MTLTextureTypeCube || type==MTLTextureTypeCubeArray;
}

constexpr NSUInteger textureSlices(MTLTextureType type, NSUInteger arrayLength) noexcept
{
    if (!cubeTextureType(type)) return arrayLength;
    return arrayLength<=std::numeric_limits<NSUInteger>::max()/6 ? arrayLength*6 : 0;
}
#endif
// Linear, single-level layered textures use four-row and 4 KiB slice padding.
struct LinearSliceLayout {
    std::size_t stride = 0;

    static constexpr LinearSliceLayout measure(std::size_t pitch, std::size_t rows) noexcept
    {
        constexpr auto limit = std::numeric_limits<std::size_t>::max();
        constexpr std::size_t rowMask = 3, sliceMask = 4095;
        if (!pitch || !rows || rows > limit - rowMask) return {};
        rows = (rows + rowMask) & ~rowMask;
        if (pitch > (limit - sliceMask) / rows) return {};
        return {(pitch * rows + sliceMask) & ~sliceMask};
    }

    constexpr bool contains(std::size_t bytes, std::size_t base,
                            std::size_t first, std::size_t count) const noexcept
    {
        if (!stride || !count || base > bytes) return false;
        const auto slices = (bytes - base) / stride;
        return first < slices && count <= slices - first;
    }
};
} // namespace xmetal::driver
