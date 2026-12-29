// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#if defined(XMETAL_DRIVER_BUNDLE)
#import "System/MetalBase.h"
#endif

NS_ASSUME_NONNULL_BEGIN
#ifdef __cplusplus
extern "C" {
#endif
uint64_t xMetalNextTraceObjectID(void);
#ifdef __cplusplus
}
#endif
@class xMetalFence, xMetalHeap, xMetalDevice, xMetalCommandQueue, xMetalCommandBuffer, xMetalBuffer, xMetalTexture, xMetalBlitCommandEncoder;

// The selectors below implement a subset of Metal's blit and command-buffer API.
// Advertise only the implemented surface. The system plugin must implement the
// remaining device contract before it can be selected by the render server.
typedef void (^xMetalCommandBufferHandler)(xMetalCommandBuffer *);

#if defined(XMETAL_DRIVER_BUNDLE)
@interface xMetalDevice : _MTLDevice
- (nullable instancetype)initWithAcceleratorPort:(mach_port_t)accelerator;
@property(nonatomic, readonly) mach_port_t acceleratorPort;
#else
@interface xMetalDevice : NSObject
+ (nullable instancetype)openWithError:(NSError *_Nullable *_Nullable)error;
#endif
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@property(nonatomic, readonly) NSUInteger maxBufferLength;
@property(nonatomic, readonly) NSUInteger maxArgumentBufferSamplerCount;
@property(nonatomic, readonly) NSUInteger maximumConcurrentCompilationTaskCount;
@property(nonatomic, readonly) uint32_t chipID;
@property(nonatomic, copy, readonly) NSString *name;
@property(nonatomic, readonly) uint64_t registryID;
@property(nonatomic, readonly) MTLArchitecture *architecture API_AVAILABLE(macos(14.0), ios(17.0));
@property(nonatomic, readonly) BOOL hasUnifiedMemory;
@property(nonatomic, readonly) MTLReadWriteTextureTier readWriteTextureSupport;
- (BOOL)supportsFamily:(MTLGPUFamily)family;
- (BOOL)supportsTextureSampleCount:(NSUInteger)count;
- (void)getDefaultSamplePositions:(MTLSamplePosition *)positions count:(NSUInteger)count;
- (nullable id<MTLEvent>)newEvent;
- (nullable id<MTLSharedEvent>)newSharedEvent;
- (nullable id<MTLSharedEvent>)newSharedEventWithHandle:(MTLSharedEventHandle *)handle;
// Unified system memory capacity. Allocation budgets are reported separately.
@property(nonatomic, readonly) NSUInteger sharedMemorySize;
@property(nonatomic, readonly) NSUInteger dedicatedMemorySize;
@property(nonatomic, readonly) BOOL supportPriorityBand;
- (BOOL)supportsSampleCount:(NSUInteger)count;
- (BOOL)supportsVertexAmplificationCount:(NSUInteger)count;
// Driver capabilities. These queries do not depend on a platform GPU profile.
@property(nonatomic, readonly, getter=areProgrammableSamplePositionsSupported) BOOL programmableSamplePositionsSupported;
@property(nonatomic, readonly, getter=areRasterOrderGroupsSupported) BOOL rasterOrderGroupsSupported;
@property(nonatomic, readonly) BOOL supports32BitMSAA;
@property(nonatomic, readonly) BOOL supports32BitFloatFiltering;
@property(nonatomic, readonly) BOOL supportsQueryTextureLOD;
@property(nonatomic, readonly) BOOL supportsPullModelInterpolation;
@property(nonatomic, readonly) BOOL supportsShaderBarycentricCoordinates;
@property(nonatomic, readonly) BOOL supportsPlacementSparse API_AVAILABLE(macos(26.4), ios(26.4));
@property(nonatomic, readonly) BOOL supportsDynamicLibraries;
@property(nonatomic, readonly) BOOL supportsRenderDynamicLibraries;
@property(nonatomic, readonly) BOOL supportsFunctionPointers;
@property(nonatomic, readonly) BOOL supportsFunctionPointersFromRender;
@property(nonatomic, readonly) BOOL supportsRaytracing;
@property(nonatomic, readonly) BOOL supportsRaytracingFromRender;
@property(nonatomic, readonly) BOOL supportsPrimitiveMotionBlur;
@property(nonatomic, readonly, nullable) NSArray<id<MTLCounterSet>> *counterSets;
- (BOOL)supportsCounterSampling:(MTLCounterSamplingPoint)point;
// Linear 2D views only. Unsupported formats raise NSInvalidArgumentException.
- (NSUInteger)minimumLinearTextureAlignmentForPixelFormat:(MTLPixelFormat)format;
- (NSUInteger)minimumTextureBufferAlignmentForPixelFormat:(MTLPixelFormat)format;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
// Metal 4 placement mappings support blits on private heaps. No shader-side sparse access.
@property(nonatomic,readonly) NSUInteger sparseTileSizeInBytes;
- (NSUInteger)sparseTileSizeInBytesForSparsePageSize:(MTLSparsePageSize)page;
- (MTLSize)sparseTileSizeWithTextureType:(MTLTextureType)type pixelFormat:(MTLPixelFormat)format
                             sampleCount:(NSUInteger)samples;
