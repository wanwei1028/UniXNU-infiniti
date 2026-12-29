// SPDX-License-Identifier: BSD-2-Clause-Patent
// A840 maps whole BOs. A sparse texture ID identifies a virtual image,
// never a GPU address. Each shader use gets a new read-only snapshot built
// from the same page mappings as a blit, after earlier queue operations.
namespace sparse4 {
using namespace xmetal::driver;
struct Page {
    xMetalHeap *heap=nil;
    std::shared_ptr<Buffer> storage;
};
struct Plane {
    NSUInteger base=0,cols=0,rows=0;
    NSUInteger page(NSUInteger x,NSUInteger y,NSUInteger slice) const {
        return base+(slice*rows+y)*cols+x;
    }
};
NSUInteger texelBytes(MTLPixelFormat format)
{
    switch (format) {
    case MTLPixelFormatRGBA32Float: return 16;
    case MTLPixelFormatRGBA16Unorm: case MTLPixelFormatRGBA16Float:
    case MTLPixelFormatRG32Float: case MTLPixelFormatRG32Uint: return 8;
    case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatBGRA8Unorm:
    case MTLPixelFormatRGBA8Unorm_sRGB: case MTLPixelFormatBGRA8Unorm_sRGB:
    case MTLPixelFormatRGB10A2Unorm:
    case MTLPixelFormatRG16Unorm: case MTLPixelFormatRG16Float: case MTLPixelFormatRG16Uint:
    case MTLPixelFormatR32Float: return 4;
    case MTLPixelFormatRG8Unorm:
    case MTLPixelFormatR16Unorm: case MTLPixelFormatR16Float: case MTLPixelFormatR16Uint: return 2;
    case MTLPixelFormatR8Unorm:
    case MTLPixelFormatR8Snorm: return 1;
    default: return 0;
    }
}
NSUInteger extent(NSUInteger base,NSUInteger level) { return std::max<NSUInteger>(1,base>>level); }
NSUInteger planesPerLevel(id image,NSUInteger level)
{
    id<MTLTexture> t=image;
    return t.textureType==MTLTextureType3D ? extent(t.depth,level) : textureSlices(t.textureType,t.arrayLength);
}
bool layeredMips(MTLTextureType type,NSUInteger levels)
{
    return levels>1 && (type==MTLTextureType2DArray || type==MTLTextureType3D || cubeTextureType(type));
}
bool layeredLayout(MTLTextureDescriptor *d,xmetal::a8xx::ImageLayout &out)
{
    using namespace xmetal::a8xx;
    ImageSpec spec{colorImageFormat(d.pixelFormat),Placement::Linear,uint32_t(d.width),
                   uint32_t(d.height),Sampled};
    spec.levels=uint32_t(d.mipmapLevelCount);
    const bool volume=d.textureType==MTLTextureType3D;
    const auto layers=volume ? d.depth : textureSlices(d.textureType,d.arrayLength);
    if (!layers || layers>maxSampleLayers ||
        (cubeTextureType(d.textureType) && (d.width!=d.height || !cubeSampleFormat(spec.format)))) return false;
    const bool ok=volume ? layoutVolumeMips(spec,uint32_t(layers),out) :
        layoutLayeredMips(spec,uint32_t(layers),out);
    return ok && !out.pixelOffset && out.alignment && !(sm8850gpu::blit::pageBytes%out.alignment) &&
           out.bytes<=UINT32_MAX;
}
// Keep layered and volume mip allocations internal. Other texture APIs use the
// single-level slice formula and must never receive this private image.
xMetalTexture *snapshotImage(xMetalDevice *device,MTLTextureDescriptor *d)
{
    if (!layeredMips(d.textureType,d.mipmapLevelCount)) return [device newTextureWithDescriptor:d];
    xmetal::a8xx::ImageLayout l{};
    if (!layeredLayout(d,l) || l.bytes>device.maxBufferLength) return nil;
    auto storage=[device newBufferWithLength:l.bytes options:MTLResourceStorageModeShared];
    return storage ? [[xMetalTexture alloc] initWithStorage:storage descriptor:d bytesPerRow:l.rowBytes] : nil;
}
bool layout(xMetalTexture *image,NSUInteger level,NSUInteger slice,NSUInteger &offset,NSUInteger &pitch)
{
    if (level>=image.mipmapLevelCount || slice>=planesPerLevel(image,level)) return false;
    if (layeredMips(image.textureType,image.mipmapLevelCount)) {
        if (image.mipRoot!=image || image.mipBase || !image.backing || image.buffer || image.bufferOffset ||
            image.storageMode!=MTLStorageModeShared || image.usage!=MTLTextureUsageShaderRead) return false;
        auto spec=mipImage(image);
        spec.baseLevel=uint32_t(level);
        spec.viewLevels=1;
        xmetal::a8xx::ImageLayout l{};
        // FDL needs the original depth even when querying a smaller mip.
        const auto layers=uint32_t(planesPerLevel(image,0));
        const bool ok=image.textureType==MTLTextureType3D ? xmetal::a8xx::layoutVolumeMips(spec,layers,l) :
            xmetal::a8xx::layoutLayeredMips(spec,layers,l);
        if (!ok || l.bytes!=image.backing->length()) return false;
        pitch=l.rowBytes;
        offset=NSUInteger(l.layerBytes)*slice+l.pixelOffset;
        return offset<=l.bytes && pitch<=(l.bytes-offset)/extent(image.height,level);
    }
    if (![image mip:level offset:&offset pitch:&pitch]) return false;
    if (slice) {
        const auto layer=LinearSliceLayout::measure(pitch,image.height);
        if (!layer.contains(image.backing->length(),offset,slice,1)) return false;
        offset+=slice*layer.stride;
    }
    return true;
}
}

