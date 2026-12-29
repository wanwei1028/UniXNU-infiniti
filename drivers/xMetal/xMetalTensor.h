// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import "xMetal.h"

NS_ASSUME_NONNULL_BEGIN
@interface xMetalDevice (Tensor)
- (MTLSizeAndAlign)tensorSizeAndAlignWithDescriptor:(MTLTensorDescriptor *)descriptor;
- (nullable id<MTLTensor>)newTensorWithDescriptor:(MTLTensorDescriptor *)descriptor error:(NSError *_Nullable *_Nullable)error;
- (nullable id<MTLTensor>)newTensorWithDescriptor:(MTLTensorDescriptor *)descriptor
                                     attachments:(MTLTensorBufferAttachments *)attachments error:(NSError *_Nullable *_Nullable)error;
@end

@interface xMetalBuffer (Tensor)
- (nullable id<MTLTensor>)newTensorWithDescriptor:(MTLTensorDescriptor *)descriptor
                                          offset:(NSUInteger)offset error:(NSError *_Nullable *_Nullable)error;
@end

@interface xMetalBlitCommandEncoder (Tensor)
- (void)copyFromTensor:(id<MTLTensor>)source sourceOrigin:(MTLTensorExtents *)origin
      sourceDimensions:(MTLTensorExtents *)size toTensor:(id<MTLTensor>)destination
     destinationOrigin:(MTLTensorExtents *)target destinationDimensions:(MTLTensorExtents *)extent;
- (void)copyFromTensor:(id<MTLTensor>)source sourceOrigin:(MTLTensorExtents *)origin
      sourceDimensions:(MTLTensorExtents *)size sourcePlane:(MTLTensorPlaneType)sourcePlane
              toTensor:(id<MTLTensor>)destination destinationOrigin:(MTLTensorExtents *)target
 destinationDimensions:(MTLTensorExtents *)extent destinationPlane:(MTLTensorPlaneType)destinationPlane;
@end
NS_ASSUME_NONNULL_END