- (MTLSize)sparseTileSizeWithTextureType:(MTLTextureType)type pixelFormat:(MTLPixelFormat)format
                             sampleCount:(NSUInteger)samples sparsePageSize:(MTLSparsePageSize)page;
- (void)convertSparsePixelRegions:(const MTLRegion *)pixels toTileRegions:(MTLRegion *)tiles
                     withTileSize:(MTLSize)tile alignmentMode:(MTLSparseTextureRegionAlignmentMode)mode
                       numRegions:(NSUInteger)count;
- (void)convertSparseTileRegions:(const MTLRegion *)tiles toPixelRegions:(MTLRegion *)pixels
                    withTileSize:(MTLSize)tile numRegions:(NSUInteger)count;
#endif
// Includes shared heaps once, page padding and live internal staging.
@property(nonatomic, readonly) NSUInteger currentAllocatedSize;
@property(nonatomic, readonly) uint64_t recommendedMaxWorkingSetSize;
- (nullable xMetalBuffer *)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options;
- (nullable xMetalBuffer *)newBufferWithBytes:(const void *)bytes length:(NSUInteger)length
                                 options:(MTLResourceOptions)options;
// One independent, linear, shared BO, 2D, one level and one sample.
// RGBA8Unorm or BGRA8Unorm, plus RGBA32Float for compute. Render targets
// and explicit shader usages can be combined on 8-bit formats. Both
// reserve padded rows and full storage layers.
// Blit-only textures with Unknown usage retain their original packed layout.
- (nullable xMetalTexture *)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor;
// The default is 64. A slot remains occupied through completion handlers.
- (nullable xMetalCommandQueue *)newCommandQueue;
- (nullable xMetalCommandQueue *)newCommandQueueWithMaxCommandBufferCount:(NSUInteger)count;
- (nullable xMetalCommandQueue *)newCommandQueueWithDescriptor:(MTLCommandQueueDescriptor *)descriptor
    API_AVAILABLE(macos(15.0), ios(18.0));
@end

#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
@interface xMetalDevice (ArgumentBuffers)
- (nullable id<MTLArgumentEncoder>)newArgumentEncoderWithArguments:(NSArray<MTLArgumentDescriptor *> *)arguments;
- (nullable id<MTLArgumentEncoder>)newArgumentEncoderWithBufferBinding:(id<MTLBufferBinding>)binding;
@end

@interface xMetalDevice (FileIO)
- (nullable id<MTLIOCommandQueue>)newIOCommandQueueWithDescriptor:(MTLIOCommandQueueDescriptor *)descriptor
                                                          error:(NSError **)error;
- (nullable id<MTLIOFileHandle>)newIOFileHandleWithURL:(NSURL *)url error:(NSError **)error;
- (nullable id<MTLIOFileHandle>)newIOFileHandleWithURL:(NSURL *)url compressionMethod:(MTLIOCompressionMethod)method
                                                error:(NSError **)error;
- (nullable id<MTLIOFileHandle>)newIOHandleWithURL:(NSURL *)url error:(NSError **)error;
- (nullable id<MTLIOFileHandle>)newIOHandleWithURL:(NSURL *)url compressionMethod:(MTLIOCompressionMethod)method
                                            error:(NSError **)error;
@end

