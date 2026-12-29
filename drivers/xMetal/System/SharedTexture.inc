// SPDX-License-Identifier: BSD-2-Clause-Patent
@interface xMetalSharedTextureHandle : MTLSharedTextureHandle
- (instancetype)initWithTexture:(xMetalTexture *)texture;
- (xMetalTexture *)newTextureForDevice:(xMetalDevice *)device;
@end

@implementation xMetalSharedTextureHandle {
    xMetalTexture *_local;
    IOSurface *_surface;
    MTLTextureDescriptor *_layout;
    xMetalDevice *_owner;
    NSString *_name;
}
+ (BOOL)supportsSecureCoding { return YES; }
- (id<MTLDevice>)device { return (id)_owner; }
- (NSString *)label { return _name; }
- (instancetype)initWithTexture:(xMetalTexture *)texture
{
    if (!texture.shareable || !(self=[super init])) return nil;
    _owner=texture.device;
    _layout=texture.sharingDescriptor;
    _local=texture;
    _surface=(__bridge IOSurface *)texture.iosurface;
    _name=[texture.label copy];
    return self;
}
- (void)encodeWithCoder:(NSCoder *)coder
{
    [coder encodeObject:_surface forKey:@"surface"];
    [coder encodeInt64:_owner.registryID forKey:@"registry"];
    [coder encodeInteger:_layout.pixelFormat forKey:@"format"];
    [coder encodeInteger:_layout.usage forKey:@"usage"];
    [coder encodeInteger:_layout.resourceOptions forKey:@"options"];
    [coder encodeBool:_layout.allowGPUOptimizedContents forKey:@"optimized"];
    [coder encodeObject:_name forKey:@"label"];
}
- (instancetype)initWithCoder:(NSCoder *)coder
{
    if (!(self=[super init])) return nil;
    _owner=xMetalSharingDevice([coder decodeInt64ForKey:@"registry"]);
    _surface=[coder decodeObjectOfClass:IOSurface.class forKey:@"surface"];
    if (!_owner || !_surface) return nil;
    auto format=MTLPixelFormat([coder decodeIntegerForKey:@"format"]);
    if (!fourCC(format) || fourCC(format)!=_surface.pixelFormat) return nil;
    _layout=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:_surface.width
                                                             height:_surface.height mipmapped:NO];
    _layout.usage=MTLTextureUsage([coder decodeIntegerForKey:@"usage"]);
    _layout.resourceOptions=MTLResourceOptions([coder decodeIntegerForKey:@"options"]);
    _layout.allowGPUOptimizedContents=[coder decodeBoolForKey:@"optimized"];
    _name=[[coder decodeObjectOfClass:NSString.class forKey:@"label"] copy];
    return descriptorOK(_layout) ? self : nil;
}
- (xMetalTexture *)newTextureForDevice:(xMetalDevice *)device
{
    if (device!=_owner) return nil;
    @synchronized (self) {
        if (_local) return [_local newSharedAlias];
        _local=[device newTextureWithDescriptor:_layout iosurface:(__bridge IOSurfaceRef)_surface plane:0];
        _local.sharingDescriptor=_layout;
        return _local;
    }
}
@end

@implementation xMetalTexture (ShareHandle)
- (MTLSharedTextureHandle *)newSharedTextureHandle
{
    return [[xMetalSharedTextureHandle alloc] initWithTexture:self];
}
@end

@implementation xMetalDevice (SharedTextures)
- (id<MTLTexture>)newSharedTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
{
    if (object_getClass(descriptor)!=object_getClass([MTLTextureDescriptor new])) return nil;
    MTLTextureDescriptor *d=[descriptor copy];
    if (!self.registryID || !descriptorOK(d) || (d.height&3) || d.cpuCacheMode!=MTLCPUCacheModeDefaultCache) return nil;
    const NSUInteger pixel=d.pixelFormat==MTLPixelFormatRGBA16Float ? 8 : 4;
    const NSUInteger alignment=std::max(16*pixel,NSUInteger(getpagesize())/(d.height&-d.height));
    const NSUInteger pitch=(pixel*d.width+alignment-1)&~(alignment-1);
    if (pitch>self.maxBufferLength/d.height) return nil;
    auto surface=[[IOSurface alloc] initWithProperties:@{
        IOSurfacePropertyKeyWidth:@(d.width),IOSurfacePropertyKeyHeight:@(d.height),
        IOSurfacePropertyKeyPixelFormat:@(fourCC(d.pixelFormat)),IOSurfacePropertyKeyBytesPerElement:@(pixel),
        IOSurfacePropertyKeyBytesPerRow:@(pitch),IOSurfacePropertyKeyAllocSize:@(pitch*d.height)
    }];
    if (!surface) return nil;
    auto t=[self newTextureWithDescriptor:d iosurface:(__bridge IOSurfaceRef)surface plane:0];
    t.sharingDescriptor=d;
    return (id)t;
}
- (id<MTLTexture>)newSharedTextureWithHandle:(MTLSharedTextureHandle *)handle
{
    if (object_getClass(handle)!=xMetalSharedTextureHandle.class) return nil;
    auto t=[(xMetalSharedTextureHandle *)handle newTextureForDevice:self];
    t.label=handle.label;
    return (id)t;
}
@end
