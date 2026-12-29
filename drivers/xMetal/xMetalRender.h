// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import "xMetalLibrary.h"
#import "xMetalSampler.h"

NS_ASSUME_NONNULL_BEGIN
@class xMetalRenderPipelineState, xMetalRenderCommandEncoder;

// Driver-local descriptors avoid casting private objects to full MTLFunction
// or MTLTexture protocol instances. Color slots have independent load and store actions.
@interface xMetalRenderPipelineDescriptor : NSObject <NSCopying>
@property(nonatomic, copy, nullable) NSString *label;
@property(nonatomic, strong, nullable) xMetalFunction *vertexFunction;
@property(nonatomic, strong, nullable) xMetalFunction *fragmentFunction;
@property(nonatomic, copy, nullable) MTLLinkedFunctions *vertexLinkedFunctions, *fragmentLinkedFunctions;
@property(nonatomic, copy, nullable) MTLVertexDescriptor *vertexDescriptor;
@property(nonatomic) MTLPixelFormat colorPixelFormat;
@property(nonatomic) MTLPixelFormat secondaryColorPixelFormat;
@property(nonatomic) MTLPixelFormat depthAttachmentPixelFormat;
@property(nonatomic) MTLPixelFormat stencilAttachmentPixelFormat;
@property(nonatomic) NSUInteger rasterSampleCount;
@end

// Local offscreen probes can fix the execution path for differential tests.
// The system Metal entry point always selects Automatic.
typedef NS_ENUM(NSUInteger, xMetalRenderMode) {
    xMetalRenderModeAutomatic, xMetalRenderModeSysmem, xMetalRenderModeGmem, xMetalRenderModeGmemCompressed
};
@interface xMetalRenderPassDescriptor : NSObject <NSCopying>
@property(nonatomic) NSUInteger imageblockSampleLength;
- (void)setColorTexture:(nullable xMetalTexture *)texture resolveTexture:(nullable xMetalTexture *)resolve
              loadAction:(MTLLoadAction)load storeAction:(MTLStoreAction)store
              clearColor:(MTLClearColor)clear atIndex:(NSUInteger)index;
@property(nonatomic, strong, nullable) xMetalTexture *colorTexture;
@property(nonatomic, strong, nullable) xMetalTexture *secondaryColorTexture;
@property(nonatomic, strong, nullable) xMetalTexture *resolveTexture;
@property(nonatomic, strong, nullable) xMetalTexture *secondaryResolveTexture;
@property(nonatomic, strong, nullable) xMetalTexture *depthTexture;
@property(nonatomic, strong, nullable) xMetalTexture *stencilTexture;
@property(nonatomic) MTLLoadAction depthLoadAction, stencilLoadAction;
@property(nonatomic) MTLStoreAction depthStoreAction, stencilStoreAction;
@property(nonatomic) double clearDepth;
@property(nonatomic) uint32_t clearStencil;
@property(nonatomic) BOOL supportColorAttachmentMapping;
@property(nonatomic) MTLLoadAction loadAction;
@property(nonatomic) MTLStoreAction storeAction;
@property(nonatomic) MTLClearColor clearColor;
@property(nonatomic) MTLLoadAction secondaryLoadAction;
@property(nonatomic) MTLStoreAction secondaryStoreAction;
@property(nonatomic) MTLClearColor secondaryClearColor;
@property(nonatomic) xMetalRenderMode executionMode;
#if XMETAL_ESTIMATED_FRAGMENTS
// Automatic only. Sum estimated covered fragments over all draws, not color targets. Zero means unknown.
@property(nonatomic) uint64_t estimatedFragments;
#endif
// Empty by default. A probe using a partial area must request GMEM.
@property(nonatomic) MTLRegion renderArea;
@end

__attribute__((objc_subclassing_restricted))
@interface xMetalDepthStencilState : NSObject
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@property(nonatomic, readonly) xMetalDevice *device;
@property(nonatomic, copy, readonly, nullable) NSString *label;
@end

@interface xMetalDevice (NativeRender)
- (nullable xMetalDepthStencilState *)newDepthStencilStateWithDescriptor:(MTLDepthStencilDescriptor *)descriptor;
// Accept an actual MTLRenderPipelineDescriptor or the local descriptor.
// The SDK form requires two same-device MTLFunction objects. A partial
// implementation is never treated as a conforming SDK resource.
- (nullable xMetalRenderPipelineState *)newRenderPipelineStateWithDescriptor:(NSObject<NSCopying> *)desc
                                                                   error:(NSError *_Nullable *_Nullable)error;
// Supply the SDK's fixed state and the native functions separately. Leave
// vertexFunction and fragmentFunction on the SDK descriptor unset.
- (nullable xMetalRenderPipelineState *)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)descriptor
                                                              vertexFunction:(xMetalFunction *)vertex
                                                            fragmentFunction:(xMetalFunction *)fragment
                                                                       error:(NSError *_Nullable *_Nullable)error;