// Shared heaps keep pages pinned through the last GPU use.
@interface xMetalDevice (SharedHeaps)
- (MTLSizeAndAlign)heapBufferSizeAndAlignWithLength:(NSUInteger)length options:(MTLResourceOptions)options;
- (MTLSizeAndAlign)heapTextureSizeAndAlignWithDescriptor:(MTLTextureDescriptor *)descriptor;
- (nullable xMetalHeap *)newHeapWithDescriptor:(MTLHeapDescriptor *)descriptor;
@end
#endif

#if defined(XMETAL_DRIVER_BUNDLE)
@interface xMetalHeap : _MTLObjectWithLabel
#else
@interface xMetalHeap : NSObject
#endif
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@property(nonatomic, readonly) xMetalDevice *device;
#if !defined(XMETAL_DRIVER_BUNDLE)
@property(atomic, copy, nullable) NSString *label;
#endif
@property(nonatomic, readonly) MTLHeapType type;
@property(nonatomic, readonly) MTLStorageMode storageMode;
@property(nonatomic, readonly) MTLCPUCacheMode cpuCacheMode;
@property(nonatomic, readonly) MTLHazardTrackingMode hazardTrackingMode;
@property(nonatomic, readonly) MTLResourceOptions resourceOptions;
@property(nonatomic, readonly) NSUInteger size, usedSize, currentAllocatedSize, allocatedSize;
- (NSUInteger)maxAvailableSizeWithAlignment:(NSUInteger)alignment;
- (nullable xMetalBuffer *)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options;
- (nullable xMetalBuffer *)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options offset:(NSUInteger)offset;
- (nullable xMetalTexture *)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor;
- (nullable xMetalTexture *)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor offset:(NSUInteger)offset;
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state;
@end

#if defined(XMETAL_DRIVER_BUNDLE)
@interface xMetalBuffer : _MTLResource
#else
@interface xMetalBuffer : NSObject
#endif
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@property(nonatomic, readonly) xMetalDevice *device;
@property(nonatomic, readonly) NSUInteger length;
@property(nonatomic, readonly) NSUInteger allocatedSize;
@property(nonatomic, readonly) MTLGPUAddress gpuAddress;
@property(nonatomic, readonly) MTLBufferSparseTier sparseBufferTier API_AVAILABLE(macos(26.0), ios(26.0));
@property(nonatomic, readonly) MTLStorageMode storageMode;
@property(nonatomic, readonly) MTLCPUCacheMode cpuCacheMode;
@property(nonatomic, readonly) MTLHazardTrackingMode hazardTrackingMode;
@property(nonatomic, readonly) MTLResourceOptions resourceOptions;
@property(nonatomic, readonly) MTLResourceOptions unfilteredResourceOptions;
@property(nonatomic, readonly) uint64_t allocationID;
@property(nonatomic, readonly) uint64_t resourceIndex;
@property(nonatomic, readonly) uint64_t uniqueIdentifier;
@property(nonatomic, readonly) uint64_t gpuHandle;
@property(nonatomic, readonly) BOOL isComplete;
@property(nonatomic, readonly) BOOL isWriteComplete;
@property(nonatomic, readonly) BOOL isPurgeable;
- (void)waitUntilComplete;
- (BOOL)doesAliasResource:(id<MTLResource>)resource;
- (BOOL)doesAliasAllResources:(const id<MTLResource> _Nonnull * _Nonnull)resources count:(NSUInteger)count;
- (BOOL)doesAliasAnyResources:(const id<MTLResource> _Nonnull * _Nonnull)resources count:(NSUInteger)count;
@property(nonatomic, readonly, nullable) xMetalHeap *heap;
@property(nonatomic, readonly) NSUInteger heapOffset;
- (BOOL)isAliasable;
#if !defined(XMETAL_DRIVER_BUNDLE)
@property(atomic, copy, nullable) NSString *label;
#endif
- (void *)contents;
// Linear 2D views support transfers and FDL-aligned fragment reads.
- (nullable xMetalTexture *)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
                                              offset:(NSUInteger)offset bytesPerRow:(NSUInteger)pitch;
- (nullable xMetalTexture *)newLinearTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
                                                    offset:(NSUInteger)offset bytesPerRow:(NSUInteger)pitch
                                             bytesPerImage:(NSUInteger)image;
@end