@interface xMetalDevice (SparseLayout)
- (BOOL)measureTexture:(MTLTextureDescriptor *)d length:(NSUInteger *)length bytesPerRow:(NSUInteger *)row;
@end

@interface xMetalHeap (SparseStorage)
- (NSUInteger)sparsePageBytes;
- (BOOL)reserveSparsePages:(const std::vector<NSUInteger> &)offsets bytes:(NSUInteger)bytes
                    output:(std::vector<std::shared_ptr<xmetal::driver::Buffer>> &)output;
@end

@interface xMetal4SparseResource : NSObject {
@public
    // Protected by the owning device, including cross-queue mapping copies.
    std::vector<sparse4::Page> pages;
    std::atomic<int> _responsibleProcess;
}
@property(nonatomic,readonly) xMetalDevice *device;
@property(nonatomic,readonly) NSUInteger pageBytes,columns,rows;
@property(nonatomic,readonly) MTLResourceOptions resourceOptions;
@property(atomic,copy) NSString *label;
@end

@implementation xMetal4SparseResource
- (instancetype)initWithDevice:(xMetalDevice *)device page:(NSUInteger)page columns:(NSUInteger)columns
                          rows:(NSUInteger)rows options:(MTLResourceOptions)options
{
    if (!page || !columns || !rows || columns>NSUIntegerMax/rows || !(self=[super init])) return nil;
    const auto hazard=options&MTLResourceHazardTrackingModeMask;
    if ((options&~MTLResourceHazardTrackingModeMask)!=MTLResourceStorageModePrivate ||
        (hazard && hazard!=MTLResourceHazardTrackingModeTracked && hazard!=MTLResourceHazardTrackingModeUntracked))
        return nil;
    std::atomic_init(&_responsibleProcess, 0);
    _device=device;
    _pageBytes=page;
    _columns=columns;
    _rows=rows;
    _resourceOptions=hazard ? options : options|MTLResourceHazardTrackingModeTracked;
    try { pages.resize(columns*rows); }
    catch (const std::bad_alloc &) { return nil; }
    return self;
}
- (unsigned long long)protectionOptions { return 0; }
- (int)responsibleProcess { return _responsibleProcess.load(std::memory_order_acquire); }
- (void)setResponsibleProcess:(int)pid { _responsibleProcess.store(pid, std::memory_order_release); }
- (uint64_t)gpuAddress { return 0; }
- (NSUInteger)allocatedSize { return 0; }
- (MTLStorageMode)storageMode { return MTLStorageModePrivate; }
- (MTLCPUCacheMode)cpuCacheMode { return MTLCPUCacheModeDefaultCache; }
- (MTLHazardTrackingMode)hazardTrackingMode
{
    return MTLHazardTrackingMode((_resourceOptions&MTLResourceHazardTrackingModeMask)>>MTLResourceHazardTrackingModeShift);
}
- (id<MTLHeap>)heap { return nil; }
- (NSUInteger)heapOffset { return 0; }
- (BOOL)isAliasable { return NO; }
- (void)makeAliasable
{
    [NSException raise:NSInvalidArgumentException format:@"Use sparse mapping operations to alias tiles"];
}
// Ordinary encoders can query storage, but the address range has no BO.
- (Buffer *)backing { return nullptr; }
- (std::shared_ptr<Buffer>)pinBacking { return {}; }
- (MTLResourceID)gpuResourceID { return {}; }
@end

