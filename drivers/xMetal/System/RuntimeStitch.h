// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import "../xMetalLibrary.h"

NS_ASSUME_NONNULL_BEGIN

@interface xMetalFunction (RuntimeStitch)
// Returns the function's validated wrapped AIR bitcode slice (zero-copy view
// over the library's immutable bitcode section) and writes its 32-byte SHA-256
// digest to hashOut when non-null. Returns nil if unavailable.
- (nullable NSData *)xMetalAirBitcodeWithHash:(uint8_t *_Nullable)hashOut;
#if defined(XMETAL_DRIVER_BUNDLE)
- (nullable NSData *)xMetalDAGBitcodeWithHash:(uint8_t *_Nullable)hashOut
                                       error:(NSError *_Nullable *_Nullable)error;
#endif
@end

@interface xMetalDevice (RuntimeStitch)
- (nullable id<MTLLibrary>)newLibraryWithDAG:(NSString *)dag
                                    functions:(NSArray<id<MTLFunction>> *)functions
                                        error:(NSError *_Nullable *_Nullable)error;
- (nullable id<MTLLibrary>)newLibraryWithStitchedDescriptorSPI:(MTLStitchedLibraryDescriptor *)descriptor
                                                         error:(NSError *_Nullable *_Nullable)error;
- (nullable id<MTLLibrary>)newLibraryWithStitchedDescriptor:(MTLStitchedLibraryDescriptor *)descriptor
                                                      error:(NSError *_Nullable *_Nullable)error;
- (nullable id<MTLLibrary>)newLibraryWithStitchedDescriptor:(MTLStitchedLibraryDescriptor *)descriptor
                                   destinationBinaryArchive:(nullable id<MTLBinaryArchive>)archive
                                                      error:(NSError *_Nullable *_Nullable)error;
- (void)newLibraryWithStitchedDescriptor:(MTLStitchedLibraryDescriptor *)descriptor
                       completionHandler:(MTLNewLibraryCompletionHandler)completionHandler;
- (nullable id<MTLLibrary>)newLibraryWithCIFilters:(NSArray *)imageFilterFunctions
                           imageFilterFunctionInfo:(const void *)functionInfo
                                             error:(NSError *_Nullable *_Nullable)error;
- (nullable id<MTLLibrary>)newLibraryWithImageFilterFunctionsSPI:(NSArray *)imageFilterFunctions
                                         imageFilterFunctionInfo:(const void *)functionInfo
                                                           error:(NSError *_Nullable *_Nullable)error;
- (nullable id<MTLComputePipelineState>)newComputePipelineStateWithImageFilterFunctionsSPI:(NSArray *)imageFilterFunctions
                                                                   imageFilterFunctionInfo:(const void *)functionInfo
                                                                                     error:(NSError *_Nullable *_Nullable)error;
@end

NS_ASSUME_NONNULL_END
