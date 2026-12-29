// SPDX-License-Identifier: BSD-2-Clause-Patent
// Shared, coherent heaps use page-granular imports and tracked hazards.
#import "xMetalResourceID.h"
#import "System/Private420.h"
@interface xMetalBuffer (SparsePage)
- (std::shared_ptr<Buffer>)pinBacking;
- (instancetype)initWithHeap:(xMetalHeap *)heap sparsePage:(std::shared_ptr<Buffer>)page offset:(NSUInteger)offset;
@end
@interface xMetalHeap (SparseConfiguration)
- (void)configureSparsePageSize:(NSUInteger)bytes;
@end
namespace {
template<class T>
T *heapSnapshot(T *object, T *reference)
{
    Class exact = object_getClass(reference);
    if (!exact || object_getClass(object) != exact) return nil;
    T *copy = [object copy];
    return object_getClass(copy) == exact && copy != object ? copy : nil;
}

MTLTextureDescriptor *heapTexture(xMetalDevice *device, MTLTextureDescriptor *input,
                                  NSUInteger &length, NSUInteger &pitch)
{
    auto d = heapSnapshot(input, [MTLTextureDescriptor new]);
    MTLStorageMode storage = MTLStorageModeShared;
    if (!d || !heapOptions(d.resourceOptions, storage) ||
        ![device measureTexture:d length:&length bytesPerRow:&pitch]) return nil;
    return d;
}

xMetalHeap *logHeapNil([[maybe_unused]] MTLHeapDescriptor *d, [[maybe_unused]] const char *reason)
{
#if defined(XMETAL_DRIVER_BUNDLE)
    static std::atomic<unsigned> logged{0};
    if (logged.fetch_add(1, std::memory_order_relaxed) < 8) {
        const unsigned long hType = d ? (unsigned long)d.type : ~0UL;
        const unsigned long hStorage = d ? (unsigned long)d.storageMode : ~0UL;
        const unsigned long hOptions = d ? (unsigned long)d.resourceOptions : ~0UL;
        const unsigned long long hSize = d ? (unsigned long long)d.size : 0ULL;
        os_log_error(OS_LOG_DEFAULT,
                     "xMetal heap nil type=%{public}lu storage=%{public}lu options=%{public}lx "
                     "size=%{public}llu reason=%{public}s",
                     hType, hStorage, hOptions, hSize, reason ?: "-");
    }
#endif
    return nil;
}
}

@protocol xMetalHeapBufferDescriptorAccess
- (NSUInteger)length;
- (MTLResourceOptions)resourceOptions;
- (BOOL)noCopy;
- (void *)contents;
- (id)addressRanges;
@end

@interface xMetalHeap ()
- (instancetype)initWithDevice:(xMetalDevice *)device arena:(std::shared_ptr<HeapArena>)arena;
- (NSArray *)argumentResources;
@end

NSArray *xMetalHeapArguments(xMetalHeap *heap)
{
    return object_getClass(heap) == xMetalHeap.class ? [heap argumentResources] : nil;
}