@end

// The completion receives a native state or an error exactly once.
typedef void (^xMetalRenderCompletion)(xMetalRenderPipelineState *_Nullable, NSError *_Nullable);
typedef void (^xMetalRenderReflectionCompletion)(xMetalRenderPipelineState *_Nullable,
    MTLRenderPipelineReflection *_Nullable, NSError *_Nullable);
@interface xMetalDevice (RenderPipelineFactories)
- (nullable xMetalRenderPipelineState *)newRenderPipelineStateWithDescriptor:(NSObject<NSCopying> *)descriptor
    options:(MTLPipelineOption)options reflection:(MTLAutoreleasedRenderPipelineReflection *_Nullable)reflection
    error:(NSError *_Nullable *_Nullable)error;
- (void)newRenderPipelineStateWithDescriptor:(NSObject<NSCopying> *)descriptor
    completionHandler:(xMetalRenderCompletion)completion;
- (void)newRenderPipelineStateWithDescriptor:(NSObject<NSCopying> *)descriptor
    options:(MTLPipelineOption)options completionHandler:(xMetalRenderReflectionCompletion)completion;
@end

@interface xMetalRenderPipelineState : NSObject
- (nullable instancetype)initWithMesh:(MTLMeshRenderPipelineDescriptor *)descriptor
                                device:(xMetalDevice *)device error:(NSError *_Nullable *_Nullable)error;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@property(nonatomic, readonly) xMetalDevice *device;
@property(nonatomic, readonly) NSUInteger allocatedSize;
@property(nonatomic, copy, readonly, nullable) NSString *label;
@property(nonatomic, readonly) MTLPixelFormat colorPixelFormat;
@property(nonatomic, readonly) MTLPixelFormat secondaryColorPixelFormat;
@property(nonatomic, readonly) MTLPixelFormat depthAttachmentPixelFormat;
@property(nonatomic, readonly) MTLPixelFormat stencilAttachmentPixelFormat;
@property(nonatomic, readonly) NSUInteger rasterSampleCount;
@end

@interface xMetalCommandBuffer (NativeRender)
// Accept an actual MTLRenderPassDescriptor or the local descriptor.
// Populated SDK color attachments must be same-device MTLTexture objects.
- (nullable xMetalRenderCommandEncoder *)renderCommandEncoderWithDescriptor:(NSObject<NSCopying> *)pass;
- (nullable id<MTLParallelRenderCommandEncoder>)parallelRenderCommandEncoderWithDescriptor:(NSObject<NSCopying> *)pass;
// Set each used color attachment to load/store. Texture slots on the SDK
// descriptor must be empty. An explicit extent must match the native target.
- (nullable xMetalRenderCommandEncoder *)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)descriptor
                                                               colorTexture:(xMetalTexture *)texture;
- (nullable xMetalRenderCommandEncoder *)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)descriptor
                                                               colorTexture:(xMetalTexture *)texture
                                                           secondaryTexture:(nullable xMetalTexture *)secondary;
@end

// Triangles or a triangle strip with optional per-draw clipping.
// Integer-coordinate fragment reads use separate Metal texture and buffer slots.
// A rejected operation invalidates the whole recording.
@interface xMetalRenderCommandEncoder : NSObject
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@property(nonatomic, readonly) xMetalDevice *device;
@property(atomic, copy, nullable) NSString *label;
- (void)setRenderPipelineState:(xMetalRenderPipelineState *)state;
- (void)setViewport:(MTLViewport)viewport;
- (void)setViewports:(const MTLViewport *)viewports count:(NSUInteger)count;
- (void)setScissorRect:(MTLScissorRect)rect;
- (void)setScissorRects:(const MTLScissorRect *)rects count:(NSUInteger)count;
- (void)setFrontFacingWinding:(MTLWinding)winding;
- (void)setCullMode:(MTLCullMode)mode;
- (void)setTriangleFillMode:(MTLTriangleFillMode)mode;
- (void)setDepthClipMode:(MTLDepthClipMode)mode;
- (void)setDepthBias:(float)bias slopeScale:(float)slope clamp:(float)limit;
- (void)setDepthTestMinBound:(float)minimum maxBound:(float)maximum;
- (void)setColorAttachmentMap:(nullable MTLLogicalToPhysicalColorAttachmentMap *)mapping;
- (void)setBlendColorRed:(float)red green:(float)green blue:(float)blue alpha:(float)alpha;
- (void)setDepthStencilState:(nullable xMetalDepthStencilState *)state;
- (void)setStencilReferenceValue:(uint32_t)reference;
- (void)setStencilFrontReferenceValue:(uint32_t)front backReferenceValue:(uint32_t)back;
- (void)setColorStoreAction:(MTLStoreAction)action atIndex:(NSUInteger)index;
- (void)setDepthStoreAction:(MTLStoreAction)action;
- (void)setStencilStoreAction:(MTLStoreAction)action;
- (void)setVertexBuffer:(nullable xMetalBuffer *)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index;
- (void)setVertexBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index;
- (void)setVertexBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index;
- (void)setVertexBuffer:(nullable xMetalBuffer *)buffer offset:(NSUInteger)offset attributeStride:(NSUInteger)stride atIndex:(NSUInteger)index;
- (void)setVertexBuffers:(const id<MTLBuffer> __unsafe_unretained _Nullable * _Nonnull)buffers offsets:(const NSUInteger *)offsets
        attributeStrides:(const NSUInteger *)strides withRange:(NSRange)range;