@interface xMetal4SparseBuffer : xMetal4SparseResource
@property(nonatomic,readonly) NSUInteger length;
@end
@implementation xMetal4SparseBuffer
- (instancetype)initWithDevice:(xMetalDevice *)device length:(NSUInteger)length
                       options:(MTLResourceOptions)options pageSize:(MTLSparsePageSize)size
{
    auto page=[device sparseTileSizeInBytesForSparsePageSize:size];
    if (!page || !length || length>device.maxBufferLength ||
        !(self=[super initWithDevice:device page:page columns:1+(length-1)/page rows:1 options:options])) return nil;
    _length=length;
    return self;
}
- (MTLBufferSparseTier)sparseBufferTier { return MTLBufferSparseTier1; }
- (MTLGPUAddress)gpuAddress { return 0; }
- (void *)contents { return nullptr; }
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d offset:(NSUInteger)o bytesPerRow:(NSUInteger)p
{
    (void)d; (void)o; (void)p;
    return nil;
}
@end

@interface xMetal4SparseTexture : xMetal4SparseResource {
@public
    std::array<sparse4::Plane,15> planes;
}
@property(nonatomic,readonly) NSUInteger width,height,arrayLength,mipmapLevelCount,slices;
@property(nonatomic,readonly) MTLTextureType textureType;
@property(nonatomic,readonly) MTLSize tile;
@property(nonatomic,readonly) MTLPixelFormat pixelFormat;
@property(nonatomic,readonly) MTLTextureUsage usage;
@end
@implementation xMetal4SparseTexture
- (instancetype)initWithDevice:(xMetalDevice *)device descriptor:(MTLTextureDescriptor *)d
{
    using namespace sparse4;
    const auto type=d.textureType;
    const bool cube=cubeTextureType(type),array=type==MTLTextureType2DArray || type==MTLTextureTypeCubeArray;
    const bool volume=type==MTLTextureType3D;
    const auto slices=volume ? d.depth : textureSlices(type,d.arrayLength);
    if ((!cube && !volume && type!=MTLTextureType2D && type!=MTLTextureType2DArray) ||
        !d.width || !d.height || d.width>16384 || d.height>16384 || (cube && d.width!=d.height) ||
        (!volume && d.depth!=1) || !d.mipmapLevelCount || d.mipmapLevelCount>15 || !slices || slices>2048 ||
        (!array && d.arrayLength!=1) || !(std::max({d.width,d.height,d.depth})>>(d.mipmapLevelCount-1)) ||
        d.sampleCount!=1 ||
        (d.usage&~MTLTextureUsageShaderRead) || d.compressionType!=MTLTextureCompressionTypeLossless ||
        !isIdentitySwizzle(d.swizzle) || !texelBytes(d.pixelFormat)) return nil;
    if (d.mipmapLevelCount>1 && !xmetal::a8xx::privateMipFormat(colorImageFormat(d.pixelFormat)) &&
        d.pixelFormat!=MTLPixelFormatRGBA8Unorm_sRGB && d.pixelFormat!=MTLPixelFormatBGRA8Unorm_sRGB) return nil;
    auto page=[device sparseTileSizeInBytesForSparsePageSize:d.placementSparsePageSize];
    auto shape=[device sparseTileSizeWithTextureType:type pixelFormat:d.pixelFormat
                                       sampleCount:1 sparsePageSize:d.placementSparsePageSize];
    if (!page || !shape.width || !shape.height || shape.width*shape.height*texelBytes(d.pixelFormat)!=page)
        return nil;
    if (layeredMips(type,d.mipmapLevelCount)) {
        xmetal::a8xx::ImageLayout l{};
        if (!layeredLayout(d,l) || l.bytes>device.maxBufferLength) return nil;
    }
    // Single-level volumes use the public allocator. The base stride also
    // occupies the four-bit minimum stride field in that case.
    if (volume && d.mipmapLevelCount==1) {
        MTLTextureDescriptor *dense=[d copy];
        dense.placementSparsePageSize=MTLSparsePageSize(0);
        dense.storageMode=MTLStorageModeShared;
        dense.usage=MTLTextureUsageShaderRead;
        NSUInteger length=0,pitch=0;
        if (!dense || ![device measureTexture:dense length:&length bytesPerRow:&pitch]) return nil;
    }
    // No packed mip tail. Each mip, array member, z plane or cube face has its
    // own complete tile grid. Its final row/column can be partial.
    NSUInteger count=0;
    std::array<Plane,15> layout{};
    for (NSUInteger level=0;level<d.mipmapLevelCount;++level) {
        auto &plane=layout[level];
        plane={count,1+(extent(d.width,level)-1)/shape.width,1+(extent(d.height,level)-1)/shape.height};
        count+=plane.cols*plane.rows*(volume ? extent(slices,level) : slices);
    }
    if (count>device.maxBufferLength/sizeof(Page) ||
        !(self=[super initWithDevice:device page:page columns:count rows:1 options:d.resourceOptions])) return nil;
    planes=layout;
    _textureType=type;
    _mipmapLevelCount=d.mipmapLevelCount;
    _arrayLength=d.arrayLength;
    _slices=slices;
    _tile=shape;
    _width=d.width;
    _height=d.height;
    _pixelFormat=d.pixelFormat;
    _usage=d.usage;
    return self;
}
- (NSUInteger)depth { return _textureType==MTLTextureType3D ? _slices : 1; }
- (NSUInteger)sampleCount { return 1; }
- (NSUInteger)firstMipmapInTail { return _mipmapLevelCount; }
- (NSUInteger)tailSizeInBytes { return 0; }
- (MTLResourceID)gpuResourceID { return xMetalIDForResource(self.device,self); }
- (BOOL)isSparse { return YES; }
// No packed tails or shader writes.
- (MTLTextureSparseTier)sparseTextureTier { return MTLTextureSparseTierNone; }
- (BOOL)isFramebufferOnly { return NO; }
- (BOOL)isShareable { return NO; }
- (BOOL)allowGPUOptimizedContents { return NO; }
- (MTLTextureCompressionType)compressionType { return MTLTextureCompressionTypeLossless; }
- (MTLTextureSwizzleChannels)swizzle { return MTLTextureSwizzleChannelsDefault; }
- (NSUInteger)bufferOffset { return 0; }
- (NSUInteger)bufferBytesPerRow { return 0; }
- (NSUInteger)parentRelativeLevel { return 0; }
- (NSUInteger)parentRelativeSlice { return 0; }
- (id<MTLBuffer>)buffer { return nil; }
- (id<MTLTexture>)parentTexture { return nil; }
- (id<MTLResource>)rootResource { return nil; }
- (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)format { (void)format; return nil; }
@end