@implementation xMetalDevice (SharedHeaps)
- (MTLSizeAndAlign)heapBufferSizeAndAlignWithLength:(NSUInteger)length options:(MTLResourceOptions)options
{
    auto *s = self.session;
    MTLStorageMode storage = MTLStorageModeShared;
    // Pure sizing uses the device limits. Do not queue behind a Submit.
    if (!s || !heapOptions(options, storage) || !SurfaceImport::canSizeHeap(*s, storage)) return {};
    return heapSize(length, heapResourceLimit(*s));
}
- (MTLSizeAndAlign)heapTextureSizeAndAlignWithDescriptor:(MTLTextureDescriptor *)descriptor
{
    NSUInteger length = 0, pitch = 0;
    auto d = heapTexture(self,descriptor,length,pitch);
    if (!d) return {};
    return [self heapBufferSizeAndAlignWithLength:length options:d.resourceOptions];
}
- (xMetalHeap *)newHeapWithDescriptor:(MTLHeapDescriptor *)descriptor
{
    auto defaults = [MTLHeapDescriptor new];
    auto d = heapSnapshot(descriptor,defaults);
    auto *s = self.session;
    if (!s) return logHeapNil(d, "no-session");
    if (!d) return logHeapNil(nil, "bad-descriptor");
    if (d.type != MTLHeapTypeAutomatic && d.type != MTLHeapTypePlacement) return logHeapNil(d, "unsupported-type");
    if (d.storageMode != MTLStorageModeShared && d.storageMode != MTLStorageModePrivate)
        return logHeapNil(d, "unsupported-storage");
    const MTLHazardTrackingMode requestedHazard = d.hazardTrackingMode;
    const bool validHazard = requestedHazard == MTLHazardTrackingModeDefault ||
                             requestedHazard == MTLHazardTrackingModeTracked ||
                             requestedHazard == MTLHazardTrackingModeUntracked;
    const MTLResourceOptions expectedOptions =
        (MTLResourceOptions(d.storageMode) << MTLResourceStorageModeShift) |
        (MTLResourceOptions(d.cpuCacheMode) << MTLResourceCPUCacheModeShift) |
        (MTLResourceOptions(requestedHazard) << MTLResourceHazardTrackingModeShift);
    // 24A446 FigMetalHeapAllocator sets both bits for wireMemory on the heap descriptor only.
    const bool wireMemory = d.storageMode == MTLStorageModeShared &&
                            d.resourceOptions == (expectedOptions | heapWireMemory);
    if (d.cpuCacheMode != MTLCPUCacheModeDefaultCache || !validHazard ||
        (!wireMemory && d.resourceOptions != expectedOptions))
        return logHeapNil(d, "unsupported-options");
    if (!SurfaceImport::supportsHeap(*s, d.storageMode)) return logHeapNil(d, "heap-unsupported");
    if (@available(macOS 13.0, iOS 16.0, *)) {
        if (d.sparsePageSize != defaults.sparsePageSize) return logHeapNil(d, "sparse-page-size");
    }
    NSUInteger sparsePage=0;
    if (@available(macOS 26.0, iOS 26.0, *)) {
        if ([d respondsToSelector:@selector(maxCompatiblePlacementSparsePageSize)] &&
            d.maxCompatiblePlacementSparsePageSize) {
            sparsePage=[self sparseTileSizeInBytesForSparsePageSize:d.maxCompatiblePlacementSparsePageSize];
            if (!sparsePage || d.type!=MTLHeapTypePlacement || d.storageMode!=MTLStorageModePrivate)
                return logHeapNil(d, "placement-sparse-page-size");
        }
    }
    const auto limit = std::min<uint64_t>(s->info().va_size, NSProcessInfo.processInfo.physicalMemory);
    const auto plan = heapSize(d.size,limit);
    if (!plan.size || !heapResourceLimit(*s)) return logHeapNil(d, "invalid-size");
    const MTLHazardTrackingMode resolvedHazard =
        requestedHazard == MTLHazardTrackingModeTracked ? MTLHazardTrackingModeTracked
                                                        : MTLHazardTrackingModeUntracked;
    auto arena = HeapArena::create(self.heapLedger, plan.size, d.type, d.storageMode,
                                   resolvedHazard, d.resourceOptions, limit);
    if (!arena) return logHeapNil(d, "arena-alloc");
    auto *heap = [[xMetalHeap alloc] initWithDevice:self arena:std::move(arena)];
    if (sparsePage) [heap configureSparsePageSize:sparsePage];
    return heap ?: logHeapNil(d, "heap-init");
}
@end

