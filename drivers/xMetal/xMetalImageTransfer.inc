// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "NativeImage.hpp"
#include "NativeDraw.hpp"

struct ImageTransfer {
    xmetal::a8xx::Rect area;
    uint32_t x, y, srcLevel, dstLevel;
    uint64_t srcOffset = 0, dstOffset = 0;
    uint32_t srcPitch = 0, dstPitch = 0;
    uint32_t srcSlice = 0, dstSlice = 0;
};

// CP_MEMCPY cannot address half words. Copy both bytes as independent
// channels so a blit also preserves NaN payloads and signed zero.
static xmetal::a8xx::ImageRegion halfRows(uint64_t offset, uint32_t pitch, xmetal::a8xx::Rect area)
{
    using namespace xmetal::a8xx;
    return {{Format::RG8Unorm,Placement::Linear,area.width,area.height,Sampled,1,pitch,offset,1,0,1},
            {0,0,area.width,area.height},true};
}

static bool privateBufferImage(xMetalTexture *t,xmetal::a8xx::ImageSpec &s);
static bool rawTransferFormat(xMetalTexture *t,xmetal::a8xx::ImageSpec &s)
{
    using namespace xmetal::a8xx;
    if (t.pixelFormat!=MTLPixelFormatBGRA8Unorm_sRGB && t.pixelFormat!=MTLPixelFormatRGBA8Unorm_sRGB &&
        t.pixelFormat!=MTLPixelFormatR8Unorm_sRGB && t.pixelFormat!=MTLPixelFormatRG8Unorm_sRGB &&
        t.pixelFormat!=MTLPixelFormatR8Snorm)
        return privateMipFormat(s.format);
    ImageLayout original{},raw{};
    if (!layoutImage(s,original) || original.rowBytes!=t.bytesPerRow || original.bytes>t.backing->length())
        return false;
    s.format=colorImageFormat(pairedColor(t.pixelFormat));
    return privateMipFormat(s.format) && layoutImage(s,raw) && raw.bytes==original.bytes &&
           raw.rowBytes==original.rowBytes && raw.layerBytes==original.layerBytes &&
           raw.bytesPerPixel==original.bytesPerPixel && raw.tiled==original.tiled &&
           raw.compressed==original.compressed && raw.pixelOffset==original.pixelOffset &&
           raw.metadataOffset==original.metadataOffset && raw.metadataBytes==original.metadataBytes &&
           raw.metadataPitch==original.metadataPitch;
}

static bool cubeTransferImage(xMetalTexture *t, uint32_t slice, xmetal::a8xx::ImageSpec &s)
{
    using namespace xmetal::a8xx;
    if (!t.backing || t.pixelFormat != MTLPixelFormatR16Float || t.sampleCount != 1 ||
        t.mipmapLevelCount != 1 || t.storageMode != MTLStorageModePrivate) return false;
    if (t.backing->privateLinearCube()) {
        NSUInteger base, pitch;
        if (![t mip:0 offset:&base pitch:&pitch] || pitch > UINT32_MAX) return false;
        const auto face = LinearSliceLayout::measure(pitch,t.height);
        if (!face.contains(t.backing->length(),base,slice,1)) return false;
        s = {Format::R16Float,Placement::Linear,uint32_t(t.width),uint32_t(t.height),Sampled,
             1,uint32_t(pitch),base+slice*face.stride};
        return true;
    }
    if (slice || t.textureType != MTLTextureType2D || !t.backing->privateImageLayout()) return false;
    s = attachmentImage(t.pixelFormat,t.storageMode,uint32_t(t.width),uint32_t(t.height),1,0);
    if (!t.allowGPUOptimizedContents) s.placement = Placement::Tiled;
    if ((t.usage & MTLTextureUsageShaderWrite) && !(t.usage & MTLTextureUsageRenderTarget))
        s.usage = Storage;
    ImageLayout layout{};
    if (!layoutImage(s,layout) || layout.rowBytes != t.bytesPerRow || layout.bytes > t.backing->length()) return false;
    if (!layout.compressed) s.placement = Placement::Tiled;
    s.usage = Color;
    return true;
}

