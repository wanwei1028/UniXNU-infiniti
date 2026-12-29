// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import <Metal/Metal.h>
@class xMetalDevice, xMetalBuffer, xMetalTexture, xMetalHeap;

MTLResourceID xMetalIDForResource(xMetalDevice *device, id object);
id xMetalResolveResourceID(xMetalDevice *device, MTLResourceID ident);
// Private compiler descriptor for a live sparse_*().resident() consumer.
xMetalTexture *xMetalSparseFeedback(xMetalTexture *texture);
@protocol xMetalRecordedWork;
// The dispatch owns both the selected pages and the staging allocation.
// Resolve only while expanding its committed Metal 4 residency set.
xMetalTexture *xMetalSparseArgument(xMetalDevice *device,MTLResourceID token,
    NSMutableDictionary<NSNumber *,id<xMetalRecordedWork>> *snapshots);

// Resolve only a live, declared resource on the specified device. A buffer
// address always refers to logical bytes, excluding backing page padding.
xMetalBuffer *xMetalResolveArgumentAddress(xMetalDevice *device, MTLGPUAddress address,
                                          NSUInteger bytes, NSUInteger alignment,
                                          NSSet *reads, NSSet *writes, bool read, bool write,
                                          NSUInteger *offset);
xMetalTexture *xMetalResolveArgumentTexture(xMetalDevice *device, MTLResourceID token,
                                           NSSet *reads, NSSet *writes, bool read, bool write);
NSArray *xMetalHeapArguments(xMetalHeap *heap);
void xMetalExpandResidentHeaps(NSMutableSet *owners);
