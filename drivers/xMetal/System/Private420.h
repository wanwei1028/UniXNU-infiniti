// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import "../xMetal.h"
#include "Video420.hpp"

@interface xMetalTexture (Private420)
- (xMetalTexture *)privateLuma;
- (xMetalTexture *)privateChroma;
@end

namespace xmetal::driver::video420 {
inline MTLTextureDescriptor *planeDescriptor(MTLTextureDescriptor *source, bool chroma)
{
    MTLTextureDescriptor *d=[source copy];
    d.pixelFormat=chroma ? MTLPixelFormatRG8Unorm : MTLPixelFormatR8Unorm;
    if (chroma) {
        d.width=source.width/2;
        d.height=source.height/2;
    }
    d.usage=MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite;
    return d;
}
}