static bool transferImage(xMetalTexture *t, xmetal::a8xx::ImageSpec &s)
{
    using namespace xmetal::a8xx;
    if (t.storageMode == MTLStorageModeMemoryless) return false;
    if (t.mipRoot) {
        s = mipImage(t);
        if (t.storageMode == MTLStorageModePrivate) s.usage = Color;
        else s.usage = Sampled;
        return privateMipFormat(s.format) && t.sampleCount == 1;
    }
    // Blit access does not require a renderable attachment. Reuse the
    // original allocation checks for single-level private transfers.
    if (t.storageMode==MTLStorageModePrivate &&
        (t.usage==MTLTextureUsageShaderRead || t.usage==MTLTextureUsageUnknown)) {
        if (!privateBufferImage(t,s)) return false;
        // Preserve native narrow formats when mixed with existing mip views.
        const auto native=colorImageFormat(t.pixelFormat);
        if (privateMipFormat(native) && t.pixelFormat!=MTLPixelFormatR8Snorm) s.format=native;
        return true;
    }
    if (t.storageMode == MTLStorageModeShared && t.textureType == MTLTextureType2D &&
        t.sampleCount == 1 && t.usage == MTLTextureUsageShaderRead && t.bytesPerRow <= UINT32_MAX) {
        s = {colorImageFormat(t.pixelFormat), Placement::Linear, uint32_t(t.width), uint32_t(t.height),
             Sampled, 1, uint32_t(t.bytesPerRow), t.bufferOffset};
        if (privateMipFormat(s.format) && t.pixelFormat!=MTLPixelFormatR8Snorm) return true;
        return t.backing && !t.parentTexture && !t.isIOSurfaceBacked && !t.buffer &&
               !t.bufferOffset && !t.bufferBytesPerRow && rawTransferFormat(t,s);
    }
    ImageLayout layout{};
    if (!colorSurface(t,s,layout)) return false;
    if (t.pixelFormat==MTLPixelFormatBGRA8Unorm_sRGB || t.pixelFormat==MTLPixelFormatRGBA8Unorm_sRGB ||
        t.pixelFormat==MTLPixelFormatR8Snorm)
        return rawTransferFormat(t,s);
    return true;
}

@interface xMetalImageTransfer : NSObject <xMetalRecordedWork>
- (instancetype)initWithSource:(xMetalTexture *)src destination:(xMetalTexture *)dst
                         region:(ImageTransfer)region;