- (void)setVertexBufferOffset:(NSUInteger)offset attributeStride:(NSUInteger)stride atIndex:(NSUInteger)index;
- (void)setVertexBytes:(const void *)bytes length:(NSUInteger)length attributeStride:(NSUInteger)stride atIndex:(NSUInteger)index;
- (void)setFragmentSamplerState:(nullable xMetalSamplerState *)sampler atIndex:(NSUInteger)index;
- (void)setFragmentSamplerState:(nullable xMetalSamplerState *)sampler lodMinClamp:(float)low
                     lodMaxClamp:(float)high atIndex:(NSUInteger)index;
- (void)setFragmentSamplerStates:(const id<MTLSamplerState> __unsafe_unretained _Nullable * _Nonnull)samplers
                     lodMinClamps:(const float *)low lodMaxClamps:(const float *)high withRange:(NSRange)range;
- (void)useResource:(id<MTLResource>)resource usage:(MTLResourceUsage)usage;
- (void)useResource:(id<MTLResource>)resource usage:(MTLResourceUsage)usage stages:(MTLRenderStages)stages;
- (void)useResources:(const id<MTLResource> __unsafe_unretained _Nonnull * _Nonnull)resources count:(NSUInteger)count usage:(MTLResourceUsage)usage;
- (void)useResources:(const id<MTLResource> __unsafe_unretained _Nonnull * _Nonnull)resources count:(NSUInteger)count
               usage:(MTLResourceUsage)usage stages:(MTLRenderStages)stages;
- (void)useHeap:(id<MTLHeap>)heap;
- (void)useHeap:(id<MTLHeap>)heap stages:(MTLRenderStages)stages;
- (void)useHeaps:(const id<MTLHeap> __unsafe_unretained _Nonnull * _Nonnull)heaps count:(NSUInteger)count;
- (void)useHeaps:(const id<MTLHeap> __unsafe_unretained _Nonnull * _Nonnull)heaps count:(NSUInteger)count stages:(MTLRenderStages)stages;
- (void)setFragmentTexture:(nullable xMetalTexture *)texture atIndex:(NSUInteger)index;
- (void)setFragmentBuffer:(nullable xMetalBuffer *)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index;
- (void)setFragmentBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index;
- (void)setFragmentBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index;
- (void)drawPrimitives:(MTLPrimitiveType)type vertexStart:(NSUInteger)first vertexCount:(NSUInteger)count;
- (void)drawPrimitives:(MTLPrimitiveType)type vertexStart:(NSUInteger)first vertexCount:(NSUInteger)count
          instanceCount:(NSUInteger)instances;
- (void)drawPrimitives:(MTLPrimitiveType)type vertexStart:(NSUInteger)first vertexCount:(NSUInteger)count
          instanceCount:(NSUInteger)instances baseInstance:(NSUInteger)base;
- (void)drawIndexedPrimitives:(MTLPrimitiveType)type indexCount:(NSUInteger)count indexType:(MTLIndexType)format
                  indexBuffer:(xMetalBuffer *)buffer indexBufferOffset:(NSUInteger)offset;
- (void)drawIndexedPrimitives:(MTLPrimitiveType)type indexCount:(NSUInteger)count indexType:(MTLIndexType)format
                  indexBuffer:(xMetalBuffer *)buffer indexBufferOffset:(NSUInteger)offset instanceCount:(NSUInteger)instances;
- (void)drawIndexedPrimitives:(MTLPrimitiveType)type indexCount:(NSUInteger)count indexType:(MTLIndexType)format
                  indexBuffer:(xMetalBuffer *)buffer indexBufferOffset:(NSUInteger)offset instanceCount:(NSUInteger)instances
                   baseVertex:(NSInteger)vertex baseInstance:(NSUInteger)base;
- (void)updateFence:(xMetalFence *)fence afterStages:(MTLRenderStages)stages;
- (void)waitForFence:(xMetalFence *)fence beforeStages:(MTLRenderStages)stages;
- (void)endEncoding;
@end
NS_ASSUME_NONNULL_END
