// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import "DeviceContract.hpp"

@protocol xMetalDrawableDescriptor
- (BOOL)isDrawable;
- (BOOL)framebufferOnly;
- (NSUInteger)rotation;
- (BOOL)forceResourceIndex;
- (NSUInteger)protectionOptions;
@end

namespace xmetal::driver {
struct DrawableFlags {
    bool drawable = false, framebufferOnly = false;
    bool forceIndex = false;
    NSUInteger rotation = 0, protection = 0;

    const char *error(MTLTextureDescriptor *descriptor, bool surface = false, bool allowTurn = false)
    {
        static Class cls = objc_lookUpClass("MTLTextureDescriptorInternal");
        static const bool abi = contract::covers(cls, @protocol(xMetalDrawableDescriptor));
        if (!abi) return "drawable-abi";
        if (!descriptor || object_getClass(descriptor) != cls) return "descriptor-class";
        auto d = (id<xMetalDrawableDescriptor>)descriptor;
        drawable = d.isDrawable;
        framebufferOnly = d.framebufferOnly;
        rotation = d.rotation;
        forceIndex = d.forceResourceIndex;
        protection = d.protectionOptions;
        if (rotation && !(allowTurn && surface && framebufferOnly && !drawable &&
            (rotation == 1 || rotation == 3 || rotation == 4) &&
            descriptor.storageMode == MTLStorageModeShared && descriptor.cpuCacheMode == MTLCPUCacheModeDefaultCache &&
            descriptor.hazardTrackingMode != MTLHazardTrackingModeUntracked &&
            descriptor.pixelFormat == MTLPixelFormatBGRA8Unorm &&
            (descriptor.usage == MTLTextureUsageRenderTarget ||
             descriptor.usage == (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead)))) return "rotation";
        if (forceIndex) return "force-index";
        if (protection) return "protection";
        if (rotation || !framebufferOnly || (drawable && descriptor.usage == MTLTextureUsageRenderTarget)) return nullptr;
        // QuartzCore's display framebuffer is an IOSurface, not a CAMetalDrawable.
        return surface && descriptor.storageMode == MTLStorageModeShared &&
            descriptor.usage == (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead) &&
            (descriptor.pixelFormat == MTLPixelFormatRGBA16Float ||
             descriptor.pixelFormat == MTLPixelFormatBGRA8Unorm ||
             descriptor.pixelFormat == MTLPixelFormatBGR10A2Unorm) ? nullptr : "framebuffer-only";
    }

    bool read(MTLTextureDescriptor *descriptor, bool surface = false)
    {
        return !error(descriptor,surface);
    }
};
} // namespace xmetal::driver