namespace sparse4 {
bool resource(id object)
{
    return object_getClass(object)==xMetal4SparseBuffer.class || object_getClass(object)==xMetal4SparseTexture.class;
}
id texture(xMetalDevice *device,MTLTextureDescriptor *d)
{
    return [[xMetal4SparseTexture alloc] initWithDevice:device descriptor:d];
}

bool bounds(NSUInteger first,NSUInteger length,NSUInteger limit)
{
    return length && first<limit && length<=limit-first;
}

struct End {
    id object=nil;
    NSUInteger offset=0,pitch=0;
    MTLOrigin origin{};
    NSUInteger level=0,slice=0;
    bool texture=false;
    NSUInteger texel=0;

    static End buffer(id b,NSUInteger offset,NSUInteger pitch=0) { return {b,offset,pitch}; }
    static End image(id t,NSUInteger slice,NSUInteger level,MTLOrigin origin={})
    {
        return {t,0,0,origin,level,slice,true};
    }
    static End plane(id t,NSUInteger index,NSUInteger level)
    {
        return [(id<MTLTexture>)t textureType]==MTLTextureType3D ?
            image(t,0,level,MTLOriginMake(0,0,index)) : image(t,index,level);
    }
    bool valid(xMetalDevice *device,NSSet *residents,NSUInteger bytes,NSUInteger rows)
    {
        const auto cls=object_getClass(object);
        if (texture ? (cls!=xMetal4SparseTexture.class && cls!=xMetalTexture.class) :
                      (cls!=xMetal4SparseBuffer.class && cls!=xMetalBuffer.class)) return false;
        auto r=(id<MTLResource>)object;
        if (r.device!=(id)device || r.isAliasable || (![residents containsObject:object] &&
            (!r.heap || ![residents containsObject:r.heap]))) return false;
        if (texture) {
            auto t=(id<MTLTexture>)object;
            texel=texelBytes(t.pixelFormat);
            const bool volume=t.textureType==MTLTextureType3D;
            // Public 3D slices are always zero. Use the z plane internally.
            if (volume) {
                if (slice) return false;
                slice=origin.z;
            }
            if (level>=t.mipmapLevelCount || slice>=planesPerLevel(t,level) || (!volume && origin.z) ||
                (!volume && t.textureType!=MTLTextureType2D && t.textureType!=MTLTextureType2DArray &&
                 !cubeTextureType(t.textureType)) ||
                t.sampleCount!=1 || !texel || bytes%texel || !bounds(origin.x,bytes/texel,extent(t.width,level)) ||
                !bounds(origin.y,rows,extent(t.height,level))) return false;
            if (cls==xMetal4SparseTexture.class) return ((origin.x*texel)&3)==0;
            auto image=(xMetalTexture *)object;
            if (image.storageMode!=MTLStorageModeShared || image.isFramebufferOnly ||
                !image.backing || !layout(image,level,slice,offset,pitch)) return false;
            offset+=origin.y*pitch+origin.x*texel;
            return ((offset|pitch)&3)==0;
        }
        auto length=[(id<MTLBuffer>)object length];
        if ((offset|pitch)&3 || !bounds(offset,bytes,length)) return false;
        return rows==1 || (pitch>=bytes && rows-1<=(length-offset-bytes)/pitch);
    }
    // Return the maximal contiguous portion of this row in one physical BO.
    // A null page is a legitimate hole. A nonresident page is an error.
    bool span(NSUInteger x,NSUInteger y,NSUInteger &length,const Buffer *&out,NSUInteger &at,
              std::vector<std::shared_ptr<Buffer>> &pins) const
    {
        at=offset+y*pitch+x;
        if (!resource(object)) {
            out=[object backing];
            return out!=nullptr;
        }
        auto sparse=(xMetal4SparseResource *)object;
        NSUInteger index=0;
        if (!texture) {
            index=at/sparse.pageBytes;
            at%=sparse.pageBytes;
            length=std::min(length,sparse.pageBytes-at);
        } else {
            auto tile=[(xMetal4SparseTexture *)object tile];
            auto column=origin.x+x/texel,row=origin.y+y;
            index=((xMetal4SparseTexture *)object)->planes[level].page(column/tile.width,row/tile.height,slice);
            at=((row%tile.height)*tile.width+column%tile.width)*texel;
            length=std::min(length,(tile.width-column%tile.width)*texel);
        }
        if (index>=sparse->pages.size()) return false;
        const auto &page=sparse->pages[index];
        out=page.storage.get();
        if (!out) return true;
        if (!ArgumentResidency::includes(page.heap)) return false;
        if (pins.empty() || pins.back()!=page.storage) pins.push_back(page.storage);
        return true;
    }
};

struct Transfer {
    End src,dst;
    NSUInteger bytes,rows=1;
    uint8_t fill=0;
    bool valid=true,fillOnly=false;
    NSUInteger depth=1,imageStride=0;
    Transfer plane(NSUInteger z) const {
        auto p=*this;
        for (auto *end:{&p.src,&p.dst}) {
            if (end->texture) end->origin.z+=z;
            else end->offset+=imageStride*z;
        }
        p.depth=1;
        return p;
    }
    static Transfer image(End from,End to,MTLSize size,NSUInteger imageBytes=0,MTLBlitOption options=MTLBlitOptionNone)
    {
        const auto pitch=from.texture ? to.pitch : from.pitch;
        id image=from.texture ? from.object : to.object;
        if (object_getClass(image)!=xMetal4SparseTexture.class && object_getClass(image)!=xMetalTexture.class)
            return {from,to,0};
        const auto texel=texelBytes([(id<MTLTexture>)image pixelFormat]);
        bool valid=size.depth && size.depth<=2048 && size.width && size.width<=16384 && size.height && size.height<=16384 &&
            texel && !options && (!imageBytes || pitch<=imageBytes/size.height);
        if ((!from.texture || !to.texture) && pitch<size.width*texel) valid=false;
        if (valid && size.depth>1) {
            for (const End *end:{&from,&to}) {
                if (end->texture) {
                    id<MTLTexture> t=end->object;
                    if ((object_getClass(t)!=xMetal4SparseTexture.class && object_getClass(t)!=xMetalTexture.class) ||
                        t.textureType!=MTLTextureType3D || end->slice || end->level>=t.mipmapLevelCount ||
                        !bounds(end->origin.z,size.depth,extent(t.depth,end->level))) valid=false;
                } else if (!imageBytes || imageBytes>(NSUIntegerMax-end->offset)/(size.depth-1)) valid=false;
            }
        }
        return {from,to,size.width*texel,size.height,0,valid,false,valid ? size.depth : 1,imageBytes};
    }
};
}

