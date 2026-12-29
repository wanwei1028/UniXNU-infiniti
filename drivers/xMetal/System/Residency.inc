// SPDX-License-Identifier: BSD-2-Clause-Patent
#include <set>
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
#import "xMetalRender.h"
#include "NativePrograms.hpp"
namespace sparse4 {
bool resource(id object);
id texture(xMetalDevice *device,MTLTextureDescriptor *descriptor);
}
@protocol xMetalResidentProgram
- (BOOL)pinPrograms:(BorrowedResources::Programs &)programs;
@end
#endif

namespace {
bool residentStorage(Class c)
{
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    static const Class tensor=objc_lookUpClass("xMetalTensor");
    if (tensor && c==tensor) return true;
    if (c == xMetalAccelerationStructure.class || c == xMetalVisibleFunctionTable.class ||
        c == xMetalIntersectionFunctionTable.class) return true;
#endif
    return c == xMetalTexture.class || c == xMetalBuffer.class;
}
bool residentAllocation(id obj, id device)
{
    Class c = object_getClass(obj);
    bool known = residentStorage(c);
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    known |= c == objc_lookUpClass("xMetal4MachineLearningPipelineState") || sparse4::resource(obj) || c == xMetalHeap.class || c == xMetalIndirectCommandBuffer.class ||
             c == xMetalRenderPipelineState.class || c == xMetalComputePipelineState.class;
#endif
    return known && [(id<MTLResource>)obj device] == device;
}

uint64_t residentBytes(NSSet *items)
{
    std::set<const void *> counted;
    uint64_t bytes = 0;
    for (id obj in items) {
        Class c = object_getClass(obj);
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        // Sparse address ranges have no storage of their own. The committed
        // placement heaps are counted below and checked again at replay.
        if (sparse4::resource(obj)) continue;
        // A member allocation covers its entire heap. Count the heap once
        // even if other members or the heap itself are also in the set.
        id heap=c==xMetalHeap.class ? obj : residentStorage(c) ? [obj heap] : nil;
        if (heap) {
            if (counted.insert((__bridge const void *)heap).second) bytes += [heap allocatedSize];
            continue;
        }
#endif
        if (residentStorage(c)) {
            if (counted.insert([obj backing]).second) bytes += [obj allocatedSize];
            continue;
        }
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        if (c == xMetalIndirectCommandBuffer.class) {
            bytes += [obj allocatedSize];
            continue;
        }
        BorrowedResources::Programs programs;
        if (![(id<xMetalResidentProgram>)obj pinPrograms:programs])
            [NSException raise:NSInvalidArgumentException format:@"Nonresident pipeline"];
        uint64_t unique = [obj allocatedSize];
        for (const auto &program : programs)
            if (!counted.insert(program.get()).second) unique -= program->allocatedSize();
        bytes += unique;
#endif
    }
    return bytes;
}
}

__attribute__((objc_subclassing_restricted))
@interface xMetalResidencySet : NSObject <MTLResidencySet>
@property(nonatomic, readonly) id<MTLDevice> device;
@property(nonatomic, readonly) NSString *label;
- (instancetype)initWithDevice:(xMetalDevice *)device descriptor:(MTLResidencySetDescriptor *)descriptor;
- (NSArray *)snapshot;
@end

@implementation xMetalResidencySet {
    NSMutableSet *_members;
    NSArray *_committed, *_requested;
    uint64_t _bytes;
}
- (instancetype)initWithDevice:(xMetalDevice *)device descriptor:(MTLResidencySetDescriptor *)descriptor
{
    if ((self = [super init])) {
        _device = (id)device;
        _label = [descriptor.label copy];
        _members = [NSMutableSet setWithCapacity:descriptor.initialCapacity];
        _committed = @[];
    }
    return self;
}
- (void)edit:(const id<MTLAllocation> __unsafe_unretained *)items count:(NSUInteger)n adding:(BOOL)add
{
    if (!items && n) [NSException raise:NSInvalidArgumentException format:@"Missing allocations"];
    for (NSUInteger i = 0; i < n; ++i)
        if (!residentAllocation(items[i],_device))
            [NSException raise:NSInvalidArgumentException format:@"Invalid residency allocation"];
    @synchronized (self) {
        for (NSUInteger i = 0; i < n; ++i)
            if (add) [_members addObject:items[i]];
            else [_members removeObject:items[i]];
    }
}
- (void)addAllocation:(id<MTLAllocation>)obj
{
    __unsafe_unretained id<MTLAllocation> item = obj;
    [self edit:&item count:1 adding:YES];
}
- (void)removeAllocation:(id<MTLAllocation>)obj
{
    __unsafe_unretained id<MTLAllocation> item = obj;
    [self edit:&item count:1 adding:NO];
}
- (void)addAllocations:(const id<MTLAllocation> __unsafe_unretained *)items count:(NSUInteger)n
{
    [self edit:items count:n adding:YES];
}
- (void)removeAllocations:(const id<MTLAllocation> __unsafe_unretained *)items count:(NSUInteger)n
{
    [self edit:items count:n adding:NO];
}
- (void)removeAllAllocations { @synchronized (self) { [_members removeAllObjects]; } }
- (BOOL)containsAllocation:(id<MTLAllocation>)obj { @synchronized (self) { return [_members containsObject:obj]; } }
- (NSUInteger)allocationCount { @synchronized (self) { return _members.count; } }
- (NSArray *)allAllocations { @synchronized (self) { return _members.allObjects; } }
- (uint64_t)allocatedSize { @synchronized (self) { return _bytes; } }
// BO mappings stay resident while their owners live. Old snapshots are held
// independently by every submitted command until its own fence retires.
- (NSArray *)snapshot { @synchronized (self) { return _committed; } }
- (void)requestResidency { @synchronized (self) { _requested = _committed; } }
- (void)endResidency { @synchronized (self) { _requested = nil; } }
- (void)commit
{
    __attribute__((objc_precise_lifetime)) NSArray *previous;
    @synchronized (self) {
        previous = _committed;
        const auto total = residentBytes(_members);
        _committed = _members.allObjects;
        if (_requested) _requested = _committed;
        _bytes = total;
    }
    (void)previous;
}
@end

namespace {
void editResidency(NSMutableSet *__strong &sets, xMetalDevice *device,
                   const id<MTLResidencySet> __unsafe_unretained *values, NSUInteger count, bool add)
{
    if (!values && count) [NSException raise:NSInvalidArgumentException format:@"Missing residency set"];
    for (NSUInteger i=0; i<count; ++i)
        if (object_getClass(values[i]) != xMetalResidencySet.class || values[i].device != (id)device)
            [NSException raise:NSInvalidArgumentException format:@"Foreign residency set"];
    if (add && count && !sets) sets = [NSMutableSet setWithCapacity:count];
    for (NSUInteger i=0; i<count; ++i)
        if (add) [sets addObject:values[i]];
        else [sets removeObject:values[i]];
}
}
