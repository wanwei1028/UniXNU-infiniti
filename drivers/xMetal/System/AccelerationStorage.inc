// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "xMetalResourceID.h"
#import "AccelerationAccess.hpp"

__attribute__((objc_subclassing_restricted))
@interface xMetalAccelerationStructure : NSObject <MTLAccelerationStructure>
- (instancetype)initWithStorage:(xMetalBuffer *)storage;
- (xmetal::driver::Buffer *)backing;
@end

@implementation xMetalAccelerationStructure {
    xMetalBuffer *_storage;
}
@synthesize label=_label;
- (instancetype)initWithStorage:(xMetalBuffer *)storage
{
    if (!storage || !storage.backing) return nil;
    if ((self=[super init])) _storage=storage;
    return self;
}
- (xmetal::driver::Buffer *)backing { return _storage.backing; }
- (id<MTLDevice>)device { return (id)_storage.device; }
- (NSUInteger)size { return _storage.length; }
- (NSUInteger)allocatedSize { return _storage.allocatedSize; }
- (MTLResourceID)gpuResourceID { return xMetalIDForResource(_storage.device,self); }
- (MTLStorageMode)storageMode { return _storage.storageMode; }
- (MTLCPUCacheMode)cpuCacheMode { return _storage.cpuCacheMode; }
- (MTLResourceOptions)resourceOptions { return _storage.resourceOptions; }
- (MTLHazardTrackingMode)hazardTrackingMode { return _storage.hazardTrackingMode; }
- (id<MTLHeap>)heap { return (id)_storage.heap; }
- (NSUInteger)heapOffset { return _storage.heapOffset; }
- (BOOL)isAliasable { return _storage.isAliasable; }
- (void)makeAliasable
{
    if (![_storage respondsToSelector:_cmd]) [NSException raise:NSInvalidArgumentException format:@"Allocation cannot alias"];
    [(id<MTLResource>)_storage makeAliasable];
}
- (kern_return_t)setOwnerWithIdentity:(task_id_token_t)token
{
    return [_storage respondsToSelector:_cmd] ? [(id<MTLResource>)_storage setOwnerWithIdentity:token] : KERN_NOT_SUPPORTED;
}
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state
{
    if (_storage.heap) return [_storage.heap setPurgeableState:state];
    return [_storage respondsToSelector:_cmd] ? [(id<MTLResource>)_storage setPurgeableState:state] : MTLPurgeableStateNonVolatile;
}
@end

#include "AccelerationBuild.inc"

const xmetal::driver::Buffer *xMetalResolveScene(xMetalDevice *device,id object,Session::Batch &batch,bool top,
                                                NSMutableArray *pins,std::vector<const Buffer *> &children)
{
    using namespace xmetal::bvh;
    if (object_getClass(object)!=xMetalAccelerationStructure.class) return nullptr;
    xMetalAccelerationStructure *s=object;
    if (s.storageMode!=MTLStorageModePrivate || s.heap) return nullptr;
    Build inspect{batch,device,nullptr,nullptr,nil,nil,0};
    Header h;
    if (!inspect.header(s,h) || h.boxGeometries || bool(h.instances)!=top || bool(h.geometryCount)==top) return nullptr;
    if (!top) return s.backing;
    std::vector<Instance> instances(h.instances);
    if (!batch.readBuildInput(s.backing,sizeof(Header),instances.data(),instances.size()*sizeof(Instance)))
        return nullptr;
    std::map<uint64_t,Header> seen;
    for (const auto &item:instances) {
        auto [it,fresh]=seen.try_emplace(item.childID);
        auto &child=it->second;
        if (fresh) {
            xMetalAccelerationStructure *a=xMetalResolveResourceID(device,{item.childID});
            if (!inspect.header(a,child) || child.instances || child.boxGeometries || !child.geometryCount ||
                a.storageMode!=MTLStorageModePrivate || a.heap || !pins) return nullptr;
            [pins addObject:a];
            children.push_back(a.backing);
        }
        if (item.root!=child.root || item.offset!=child.root-child.self) return nullptr;
    }
    return s.backing;
}

@implementation xMetalDevice (AccelerationStorage)
- (MTLAccelerationStructureSizes)accelerationStructureSizesWithDescriptor:(MTLAccelerationStructureDescriptor *)desc
{
    return xmetal::bvh::sizes(self,desc);
}
- (MTLSizeAndAlign)heapAccelerationStructureSizeAndAlignWithDescriptor:(MTLAccelerationStructureDescriptor *)desc
{
    const auto s=xmetal::bvh::sizes(self,desc);
    return s.accelerationStructureSize ? [self heapAccelerationStructureSizeAndAlignWithSize:s.accelerationStructureSize]
                                       : MTLSizeAndAlign{};
}
- (id<MTLAccelerationStructure>)newAccelerationStructureWithDescriptor:(MTLAccelerationStructureDescriptor *)desc
{
    return [self newAccelerationStructureWithSize:xmetal::bvh::sizes(self,desc).accelerationStructureSize];
}
- (MTLSizeAndAlign)heapAccelerationStructureSizeAndAlignWithSize:(NSUInteger)size
{
    return [self heapBufferSizeAndAlignWithLength:size options:MTLResourceStorageModeShared];
}
- (id<MTLAccelerationStructure>)newAccelerationStructureWithSize:(NSUInteger)size
{
    if (!self.session || !size || size>self.maxBufferLength) return nil;
    auto buffer=[self newBufferWithLength:size options:MTLResourceStorageModePrivate];
    return [[xMetalAccelerationStructure alloc] initWithStorage:buffer];
}
@end

@implementation xMetalHeap (AccelerationStorage)
- (id<MTLAccelerationStructure>)newAccelerationStructureWithDescriptor:(MTLAccelerationStructureDescriptor *)desc
{
    const auto s=xmetal::bvh::sizes((id)self.device,desc);
    return s.accelerationStructureSize ? [self newAccelerationStructureWithSize:s.accelerationStructureSize] : nil;
}
- (id<MTLAccelerationStructure>)newAccelerationStructureWithDescriptor:(MTLAccelerationStructureDescriptor *)desc
                                                               offset:(NSUInteger)offset
{
    const auto s=xmetal::bvh::sizes((id)self.device,desc);
    return s.accelerationStructureSize ? [self newAccelerationStructureWithSize:s.accelerationStructureSize offset:offset] : nil;
}
- (id<MTLAccelerationStructure>)newAccelerationStructureWithSize:(NSUInteger)size
{
    auto buffer=[self newBufferWithLength:size options:self.resourceOptions];
    return [[xMetalAccelerationStructure alloc] initWithStorage:buffer];
}
- (id<MTLAccelerationStructure>)newAccelerationStructureWithSize:(NSUInteger)size offset:(NSUInteger)offset
{
    auto buffer=[self newBufferWithLength:size options:self.resourceOptions offset:offset];
    return [[xMetalAccelerationStructure alloc] initWithStorage:buffer];
}
@end

#include "AccelerationEncoder.inc"