@implementation xMetalHeap {
    uint64_t _traceID;
    std::shared_ptr<HeapArena> _arena;
    NSHashTable<xMetalBuffer *> *_placements;
    NSHashTable *_arguments;
    NSUInteger _sparsePageBytes;
    // Native pages keep the arena alive but do not retain this heap wrapper.
    // Unmapping a virtual tile doesn't erase the physical placement memory.
    std::map<NSUInteger,std::shared_ptr<Buffer>> _sparsePages;
}
- (instancetype)initWithDevice:(xMetalDevice *)device arena:(std::shared_ptr<HeapArena>)arena
{
    if (!device || !arena) return nil;
    if ((self = [super init])) {
        _traceID = xMetalNextTraceObjectID();
        _device = device;
        _arena = std::move(arena);
        _arguments = [NSHashTable weakObjectsHashTable];
        if (_arena->type == MTLHeapTypePlacement) _placements = [NSHashTable weakObjectsHashTable];
    }
    return self;
}
- (uint64_t)globalTraceObjectID { return _traceID; }
- (unsigned long long)protectionOptions { return 0; }
- (uint64_t)gpuAddress { return 0; }
- (BOOL)detachBacking { return NO; }
- (BOOL)replaceBackingWithRanges:(id)ranges readOnly:(BOOL)readOnly
{
    (void)ranges;
    (void)readOnly;
    return NO;
}
- (id<MTLBuffer>)newBufferWithDescriptor:(id)desc
{
    if (!desc || ![desc respondsToSelector:@selector(length)] ||
        ![desc respondsToSelector:@selector(resourceOptions)])
        return nil;
    if ([desc respondsToSelector:@selector(noCopy)] && [(id<xMetalHeapBufferDescriptorAccess>)desc noCopy])
        return nil;
    if ([desc respondsToSelector:@selector(contents)] && [(id<xMetalHeapBufferDescriptorAccess>)desc contents])
        return nil;
    if ([desc respondsToSelector:@selector(addressRanges)] && [(id<xMetalHeapBufferDescriptorAccess>)desc addressRanges])
        return nil;
    return (id<MTLBuffer>)[self newBufferWithLength:[(id<xMetalHeapBufferDescriptorAccess>)desc length]
                                            options:[(id<xMetalHeapBufferDescriptorAccess>)desc resourceOptions]];
}
- (MTLHeapType)type { return _arena->type; }
- (void)configureSparsePageSize:(NSUInteger)size { _sparsePageBytes=size; }
- (NSUInteger)sparsePageBytes { return _sparsePageBytes; }
- (MTLStorageMode)storageMode { return _arena->storageMode; }
- (MTLCPUCacheMode)cpuCacheMode { return MTLCPUCacheModeDefaultCache; }
- (MTLHazardTrackingMode)hazardTrackingMode { return _arena->hazardTrackingMode; }
- (MTLResourceOptions)resourceOptions { return _arena->resourceOptions; }
- (MTLResourceOptions)unfilteredResourceOptions { return _arena->unfilteredResourceOptions; }
- (NSUInteger)size { return _arena->size; }
- (NSUInteger)allocatedSize { return _arena->size; }
- (NSUInteger)currentAllocatedSize { return _arena->size; }
- (NSUInteger)usedSize { return _arena->used(); }
- (void)rememberArgument:(id)resource
{
    // A weak-table insertion can temporarily autorelease an existing
    // placement peer. Release that reference before the allocation returns.
    if (resource) @synchronized (self) {
        @autoreleasepool { [_arguments addObject:resource]; }
    }
}
- (NSArray *)argumentResources
{
    @synchronized (self) { return _arguments.allObjects; }
}
- (NSUInteger)maxAvailableSizeWithAlignment:(NSUInteger)alignment
{
    auto *s = _device.session;
    if (!s || !SurfaceImport::supportsHeap(*s, _arena->storageMode)) return 0;
    return std::min(_arena->available(alignment),heapResourceLimit(*s));
}
- (NSUInteger)placementOffsetForAddress:(const void *)address
{
    return _arena->type == MTLHeapTypePlacement && _arena->storageMode == MTLStorageModeShared && address
        ? uintptr_t(address) - _arena->boundary.begin : 0;
}
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state { return _arena->purge(state); }
- (xMetalBuffer *)newStorageWithLength:(NSUInteger)length options:(MTLResourceOptions)options
                                offset:(NSUInteger)offset privateImage:(BOOL)privateImage linearCube:(BOOL)linearCube
{
    auto *s = _device.session;
    if (!s || !heapResourceOptions(options, _arena->storageMode, _arena->hazardTrackingMode)) return nil;
    const auto plan = heapSize(length,heapResourceLimit(*s));
    if (!plan.size) return nil;
    auto slot = std::unique_ptr<HeapSlot>(new (std::nothrow) HeapSlot(_arena));
    if (!slot || !slot->take(plan.size,offset)) return nil;
    const NSUInteger slotOffset = slot->offset;
    auto *address = slot->address();
    std::unique_ptr<Buffer> backing;
    if (_arena->storageMode == MTLStorageModePrivate) {
        if (!SurfaceImport::bindPrivateHeap(*s, std::move(slot), length, bool(privateImage), bool(linearCube), backing)) return nil;
    } else {
        if (!SurfaceImport::bindHeap(*s, std::move(slot), length, backing)) return nil;
    }
    return [[xMetalBuffer alloc] initWithHeap:self buffer:std::move(backing) bytes:address offset:slotOffset];
}
- (xMetalBuffer *)newStorageWithLength:(NSUInteger)length options:(MTLResourceOptions)options
                                offset:(NSUInteger)offset privateImage:(BOOL)privateImage
{
    return [self newStorageWithLength:length options:options offset:offset privateImage:privateImage linearCube:NO];
}
- (xMetalBuffer *)newPlacementStorageWithLength:(NSUInteger)length options:(MTLResourceOptions)options
                                         offset:(NSUInteger)offset privateImage:(BOOL)privateImage linearCube:(BOOL)linearCube
{
    if (self.type != MTLHeapTypePlacement ||
        !heapResourceOptions(options, _arena->storageMode, _arena->hazardTrackingMode)) return nil;
    @synchronized (self) {
        // An exact alias shares both the import and its hazard identity.
        // Partially overlapping BOs cannot be registered independently.
        xMetalBuffer *storage = nil;
        // Both enumeration and insertion can load weak peers into the pool.
        @autoreleasepool {
            const bool isPrivate = _arena->storageMode == MTLStorageModePrivate;
            for (xMetalBuffer *peer in _placements)
                if (peer.heapOffset == offset && peer.length == length &&
                    (!isPrivate || (SurfaceImport::isPrivateImage(peer.backing) == bool(privateImage) &&
                                    peer.backing->privateLinearCube() == bool(linearCube)))) {
                    // An alias bypasses bindHeap and its session failure check.
                    auto *s = _device.session;
                    if (!s || !SurfaceImport::supportsHeap(*s, _arena->storageMode)) return nil;
                    storage = [[xMetalBuffer alloc] initWithPlacementAlias:peer];
                    break;
                }
            if (!storage && isPrivate && !privateImage && _sparsePageBytes) {
                auto *s=_device.session;
                if (!s || !SurfaceImport::supportsHeap(*s,_arena->storageMode)) return nil;
                auto it=_sparsePages.find(offset);
                if (it!=_sparsePages.end() && it->second->length()==length)
                    storage=[[xMetalBuffer alloc] initWithHeap:self sparsePage:it->second offset:offset];
            }
            if (!storage)
                storage = [self newStorageWithLength:length options:options offset:offset privateImage:privateImage linearCube:linearCube];
            if (storage) [_placements addObject:storage];
        }
        return storage;
    }
}
- (BOOL)reserveSparsePages:(const std::vector<NSUInteger> &)offsets bytes:(NSUInteger)bytes
                    output:(std::vector<std::shared_ptr<Buffer>> &)output
{
    if (!bytes || bytes>_sparsePageBytes || !output.empty()) return NO;
    @synchronized (self) {
        auto *s=_device.session;
        if (!s || !SurfaceImport::supportsHeap(*s,_arena->storageMode)) return NO;
        std::map<NSUInteger,std::shared_ptr<Buffer>> pending;
        output.reserve(offsets.size());
        for (auto offset:offsets) @autoreleasepool {
            auto it=_sparsePages.find(offset);
            if (it!=_sparsePages.end()) {
                if (it->second->length()!=bytes) return NO;
                output.push_back(it->second);
                continue;
            }
            auto &page=pending[offset];
            if (!page) {
                xMetalBuffer *storage=[self newPlacementStorageWithLength:bytes options:self.resourceOptions
                                                                   offset:offset privateImage:NO linearCube:NO];
                if (!storage) return NO;
                page=[storage pinBacking];
            }
            output.push_back(page);
        }
        // No committed table change when any slot overlaps an incompatible
        // placement, exceeds the heap or fails allocation.
        _sparsePages.merge(pending);
        return YES;
    }
}
- (xMetalBuffer *)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options
{
    auto buffer = self.type == MTLHeapTypeAutomatic
        ? [self newStorageWithLength:length options:options offset:0 privateImage:NO] : nil;
    [self rememberArgument:buffer];
    return buffer;
}
- (xMetalBuffer *)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options offset:(NSUInteger)offset
{
    auto buffer = [self newPlacementStorageWithLength:length options:options offset:offset privateImage:NO linearCube:NO];
    [self rememberArgument:buffer];
    return buffer;
}
- (xMetalTexture *)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
{
    if (self.type != MTLHeapTypeAutomatic) return nil;
    NSUInteger length = 0, pitch = 0;
    auto d = heapTexture(_device,descriptor,length,pitch);
    if (!d) return nil;
    auto storage = [self newStorageWithLength:length options:d.resourceOptions offset:0
                                 privateImage:_arena->storageMode == MTLStorageModePrivate && !xmetal::astcBlock(d.pixelFormat)
                                          linearCube:d.storageMode == MTLStorageModePrivate && d.textureType == MTLTextureTypeCube];
    auto texture = storage ? [[xMetalTexture alloc] initWithStorage:storage descriptor:d bytesPerRow:pitch] : nil;
    [self rememberArgument:texture];
    return texture;
}
- (xMetalTexture *)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor offset:(NSUInteger)offset
{
    if (self.type != MTLHeapTypePlacement) return nil;
    NSUInteger length = 0, pitch = 0;
    auto d = heapTexture(_device,descriptor,length,pitch);
    if (!d) return nil;
    auto storage = [self newPlacementStorageWithLength:length options:d.resourceOptions offset:offset
                                          privateImage:_arena->storageMode == MTLStorageModePrivate && !xmetal::astcBlock(d.pixelFormat)
                                          linearCube:d.storageMode == MTLStorageModePrivate && d.textureType == MTLTextureTypeCube];
    auto texture = storage ? [[xMetalTexture alloc] initWithStorage:storage descriptor:d bytesPerRow:pitch] : nil;
    [self rememberArgument:texture];
    return texture;
}
@end