#if XMETAL_ESTIMATED_FRAGMENTS
- (BOOL)matchesSource:(xMetalTexture *)src destination:(xMetalTexture *)dst region:(ImageTransfer)region;
#endif
@end
@implementation xMetalImageTransfer {
    xMetalTexture *_src, *_dst;
    ImageTransfer _region;
}
- (instancetype)initWithSource:(xMetalTexture *)src destination:(xMetalTexture *)dst
                         region:(ImageTransfer)region
{
    if ((self = [super init])) {
        _src = src;
        _dst = dst;
        _region = region;
    }
    return self;
}
#if XMETAL_ESTIMATED_FRAGMENTS
- (BOOL)matchesSource:(xMetalTexture *)src destination:(xMetalTexture *)dst region:(ImageTransfer)r
{
    // A copy to aliased storage can change the source for the next copy.
    return _src == src && _dst == dst && src.backing != dst.backing &&
           _region.x == r.x && _region.y == r.y &&
           _region.srcLevel == r.srcLevel && _region.dstLevel == r.dstLevel &&
           _region.srcSlice == r.srcSlice && _region.dstSlice == r.dstSlice &&
           _region.area.x == r.area.x && _region.area.y == r.area.y &&
           _region.area.width == r.area.width && _region.area.height == r.area.height;
}
#endif
- (xMetalResolveWork)borrowResources:(BorrowedResources &)bindings
{
    const auto source = bindings.bind(_src), destination = bindings.bind(_dst);
    const auto region = _region;
    return ^id<xMetalRecordedWork>(NSArray *objects) {
        return [[xMetalImageTransfer alloc] initWithSource:source(objects) destination:destination(objects) region:region];
    };
}
- (IOReturn)appendToBatch:(Session::Batch &)batch
{
    if (_region.srcPitch) {
        const auto &r = _region;
        return NativeDraw::copyRegion(batch,*_src.backing,*_dst.backing,
                                      halfRows(r.srcOffset,r.srcPitch,r.area),halfRows(r.dstOffset,r.dstPitch,r.area));
    }
    xmetal::a8xx::ImageSpec src{}, dst{};
    const bool cube = (_src.backing && _src.backing->privateLinearCube()) ||
                      (_dst.backing && _dst.backing->privateLinearCube());
    const bool from = cube ? cubeTransferImage(_src,_region.srcSlice,src) : transferImage(_src,src);
    if (!from || !(cube ? cubeTransferImage(_dst,_region.dstSlice,dst) : transferImage(_dst,dst))) {
#if defined(XMETAL_DRIVER_BUNDLE)
        static std::atomic<unsigned> failures{};
        if (failures.load(std::memory_order_relaxed)<8 && failures.fetch_add(1,std::memory_order_relaxed)<8)
            os_log_error(OS_LOG_DEFAULT,
                "xMetal image transfer rejected side=%{public}s format=%{public}lu "
                "src=%{public}lux%{public}lu/s%{public}lu/u%{public}lx/m%{public}lu "
                "dst=%{public}lux%{public}lu/s%{public}lu/u%{public}lx/m%{public}lu",
                from?"dst":"src",_src.pixelFormat,_src.width,_src.height,_src.storageMode,_src.usage,
                _src.mipmapLevelCount,_dst.width,_dst.height,_dst.storageMode,_dst.usage,_dst.mipmapLevelCount);
#endif
        return kIOReturnUnsupported;
    }
    const auto &r = _region;
    const bool useCopyRegion = _src.mipRoot || _dst.mipRoot ||
        src.usage != xmetal::a8xx::Color || dst.usage != xmetal::a8xx::Color ||
        src.exactLinearHeight || dst.exactLinearHeight ||
        r.x != r.area.x || r.y != r.area.y ||
        src.width != dst.width || src.height != dst.height || _src.backing == _dst.backing;
    IOReturn status = kIOReturnSuccess;
    if (useCopyRegion) {
        src.baseLevel += r.srcLevel;
        dst.baseLevel += r.dstLevel;
        src.viewLevels = dst.viewLevels = 1;
        if (src.placement == xmetal::a8xx::Placement::Linear) src.usage = xmetal::a8xx::Sampled;
        status = NativeDraw::copyRegion(batch,*_src.backing,*_dst.backing,{src,r.area},
                                        {dst,{r.x,r.y,r.area.width,r.area.height}});
    } else {
        status = NativeDraw::copyImage(batch, *_src.backing, *_dst.backing, src, dst, r.area);
    }
#if defined(XMETAL_DRIVER_BUNDLE)
    if (status) {
        static std::atomic<unsigned> execFailures{};
        if (execFailures.load(std::memory_order_relaxed)<8 && execFailures.fetch_add(1,std::memory_order_relaxed)<8)
            os_log_error(OS_LOG_DEFAULT,
                "xMetal image transfer failed op=%{public}s status=%{public}x fmt=%{public}u "
                "src=%{public}ux%{public}u/p%{public}u/u%{public}x/ex%{public}d "
                "dst=%{public}ux%{public}u/p%{public}u/u%{public}x/ex%{public}d "
                "rect=%{public}u,%{public}u+%{public}ux%{public}u->%{public}u,%{public}u",
                useCopyRegion?"copyRegion":"copyImage",unsigned(status),unsigned(src.format),
                src.width,src.height,unsigned(src.placement),src.usage,int(src.exactLinearHeight),
                dst.width,dst.height,unsigned(dst.placement),dst.usage,int(dst.exactLinearHeight),
                r.area.x,r.area.y,r.area.width,r.area.height,r.x,r.y);
    }
#endif
    return status;
}
@end

