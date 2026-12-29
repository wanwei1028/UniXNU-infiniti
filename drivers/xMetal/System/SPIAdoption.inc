// SPDX-License-Identifier: BSD-2-Clause-Patent
// Complete SPI protocol adoption categories for all 21 MTL*SPI protocols
// verified by contract::covers() in xMetalDevice initWithAcceleratorPort:.

#include <cmath>
#include "A840Depth.hpp"

namespace {
inline uint8_t spiToUnorm8(double v) noexcept
{
    const double c = std::clamp(std::isnan(v) ? 0.0 : v, 0.0, 1.0);
    return static_cast<uint8_t>(std::lround(c * 255.0));
}

inline uint8_t spiToSnorm8(double v) noexcept
{
    const double c = std::clamp(std::isnan(v) ? 0.0 : v, -1.0, 1.0);
    return static_cast<uint8_t>(static_cast<int8_t>(std::lround(c * 127.0)));
}

inline uint8_t spiToSrgb8(double v) noexcept
{
    const double c = std::clamp(std::isnan(v) ? 0.0 : v, 0.0, 1.0);
    const double s = c <= 0.0031308 ? c * 12.92 : 1.055 * std::pow(c, 1.0 / 2.4) - 0.055;
    return static_cast<uint8_t>(std::lround(std::clamp(s, 0.0, 1.0) * 255.0));
}

inline uint16_t spiToUnorm16(double v) noexcept
{
    const double c = std::clamp(std::isnan(v) ? 0.0 : v, 0.0, 1.0);
    return static_cast<uint16_t>(std::lround(c * 65535.0));
}

inline uint16_t spiToUnorm10(double v) noexcept
{
    const double c = std::clamp(std::isnan(v) ? 0.0 : v, 0.0, 1.0);
    return static_cast<uint16_t>(std::lround(c * 1023.0));
}

inline uint16_t spiToUnorm2(double v) noexcept
{
    const double c = std::clamp(std::isnan(v) ? 0.0 : v, 0.0, 1.0);
    return static_cast<uint16_t>(std::lround(c * 3.0));
}

inline uint16_t spiToHalfBits(double v) noexcept
{
    const _Float16 h = static_cast<_Float16>(static_cast<float>(v));
    uint16_t bits = 0;
    std::memcpy(&bits, &h, sizeof(bits));
    return bits;
}

inline bool spiEncodeClearColor(MTLPixelFormat format, MTLClearColor c, uint8_t out[16], size_t &len) noexcept
{
    switch (format) {
    case MTLPixelFormatA8Unorm:
        out[0] = spiToUnorm8(c.alpha);
        len = 1;
        return true;
    case MTLPixelFormatR8Unorm:
        out[0] = spiToUnorm8(c.red);
        len = 1;
        return true;
    case MTLPixelFormatR8Snorm:
        out[0] = spiToSnorm8(c.red);
        len = 1;
        return true;
    case MTLPixelFormatR8Unorm_sRGB:
        out[0] = spiToSrgb8(c.red);
        len = 1;
        return true;
    case MTLPixelFormatRG8Unorm:
        out[0] = spiToUnorm8(c.red);
        out[1] = spiToUnorm8(c.green);
        len = 2;
        return true;
    case MTLPixelFormatRG8Unorm_sRGB:
        out[0] = spiToSrgb8(c.red);
        out[1] = spiToSrgb8(c.green);
        len = 2;
        return true;
    case MTLPixelFormatRGBA8Unorm:
        out[0] = spiToUnorm8(c.red);
        out[1] = spiToUnorm8(c.green);
        out[2] = spiToUnorm8(c.blue);
        out[3] = spiToUnorm8(c.alpha);
        len = 4;
        return true;
    case MTLPixelFormatBGRA8Unorm:
        out[0] = spiToUnorm8(c.blue);
        out[1] = spiToUnorm8(c.green);
        out[2] = spiToUnorm8(c.red);
        out[3] = spiToUnorm8(c.alpha);
        len = 4;
        return true;
    case MTLPixelFormatRGBA8Unorm_sRGB:
        out[0] = spiToSrgb8(c.red);
        out[1] = spiToSrgb8(c.green);
        out[2] = spiToSrgb8(c.blue);
        out[3] = spiToUnorm8(c.alpha);
        len = 4;
        return true;
    case MTLPixelFormatBGRA8Unorm_sRGB:
        out[0] = spiToSrgb8(c.blue);
        out[1] = spiToSrgb8(c.green);
        out[2] = spiToSrgb8(c.red);
        out[3] = spiToUnorm8(c.alpha);
        len = 4;
        return true;
    case MTLPixelFormatRGB10A2Unorm: {
        const uint32_t packed = uint32_t(spiToUnorm10(c.red)) |
                                (uint32_t(spiToUnorm10(c.green)) << 10) |
                                (uint32_t(spiToUnorm10(c.blue)) << 20) |
                                (uint32_t(spiToUnorm2(c.alpha)) << 30);
        std::memcpy(out, &packed, 4);
        len = 4;
        return true;
    }
    case MTLPixelFormatBGR10A2Unorm: {
        const uint32_t packed = uint32_t(spiToUnorm10(c.blue)) |
                                (uint32_t(spiToUnorm10(c.green)) << 10) |
                                (uint32_t(spiToUnorm10(c.red)) << 20) |
                                (uint32_t(spiToUnorm2(c.alpha)) << 30);
        std::memcpy(out, &packed, 4);
        len = 4;
        return true;
    }
    case MTLPixelFormatR16Unorm: {
        const uint16_t v = spiToUnorm16(c.red);
        std::memcpy(out, &v, 2);
        len = 2;
        return true;
    }
    case MTLPixelFormatRG16Unorm: {
        const uint16_t v[2] = {spiToUnorm16(c.red), spiToUnorm16(c.green)};
        std::memcpy(out, v, 4);
        len = 4;
        return true;
    }
    case MTLPixelFormatRGBA16Unorm: {
        const uint16_t v[4] = {spiToUnorm16(c.red), spiToUnorm16(c.green),
                               spiToUnorm16(c.blue), spiToUnorm16(c.alpha)};
        std::memcpy(out, v, 8);
        len = 8;
        return true;
    }
    case MTLPixelFormatR16Float: {
        const uint16_t v = spiToHalfBits(c.red);
        std::memcpy(out, &v, 2);
        len = 2;
        return true;
    }
    case MTLPixelFormatRG16Float: {
        const uint16_t v[2] = {spiToHalfBits(c.red), spiToHalfBits(c.green)};
        std::memcpy(out, v, 4);
        len = 4;
        return true;
    }
    case MTLPixelFormatRGBA16Float: {
        const uint16_t v[4] = {spiToHalfBits(c.red), spiToHalfBits(c.green),
                               spiToHalfBits(c.blue), spiToHalfBits(c.alpha)};
        std::memcpy(out, v, 8);
        len = 8;
        return true;
    }
    case MTLPixelFormatR32Float: {
        const float v = static_cast<float>(c.red);
        std::memcpy(out, &v, 4);
        len = 4;
        return true;
    }
    case MTLPixelFormatRG32Float: {
        const float v[2] = {static_cast<float>(c.red), static_cast<float>(c.green)};
        std::memcpy(out, v, 8);
        len = 8;
        return true;
    }
    case MTLPixelFormatRGBA32Float: {
        const float v[4] = {static_cast<float>(c.red), static_cast<float>(c.green),
                            static_cast<float>(c.blue), static_cast<float>(c.alpha)};
        std::memcpy(out, v, 16);
        len = 16;
        return true;
    }
    case MTLPixelFormatR16Uint: {
        const uint16_t v = static_cast<uint16_t>(std::clamp(std::isnan(c.red) ? 0.0 : c.red, 0.0, 65535.0));
        std::memcpy(out, &v, 2);
        len = 2;
        return true;
    }
    case MTLPixelFormatRG16Uint: {
        const uint16_t v[2] = {
            static_cast<uint16_t>(std::clamp(std::isnan(c.red) ? 0.0 : c.red, 0.0, 65535.0)),
            static_cast<uint16_t>(std::clamp(std::isnan(c.green) ? 0.0 : c.green, 0.0, 65535.0))};
        std::memcpy(out, v, 4);
        len = 4;
        return true;
    }
    case MTLPixelFormatRG32Uint: {
        const uint32_t v[2] = {
            static_cast<uint32_t>(std::clamp(std::isnan(c.red) ? 0.0 : c.red, 0.0, double(UINT32_MAX))),
            static_cast<uint32_t>(std::clamp(std::isnan(c.green) ? 0.0 : c.green, 0.0, double(UINT32_MAX)))};
        std::memcpy(out, v, 8);
        len = 8;
        return true;
    }
    default:
        return false;
    }
}

static char kSPILibraryIdentifierKey;
static char kSPILibraryOverrideTripleKey;
static char kSPILibraryShaderValidationKey;
static char kSPIResponsibleProcessKey;

inline int spiResponsibleProcess(id obj)
{
    @synchronized (obj) {
        NSNumber *v = objc_getAssociatedObject(obj, &kSPIResponsibleProcessKey);
        return v.intValue;
    }
}

inline void spiSetResponsibleProcess(id obj, int pid)
{
    @synchronized (obj) {
        objc_setAssociatedObject(obj, &kSPIResponsibleProcessKey, @(pid), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}
} // namespace

@interface xMetalCommandBuffer (SPIPrivateAccess)
- (void)recordEncoderError:(IOReturn)error;
- (void)keepInternalResource:(id)resource;
@end

@interface xMetalDepthStencilState (SPIPrivateAccess)
- (xmetal::a8xx::DepthStencil)tests;
@end

@interface xMetalRenderPipelineState (SPIPrivateAccess)
- (id<MTLFunctionHandle>)functionHandleWithFunction:(id<MTLFunction>)function stage:(MTLRenderStages)stage;
- (id<MTLVisibleFunctionTable>)newVisibleFunctionTableWithDescriptor:(MTLVisibleFunctionTableDescriptor *)d
                                                              stage:(MTLRenderStages)s;
- (id<MTLIntersectionFunctionTable>)newIntersectionFunctionTableWithDescriptor:(MTLIntersectionFunctionTableDescriptor *)d
                                                                        stage:(MTLRenderStages)s;
- (id<MTLRenderPipelineState>)newRenderPipelineStateWithAdditionalBinaryFunctions:(MTLRenderPipelineFunctionsDescriptor *)additionalBinaryFunctions
                                                                            error:(NSError **)error;
@end

@implementation xMetalBuffer (SPIAdoption)
- (IOSurfaceRef)iosurface { return nullptr; }
- (IOSurfaceRef)_aneIOSurface { return nullptr; }
@end

@implementation xMetalTexture (SPIAdoption)
- (NSUInteger)sparseSurfaceDefaultValue { return 0; }
- (NSUInteger)numFaces
{
    const auto type = self.textureType;
    return (type == MTLTextureTypeCube || type == MTLTextureTypeCubeArray) ? 6u : 1u;
}
- (BOOL)isCompressed { return NO; }
- (NSInteger)compressionFeedback { return 0; }
- (uint32_t)swizzleKey
{
    const auto sw = self.swizzle;
    return uint32_t(sw.red) | (uint32_t(sw.green) << 8) |
           (uint32_t(sw.blue) << 16) | (uint32_t(sw.alpha) << 24);
}
@end

@implementation xMetalHeap (SPIAdoption)
- (id<MTLAccelerationStructure>)newAccelerationStructureWithSize:(NSUInteger)size
                                                   resourceIndex:(uint64_t)resourceIndex
{
    (void)resourceIndex;
    return [self newAccelerationStructureWithSize:size];
}
- (id<MTLAccelerationStructure>)newAccelerationStructureWithSize:(NSUInteger)size
                                                          offset:(NSUInteger)offset
                                                   resourceIndex:(uint64_t)resourceIndex
{
    (void)resourceIndex;
    return [self newAccelerationStructureWithSize:size offset:offset];
}
- (uint64_t)memoryPoolId { return 0; }
- (NSString *)formattedDescription:(NSUInteger)indentation
{
    const int spaces = static_cast<int>(std::min<NSUInteger>(indentation, 64));
    return [NSString stringWithFormat:@"%*s<xMetalHeap: %p> label=%@ size=%lu storageMode=%lu",
                                      spaces, "", self, self.label ?: @"(none)",
                                      (unsigned long)self.size, (unsigned long)self.storageMode];
}
@end

@implementation xMetalIndirectCommandBuffer (SPIAdoption)
- (unsigned long long)protectionOptions { return 0; }
- (int)responsibleProcess { return spiResponsibleProcess(self); }
- (void)setResponsibleProcess:(int)pid { spiSetResponsibleProcess(self, pid); }
- (uint64_t)gpuAddress { return 0; }
- (NSUInteger)resourceSize { return self.allocatedSize; }
- (void)getHeader:(void **)header headerSize:(size_t *)headerSize
{
    if (header) *header = nullptr;
    if (headerSize) *headerSize = 0;
}
@end

@implementation xMetalResource (SPIAdoption)
- (unsigned long long)protectionOptions { return _storage ? _storage.protectionOptions : 0; }
- (int)responsibleProcess { return _storage ? _storage.responsibleProcess : 0; }
- (void)setResponsibleProcess:(int)pid { if (_storage) _storage.responsibleProcess = pid; }
- (uint64_t)gpuAddress { return _storage ? _storage.gpuAddress : 0; }
@end

@implementation xMetalTensor (SPIAdoption)
- (unsigned long long)protectionOptions { return _storage ? _storage.protectionOptions : 0; }
- (int)responsibleProcess { return _storage ? _storage.responsibleProcess : 0; }
- (void)setResponsibleProcess:(int)pid { if (_storage) _storage.responsibleProcess = pid; }
- (uint64_t)gpuAddress { return _storage ? _storage.gpuAddress : 0; }
@end

@implementation xMetalAccelerationStructure (SPIAdoption)
- (unsigned long long)protectionOptions { return _storage ? _storage.protectionOptions : 0; }
- (int)responsibleProcess { return _storage ? _storage.responsibleProcess : 0; }
- (void)setResponsibleProcess:(int)pid { if (_storage) _storage.responsibleProcess = pid; }
- (uint64_t)gpuAddress { return _storage ? _storage.gpuAddress : 0; }
@end

@implementation xMetal4CommandBuffer (SPIAdoption)
- (unsigned long long)protectionOptions { return 0; }
- (int)responsibleProcess { return spiResponsibleProcess(self); }
- (void)setResponsibleProcess:(int)pid { spiSetResponsibleProcess(self, pid); }
- (uint64_t)gpuAddress { return 0; }
@end

@interface xMetalArgumentEncoder : NSObject
@end

@implementation xMetalArgumentEncoder (SPIAdoption)
- (id)layout { return nil; }
@end

@implementation xMetalCommandBuffer (SPIAdoption)
- (void)addPurgedResource:(id<MTLResource>)resource
{
    (void)resource;
}
- (void)addPurgedHeap:(id<MTLHeap>)heap
{
    (void)heap;
}
@end

@implementation xMetalBlitCommandEncoder (SPIAdoption)
- (void)synchronizeResource:(id<MTLResource>)resource
{
    (void)resource;
    [self checkActive];
}
- (void)synchronizeTexture:(id<MTLTexture>)texture slice:(NSUInteger)slice level:(NSUInteger)level
{
    (void)texture;
    (void)slice;
    (void)level;
    [self checkActive];
}
- (void)copyFromTexture:(id<MTLTexture>)sourceTexture
            sourceSlice:(NSUInteger)sourceSlice
            sourceLevel:(NSUInteger)sourceLevel
           sourceOrigin:(MTLOrigin)sourceOrigin
             sourceSize:(MTLSize)sourceSize
              toTexture:(id<MTLTexture>)destinationTexture
       destinationSlice:(NSUInteger)destinationSlice
       destinationLevel:(NSUInteger)destinationLevel
      destinationOrigin:(MTLOrigin)destinationOrigin
                options:(MTLBlitOption)options
{
    [self checkActive];
    auto *cmd = (xMetalCommandBuffer *)self.commandBuffer;
    if (options != MTLBlitOptionNone) {
        [cmd recordEncoderError:kIOReturnUnsupported];
        return;
    }
    [self copyFromTexture:(xMetalTexture *)sourceTexture
              sourceSlice:sourceSlice
              sourceLevel:sourceLevel
             sourceOrigin:sourceOrigin
               sourceSize:sourceSize
                toTexture:(xMetalTexture *)destinationTexture
         destinationSlice:destinationSlice
         destinationLevel:destinationLevel
        destinationOrigin:destinationOrigin];
}
- (void)fillBuffer:(id<MTLBuffer>)buffer range:(NSRange)range pattern4:(uint32_t)pattern
{
    [self checkActive];
    const uint8_t b = uint8_t(pattern & 0xffu);
    if (pattern == uint32_t(b) * 0x01010101u) {
        [self fillBuffer:(xMetalBuffer *)buffer range:range value:b];
        return;
    }
    auto *cmd = (xMetalCommandBuffer *)self.commandBuffer;
    if (![buffer isMemberOfClass:xMetalBuffer.class] || buffer.device != self.device ||
        !range.length || range.location >= buffer.length ||
        range.length > buffer.length - range.location) {
        [cmd recordEncoderError:kIOReturnBadArgument];
        return;
    }
    if ((range.location | range.length) & 3u) {
        [cmd recordEncoderError:kIOReturnUnsupported];
        return;
    }
    constexpr NSUInteger kChunkCap = 65536u;
    const NSUInteger stagingSize = std::min<NSUInteger>(range.length, kChunkCap);
    auto *staging = [(xMetalDevice *)self.device newBufferWithLength:stagingSize
                                                             options:MTLResourceStorageModeShared];
    if (!staging || !staging.contents) {
        [cmd recordEncoderError:kIOReturnNoMemory];
        return;
    }
    auto *words = static_cast<uint32_t *>(staging.contents);
    for (NSUInteger i = 0; i < stagingSize / 4u; ++i) words[i] = pattern;
    [cmd keepInternalResource:staging];
    for (NSUInteger offset = 0; offset < range.length; offset += stagingSize) {
        const NSUInteger chunk = std::min<NSUInteger>(stagingSize, range.length - offset);
        [self copyFromBuffer:staging
                sourceOffset:0
                    toBuffer:(xMetalBuffer *)buffer
           destinationOffset:range.location + offset
                        size:chunk];
    }
}
- (void)fillTexture:(id<MTLTexture>)texture
              level:(NSUInteger)level
              slice:(NSUInteger)slice
             region:(MTLRegion)region
              bytes:(const void *)bytes
             length:(NSUInteger)length
{
    [self checkActive];
    auto *cmd = (xMetalCommandBuffer *)self.commandBuffer;
    if (![texture isMemberOfClass:xMetalTexture.class] || texture.device != self.device ||
        !bytes || !length || level >= texture.mipmapLevelCount ||
        slice >= textureSlices(texture.textureType, texture.arrayLength) ||
        region.origin.z != 0 || region.size.depth != 1 ||
        !region.size.width || !region.size.height) {
        [cmd recordEncoderError:kIOReturnBadArgument];
        return;
    }
    if (texture.isFramebufferOnly || texture.storageMode == MTLStorageModeMemoryless ||
        xmetal::astcBlock(texture.pixelFormat) || video420::planarFormat(texture.pixelFormat) ||
        texture.pixelFormat == MTLPixelFormatDepth32Float_Stencil8 ||
        texture.pixelFormat == MTLPixelFormatDepth32Float ||
        texture.pixelFormat == MTLPixelFormatDepth16Unorm ||
        texture.pixelFormat == MTLPixelFormatStencil8) {
        [cmd recordEncoderError:kIOReturnUnsupported];
        return;
    }
    const NSUInteger w = std::max<NSUInteger>(1, texture.width >> level);
    const NSUInteger h = std::max<NSUInteger>(1, texture.height >> level);
    if (region.origin.x >= w || region.size.width > w - region.origin.x ||
        region.origin.y >= h || region.size.height > h - region.origin.y) {
        [cmd recordEncoderError:kIOReturnBadArgument];
        return;
    }
    const NSUInteger bpp = texelSize(texture.pixelFormat);
    if (length != bpp) {
        [cmd recordEncoderError:kIOReturnBadArgument];
        return;
    }
    const NSUInteger align = [(xMetalDevice *)self.device minimumLinearTextureAlignmentForPixelFormat:texture.pixelFormat];
    const NSUInteger rowRaw = region.size.width * bpp;
    const NSUInteger rowBytes = (rowRaw + align - 1u) & ~(align - 1u);
    const NSUInteger limit = self.device.maxBufferLength;
    if (!rowBytes || rowBytes > limit || region.size.height > limit / rowBytes) {
        [cmd recordEncoderError:kIOReturnNoMemory];
        return;
    }
    const NSUInteger totalBytes = rowBytes * region.size.height;
    auto *staging = [(xMetalDevice *)self.device newBufferWithLength:totalBytes
                                                             options:MTLResourceStorageModeShared];
    if (!staging || !staging.contents) {
        [cmd recordEncoderError:kIOReturnNoMemory];
        return;
    }
    auto *base = static_cast<uint8_t *>(staging.contents);
    for (NSUInteger x = 0; x < region.size.width; ++x)
        std::memcpy(base + x * bpp, bytes, bpp);
    for (NSUInteger y = 1; y < region.size.height; ++y)
        std::memcpy(base + y * rowBytes, base, rowRaw);
    [cmd keepInternalResource:staging];
    [self copyFromBuffer:staging
            sourceOffset:0
       sourceBytesPerRow:rowBytes
     sourceBytesPerImage:totalBytes
              sourceSize:region.size
               toTexture:(xMetalTexture *)texture
        destinationSlice:slice
        destinationLevel:level
       destinationOrigin:region.origin];
}
- (void)fillTexture:(id<MTLTexture>)texture
              level:(NSUInteger)level
              slice:(NSUInteger)slice
             region:(MTLRegion)region
              color:(MTLClearColor)color
        pixelFormat:(MTLPixelFormat)pixelFormat
{
    [self checkActive];
    auto *cmd = (xMetalCommandBuffer *)self.commandBuffer;
    const MTLPixelFormat targetFmt = pixelFormat == MTLPixelFormatInvalid ? texture.pixelFormat : pixelFormat;
    if (targetFmt != texture.pixelFormat) {
        [cmd recordEncoderError:kIOReturnUnsupported];
        return;
    }
    uint8_t texel[16]{};
    size_t len = 0;
    if (!spiEncodeClearColor(targetFmt, color, texel, len)) {
        [cmd recordEncoderError:kIOReturnUnsupported];
        return;
    }
    [self fillTexture:texture level:level slice:slice region:region bytes:texel length:len];
}
- (void)fillTexture:(id<MTLTexture>)texture
              level:(NSUInteger)level
              slice:(NSUInteger)slice
             region:(MTLRegion)region
              color:(MTLClearColor)color
{
    [self fillTexture:texture level:level slice:slice region:region color:color pixelFormat:texture.pixelFormat];
}
@end

@implementation xMetalComputeCommandEncoder (SPIAdoption)
- (id)newKernelDebugInfo { return nil; }
@end

@implementation xMetalRenderCommandEncoder (SPIAdoption)
- (id)endEncodingAndRetrieveProgramAddressTable
{
    [self endEncoding];
    return nil;
}
- (void)insertSplit {}
- (void)addSplitHandler:(void (^)(id<MTLRenderCommandEncoder>, NSUInteger))block
{
    (void)block;
}
- (BOOL)isMemorylessRender { return NO; }
- (void)useResidencySet:(id<MTLResidencySet>)residencySet
{
    [(id<MTLCommandBuffer>)self.commandBuffer useResidencySet:residencySet];
}
- (void)useResidencySets:(const id<MTLResidencySet> __unsafe_unretained *)residencySets count:(NSUInteger)count
{
    if (count) [(id<MTLCommandBuffer>)self.commandBuffer useResidencySets:residencySets count:count];
}
- (void)setDepthClipModeSPI:(MTLDepthClipMode)mode
{
    [(id<MTLRenderCommandEncoder>)self setDepthClipMode:mode];
}
- (void)setLineWidth:(float)width
{
    (void)width;
}
- (void)setToolsDispatchBufferSPI:(uint64_t)buffer atIndex:(NSUInteger)index stages:(MTLRenderStages)stages
{
    (void)buffer;
    (void)index;
    (void)stages;
}
- (void)setVertexAmplificationMode:(NSUInteger)mode value:(NSUInteger)value
{
    (void)mode;
    (void)value;
}
- (void)setMeshVisibleFunctionTable:(id<MTLVisibleFunctionTable>)functionTable atBufferIndex:(NSUInteger)bufferIndex
{
    (void)bufferIndex;
    if (functionTable) [(xMetalCommandBuffer *)self.commandBuffer recordEncoderError:kIOReturnUnsupported];
}
- (void)setMeshVisibleFunctionTables:(const id<MTLVisibleFunctionTable> __unsafe_unretained *)functionTables
                     withBufferRange:(NSRange)bufferRange
{
    if (!functionTables) return;
    for (NSUInteger i = 0; i < bufferRange.length; ++i) {
        if (functionTables[i]) {
            [(xMetalCommandBuffer *)self.commandBuffer recordEncoderError:kIOReturnUnsupported];
            return;
        }
    }
}
- (void)setObjectVisibleFunctionTable:(id<MTLVisibleFunctionTable>)functionTable atBufferIndex:(NSUInteger)bufferIndex
{
    (void)bufferIndex;
    if (functionTable) [(xMetalCommandBuffer *)self.commandBuffer recordEncoderError:kIOReturnUnsupported];
}
- (void)setObjectVisibleFunctionTables:(const id<MTLVisibleFunctionTable> __unsafe_unretained *)functionTables
                       withBufferRange:(NSRange)bufferRange
{
    if (!functionTables) return;
    for (NSUInteger i = 0; i < bufferRange.length; ++i) {
        if (functionTables[i]) {
            [(xMetalCommandBuffer *)self.commandBuffer recordEncoderError:kIOReturnUnsupported];
            return;
        }
    }
}
@end

@implementation xMetalParallelRenderCommandEncoder (SPIAdoption)
- (id)endEncodingAndRetrieveProgramAddressTable
{
    [self endEncoding];
    return nil;
}
- (void)insertSplit {}
@end

@implementation xMetalAccelerationStructureCommandEncoder (SPIAdoption)
- (void)serializeAccelerationStructure:(id<MTLAccelerationStructure>)accelerationStructure
                              toBuffer:(id<MTLBuffer>)buffer
                serializedBufferOffset:(NSUInteger)offset
{
    (void)accelerationStructure; (void)buffer; (void)offset;
    [self active];
    [(xMetalCommandBuffer *)self.commandBuffer recordEncoderError:kIOReturnUnsupported];
}
- (void)deserializeAccelerationStructure:(id<MTLAccelerationStructure>)accelerationStructure
                            fromBuffer:(id<MTLBuffer>)buffer
                serializedBufferOffset:(NSUInteger)offset
{
    (void)accelerationStructure; (void)buffer; (void)offset;
    [self active];
    [(xMetalCommandBuffer *)self.commandBuffer recordEncoderError:kIOReturnUnsupported];
}
- (void)deserializeAccelerationStructure:(id<MTLAccelerationStructure>)accelerationStructure
       primitiveAccelerationStructures:(NSArray<id<MTLAccelerationStructure>> *)primitives
                            fromBuffer:(id<MTLBuffer>)buffer
                serializedBufferOffset:(NSUInteger)offset
{
    (void)accelerationStructure; (void)primitives; (void)buffer; (void)offset;
    [self active];
    [(xMetalCommandBuffer *)self.commandBuffer recordEncoderError:kIOReturnUnsupported];
}
- (void)deserializeInstanceAccelerationStructure:(id<MTLAccelerationStructure>)accelerationStructure
                 primitiveAccelerationStructures:(NSArray<id<MTLAccelerationStructure>> *)primitives
                                      fromBuffer:(id<MTLBuffer>)buffer
                          serializedBufferOffset:(NSUInteger)offset
{
    (void)accelerationStructure; (void)primitives; (void)buffer; (void)offset;
    [self active];
    [(xMetalCommandBuffer *)self.commandBuffer recordEncoderError:kIOReturnUnsupported];
}
- (void)deserializePrimitiveAccelerationStructure:(id<MTLAccelerationStructure>)accelerationStructure
                                     fromBuffer:(id<MTLBuffer>)buffer
                         serializedBufferOffset:(NSUInteger)offset
{
    (void)accelerationStructure; (void)buffer; (void)offset;
    [self active];
    [(xMetalCommandBuffer *)self.commandBuffer recordEncoderError:kIOReturnUnsupported];
}
- (void)serializeInstanceAccelerationStructure:(id<MTLAccelerationStructure>)accelerationStructure
               primitiveAccelerationStructures:(NSArray<id<MTLAccelerationStructure>> *)primitives
                                      toBuffer:(id<MTLBuffer>)buffer
                        serializedBufferOffset:(NSUInteger)offset
{
    (void)accelerationStructure; (void)primitives; (void)buffer; (void)offset;
    [self active];
    [(xMetalCommandBuffer *)self.commandBuffer recordEncoderError:kIOReturnUnsupported];
}
- (void)serializePrimitiveAccelerationStructure:(id<MTLAccelerationStructure>)accelerationStructure
                                       toBuffer:(id<MTLBuffer>)buffer
                         serializedBufferOffset:(NSUInteger)offset
{
    (void)accelerationStructure; (void)buffer; (void)offset;
    [self active];
    [(xMetalCommandBuffer *)self.commandBuffer recordEncoderError:kIOReturnUnsupported];
}
- (void)writeDeserializedAccelerationStructureSize:(id<MTLBuffer>)serializedBuffer
                                  serializedOffset:(NSUInteger)serializedOffset
                                          toBuffer:(id<MTLBuffer>)sizeBuffer
                                  sizeBufferOffset:(NSUInteger)sizeBufferOffset
{
    (void)serializedBuffer; (void)serializedOffset; (void)sizeBuffer; (void)sizeBufferOffset;
    [self active];
    [(xMetalCommandBuffer *)self.commandBuffer recordEncoderError:kIOReturnUnsupported];
}
- (void)writeDeserializedPrimitiveAccelerationStructureSizes:(id<MTLBuffer>)serializedBuffer
                                            serializedOffset:(NSUInteger)serializedOffset
                                                    toBuffer:(id<MTLBuffer>)sizesBuffer
                                           sizesBufferOffset:(NSUInteger)sizesBufferOffset
{
    (void)serializedBuffer; (void)serializedOffset; (void)sizesBuffer; (void)sizesBufferOffset;
    [self active];
    [(xMetalCommandBuffer *)self.commandBuffer recordEncoderError:kIOReturnUnsupported];
}
- (void)writeGeometryOfAccelerationStructure:(id<MTLAccelerationStructure>)accelerationStructure
                                    toBuffer:(id<MTLBuffer>)buffer
                        geometryBufferOffset:(NSUInteger)offset
{
    (void)accelerationStructure; (void)buffer; (void)offset;
    [self active];
    [(xMetalCommandBuffer *)self.commandBuffer recordEncoderError:kIOReturnUnsupported];
}
- (void)writeGeometrySizeOfAccelerationStructure:(id<MTLAccelerationStructure>)accelerationStructure
                                        toBuffer:(id<MTLBuffer>)buffer
                                sizeBufferOffset:(NSUInteger)offset
{
    (void)accelerationStructure; (void)buffer; (void)offset;
    [self active];
    [(xMetalCommandBuffer *)self.commandBuffer recordEncoderError:kIOReturnUnsupported];
}
- (void)writeSerializedAccelerationStructureSize:(id<MTLAccelerationStructure>)accelerationStructure
                                        toBuffer:(id<MTLBuffer>)buffer
                                sizeBufferOffset:(NSUInteger)offset
{
    (void)accelerationStructure; (void)buffer; (void)offset;
    [self active];
    [(xMetalCommandBuffer *)self.commandBuffer recordEncoderError:kIOReturnUnsupported];
}
@end

@implementation xMetalRenderPipelineState (SPIAdoption)
- (uint64_t)gpuAddress { return 0; }
- (NSInteger)shaderValidationState { return MTLShaderValidationDisabled; }
- (NSInteger)textureWriteRoundingMode { return 0; }
- (id)pipelineBinaries { return nil; }
- (id)vertexDebugInstrumentationData { return nil; }
- (id)fragmentDebugInstrumentationData { return nil; }
- (id)tileDebugInstrumentationData { return nil; }
- (id)objectDebugInstrumentationData { return nil; }
- (id)meshDebugInstrumentationData { return nil; }
- (id)newVertexShaderDebugInfo { return nil; }
- (id)newFragmentShaderDebugInfo { return nil; }
- (uint32_t)getVertexShaderTelemetryID { return 0; }
- (uint32_t)getFragmentShaderTelemetryID { return 0; }
- (NSUInteger)vertexGlobalConstantsBase { return 0; }
- (NSUInteger)vertexGlobalConstantsSize { return 0; }
- (NSUInteger)fragmentGlobalConstantsBase { return 0; }
- (NSUInteger)fragmentGlobalConstantsSize { return 0; }
- (NSUInteger)tileGlobalConstantsBase { return 0; }
- (NSUInteger)tileGlobalConstantsSize { return 0; }
- (NSUInteger)objectGlobalConstantsBase { return 0; }
- (NSUInteger)objectGlobalConstantsSize { return 0; }
- (NSUInteger)meshGlobalConstantsBase { return 0; }
- (NSUInteger)meshGlobalConstantsSize { return 0; }
- (id)reflectionForFunctionDescriptor:(id)descriptor
{
    (void)descriptor;
    return nil;
}
- (id)functionReflectionWithFunctionDescriptor:(id)descriptor stage:(MTLRenderStages)stage
{
    (void)descriptor;
    (void)stage;
    return nil;
}
- (id<MTLFunctionHandle>)vertexFunctionHandleWithFunction:(id<MTLFunction>)function
{
    return [self functionHandleWithFunction:function stage:MTLRenderStageVertex];
}
- (id<MTLFunctionHandle>)fragmentFunctionHandleWithFunction:(id<MTLFunction>)function
{
    return [self functionHandleWithFunction:function stage:MTLRenderStageFragment];
}
- (id<MTLFunctionHandle>)tileFunctionHandleWithFunction:(id<MTLFunction>)function
{
    return [self functionHandleWithFunction:function stage:MTLRenderStageTile];
}
- (id<MTLFunctionHandle>)objectFunctionHandleWithFunction:(id<MTLFunction>)function
{
    (void)function;
    return nil;
}
- (id<MTLFunctionHandle>)meshFunctionHandleWithFunction:(id<MTLFunction>)function
{
    (void)function;
    return nil;
}
- (id<MTLVisibleFunctionTable>)newVisibleFunctionTableFromVertexStageWithDescriptor:(MTLVisibleFunctionTableDescriptor *)descriptor
{
    return [self newVisibleFunctionTableWithDescriptor:descriptor stage:MTLRenderStageVertex];
}
- (id<MTLVisibleFunctionTable>)newVisibleFunctionTableFromFragmentStageWithDescriptor:(MTLVisibleFunctionTableDescriptor *)descriptor
{
    return [self newVisibleFunctionTableWithDescriptor:descriptor stage:MTLRenderStageFragment];
}
- (id<MTLVisibleFunctionTable>)newVisibleFunctionTableFromTileStageWithDescriptor:(MTLVisibleFunctionTableDescriptor *)descriptor
{
    return [self newVisibleFunctionTableWithDescriptor:descriptor stage:MTLRenderStageTile];
}
- (id<MTLVisibleFunctionTable>)newVisibleFunctionTableFromObjectStageWithDescriptor:(MTLVisibleFunctionTableDescriptor *)descriptor
{
    (void)descriptor;
    return nil;
}
- (id<MTLVisibleFunctionTable>)newVisibleFunctionTableFromMeshStageWithDescriptor:(MTLVisibleFunctionTableDescriptor *)descriptor
{
    (void)descriptor;
    return nil;
}
- (id<MTLIntersectionFunctionTable>)newVertexIntersectionFunctionTableWithDescriptor:(MTLIntersectionFunctionTableDescriptor *)descriptor
{
    return [self newIntersectionFunctionTableWithDescriptor:descriptor stage:MTLRenderStageVertex];
}
- (id<MTLIntersectionFunctionTable>)newFragmentIntersectionFunctionTableWithDescriptor:(MTLIntersectionFunctionTableDescriptor *)descriptor
{
    return [self newIntersectionFunctionTableWithDescriptor:descriptor stage:MTLRenderStageFragment];
}
- (id<MTLIntersectionFunctionTable>)newTileIntersectionFunctionTableWithDescriptor:(MTLIntersectionFunctionTableDescriptor *)descriptor
{
    return [self newIntersectionFunctionTableWithDescriptor:descriptor stage:MTLRenderStageTile];
}
- (id<MTLRenderPipelineState>)newTileRenderPipelineStateWithAdditionalBinaryFunctions:(NSArray<id<MTLFunction>> *)functions
                                                                                error:(NSError **)error
{
    auto *desc = [MTLRenderPipelineFunctionsDescriptor new];
    desc.tileAdditionalBinaryFunctions = functions;
    return [self newRenderPipelineStateWithAdditionalBinaryFunctions:desc error:error];
}
- (id<MTLRenderPipelineState>)newRenderPipelineStateWithAdditionalBinaryFunctions:(NSArray<id<MTLFunction>> *)vertexFunctions
                                                fragmentAdditionalBinaryFunctions:(NSArray<id<MTLFunction>> *)fragmentFunctions
                                                                            error:(NSError **)error
{
    auto *desc = [MTLRenderPipelineFunctionsDescriptor new];
    desc.vertexAdditionalBinaryFunctions = vertexFunctions;
    desc.fragmentAdditionalBinaryFunctions = fragmentFunctions;
    return [self newRenderPipelineStateWithAdditionalBinaryFunctions:desc error:error];
}
@end

@implementation xMetalSamplerState (SPIAdoption)
- (uint64_t)gpuAddress { return 0; }
- (MTLPixelFormat)pixelFormat { return MTLPixelFormatInvalid; }
@end

@implementation xMetalDepthStencilState (SPIAdoption)
- (BOOL)readsDepth
{
    const auto t = [self tests];
    return t.compare != xmetal::a8xx::Compare::Always || t.write;
}
- (BOOL)writesDepth { return [self tests].write; }
- (BOOL)readsStencil { return [self tests].stencil; }
- (BOOL)writesStencil { return [self tests].writesStencil(); }
@end

@implementation xMetalIOCommandQueue (SPIAdoption)
- (void)barrier { [self enqueueBarrier]; }
@end

@implementation xMetalIOCommandBuffer (SPIAdoption)
- (void)barrier { [self addBarrier]; }
- (void)encodeSignalEvent:(id<MTLSharedEvent>)event value:(uint64_t)value
{
    [self signalEvent:event value:value];
}
- (void)encodeWaitForEvent:(id<MTLSharedEvent>)event value:(uint64_t)value
{
    [self waitForEvent:event value:value];
}
@end

@implementation xMetalLibrary (SPIAdoption)
- (NSUUID *)libraryIdentifier
{
    @synchronized (self) {
        NSUUID *identifier = objc_getAssociatedObject(self, &kSPILibraryIdentifierKey);
        if (!identifier) {
            identifier = [NSUUID UUID];
            objc_setAssociatedObject(self, &kSPILibraryIdentifierKey, identifier, OBJC_ASSOCIATION_RETAIN);
        }
        return identifier;
    }
}
- (NSString *)overrideTriple
{
    return objc_getAssociatedObject(self, &kSPILibraryOverrideTripleKey);
}
- (void)setOverrideTriple:(NSString *)overrideTriple
{
    objc_setAssociatedObject(self, &kSPILibraryOverrideTripleKey, [overrideTriple copy], OBJC_ASSOCIATION_RETAIN);
}
- (NSData *)bitcodeData { return nil; }
- (BOOL)serializeToURL:(NSURL *)url error:(NSError **)error
{
    if (error) *error = nil;
    if (![url isKindOfClass:NSURL.class] || !url.isFileURL || !url.fileSystemRepresentation ||
        url.hasDirectoryPath || (url.host.length && [url.host caseInsensitiveCompare:@"localhost"] != NSOrderedSame) ||
        !self.catalog || !self.catalog->archiveBytes()) {
        if (error) *error = [NSError errorWithDomain:MTLLibraryErrorDomain
                                                code:MTLLibraryErrorInternal
                                            userInfo:@{NSLocalizedDescriptionKey: @"Cannot serialize library"}];
        return NO;
    }
    NSData *data = [NSData dataWithBytes:self.catalog->archiveData() length:self.catalog->archiveBytes()];
    return [data writeToURL:url options:NSDataWritingAtomic error:error];
}
- (id<MTLFunction>)newFunctionWithDescriptor:(MTLFunctionDescriptor *)descriptor
                          destinationArchive:(id)destinationArchive
                                       error:(NSError **)error
{
    (void)destinationArchive;
    return (id)[self newFunctionWithDescriptor:descriptor error:error];
}
- (BOOL)shaderValidationEnabled
{
    NSNumber *v = objc_getAssociatedObject(self, &kSPILibraryShaderValidationKey);
    return v.boolValue;
}
- (void)setShaderValidationEnabled:(BOOL)shaderValidationEnabled
{
    objc_setAssociatedObject(self, &kSPILibraryShaderValidationKey, @(shaderValidationEnabled), OBJC_ASSOCIATION_RETAIN);
}
- (id<MTLFunction>)newFunctionWithName:(NSString *)name
                        constantValues:(MTLFunctionConstantValues *)constantValues
                         functionCache:(id)functionCache
                                 error:(NSError **)error
{
    (void)functionCache;
    return (id)[self newFunctionWithName:name constantValues:constantValues error:error];
}
- (id<MTLFunction>)newExternFunctionWithName:(NSString *)name
{
    if (![name isKindOfClass:NSString.class] || ![[self externFunctionNames] containsObject:name])
        return nil;
    return (id)[self newFunctionWithName:name];
}
@end

@implementation xMetalFunction (SPIAdoption)
- (NSArray *)arguments { return nil; }
- (NSArray *)bindings { return nil; }
- (NSArray *)relocations { return nil; }
- (void)setRelocations:(NSArray *)relocations { (void)relocations; }
- (NSString *)filePath { return nil; }
- (NSString *)unpackedFilePath { return nil; }
- (NSInteger)lineNumber { return 0; }
- (NSArray *)importedSymbols { return nil; }
- (NSArray *)importedLibraries { return nil; }
- (NSData *)bitcodeData { return nil; }
- (id)debugInstrumentationData { return nil; }
- (id)returnType { return nil; }
- (NSUInteger)renderTargetArrayIndexType { return 0; }
- (id)functionHandle { return nil; }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
- (id<MTLArgumentEncoder>)newArgumentEncoderWithBufferIndex:(NSUInteger)bufferIndex
                                                 reflection:(MTLAutoreleasedArgument *)reflection
                                             binaryArchives:(NSArray<id<MTLBinaryArchive>> *)binaryArchives
{
    (void)binaryArchives;
    return [self newArgumentEncoderWithBufferIndex:bufferIndex reflection:reflection];
}
- (id<MTLArgumentEncoder>)newArgumentEncoderWithBufferIndex:(NSUInteger)bufferIndex
                                            pipelineLibrary:(id)pipelineLibrary
{
    (void)pipelineLibrary;
    return [self newArgumentEncoderWithBufferIndex:bufferIndex];
}
- (id<MTLArgumentEncoder>)newArgumentEncoderWithBufferIndex:(NSUInteger)bufferIndex
                                                 reflection:(MTLAutoreleasedArgument *)reflection
                                            pipelineLibrary:(id)pipelineLibrary
{
    (void)pipelineLibrary;
    return [self newArgumentEncoderWithBufferIndex:bufferIndex reflection:reflection];
}
#pragma clang diagnostic pop
- (id)reflectionWithOptions:(MTLPipelineOption)options
{
    (void)options;
    return nil;
}
- (id)reflectionWithOptions:(MTLPipelineOption)options
             binaryArchives:(NSArray<id<MTLBinaryArchive>> *)binaryArchives
{
    (void)options;
    (void)binaryArchives;
    return nil;
}
- (id)reflectionWithOptions:(MTLPipelineOption)options
            pipelineLibrary:(id)pipelineLibrary
{
    (void)options;
    (void)pipelineLibrary;
    return nil;
}
- (void)reflectionWithOptions:(MTLPipelineOption)options
            completionHandler:(void (^)(id))completionHandler
{
    (void)options;
    if (completionHandler) completionHandler(nil);
}
- (id<MTLFunction>)newFunctionWithPluginData:(NSData *)pluginData bitcodeType:(uint8_t)bitcodeType
{
    (void)pluginData;
    (void)bitcodeType;
    return nil;
}
@end