// Shared by the color copy and its optional compiler-generated descriptor.
// A graphics encoder requests the mask while recording, a specialized
// compute variant can request it after the copy was appended. Both see the
// same immutable page snapshot. No texture contents determine residency.
static char sparseFeedbackKey;
@interface xMetalSparseFootprint : NSObject
- (BOOL)capture:(xMetal4SparseTexture *)source;
- (xMetalTexture *)feedbackFor:(xMetalTexture *)source;
@end
@implementation xMetalSparseFootprint {
    xMetalTexture *_mask;
    std::vector<uint8_t> _holes;
    MTLSize _tile;
    std::array<sparse4::Plane,15> _planes;
}
- (BOOL)populate
{
    if (!_mask) return YES;
    if (!_mask.backing || !_mask.backing->contents()) return NO;
    const NSUInteger cpp=_mask.pixelFormat==MTLPixelFormatR8Unorm ? 1 : 4;
    for (NSUInteger l=0;l<_mask.mipmapLevelCount;++l) for (NSUInteger slice=0;slice<sparse4::planesPerLevel(_mask,l);++slice) {
        auto width=sparse4::extent(_mask.width,l),height=sparse4::extent(_mask.height,l);
        NSUInteger offset=0,pitch=0;
        if (!sparse4::layout(_mask,l,slice,offset,pitch) || pitch<width*cpp ||
            offset>_mask.backing->length() || pitch>(_mask.backing->length()-offset)/height) return NO;
        auto bytes=static_cast<uint8_t *>(_mask.backing->contents())+offset;
        memset(bytes,0,pitch*height);
        if (_holes.empty()) continue;
        for (NSUInteger y=0;y<height;++y)
            for (NSUInteger x=0;x<width;x+=_tile.width)
                if (_holes[_planes[l].page(x/_tile.width,y/_tile.height,slice)])
                    memset(bytes+y*pitch+x*cpp,255,std::min(width-x,_tile.width)*cpp);
    }
    return YES;
}
- (BOOL)capture:(xMetal4SparseTexture *)source
{
    _tile=source.tile;
    _planes=source->planes;
    _holes.resize(source->pages.size());
    for (size_t i=0;i<_holes.size();++i) _holes[i]=!source->pages[i].storage;
    return [self populate];
}
- (xMetalTexture *)feedbackFor:(xMetalTexture *)source
{
    if (_mask) return _mask;
    // The existing cube descriptor accepts RGBA formats. Its R channel
    // carries the same coverage convention, with all face strides intact.
    auto format=cubeTextureType(source.textureType) || source.mipmapLevelCount>1 ?
        MTLPixelFormatRGBA8Unorm : MTLPixelFormatR8Unorm;
    auto d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
        width:source.width height:source.height mipmapped:NO];
    d.textureType=source.textureType;
    d.depth=source.depth;
    d.arrayLength=source.arrayLength;
    d.mipmapLevelCount=source.mipmapLevelCount;
    d.storageMode=MTLStorageModeShared;
    d.usage=MTLTextureUsageShaderRead;
    _mask=sparse4::snapshotImage(source.device,d);
    if (![self populate]) _mask=nil;
    return _mask;
}
@end

