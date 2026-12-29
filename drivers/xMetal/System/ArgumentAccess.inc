// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalResourceID.h"

// The VA namespace belongs to a device connection. Never dereference a GPU
// address on the CPU, or infer the resource's logical length from page size.
// Multiple placement aliases may share a base, so keep every live owner.
namespace {
struct ArgumentAddress {
    __weak xMetalBuffer *owner;
    // Only ordinary device-created shared buffers opt in. Never derive this
    // CPU base from a GPU address, page extent or caller-supplied mapping.
    const void *graphBase = nullptr;
};
using ArgumentAddresses = std::multimap<MTLGPUAddress, ArgumentAddress>;
static char argumentAddressKey;
}
@interface xMetalArgumentAddresses : NSObject {
@public
    ArgumentAddresses entries;
}
@end
@implementation xMetalArgumentAddresses
@end

namespace {
struct ArgumentAddressLease {
    xMetalArgumentAddresses *table = nil;
    ArgumentAddresses::iterator it;
    bool publish(xMetalBuffer *owner, xMetalDevice *device, MTLGPUAddress base,
                 const void *graphBase = nullptr) {
        if (!base) return true;
        xMetalArgumentAddresses *index = objc_getAssociatedObject(device, &argumentAddressKey);
        if (!index) @synchronized (device) {
            index = objc_getAssociatedObject(device, &argumentAddressKey);
            if (!index) {
                index = [xMetalArgumentAddresses new];
                if (!index) return false;
                objc_setAssociatedObject(device, &argumentAddressKey, index, OBJC_ASSOCIATION_RETAIN);
            }
        }
        @synchronized (index) {
            try { it = index->entries.emplace(base, ArgumentAddress{owner, graphBase}); }
            catch (const std::bad_alloc &) { return false; }
            table = index;
        }
        return true;
    }
    ~ArgumentAddressLease() {
        if (table) @synchronized (table) { table->entries.erase(it); }
    }
};

// A failed graph import is rare. Reuse the device's existing weak registry,
// avoiding a second address index on every buffer allocation. Promote the
// exact owner before releasing the lock. Never touch the supplied memory.
static xMetalBuffer *graphOwner(xMetalDevice *device, const void *base)
{
    if (!device || !base) return nil;
    xMetalArgumentAddresses *index = objc_getAssociatedObject(device, &argumentAddressKey);
    if (!index) return nil;
    xMetalBuffer *owner = nil;
    @synchronized (index) {
        for (const auto &entry : index->entries) {
            if (entry.second.graphBase != base) continue;
            owner = entry.second.owner;
            if (owner) break;
        }
    }
    return owner;
}

// Only command expansion runs inside this scope. Its immutable set is owned
// by the command through retirement, including across split submissions.
// A nested expansion (or an early error) must restore the previous scope.
struct ArgumentResidency {
    static thread_local const ArgumentResidency *active;
    const ArgumentResidency *previous = active;
    __unsafe_unretained NSSet *items;
    const bool allowSparseArguments;
    explicit ArgumentResidency(NSSet *owners,bool sparse=false) : items(owners),allowSparseArguments(sparse)
        { active = this; }
    ~ArgumentResidency() { active = previous; }
    static bool includes(id item) { return active && [active->items containsObject:item]; }
};
thread_local const ArgumentResidency *ArgumentResidency::active = nullptr;

bool argumentAllowed(id item, NSSet *reads, NSSet *writes, bool read, bool write)
{
    return ArgumentResidency::includes(item) ||
           ((!read || [reads containsObject:item]) && (!write || [writes containsObject:item]));
}
}

xMetalBuffer *xMetalResolveArgumentAddress(xMetalDevice *device, MTLGPUAddress address,
                                          NSUInteger bytes, NSUInteger alignment,
                                          NSSet *reads, NSSet *writes, bool read, bool write, NSUInteger *offset)
{
    if (!offset) return nil;
    *offset = 0;
    if (!device || !address || !bytes || (!read && !write) || !alignment ||
        (alignment & (alignment - 1)) || address % alignment || bytes - 1 > UINT64_MAX - address) return nil;
    xMetalArgumentAddresses *index = objc_getAssociatedObject(device, &argumentAddressKey);
    if (!index) return nil;
    xMetalBuffer *first = nil;
    NSMutableArray *aliases = nil;
    MTLGPUAddress base = 0;
    @synchronized (index) {
        const auto end = index->entries.upper_bound(address);
        if (end == index->entries.begin()) return nil;
        base = std::prev(end)->first;
        // Promote weak references under the lock, then release the lock
        // before consulting the resource, the declarations or the heap.
        for (auto it = index->entries.lower_bound(base); it != end; ++it) {
            xMetalBuffer *buffer = it->second.owner;
            if (!buffer) continue;
            if (!first) first = buffer;
            else {
                if (!aliases) aliases = [NSMutableArray array];
                [aliases addObject:buffer];
            }
        }
    }
    xMetalBuffer *match = first && argumentAllowed(first, reads, writes, read, write) ? first : nil;
    for (xMetalBuffer *other in aliases) if (argumentAllowed(other, reads, writes, read, write)) {
        if (match) return nil;
        match = other;
    }
    const auto delta = address - base;
    if (!match || match.device != device || !match.backing || match.isAliasable ||
        match.gpuAddress != base || delta >= match.length || bytes > match.length - delta) return nil;
    *offset = delta;
    return match;
}

xMetalTexture *xMetalResolveArgumentTexture(xMetalDevice *device, MTLResourceID token,
                                           NSSet *reads, NSSet *writes, bool read, bool write)
{
    if (!device || !token._impl || (!read && !write)) return nil;
    xMetalTexture *texture = xMetalResolveResourceID(device, token);
    if (object_getClass(texture) != xMetalTexture.class || texture.device != device ||
        !texture.backing || texture.isAliasable || texture.storageMode == MTLStorageModeMemoryless ||
        texture.framebufferOnly || (write && !(texture.usage & MTLTextureUsageShaderWrite)) ||
        (read && texture.usage && !(texture.usage & MTLTextureUsageShaderRead))) return nil;
    // A view also shares residency with its parent allocation. For an
    // explicit write declaration require the named texture or its parent.
    for (auto view = texture; view; view = view.parentTexture) {
        if (argumentAllowed(view, reads, writes, read, write)) return texture;
        if (view.buffer && (ArgumentResidency::includes(view.buffer) ||
                            (!write && [reads containsObject:view.buffer]))) return texture;
    }
    return nil;
}

void xMetalExpandResidentHeaps(NSMutableSet *owners)
{
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    // A committed allocation from a heap covers the entire heap. Freeze its live
    // public resources here so a later removal cannot invalidate this work.
    NSMutableSet *heaps = [NSMutableSet set];
    for (id item in owners) {
        if (object_getClass(item) == xMetalHeap.class) [heaps addObject:item];
        else if (residentStorage(object_getClass(item))) {
            auto heap = [(xMetalBuffer *)item heap];
            if (heap) [heaps addObject:heap];
        }
    }
    for (xMetalHeap *heap in heaps) [owners addObjectsFromArray:xMetalHeapArguments(heap)];
#else
    (void)owners;
#endif
}
