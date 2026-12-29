// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import <Metal/Metal.h>
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
#include "xMetalAstc.hpp"
#else
#include <xMetal/include/xMetalAstc.hpp>
#endif

namespace xmetal::driver {
inline bool blockRegion(AstcBlock block, NSUInteger width, NSUInteger height, MTLOrigin &origin, MTLSize &size)
{
    if (origin.x >= width || origin.y >= height || size.width > width-origin.x || size.height > height-origin.y ||
        origin.x % block.width || origin.y % block.height ||
        (size.width % block.width && size.width != width-origin.x) ||
        (size.height % block.height && size.height != height-origin.y)) return false;
    origin.x /= block.width;
    origin.y /= block.height;
    size.width = block.rowBytes(uint32_t(size.width))/16;
    size.height = block.rows(uint32_t(size.height));
    return true;
}
}
