// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import "xMetalLibrary.h"
#import "xMetalSampler.h"

NS_ASSUME_NONNULL_BEGIN
@class xMetalTilePipelineState, xMetalTileCommandEncoder;

typedef void (^xMetalTileCompletion)(xMetalTilePipelineState *_Nullable,
    MTLRenderPipelineReflection *_Nullable, NSError *_Nullable);
@interface xMetalDevice (TileRender)
- (nullable xMetalTilePipelineState *)newRenderPipelineStateWithTileDescriptor:(MTLTileRenderPipelineDescriptor *)descriptor
    options:(MTLPipelineOption)options reflection:(MTLAutoreleasedRenderPipelineReflection *_Nullable)reflection
    error:(NSError *_Nullable *_Nullable)error;
- (void)newRenderPipelineStateWithTileDescriptor:(MTLTileRenderPipelineDescriptor *)descriptor
    options:(MTLPipelineOption)options completionHandler:(xMetalTileCompletion)completion;
- (nullable xMetalTilePipelineState *)newRenderPipelineStateWithTileDescriptor:(MTLTileRenderPipelineDescriptor *)descriptor
                                                                  tileFunction:(xMetalFunction *)function
                                                                         error:(NSError *_Nullable *_Nullable)error;
@end

@interface xMetalTilePipelineState : NSObject
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@property(nonatomic, readonly) xMetalDevice *device;
@property(nonatomic, readonly) MTLPixelFormat colorPixelFormat;
@property(nonatomic, copy, readonly, nullable) NSString *label;
@property(nonatomic, readonly) NSUInteger maxTotalThreadsPerThreadgroup;
@property(nonatomic, readonly) BOOL threadgroupSizeMatchesTileSize;
@end

@interface xMetalCommandBuffer (TileRender)
// A dedicated pass with one Load/Store color attachment at index zero.
// Tile size is selected by the pass and checked against the AIR program.
- (nullable xMetalTileCommandEncoder *)tileRenderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)descriptor
                                                               colorTexture:(xMetalTexture *)texture;
@end

@interface xMetalTileCommandEncoder : NSObject
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
+ (BOOL)acceptsColorTexture:(xMetalTexture *)texture device:(xMetalDevice *)device;
+ (BOOL)acceptsColorTexture:(xMetalTexture *)texture device:(xMetalDevice *)device tileSide:(NSUInteger)size;
+ (NSUInteger)tileSide;
- (nullable instancetype)initWithinRenderPass:(xMetalCommandBuffer *)owner colorTexture:(xMetalTexture *)texture
                                     tileSide:(NSUInteger)size;
@property(nonatomic, readonly) xMetalDevice *device;
@property(atomic, copy, nullable) NSString *label;
@property(nonatomic, readonly) NSUInteger tileWidth;
@property(nonatomic, readonly) NSUInteger tileHeight;
- (void)setRenderPipelineState:(xMetalTilePipelineState *)state;
- (void)setTileTexture:(nullable xMetalTexture *)texture atIndex:(NSUInteger)index;
- (void)setTileTextures:(const id<MTLTexture> _Nullable __unsafe_unretained * _Nonnull)textures withRange:(NSRange)range;
- (void)setTileSamplerState:(nullable xMetalSamplerState *)sampler atIndex:(NSUInteger)index;
- (void)setTileSamplerState:(nullable xMetalSamplerState *)sampler lodMinClamp:(float)low
                lodMaxClamp:(float)high atIndex:(NSUInteger)index;
- (void)setTileSamplerStates:(const id<MTLSamplerState> _Nullable __unsafe_unretained * _Nonnull)samplers
                  withRange:(NSRange)range;
- (void)setTileSamplerStates:(const id<MTLSamplerState> _Nullable __unsafe_unretained * _Nonnull)samplers
               lodMinClamps:(const float *)low lodMaxClamps:(const float *)high withRange:(NSRange)range;
- (void)setTileBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index;
- (void)setTileBuffer:(nullable xMetalBuffer *)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index;
- (void)setTileBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index;
- (void)setTileBuffers:(const id<MTLBuffer> _Nullable __unsafe_unretained * _Nonnull)buffers
               offsets:(const NSUInteger *)offsets withRange:(NSRange)range;
- (void)dispatchThreadsPerTile:(MTLSize)threads;
- (void)updateFence:(xMetalFence *)fence afterStages:(MTLRenderStages)stages;
- (void)waitForFence:(xMetalFence *)fence beforeStages:(MTLRenderStages)stages;
- (void)endEncoding;
@end
NS_ASSUME_NONNULL_END
