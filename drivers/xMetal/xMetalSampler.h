// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import "xMetal.h"

NS_ASSUME_NONNULL_BEGIN

__attribute__((objc_subclassing_restricted))
@interface xMetalSamplerState : NSObject
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@property(nonatomic, readonly) xMetalDevice *device;
@property(nonatomic, copy, readonly, nullable) NSString *label;
@property(nonatomic, readonly) MTLResourceID gpuResourceID;
@property(nonatomic, readonly) BOOL supportArgumentBuffers;
@end

@interface xMetalDevice (NativeSampler)
- (nullable xMetalSamplerState *)newSamplerStateWithDescriptor:(MTLSamplerDescriptor *)descriptor;
@end

NS_ASSUME_NONNULL_END