#if defined(XMETAL_DRIVER_BUNDLE)
@interface xMetalTexture : _MTLResource
#else
@interface xMetalTexture : NSObject
#endif
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@property(nonatomic, readonly) xMetalDevice *device;
@property(nonatomic, readonly) MTLTextureType textureType;
@property(nonatomic, readonly, nullable) xMetalBuffer *buffer;
@property(nonatomic, readonly) NSUInteger bufferOffset, bufferBytesPerRow;
@property(nonatomic, readonly) MTLPixelFormat pixelFormat;
@property(nonatomic, readonly) NSUInteger width, height, depth, mipmapLevelCount, sampleCount, arrayLength;
@property(nonatomic, readonly) MTLTextureUsage usage;
// The immediate parent is either a buffer or a texture. Native device
// textures never expose their implementation BO through rootResource.
@property(nonatomic, readonly, nullable) id rootResource;
@property(nonatomic, readonly, nullable) xMetalTexture *parentTexture;
@property(nonatomic, readonly) NSUInteger parentRelativeLevel, parentRelativeSlice;
// Contiguous 2D levels. Only read-only linear R8 and A8 buffer masks
// may select nonidentity component swizzles.
// A view retains its parent and reuses the exact native allocation.
- (nullable xMetalTexture *)newTextureViewWithPixelFormat:(MTLPixelFormat)format;
- (nullable xMetalTexture *)newTextureViewWithPixelFormat:(MTLPixelFormat)format
                                             textureType:(MTLTextureType)type
                                                  levels:(NSRange)levels slices:(NSRange)slices;
- (nullable xMetalTexture *)newTextureViewWithPixelFormat:(MTLPixelFormat)format
                                             textureType:(MTLTextureType)type
                                                  levels:(NSRange)levels slices:(NSRange)slices
                                                 swizzle:(MTLTextureSwizzleChannels)swizzle;
- (nullable xMetalTexture *)newTextureViewWithDescriptor:(MTLTextureViewDescriptor *)descriptor
    API_AVAILABLE(macos(26.0), ios(26.0));
@property(nonatomic, readonly, getter=isShareable) BOOL shareable;
@property(nonatomic, readonly, getter=isFramebufferOnly) BOOL framebufferOnly;
@property(nonatomic, readonly) BOOL isSparse, allowGPUOptimizedContents;
@property(nonatomic, readonly) NSUInteger firstMipmapInTail, tailSizeInBytes;
@property(nonatomic, readonly) MTLTextureSparseTier sparseTextureTier API_AVAILABLE(macos(26.0), ios(26.0));
@property(nonatomic, readonly) MTLTextureCompressionType compressionType;
@property(nonatomic, readonly) MTLTextureSwizzleChannels swizzle;
@property(nonatomic, readonly) float minLOD API_AVAILABLE(macos(27.0), ios(27.0));
@property(nonatomic, readonly) NSUInteger allocatedSize;
@property(nonatomic, readonly) MTLStorageMode storageMode;
@property(nonatomic, readonly) MTLCPUCacheMode cpuCacheMode;
@property(nonatomic, readonly) MTLHazardTrackingMode hazardTrackingMode;
@property(nonatomic, readonly) MTLResourceOptions resourceOptions;
@property(nonatomic, readonly) MTLResourceOptions unfilteredResourceOptions;
@property(nonatomic, readonly) uint64_t allocationID;
@property(nonatomic, readonly) uint64_t resourceIndex;
@property(nonatomic, readonly) uint64_t uniqueIdentifier;
@property(nonatomic, readonly) uint64_t gpuHandle;
@property(nonatomic, readonly) BOOL isComplete;
@property(nonatomic, readonly) BOOL isWriteComplete;
@property(nonatomic, readonly) BOOL isPurgeable;
- (void)waitUntilComplete;
- (BOOL)doesAliasResource:(id<MTLResource>)resource;
- (BOOL)doesAliasAllResources:(const id<MTLResource> _Nonnull * _Nonnull)resources count:(NSUInteger)count;
- (BOOL)doesAliasAnyResources:(const id<MTLResource> _Nonnull * _Nonnull)resources count:(NSUInteger)count;
@property(nonatomic, readonly, nullable) xMetalHeap *heap;
@property(nonatomic, readonly) NSUInteger heapOffset;
- (BOOL)isAliasable;
#if !defined(XMETAL_DRIVER_BUNDLE)
@property(atomic, copy, nullable) NSString *label;
#endif
@end