xMetalTexture *xMetalSparseFeedback(xMetalTexture *source)
{
    if (object_getClass(source)!=xMetalTexture.class ||
        (source.textureType!=MTLTextureType2D && source.textureType!=MTLTextureType2DArray &&
         source.textureType!=MTLTextureType3D && !cubeTextureType(source.textureType)) || source.sampleCount!=1 || !source.backing || source.isAliasable ||
        source.isFramebufferOnly || (source.usage && !(source.usage&MTLTextureUsageShaderRead))) return nil;
    @synchronized (source.device) {
        xMetalSparseFootprint *plan=objc_getAssociatedObject(source,&sparseFeedbackKey);
        if (!plan) {
            // A fully backed image may also be passed to sparse_read.
            plan=[xMetalSparseFootprint new];
            objc_setAssociatedObject(source,&sparseFeedbackKey,plan,OBJC_ASSOCIATION_RETAIN);
        }
        return [plan feedbackFor:source];
    }
}

@interface xMetalSparseBlit : NSObject <xMetalRecordedWork>
@end
@implementation xMetalSparseBlit {
    std::vector<sparse4::Transfer> _transfers;
    xMetalDevice *_device;
    std::vector<std::shared_ptr<Buffer>> _pins;
    std::unique_ptr<Buffer> _pattern;
}
- (instancetype)initWithTransfer:(sparse4::Transfer)transfer device:(xMetalDevice *)device residents:(NSSet *)residents
{
    if (!(self=[super init])) return nil;
    _device=device;
    return [self addTransfer:transfer residents:residents] ? self : nil;
}
- (BOOL)addTransfer:(sparse4::Transfer)transfer residents:(NSSet *)residents
{
    if (!transfer.valid || !transfer.bytes || transfer.bytes%4 || !transfer.rows ||
        !transfer.depth || !_device) return NO;
    // Validate both ends for the entire volume before scheduling any copy.
    // Alias checks and the mapping lock must also span the full z range.
    try {
        if (_transfers.empty()) _transfers.reserve(transfer.depth);
        for (NSUInteger z=0;z<transfer.depth;++z) {
            auto &p=_transfers.emplace_back(transfer.plane(z));
            if (!p.dst.valid(_device,residents,p.bytes,p.rows) ||
                (!p.fillOnly && !p.src.valid(_device,residents,p.bytes,p.rows)) ||
                (p.src.texture && p.dst.texture &&
                 [(id<MTLTexture>)p.src.object pixelFormat]!=[(id<MTLTexture>)p.dst.object pixelFormat])) return NO;
        }
    } catch (const std::bad_alloc &) { return NO; }
    return YES;
}
- (IOReturn)appendToBatch:(Session::Batch &)batch
{
    try { return [self appendCopies:batch]; }
    catch (const std::bad_alloc &) { return kIOReturnNoMemory; }
}
- (IOReturn)appendCopies:(Session::Batch &)batch
{
    // Mapping and transfer work are ordered on the native command worker.
    // Retain the chosen pages independently until the submission retires.
    std::vector<Copy> copies;
    std::set<const Buffer *> reads,writes;
    @synchronized (_device) {
        for (const auto &t:_transfers) for (NSUInteger y=0;y<t.rows;++y) for (NSUInteger x=0;x<t.bytes;) {
            NSUInteger n=t.bytes-x,from=0,to=0;
            const Buffer *source=nullptr,*target=nullptr;
            if (!t.dst.span(x,y,n,target,to,_pins) ||
                (t.src.object && !t.src.span(x,y,n,source,from,_pins))) return kIOReturnBadArgument;
            if (target) {
                if (!source) {
                    if (!_pattern) {
                        auto length=std::min<NSUInteger>(t.bytes,262144);
                        if (auto error=_device.session->newBuffer(length,_pattern)) return error;
                        memset(_pattern->contents(),t.fill,length);
                    }
                    n=std::min<NSUInteger>(n,_pattern->length());
                    source=_pattern.get();
                    from=0;
                }
                if (reads.count(target) || writes.count(source) || source==target) return kIOReturnBadArgument;
                reads.insert(source);
                writes.insert(target);
                auto *last=copies.empty() ? nullptr : &copies.back();
                if (last && last->source==source && last->destination==target &&
                    last->sourceOffset+last->bytes==from && last->destinationOffset+last->bytes==to)
                    last->bytes+=n;
                else {
                    if (copies.size()>=maxCopies) return kIOReturnNoSpace;
                    copies.push_back({source,from,target,to,n});
                }
            }
            x+=n;
        }
    }
    // Keep the pairwise staged-host alias checks inside Batch::blit bounded.
    for (size_t i=0;i<copies.size();i+=512)
        if (auto err=batch.blit(copies.data()+i,std::min<size_t>(512,copies.size()-i))) return err;
    return kIOReturnSuccess;
}
@end

