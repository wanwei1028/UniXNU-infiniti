// SPDX-License-Identifier: BSD-2-Clause-Patent
@implementation xMetalTextureViewRecord {
    __weak xMetalTexture *_texture, *_cached;
    __weak xMetalBuffer *_buffer;
    MTLTextureViewDescriptor *_view;
    MTLTextureDescriptor *_layout;
    NSUInteger _offset, _pitch;
}
- (instancetype)initWithTexture:(xMetalTexture *)texture view:(MTLTextureViewDescriptor *)descriptor
{
    if ((self=[super init])) {
        _texture=texture;
        _view=[descriptor copy];
    }
    return self;
}
- (instancetype)initWithBuffer:(xMetalBuffer *)buffer layout:(MTLTextureDescriptor *)layout
                        offset:(NSUInteger)offset pitch:(NSUInteger)pitch
{
    if ((self=[super init])) {
        _buffer=buffer;
        _layout=[layout copy];
        _offset=offset;
        _pitch=pitch;
    }
    return self;
}
- (xMetalTexture *)resolve
{
    @synchronized (self) {
        xMetalTexture *t=_cached;
        if (t) return t;
        if (_layout) t=[_buffer newTextureWithDescriptor:_layout offset:_offset bytesPerRow:_pitch];
        else if (_view) t=[_texture newTextureViewWithDescriptor:_view];
        else return _texture;
        _cached=t;
        return t;
    }
}
@end

@interface xMetalResourceViewPool : NSObject <MTLResourceViewPool> {
@protected
    MTLResourceID _baseResourceID;
    id<MTLDevice> _device;
    NSString *_label;
}
@property(nonatomic,readonly) MTLResourceID baseResourceID;
@property(nonatomic,readonly) NSUInteger resourceViewCount;
@property(nonatomic,readonly) id<MTLDevice> device;
@property(nonatomic,readonly) NSString *label;
@end
@implementation xMetalResourceViewPool
@synthesize baseResourceID=_baseResourceID, device=_device, label=_label;
- (NSUInteger)resourceViewCount { return 0; }
- (MTLResourceID)copyResourceViewsFromPool:(id<MTLResourceViewPool>)sourcePool sourceRange:(NSRange)sourceRange
                          destinationIndex:(NSUInteger)destinationIndex
{
    (void)sourcePool; (void)sourceRange; (void)destinationIndex;
    return {0};
}
@end

@interface xMetalTextureViewPool : xMetalResourceViewPool <MTLTextureViewPool>
@end
@implementation xMetalTextureViewPool {
    NSMapTable<NSNumber *,id> *_table;
    std::vector<xMetalTextureViewRecord *> _views;
}
- (MTLResourceID)baseResourceID { return _baseResourceID; }
- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (instancetype)initWithDevice:(xMetalDevice *)device descriptor:(MTLResourceViewPoolDescriptor *)descriptor
{
    if (!(self=[super init])) return nil;
    const auto count=descriptor.resourceViewCount;
    if (!count || count>device.maxBufferLength/sizeof(id)) return nil;
    try { _views.resize(count); }
    catch (const std::bad_alloc &) { return nil; }
    _baseResourceID={reserveResourceIDs(count)};
    if (!_baseResourceID._impl) return nil;
    _device=(id)device;
    _label=[descriptor.label copy];
    _table=resourceTable(device);
    return self;
}
- (void)dealloc
{
    @synchronized (_table) {
        for (size_t i=0;i<_views.size();++i)
            if (_views[i]) [_table removeObjectForKey:@(_baseResourceID._impl+i)];
    }
}
- (NSUInteger)resourceViewCount { return _views.size(); }
- (void)store:(xMetalTextureViewRecord *)view at:(NSUInteger)i
{
    _views[i]=view;
    auto key=@(_baseResourceID._impl+i);
    if (view) [_table setObject:view forKey:key];
    else [_table removeObjectForKey:key];
}
- (MTLResourceID)install:(xMetalTextureViewRecord *)view at:(NSUInteger)i
{
    if (i>=_views.size() || ![view resolve])
        [NSException raise:NSInvalidArgumentException format:@"Invalid texture view or pool index"];
    @synchronized (_table) { [self store:view at:i]; }
    return {_baseResourceID._impl+i};
}
- (MTLResourceID)setTextureView:(id<MTLTexture>)texture atIndex:(NSUInteger)i
{
    if (object_getClass(texture)!=xMetalTexture.class || texture.device!=_device || texture.isFramebufferOnly ||
        texture.storageMode==MTLStorageModeMemoryless)
        [NSException raise:NSInvalidArgumentException format:@"Invalid texture for view pool"];
    return [self install:[[xMetalTextureViewRecord alloc] initWithTexture:(id)texture view:nil] at:i];
}
- (MTLResourceID)setTextureView:(id<MTLTexture>)texture descriptor:(MTLTextureViewDescriptor *)d atIndex:(NSUInteger)i
{
    if (object_getClass(texture)!=xMetalTexture.class || texture.device!=_device ||
        texture.isFramebufferOnly || texture.storageMode==MTLStorageModeMemoryless ||
        object_getClass(d)!=object_getClass([MTLTextureViewDescriptor new]))
        [NSException raise:NSInvalidArgumentException format:@"Invalid texture or view descriptor"];
    return [self install:[[xMetalTextureViewRecord alloc] initWithTexture:(id)texture view:d] at:i];
}
- (MTLResourceID)setTextureViewFromBuffer:(id<MTLBuffer>)buffer descriptor:(MTLTextureDescriptor *)d
                                   offset:(NSUInteger)offset bytesPerRow:(NSUInteger)pitch atIndex:(NSUInteger)i
{
    if (object_getClass(buffer)!=xMetalBuffer.class || buffer.device!=_device ||
        object_getClass(d)!=object_getClass([MTLTextureDescriptor new]))
        [NSException raise:NSInvalidArgumentException format:@"Invalid buffer or texture descriptor"];
    auto view=[[xMetalTextureViewRecord alloc] initWithBuffer:(id)buffer layout:d offset:offset pitch:pitch];
    return [self install:view at:i];
}
- (MTLResourceID)copyResourceViewsFromPool:(id<MTLResourceViewPool>)pool sourceRange:(NSRange)r
                          destinationIndex:(NSUInteger)index
{
    if (object_getClass(pool)!=xMetalTextureViewPool.class || pool.device!=_device ||
        r.location>pool.resourceViewCount || r.length>pool.resourceViewCount-r.location ||
        index>=_views.size() || r.length>_views.size()-index)
        [NSException raise:NSInvalidArgumentException format:@"Invalid texture pool copy"];
    auto source=(xMetalTextureViewPool *)pool;
    @synchronized (_table) {
        const bool reverse=source==self && index>r.location;
        for (NSUInteger j=0;j<r.length;++j) {
            const auto i=reverse ? r.length-j-1 : j;
            [self store:source->_views[r.location+i] at:index+i];
        }
    }
    return {_baseResourceID._impl+index};
}
@end

@implementation xMetalDevice (TextureViewPools)
- (id<MTLTextureViewPool>)newTextureViewPoolWithDescriptor:(MTLResourceViewPoolDescriptor *)d error:(NSError **)error
{
    if (error) *error=nil;
    if (object_getClass(d)==object_getClass([MTLResourceViewPoolDescriptor new])) {
        auto pool=[[xMetalTextureViewPool alloc] initWithDevice:self descriptor:[d copy]];
        if (pool) return pool;
    }
    if (error) *error=[NSError errorWithDomain:NSPOSIXErrorDomain code:EINVAL userInfo:nil];
    return nil;
}
@end
