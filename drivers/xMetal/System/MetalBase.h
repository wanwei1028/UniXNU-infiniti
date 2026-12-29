// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <mach/mach_types.h>

#if !defined(XMETAL_DRIVER_BUNDLE)
#error This interface belongs only to the system driver
#endif
// Metal exports the class in the iOS SDK text stub. Do not duplicate its
// ivars, protocol descriptions or implementation. The non-fragile runtime
// determines the correct superclass size. Portable tools use NSObject.
struct MTLCompilerConnectionManager;
@interface _MTLDevice : NSObject
- (struct MTLCompilerConnectionManager *_Nullable)getCompilerConnectionManager:(int)mode;
- (nullable id)newLibraryWithSource:(NSString *_Nonnull)source options:(MTLCompileOptions *_Nullable)options error:(NSError *_Nullable *_Nullable)error;
- (void)newLibraryWithSource:(NSString *_Nonnull)source options:(MTLCompileOptions *_Nullable)options
           completionHandler:(MTLNewLibraryCompletionHandler _Nonnull)handler;
@end

NS_ASSUME_NONNULL_BEGIN
@interface _MTLObjectWithLabel : NSObject
- (nullable instancetype)init;
@property(atomic, copy, nullable) NSString *label;
@end

@interface _MTLAllocation : _MTLObjectWithLabel
- (nullable instancetype)initWithAllocationType:(NSUInteger)allocationType;
@end

@interface _MTLResource : _MTLAllocation
- (nullable instancetype)init;
@end

@interface _MTLFence : _MTLObjectWithLabel
- (nullable instancetype)init;
@end

@interface _MTLCommandQueue : _MTLObjectWithLabel
- (nullable instancetype)initWithDevice:(id)device descriptor:(nullable id)descriptor;
- (NSUInteger)maxCommandBufferCount;
@end

@interface _MTLCommandBuffer : _MTLObjectWithLabel
- (nullable instancetype)initWithQueue:(id)queue retainedReferences:(BOOL)retained synchronousDebugMode:(BOOL)synchronous;
@end

@interface _MTLCommandEncoder : _MTLObjectWithLabel
- (nullable instancetype)initWithCommandBuffer:(id)commandBuffer;
- (void)endEncoding;
@end

@interface _MTLComputePipelineState : _MTLAllocation
- (nullable instancetype)initWithDevice:(id)device pipelineStateDescriptor:(nullable id)descriptor;
@end

@interface _MTLRasterizationRateMap : NSObject
- (nullable instancetype)initWithDevice:(id)device descriptor:(nullable id)descriptor;
@end
NS_ASSUME_NONNULL_END