// One critical section covers every level, face and the matching
// feedback image. A concurrent mapping cannot tear a shader snapshot.
@interface xMetalSparseSnapshot : NSObject <xMetalRecordedWork> {
@public
    xMetal4SparseTexture *source;
    xMetalTexture *view;
    xMetalSparseFootprint *plan;
    xMetalSparseBlit *planes;
}
@end
@implementation xMetalSparseSnapshot
- (IOReturn)appendToBatch:(Session::Batch &)batch
{
    try {
        @synchronized (source.device) {
            if (![plan capture:source]) return kIOReturnBadArgument;
            return [planes appendToBatch:batch];
        }
    } catch (const std::bad_alloc &) { return kIOReturnNoMemory; }
}
@end

namespace sparse4 {
// Called from a native encoder during replay. The worker resolves the pages
// later, at the exact position of this operation, and pins them to retirement.
// No host read of the color image is permitted: a preceding GPU writer may
// still be in flight, even in this command buffer.
xMetalSparseSnapshot *prepareView(xMetalDevice *device,NSSet *resident,id item)
{
    if (object_getClass(item)!=xMetal4SparseTexture.class || ![resident containsObject:item]) return nil;
    xMetal4SparseTexture *source=item;
    if (source.device!=device) return nil;
    auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:source.pixelFormat
        width:source.width height:source.height mipmapped:NO];
    desc.textureType=source.textureType;
    desc.mipmapLevelCount=source.mipmapLevelCount;
    desc.depth=source.depth;
    desc.arrayLength=source.arrayLength;
    desc.usage=MTLTextureUsageShaderRead;
    desc.storageMode=MTLStorageModeShared;
    auto snapshot=snapshotImage(device,desc);
    if (!snapshot) return nil;
    auto work=[xMetalSparseSnapshot new];
    if (!work) return nil;
    work->source=source;
    work->plan=[xMetalSparseFootprint new];
    if (!work->plan) return nil;
    // Pack all faces and levels into the same bounded sequence of copies,
    // avoiding a separate kernel command buffer per tiny mip level.
    // Source membership was checked above. Avoid cloning a potentially
    // large committed set for each distinct texture in a bindless table.
    NSSet *owners=[NSSet setWithObjects:source,snapshot,nil];
    for (NSUInteger l=0;l<source.mipmapLevelCount;++l) for (NSUInteger i=0;i<planesPerLevel(source,l);++i) {
        auto transfer=Transfer::image(End::plane(source,i,l),End::plane(snapshot,i,l),
                                      MTLSizeMake(extent(source.width,l),extent(source.height,l),1));
        if (!work->planes) {
            work->planes=[[xMetalSparseBlit alloc] initWithTransfer:transfer device:device residents:owners];
            if (!work->planes) return nil;
        } else if (![work->planes addTransfer:transfer residents:owners]) return nil;
    }
    objc_setAssociatedObject(snapshot,&sparseFeedbackKey,work->plan,OBJC_ASSOCIATION_RETAIN);
    work->view=snapshot;
    return work;
}
xMetalTexture *shaderView(xMetalCommandBuffer *cmd,NSSet *resident,id item)
{
    auto work=prepareView(cmd.device,resident,item);
    if (!work) return nil;
    [cmd recordQueueBarrier];
    [cmd recordWork:work error:kIOReturnSuccess];
    return work->view;
}
}

xMetalTexture *xMetalSparseArgument(xMetalDevice *device,MTLResourceID token,
    NSMutableDictionary<NSNumber *,id<xMetalRecordedWork>> *snapshots)
{
    const auto *scope=ArgumentResidency::active;
    if (!device || !scope || !scope->allowSparseArguments || !snapshots || !token._impl) return nil;
    auto key=@(token._impl);
    auto work=(xMetalSparseSnapshot *)snapshots[key];
    if (!work) {
        // At least one blit item is needed per captured view, in addition
        // to the consuming compute operation.
        if (snapshots.count>=xmetal::maxCommandOperations-1) return nil;
        id source=xMetalResolveResourceID(device,token);
        work=sparse4::prepareView(device,scope->items,source);
        if (!work) return nil;
        snapshots[key]=work;
    }
    return work->view;
}
