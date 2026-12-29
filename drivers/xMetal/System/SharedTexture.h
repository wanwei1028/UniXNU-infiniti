// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import "../xMetal.h"

inline xMetalDevice *xMetalSharingDevice(uint64_t identifier,xMetalDevice *device=nil)
{
    static NSMapTable *devices=[NSMapTable strongToWeakObjectsMapTable];
    @synchronized (devices) {
        if (!identifier) return nil;
        if (device) [devices setObject:device forKey:@(identifier)];
        return [devices objectForKey:@(identifier)];
    }
}

@interface xMetalTexture ()
@property(nonatomic,copy) MTLTextureDescriptor *sharingDescriptor;
- (xMetalTexture *)newSharedAlias;
@end
