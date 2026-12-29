// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import "xMetal.h"
#import <dispatch/dispatch.h>

NS_ASSUME_NONNULL_BEGIN
@class xMetalLibrary, xMetalFunction, xMetalComputePipelineState, xMetalComputeCommandEncoder, xMetalSamplerState;

// Link the xMetal compiler variant to use these selectors. The public
// types describe only the implemented subset of Metal 4.
@interface xMetalDevice (NativeLibrary)
// Per-axis limits of the compiled direct-dispatch profiles. Each pipeline
// further restricts its shape and total thread count.
@property(nonatomic, readonly) MTLSize maxThreadsPerThreadgroup;
@property(nonatomic, readonly) NSUInteger maxTotalComputeThreadsPerThreadgroup;
@property(nonatomic, readonly) NSUInteger maxThreadgroupMemoryLength;
- (nullable xMetalLibrary *)newLibraryWithData:(dispatch_data_t)data error:(NSError *_Nullable *_Nullable)error;
- (nullable xMetalComputePipelineState *)newComputePipelineStateWithFunction:(xMetalFunction *)function
                                                                   error:(NSError *_Nullable *_Nullable)error;
@end

// The completion receives a native state or an error exactly once.
typedef void (^xMetalComputeCompletion)(xMetalComputePipelineState *_Nullable, NSError *_Nullable);
typedef void (^xMetalComputeReflectionCompletion)(xMetalComputePipelineState *_Nullable,
    MTLComputePipelineReflection *_Nullable, NSError *_Nullable);
@interface xMetalDevice (ComputePipelineFactories)
- (nullable xMetalComputePipelineState *)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)descriptor
    error:(NSError *_Nullable *_Nullable)error;
- (nullable xMetalComputePipelineState *)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)descriptor
    options:(MTLPipelineOption)options reflection:(MTLAutoreleasedComputePipelineReflection *_Nullable)reflection
    error:(NSError *_Nullable *_Nullable)error;
- (void)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)descriptor
    options:(MTLPipelineOption)options completionHandler:(xMetalComputeReflectionCompletion)completion;
- (nullable xMetalComputePipelineState *)newComputePipelineStateWithFunction:(xMetalFunction *)function
    options:(MTLPipelineOption)options reflection:(MTLAutoreleasedComputePipelineReflection *_Nullable)reflection
    error:(NSError *_Nullable *_Nullable)error;
- (void)newComputePipelineStateWithFunction:(xMetalFunction *)function
    completionHandler:(xMetalComputeCompletion)completion;
- (void)newComputePipelineStateWithFunction:(xMetalFunction *)function
    options:(MTLPipelineOption)options completionHandler:(xMetalComputeReflectionCompletion)completion;
@end

// Accepts Bool, Char, Long, ULong, UChar, UChar2, UChar4, Short, Short2
// and scalar or 2–4 lane UShort, Half, Float, Int and UInt.
// Unsupported setters invalidate the values until reset.
@interface xMetalFunctionConstantValues : MTLFunctionConstantValues
@end

@interface xMetalLibrary : NSObject
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@property(nonatomic, readonly) xMetalDevice *device;
@property(atomic, copy, nullable) NSString *label;
@property(nonatomic, copy, readonly) NSArray<NSString *> *functionNames;
@property(nonatomic, copy, readonly) NSArray<NSString *> *externFunctionNames;
- (nullable MTLFunctionReflection *)reflectionForFunctionWithName:(NSString *)name;
- (nullable xMetalFunction *)newFunctionWithName:(NSString *)name;
// Supports SDK constant arrays and xMetalFunctionConstantValues.
// A specialized signature does not guarantee a supported pipeline.
- (nullable xMetalFunction *)newFunctionWithName:(NSString *)name
                                 constantValues:(MTLFunctionConstantValues *)values
                                          error:(NSError *_Nullable *_Nullable)error;
@end

typedef void (^xMetalFunctionCompletion)(xMetalFunction *_Nullable, NSError *_Nullable);
@interface xMetalLibrary (FunctionFactories)
@property(nonatomic, readonly) MTLLibraryType type;
@property(nonatomic, readonly, nullable) NSString *installName;
- (nullable xMetalFunction *)newFunctionWithDescriptor:(MTLFunctionDescriptor *)descriptor
                                                 error:(NSError *_Nullable *_Nullable)error;
