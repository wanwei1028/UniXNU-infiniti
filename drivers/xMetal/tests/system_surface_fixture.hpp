// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import <TargetConditionals.h>
#if !TARGET_OS_OSX
#error Mac-only IOSurface fixtures
#endif
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>
#include <IOKit/IOMapTypes.h>
#import <Metal/Metal.h>

extern "C" uint32_t IOSurfaceGetCacheMode(IOSurfaceRef);

// Use only locally created IOSurfaces. No lookup, global namespace or port.
static IOSurfaceRef makeImage(size_t w, size_t h, size_t row, size_t total,
                              size_t offset = 0, uint32_t fourcc = 0x42475241,
                              bool planar = false, bool wc = false, size_t pixel = 4,
                              uint32_t cache = kIOSurfaceMapDefaultCache,
                              bool defaultElement = false) CF_RETURNS_RETAINED
{
    NSMutableDictionary *properties = [@{
        (__bridge NSString *)kIOSurfaceWidth:@(w),
        (__bridge NSString *)kIOSurfaceHeight:@(h),
        (__bridge NSString *)kIOSurfaceBytesPerElement:@(pixel),
        (__bridge NSString *)kIOSurfaceBytesPerRow:@(row),
        (__bridge NSString *)kIOSurfaceAllocSize:@(total),
        (__bridge NSString *)kIOSurfacePixelFormat:@(fourcc),
        (__bridge NSString *)kIOSurfaceOffset:@(offset),
        (__bridge NSString *)kIOSurfaceCacheMode:@(wc ? kIOSurfaceMapWriteCombineCache : cache)
    } mutableCopy];
    if (defaultElement) [properties removeObjectForKey:(__bridge NSString *)kIOSurfaceBytesPerElement];
    if (planar) properties[(__bridge NSString *)kIOSurfacePlaneInfo] = @[@{
        (__bridge NSString *)kIOSurfacePlaneWidth:@(w),
        (__bridge NSString *)kIOSurfacePlaneHeight:@(h),
        (__bridge NSString *)kIOSurfacePlaneBytesPerElement:@(pixel),
        (__bridge NSString *)kIOSurfacePlaneBytesPerRow:@(row),
        (__bridge NSString *)kIOSurfacePlaneSize:@(total)
    }];
    return IOSurfaceCreate((__bridge CFDictionaryRef)properties);
}
static MTLTextureDescriptor *targetDescriptor(NSUInteger w, NSUInteger h)
{
    auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                  width:w height:h mipmapped:NO];
    d.storageMode = MTLStorageModeShared;
    d.allowGPUOptimizedContents = NO;
    d.usage = MTLTextureUsageRenderTarget;
    return d;
}