// Use the same A2D transfer for a single private level. Rebuild the FDL
// layout selected by allocation, including its UBWC plane, before exposing
// any address to the copy engine. sRGB copies transfer the encoded bytes.
static bool privateBufferImage(xMetalTexture *t, xmetal::a8xx::ImageSpec &s)
{
    using namespace xmetal::a8xx;
    if (!t.backing || t.storageMode != MTLStorageModePrivate || t.textureType != MTLTextureType2D ||
        t.sampleCount != 1 || t.bufferOffset || t.bufferBytesPerRow) return false;
    if (t.mipRoot) {
        s = mipImage(t);
        return privateMipFormat(s.format);
    }
    if (t.parentTexture || t.mipmapLevelCount != 1 || !t.width || !t.height ||
        t.width > 16384 || t.height > 16384) return false;
    s = attachmentImage(t.pixelFormat, t.storageMode, uint32_t(t.width), uint32_t(t.height), 1, 0);
    if (!t.allowGPUOptimizedContents) s.placement = Placement::Tiled;
    ImageLayout original{};
    if (s.usage != Color || !layoutImage(s,original) || original.rowBytes != t.bytesPerRow ||
        original.bytes > t.backing->length()) return false;
    return rawTransferFormat(t,s);
}

struct MipBufferTransfer {
    xmetal::a8xx::ImageSpec image;
    xmetal::a8xx::Rect area;
    uint64_t offset;
    uint32_t pitch, level;
    bool upload;
};

@interface xMetalMipBufferTransfer : NSObject <xMetalRecordedWork>
- (instancetype)initWithTexture:(xMetalTexture *)texture buffer:(xMetalBuffer *)buffer region:(MipBufferTransfer)region;
@end

@implementation xMetalMipBufferTransfer {
    xMetalTexture *_texture;
    xMetalBuffer *_buffer;
    MipBufferTransfer _region;
}
- (instancetype)initWithTexture:(xMetalTexture *)texture buffer:(xMetalBuffer *)buffer region:(MipBufferTransfer)region
{
    if ((self = [super init])) {
        _texture = texture;
        _buffer = buffer;
        _region = region;
    }
    return self;
}
- (xMetalResolveWork)borrowResources:(BorrowedResources &)bindings
{
    const auto texture = bindings.bind(_texture);
    const auto buffer = bindings.bind(_buffer);
    const auto region = _region;
    return ^id<xMetalRecordedWork>(NSArray *objects) {
        return [[xMetalMipBufferTransfer alloc] initWithTexture:texture(objects) buffer:buffer(objects) region:region];
    };
}
- (IOReturn)appendToBatch:(Session::Batch &)batch
{
    using namespace xmetal::a8xx;
    const auto &r = _region;
    if (_texture.backing->privateLinearCube()) {
        auto texture = halfRows(r.image.offset,r.image.rowBytes,r.area);
        auto buffer = halfRows(r.offset,r.pitch,r.area);
        return r.upload ? NativeDraw::copyRegion(batch,*_buffer.backing,*_texture.backing,buffer,texture) :
                          NativeDraw::copyRegion(batch,*_texture.backing,*_buffer.backing,texture,buffer);
    }
    ImageRegion texture{r.image,r.area};
    texture.image.baseLevel += r.level;
    texture.image.viewLevels = 1;
    texture.image.usage = Color;
    ImageRegion buffer{{texture.image.format,Placement::Linear,r.area.width,r.area.height,Sampled,
                        1,r.pitch,r.offset,1,0,1},{0,0,r.area.width,r.area.height},true};
    return r.upload ? NativeDraw::copyRegion(batch,*_buffer.backing,*_texture.backing,buffer,texture) :
                      NativeDraw::copyRegion(batch,*_texture.backing,*_buffer.backing,texture,buffer);
}
@end

@interface xMetalGenerateMipmaps : NSObject <xMetalRecordedWork>
- (instancetype)initWithTexture:(xMetalTexture *)texture;
@end

@implementation xMetalGenerateMipmaps {
    xMetalTexture *_texture;
}
- (instancetype)initWithTexture:(xMetalTexture *)texture
{
    if ((self = [super init])) _texture = texture;
    return self;
}
- (xMetalResolveWork)borrowResources:(BorrowedResources &)bindings
{
    const auto texture = bindings.bind(_texture);
    return ^id<xMetalRecordedWork>(NSArray *objects) {
        return [[xMetalGenerateMipmaps alloc] initWithTexture:texture(objects)];
    };
}
- (IOReturn)appendToBatch:(Session::Batch &)batch
{
    if (!_texture.mipRoot || !_texture.backing) return kIOReturnBadArgument;
    return NativeDraw::mipmaps(batch,*_texture.backing,mipImage(_texture));
}
@end
