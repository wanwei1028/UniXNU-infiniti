// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalResourceID.h"

@interface xMetalResourceKey : NSObject
@property(nonatomic) uint64_t value;
@property(nonatomic,strong) NSMapTable<NSNumber *,id> *table;
@end
@implementation xMetalResourceKey
- (void)dealloc
{
    @synchronized (_table) { [_table removeObjectForKey:@(_value)]; }
}
@end

static char resourceDirectory, resourceKey;

@interface xMetalTextureViewRecord : NSObject
- (xMetalTexture *)resolve;
@end

static NSMapTable<NSNumber *,id> *resourceTable(xMetalDevice *device)
{
    @synchronized (device) {
        NSMapTable *table=objc_getAssociatedObject(device,&resourceDirectory);
        if (!table) {
            table=[NSMapTable strongToWeakObjectsMapTable];
            objc_setAssociatedObject(device,&resourceDirectory,table,OBJC_ASSOCIATION_RETAIN);
        }
        return table;
    }
}

static uint64_t reserveResourceIDs(NSUInteger count)
{
    static std::atomic<uint64_t> next{1};
    auto base=next.load(std::memory_order_relaxed);
    while (count && count<=UINT64_MAX-base)
        if (next.compare_exchange_weak(base,base+count,std::memory_order_relaxed)) return base;
    return 0;
}

MTLResourceID xMetalIDForResource(xMetalDevice *device,id object)
{
    if (!device || !object || [(id<MTLResource>)object device]!=(id)device) return {};
    xMetalResourceKey *key=objc_getAssociatedObject(object,&resourceKey);
    if (!key) @synchronized (device) {
        key=objc_getAssociatedObject(object,&resourceKey);
        if (!key) {
            NSMapTable *table=resourceTable(device);
            key=[xMetalResourceKey new];
            key.value=reserveResourceIDs(1);
            if (!key.value) return {};
            key.table=table;
            @synchronized (table) { [table setObject:object forKey:@(key.value)]; }
            objc_setAssociatedObject(object,&resourceKey,key,OBJC_ASSOCIATION_RETAIN);
        }
    }
    return {key.value};
}

id xMetalResolveResourceID(xMetalDevice *device,MTLResourceID ident)
{
    if (!device || !ident._impl) return nil;
    NSMapTable *table=objc_getAssociatedObject(device,&resourceDirectory);
    id item=nil;
    @synchronized (table) { item=[table objectForKey:@(ident._impl)]; }
    return object_getClass(item)==xMetalTextureViewRecord.class ? [(xMetalTextureViewRecord *)item resolve] : item;
}