// Tracked by this device's submission and retirement queues. Waiting
// after updating the same fence in a single encoder is invalid.
#if defined(XMETAL_DRIVER_BUNDLE)
@interface xMetalFence : _MTLFence
#else
@interface xMetalFence : NSObject
#endif
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@property(nonatomic, readonly) xMetalDevice *device;
#if !defined(XMETAL_DRIVER_BUNDLE)
@property(atomic, copy, nullable) NSString *label;
#endif
@end
@interface xMetalDevice (EncoderFences)
- (nullable xMetalFence *)newFence;
@end

#if defined(XMETAL_DRIVER_BUNDLE)
@interface xMetalCommandQueue : _MTLCommandQueue
#else
@interface xMetalCommandQueue : NSObject
#endif
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@property(nonatomic, readonly) xMetalDevice *device;
#if !defined(XMETAL_DRIVER_BUNDLE)
@property(atomic, copy, nullable) NSString *label;
#endif
@property(nonatomic, readonly) uint64_t globalTraceObjectID;
@property(nonatomic, readonly, getter=isProfilingEnabled) BOOL profilingEnabled;
- (void)finish;
// Requesting another buffer from a handler on a full queue returns nil
// instead of waiting for that same handler to return.
- (nullable xMetalCommandBuffer *)commandBuffer;
// Keep every bound resource alive until completion. Expired references
// detected before staging fail the entire command buffer.
- (nullable xMetalCommandBuffer *)commandBufferWithUnretainedReferences;
- (nullable xMetalCommandBuffer *)commandBufferWithDescriptor:(MTLCommandBufferDescriptor *)descriptor;
@end

#if defined(XMETAL_DRIVER_BUNDLE)
@interface xMetalCommandBuffer : _MTLCommandBuffer
#else
@interface xMetalCommandBuffer : NSObject
#endif
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@property(nonatomic, readonly) xMetalDevice *device;
@property(nonatomic, readonly) xMetalCommandQueue *commandQueue;
@property(nonatomic, readonly) BOOL retainedReferences;
@property(nonatomic, readonly) MTLCommandBufferErrorOption errorOptions;
#if !defined(XMETAL_DRIVER_BUNDLE)
@property(atomic, copy, nullable) NSString *label;
#endif
@property(nonatomic, readonly) uint64_t globalTraceObjectID;
@property(nonatomic, readonly, getter=isProfilingEnabled) BOOL profilingEnabled;
@property(atomic, readonly) MTLCommandBufferStatus status;
@property(atomic, readonly, nullable) NSError *error;
@property(nonatomic, readonly) NSMutableDictionary *userDictionary;
// Diagnostic evidence of a driver submission. An empty command buffer has no fence.
@property(atomic, readonly) uint64_t submittedFence;
- (xMetalBlitCommandEncoder *)blitCommandEncoder;
// The current A840 path has no counter sampling attachments.
- (nullable xMetalBlitCommandEncoder *)blitCommandEncoderWithDescriptor:(MTLBlitPassDescriptor *)descriptor;
// Until display can import a GPU fence, forward presentation only once the
// queue confirms retirement. A request is not an on-panel acknowledgement.
- (void)presentDrawable:(id<MTLDrawable>)drawable;
- (void)presentDrawable:(id<MTLDrawable>)drawable atTime:(CFTimeInterval)time;
- (void)presentDrawable:(id<MTLDrawable>)drawable afterMinimumDuration:(CFTimeInterval)duration;
- (void)addScheduledHandler:(xMetalCommandBufferHandler)handler;
- (void)addCompletedHandler:(xMetalCommandBufferHandler)handler;
- (void)enqueue;
- (void)commit;
- (void)waitUntilScheduled;
- (void)waitUntilCompleted;
@end