- (void)newFunctionWithDescriptor:(MTLFunctionDescriptor *)descriptor
                completionHandler:(xMetalFunctionCompletion)completion;
- (void)newFunctionWithName:(NSString *)name constantValues:(MTLFunctionConstantValues *)values
          completionHandler:(xMetalFunctionCompletion)completion;
- (nullable xMetalFunction *)newFunctionWithName:(NSString *)name
                                  constantValues:(nullable MTLFunctionConstantValues *)values
                                 pipelineLibrary:(nullable id)pipelineLibrary
                                           error:(NSError *_Nullable *_Nullable)error;
- (void)newFunctionWithName:(NSString *)name
             constantValues:(nullable MTLFunctionConstantValues *)values
            pipelineLibrary:(nullable id)pipelineLibrary
          completionHandler:(xMetalFunctionCompletion)completion;
@end

typedef struct {
    unsigned char key[32];
} xMetalBitCodeHash;

// The plain selector returns declarations, the specialized one resolves inputs.
// A nonempty functionConstantsDictionary precludes pipeline creation.
// This does not declare MTLFunction. Its device must first implement the
// complete MTLDevice contract before use as an SDK descriptor resource.
@interface xMetalFunction : NSObject
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@property(nonatomic, readonly) xMetalDevice *device;
@property(atomic, copy, nullable) NSString *label;
@property(nonatomic, readonly) MTLFunctionType functionType;
@property(nonatomic, copy, readonly) NSString *name;
@property(nonatomic, readonly) MTLFunctionOptions options;
@property(nonatomic, readonly) MTLPatchType patchType;
@property(nonatomic, readonly) NSInteger patchControlPointCount;
@property(nonatomic, copy, readonly, nullable) NSArray<MTLVertexAttribute *> *vertexAttributes;
@property(nonatomic, copy, readonly, nullable) NSArray<MTLAttribute *> *stageInputAttributes;
@property(nonatomic, copy, readonly) NSDictionary<NSString *, MTLFunctionConstant *> *functionConstantsDictionary;
- (const xMetalBitCodeHash *)bitCodeHash;
- (nullable id<MTLArgumentEncoder>)newArgumentEncoderWithBufferIndex:(NSUInteger)index;
- (nullable id<MTLArgumentEncoder>)newArgumentEncoderWithBufferIndex:(NSUInteger)index
                                                       reflection:(MTLAutoreleasedArgument *_Nullable)reflection
    API_DEPRECATED("Use buffer bindings instead", macos(10.13, 13.0), ios(11.0, 16.0));
@end

#if defined(XMETAL_DRIVER_BUNDLE)
@interface xMetalComputePipelineState : _MTLComputePipelineState
#else
@interface xMetalComputePipelineState : NSObject
#endif
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@property(nonatomic, readonly) xMetalDevice *device;
#if !defined(XMETAL_DRIVER_BUNDLE)
@property(nonatomic, readonly, copy, nullable) NSString *label;
#endif
@property(nonatomic, readonly, nullable) MTLComputePipelineReflection *reflection;
@property(nonatomic, readonly) MTLShaderValidation shaderValidation;
@property(nonatomic, readonly) MTLForwardProgressUsage forwardProgressUsage API_AVAILABLE(macos(27.0),ios(27.0));
@property(nonatomic, readonly) MTLSize requiredThreadsPerThreadgroup;
- (NSUInteger)recommendedPersistentThreadgroupsPerGridForThreadsPerThreadgroup:(MTLSize)size;
@property(nonatomic, readonly) NSUInteger allocatedSize;
@property(nonatomic, readonly) NSUInteger maxTotalThreadsPerThreadgroup;
@property(nonatomic, readonly) NSUInteger threadExecutionWidth;
@property(nonatomic, readonly) NSUInteger staticThreadgroupMemoryLength;
@property(nonatomic, readonly) uint64_t resourceIndex;
@property(nonatomic, readonly) uint64_t uniqueIdentifier;
@property(nonatomic, readonly) uint64_t gpuHandle;
// Querying logical storage does not change the compiled workgroup shape.
- (NSUInteger)imageblockMemoryLengthForDimensions:(MTLSize)dimensions;
@end

