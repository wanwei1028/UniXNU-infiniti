// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import "xMetal.h"
#import <IOSurface/IOSurfaceRef.h>

NS_ASSUME_NONNULL_BEGIN

#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
// Layout operations accept independent, caller-owned, live CPU spans.
// No retained storage. Finish these operations before granting a no-copy
// lease. Offsets are bytes, regions are pixels, strides are block rows.
typedef struct { uint64_t words[2]; } xMetalLayoutWatermark;
@protocol xMetalTextureLayout <NSObject>
@property(nonatomic, readonly) NSUInteger size;
@property(nonatomic, readonly) NSUInteger alignment;
@property(nonatomic, readonly) MTLSize copyGranularity;
@property(nonatomic, readonly) xMetalLayoutWatermark watermark;
- (void)initializeTextureMemory:(void *)memory;
- (void)finalizeTextureMemory:(void *)memory;
- (void)copyFromLinearBytes:(const void *)bytes linearOffset:(NSUInteger)offset
          linearBytesPerRow:(NSUInteger)row linearBytesPerImage:(NSUInteger)image
            toTextureMemory:(void *)memory textureSlice:(NSUInteger)slice
               textureLevel:(NSUInteger)level textureRegion:(MTLRegion)region;
- (void)copyFromTextureMemory:(const void *)memory textureSlice:(NSUInteger)slice
                 textureLevel:(NSUInteger)level textureRegion:(MTLRegion)region
                toLinearBytes:(void *)bytes linearOffset:(NSUInteger)offset
            linearBytesPerRow:(NSUInteger)row linearBytesPerImage:(NSUInteger)image;
@end
#endif

@interface xMetalDevice (IOSurfaceStorage)
// One caller-owned shared span. Keep it mapped and do not resize or hand
// it off until all uses finish. Writable linear render views must cover
// the whole buffer, including full rows, and have a writable live lease.
// Synchronize CPU access with command completion.
// Failure leaves ownership with the caller. On success a supplied block
// runs once after verified release. An ambiguous GPU fault or pin release
// can quarantine the allocation and its block until process exit.
- (nullable xMetalBuffer *)newBufferWithBytesNoCopy:(void *)pointer length:(NSUInteger)length
                                           options:(MTLResourceOptions)options
                                       deallocator:(void (^ NS_SWIFT_SENDABLE _Nullable)(void *, NSUInteger))deallocator;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
// Sample-only, single-slice/level ASTC LDR or sRGB in plain block rows.
// FDL padding, when needed, is private to the staged GPU allocation.
- (nullable id<xMetalTextureLayout>)newTextureLayoutWithDescriptor:(MTLTextureDescriptor *)descriptor
                                            isHeapOrBufferBacked:(BOOL)backed;
- (nullable xMetalTexture *)newTextureWithBytesNoCopy:(void *)pointer length:(NSUInteger)length
                                          descriptor:(MTLTextureDescriptor *)descriptor
                                         deallocator:(void (^ NS_SWIFT_SENDABLE _Nullable)(void *, NSUInteger))deallocator;
#endif
// Direct shared-buffer view over the complete allocation, including row
// padding. Same surface layout and exclusion rules as the texture below.
// Only coherent imports are allowed. The caller must serialize CPU access
// with producers, GPU work and display users and honor IOSurface locking.
- (nullable xMetalBuffer *)newBufferWithIOSurface:(IOSurfaceRef)surface;
// Tracked, shader-read-only 420f/v and 444f/v plane views stage the selected
// R8Unorm Y or RG8Unorm CbCr plane at its exact extent. For combined plane 0
// sampling, formats 500 (4:2:0) and 503 (4:4:4) stage converted RGBA16Float.
// Nonplanar BGRA/RGBA (linear or sRGB), l10r (BGR10A2Unorm), RGhA (RGBA16Float).
// Four-row alignment, pitch aligned to 16 pixels and a whole-page allocation.
// Tightly packed RGhA also accepts a 64-byte pitch alignment and final page padding.
// Cached RGhA render/read surfaces and cached BGRA8Unorm RT|ShaderRead surfaces
// (when unaligned or without coherent RW import) use a padded BO with fence-bound row copies.
// Default CPU cache requires a coherent import unless staged as above. The render server may
// use WriteCombined (including RT|ShaderRead and ShaderRead for BGRA/BGR10A2/RGhA) for a surface
// whose entire mapping the kernel verifies as write-combined. Neither mode retries the other.
// The caller must serialize other CPU, GPU, pool and display users, including
// other processes. Keep the surface nonvolatile and its mapping intact.
// Wait for successful command completion before handing off its contents.
// A failed wait or uncertain release can keep the surface reserved until exit.
- (nullable xMetalTexture *)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
                                           iosurface:(IOSurfaceRef)iosurface
                                               plane:(NSUInteger)plane;
// Only slice 0. Non-planar surfaces also require plane 0.
// Check both indices before importing or retaining the surface.
- (nullable xMetalTexture *)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
                                           iosurface:(IOSurfaceRef)iosurface
                                               plane:(NSUInteger)plane slice:(NSUInteger)slice;
@end

@interface xMetalTexture (IOSurfaceStorage)
// Borrowed for the lifetime of the texture. Ordinary textures return null.
@property(nonatomic, readonly, nullable) IOSurfaceRef iosurface;
@property(nonatomic, readonly) NSUInteger iosurfacePlane;
@end

// These immediate transfers work on owned 2D textures, linear 2D views
// and coherent writable imports. Video planes allow reads only. The entire backing
// allocation is excluded as a caller buffer. Write-combined imports are
// always excluded, even when the texture is a regular render target.
// Synchronize all producers, consumers and pool users before the call.
// The caller must provide disjoint live memory through the last visible byte
// of the last row. Only slice/level 0, depth 1 and bytesPerImage 0 are valid.
@interface xMetalTexture (SharedAccess)
- (void)getBytes:(void *)bytes bytesPerRow:(NSUInteger)row fromRegion:(MTLRegion)region
     mipmapLevel:(NSUInteger)level;
- (void)getBytes:(void *)bytes bytesPerRow:(NSUInteger)row bytesPerImage:(NSUInteger)image
      fromRegion:(MTLRegion)region mipmapLevel:(NSUInteger)level slice:(NSUInteger)slice;
- (void)replaceRegion:(MTLRegion)region mipmapLevel:(NSUInteger)level
            withBytes:(const void *)bytes bytesPerRow:(NSUInteger)row;
- (void)replaceRegion:(MTLRegion)region mipmapLevel:(NSUInteger)level slice:(NSUInteger)slice
            withBytes:(const void *)bytes bytesPerRow:(NSUInteger)row bytesPerImage:(NSUInteger)image;
@end

NS_ASSUME_NONNULL_END