#if defined(XMETAL_DRIVER_BUNDLE)
@interface xMetalBlitCommandEncoder : _MTLCommandEncoder
#else
@interface xMetalBlitCommandEncoder : NSObject
#endif
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@property(nonatomic, readonly) xMetalDevice *device;
#if !defined(XMETAL_DRIVER_BUNDLE)
@property(atomic, copy, nullable) NSString *label;
#endif
@property(nonatomic, readonly) uint64_t globalTraceObjectID;
- (NSUInteger)getType;
- (uint64_t)getDriverUniqueID;
- (nullable id<MTLCommandBuffer>)commandBuffer;
- (void)barrierAfterQueueStages:(MTLStages)after beforeStages:(MTLStages)before API_AVAILABLE(macos(26.0), ios(26.0));
- (void)optimizeContentsForCPUAccess:(xMetalTexture *)texture;
- (void)optimizeContentsForCPUAccess:(xMetalTexture *)texture slice:(NSUInteger)slice level:(NSUInteger)level;
- (void)optimizeContentsForGPUAccess:(xMetalTexture *)texture;
- (void)optimizeContentsForGPUAccess:(xMetalTexture *)texture slice:(NSUInteger)slice level:(NSUInteger)level;
- (void)copyFromBuffer:(xMetalBuffer *)src sourceOffset:(NSUInteger)srcOffset
              toBuffer:(xMetalBuffer *)dst destinationOffset:(NSUInteger)dstOffset size:(NSUInteger)size;
// Pixel coordinates, byte offsets and strides. 2D transfers use depth 1,
// z, slice, level and bytesPerImage all zero. No format conversion.
- (void)copyFromBuffer:(xMetalBuffer *)src sourceOffset:(NSUInteger)offset
     sourceBytesPerRow:(NSUInteger)stride sourceBytesPerImage:(NSUInteger)imageBytes
            sourceSize:(MTLSize)size toTexture:(xMetalTexture *)dst
      destinationSlice:(NSUInteger)slice destinationLevel:(NSUInteger)level
     destinationOrigin:(MTLOrigin)origin;
- (void)copyFromTexture:(xMetalTexture *)src sourceSlice:(NSUInteger)slice
            sourceLevel:(NSUInteger)level sourceOrigin:(MTLOrigin)origin sourceSize:(MTLSize)size
               toBuffer:(xMetalBuffer *)dst destinationOffset:(NSUInteger)offset
 destinationBytesPerRow:(NSUInteger)stride destinationBytesPerImage:(NSUInteger)imageBytes;
// Explicit options accept MTLBlitOptionNone. Copying between two distinct
// textures preserves raw texels, regardless of their individual row pitches.
- (void)copyFromBuffer:(xMetalBuffer *)src sourceOffset:(NSUInteger)offset
     sourceBytesPerRow:(NSUInteger)stride sourceBytesPerImage:(NSUInteger)imageBytes
            sourceSize:(MTLSize)size toTexture:(xMetalTexture *)dst
      destinationSlice:(NSUInteger)slice destinationLevel:(NSUInteger)level
     destinationOrigin:(MTLOrigin)origin options:(MTLBlitOption)options;
- (void)copyFromTexture:(xMetalTexture *)src sourceSlice:(NSUInteger)slice
            sourceLevel:(NSUInteger)level sourceOrigin:(MTLOrigin)origin sourceSize:(MTLSize)size
               toBuffer:(xMetalBuffer *)dst destinationOffset:(NSUInteger)offset
 destinationBytesPerRow:(NSUInteger)stride destinationBytesPerImage:(NSUInteger)imageBytes options:(MTLBlitOption)options;
- (void)copyFromTexture:(xMetalTexture *)src sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl
           sourceOrigin:(MTLOrigin)so sourceSize:(MTLSize)size toTexture:(xMetalTexture *)dst
       destinationSlice:(NSUInteger)ds destinationLevel:(NSUInteger)dl destinationOrigin:(MTLOrigin)target;
- (void)copyFromTexture:(xMetalTexture *)src sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl
              toTexture:(xMetalTexture *)dst destinationSlice:(NSUInteger)ds destinationLevel:(NSUInteger)dl
             sliceCount:(NSUInteger)slices levelCount:(NSUInteger)levels;
- (void)copyFromTexture:(xMetalTexture *)src toTexture:(xMetalTexture *)dst;
- (void)generateMipmapsForTexture:(xMetalTexture *)texture;
// A840 currently supports nonempty four-byte-aligned ranges only. Unsupported
// byte ranges fail the whole command buffer without writing adjacent bytes.
- (void)fillBuffer:(xMetalBuffer *)buffer range:(NSRange)range value:(uint8_t)value;
- (void)updateFence:(xMetalFence *)fence;
- (void)waitForFence:(xMetalFence *)fence;
- (void)endEncoding;
@end
NS_ASSUME_NONNULL_END

#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
#import "xMetalTensor.h"
#endif