@interface xMetalCommandBuffer (NativeCompute)
- (xMetalComputeCommandEncoder *)computeCommandEncoder;
// Descriptors require serial dispatch without counter attachments.
// The explicit dispatch-type overload uses the SDK serial fallback.
- (nullable xMetalComputeCommandEncoder *)computeCommandEncoderWithDescriptor:(MTLComputePassDescriptor *)descriptor;
- (nullable xMetalComputeCommandEncoder *)computeCommandEncoderWithDispatchType:(MTLDispatchType)type;
@end

// Serial, complete group dispatches only. The device verifies slots
// from the function signature and requires separate session-owned resources.
#if defined(XMETAL_DRIVER_BUNDLE)
@interface xMetalComputeCommandEncoder : _MTLCommandEncoder
#else
@interface xMetalComputeCommandEncoder : NSObject
#endif
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@property(nonatomic, readonly) xMetalDevice *device;
#if !defined(XMETAL_DRIVER_BUNDLE)
@property(atomic, copy, nullable) NSString *label;
#endif
@property(nonatomic, readonly) MTLDispatchType dispatchType;
@property(nonatomic, readonly) uint64_t globalTraceObjectID;
- (NSUInteger)getType;
- (uint64_t)getDriverUniqueID;
- (nullable id<MTLCommandBuffer>)commandBuffer;
- (void)setComputePipelineState:(xMetalComputePipelineState *)state;
- (void)setImageblockWidth:(NSUInteger)width height:(NSUInteger)height;
- (void)setBuffer:(nullable xMetalBuffer *)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index;
- (void)setBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index;
- (void)setBuffer:(nullable xMetalBuffer *)buffer offset:(NSUInteger)offset attributeStride:(NSUInteger)stride atIndex:(NSUInteger)index;
- (void)setBufferOffset:(NSUInteger)offset attributeStride:(NSUInteger)stride atIndex:(NSUInteger)index;
- (void)setBuffers:(const id<MTLBuffer> _Nullable __unsafe_unretained * _Nonnull)buffers offsets:(const NSUInteger *)offsets
    attributeStrides:(const NSUInteger *)strides withRange:(NSRange)range;
- (void)setBytes:(const void *)bytes length:(NSUInteger)length attributeStride:(NSUInteger)stride atIndex:(NSUInteger)index;
- (void)setBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index;
- (void)setTexture:(nullable xMetalTexture *)texture atIndex:(NSUInteger)index;
- (void)setSamplerState:(nullable xMetalSamplerState *)sampler atIndex:(NSUInteger)index;
- (void)setSamplerStates:(const id<MTLSamplerState> _Nullable __unsafe_unretained * _Nonnull)samplers withRange:(NSRange)range;
- (void)setSamplerState:(nullable xMetalSamplerState *)sampler lodMinClamp:(float)minimum lodMaxClamp:(float)maximum atIndex:(NSUInteger)index;
- (void)setSamplerStates:(const id<MTLSamplerState> _Nullable __unsafe_unretained * _Nonnull)samplers
    lodMinClamps:(const float *)minimum lodMaxClamps:(const float *)maximum withRange:(NSRange)range;
- (void)useResource:(id<MTLResource>)resource usage:(MTLResourceUsage)usage;
- (void)useResources:(const id<MTLResource> _Nonnull __unsafe_unretained * _Nonnull)resources count:(NSUInteger)count usage:(MTLResourceUsage)usage;
- (void)useHeap:(id<MTLHeap>)heap;
- (void)useHeaps:(const id<MTLHeap> _Nonnull __unsafe_unretained * _Nonnull)heaps count:(NSUInteger)count;
- (void)memoryBarrierWithScope:(MTLBarrierScope)scope;
- (void)memoryBarrierWithResources:(const id<MTLResource> _Nonnull __unsafe_unretained * _Nonnull)resources count:(NSUInteger)count;
- (void)setThreadgroupMemoryLength:(NSUInteger)length atIndex:(NSUInteger)index;
- (void)dispatchThreadgroups:(MTLSize)groups threadsPerThreadgroup:(MTLSize)threads;
- (void)dispatchThreads:(MTLSize)grid threadsPerThreadgroup:(MTLSize)threads;
- (void)updateFence:(xMetalFence *)fence;
- (void)waitForFence:(xMetalFence *)fence;
- (void)endEncoding;
@end
NS_ASSUME_NONNULL_END
