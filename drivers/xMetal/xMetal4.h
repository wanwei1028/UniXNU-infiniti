// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import "xMetal.h"

NS_ASSUME_NONNULL_BEGIN
@interface xMetalDevice (Metal4)
- (nullable id<MTL4ArgumentTable>)newArgumentTableWithDescriptor:(MTL4ArgumentTableDescriptor *)descriptor
                                                         error:(NSError *_Nullable *_Nullable)error;
- (nullable id<MTL4CommandAllocator>)newCommandAllocator;
- (nullable id<MTL4CommandAllocator>)newCommandAllocatorWithDescriptor:(MTL4CommandAllocatorDescriptor *)descriptor
                                                               error:(NSError *_Nullable *_Nullable)error;
- (nullable id<MTL4CommandBuffer>)newCommandBuffer;
- (nullable id<MTL4CommandQueue>)newMTL4CommandQueue;
- (nullable id<MTL4CommandQueue>)newMTL4CommandQueueWithDescriptor:(MTL4CommandQueueDescriptor *)descriptor
                                                            error:(NSError *_Nullable *_Nullable)error;
@end
@interface xMetalDevice (Metal4Compiler)
- (nullable id<MTL4Compiler>)newCompilerWithDescriptor:(MTL4CompilerDescriptor *)descriptor
                                               error:(NSError *_Nullable *_Nullable)error;
@end
NS_ASSUME_NONNULL_END
