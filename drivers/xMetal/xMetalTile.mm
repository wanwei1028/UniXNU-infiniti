// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "xMetalTile.h"
#import "System/Compilation.h"
#import "System/BindingReflection.h"
#import <objc/runtime.h>
#import "RecordedWork.hpp"
#import "System/FunctionTables.h"
#include "NativeSampler.hpp"
#include "NativeCompute.hpp"
#include "NativeInline.hpp"
#include "NativeImage.hpp"
#include "A840Compute.hpp"
#include "NativePrograms.hpp"
#include "NativeTextureFormat.hpp"
#include "xMetalAir.hpp"
#include <cstring>
#include <new>

using namespace xmetal::driver;
namespace air = xmetal::air;

@interface xMetalLibrary (TileInputs)
- (const air::Library *)catalog;
@end
@interface xMetalFunction (TileInputs)
@property(nonatomic, readonly) xMetalLibrary *library;
@property(nonatomic, readonly, copy) NSString *entryName;
@end

namespace {
constexpr unsigned side = air::TileLayout::side, threads = air::TileLayout::threads;

struct TileBuffer {
    xMetalBuffer *buffer = nil;
    NSUInteger offset = 0;
    NativeCompute::Uniform uniform(uint32_t bytes) const {
        return {buffer.backing, offset, buffer ? bytes : 0};
    }
    bool covers(uint64_t bytes, uint32_t alignment) const {
        return buffer && buffer.backing && buffer.storageMode == MTLStorageModeShared &&
               buffer.backing->contents() && !(offset % alignment) && offset <= buffer.length &&
               bytes <= buffer.length - offset;
    }
    IOReturn snapshot(Session::Batch &batch, void *dst, uint32_t bytes) const {
        if (!buffer) return kIOReturnSuccess;
        if (batch.hasPendingWrite(buffer.backing, offset, bytes)) return kXMetalBatchSplitRequired;
        return batch.readBuildInput(buffer.backing, offset, dst, bytes) ? kIOReturnSuccess : kIOReturnBadArgument;
    }
};

// These are private to one dispatch. Inline bytes are captured during
// encoding. Bound constants are filled after all earlier GPU writers retire.
// The GPU consumes the validated snapshot, with a full final dword even
// when the source ends at an odd half or at the end of a buffer.
struct TileParameters {
    uint16_t params[8]{}, weights[28]{};
    static uint32_t paramBytes(air::TileLayout layout) {
        return layout.luma() ? 8 : layout.weightCount ? 12 : 4;
    }
    static uint32_t weightBytes(air::TileLayout layout) {
        return layout.luma() ? 0 : layout.weightCount ? 2 * layout.weightCount : 2;
    }
};
static_assert(offsetof(TileParameters, weights) == 16 && sizeof(TileParameters) == 72);

IOReturn appendGeneralTile(Session::Batch &batch, LiveProgram program, xMetalTexture *attachment,
                           xMetalTexture *texture, const TileBuffer &first, const TileBuffer &second,
                           xMetalBuffer *upload)
{
    const auto &shader = *program->primary;
    const auto layout = shader.textures().tile;
    const auto &abi = shader.generalCompute();
    const bool blur = layout.mode == air::TileLayout::Mode::Blur;
    if (!layout.valid() || !layout.general() || abi.buffers.size() != 2 || abi.samples.size() != 1 ||
        abi.storages.size() != unsigned(!layout.luma()) || abi.boundSamplerCount() ||
        !upload.contents || upload.length != sizeof(TileParameters)) return kIOReturnBadArgument;
    const auto pBytes = TileParameters::paramBytes(layout), wBytes = TileParameters::weightBytes(layout);
    TileParameters values;
    std::memcpy(&values, upload.contents, sizeof(values));
    if (auto status = first.snapshot(batch, values.params, pBytes)) return status;
    if (wBytes) {
        if (auto status = second.snapshot(batch, values.weights, wBytes)) return status;
    }
    const uint32_t w = uint32_t(attachment.width), h = uint32_t(attachment.height);
    const uint32_t tile = layout.tileSide(), local = layout.localSide();
    const uint32_t gx = (w + tile - 1) / tile, gy = (h + tile - 1) / tile;
    const auto &p = values.params;
    uint64_t outputBytes = 0;
    if (layout.luma()) {
        // Every group, including one whose valid pixel count is zero,
        // stores 8 SIMD or 16 quad float2 partials. Only loads are masked.
        if (!p[0] || !p[1] || p[0] > w || p[1] > h || p[2] < gx) return kIOReturnBadArgument;
        const uint64_t blocks = uint64_t(gy - 1) * p[2] + gx;
        outputBytes = blocks * (layout.mode == air::TileLayout::Mode::Luma ? 64 : 128);
        if (!second.covers(outputBytes, 8) || outputBytes > 0x3fffffffull * 4 ||
            (second.buffer.backing == first.buffer.backing &&
             first.offset < second.offset + outputBytes && second.offset < first.offset + pBytes))
            return kIOReturnBadArgument;
    } else if (blur) {
        // Each lane reads both the primary tile and its fill neighbour.
        if (w % tile || h % tile || p[0] + p[2] + w > texture.width ||
            p[1] + p[3] + h > texture.height || p[4] > 1 || p[5] >= 0x7c00) return kIOReturnBadArgument;
        for (unsigned i = 0; i < layout.weightCount; ++i)
            if ((values.weights[i] & 0x7c00) == 0x7c00) return kIOReturnBadArgument;
    } else {
        const air::TileArguments args{p[0], p[1], values.weights[0]};
        if (!args.valid() || w % tile || h % tile || args.x + w / layout.scale() > texture.width ||
            args.y + h / layout.scale() > texture.height) return kIOReturnBadArgument;
    }
    std::memcpy(upload.contents, &values, sizeof(values));
    NativeCompute::GeneralBufferView buffers[2]{};
    for (unsigned i = 0; i < 2; ++i) {
        const auto &slot = abi.buffers[i];
        if (slot.index == layout.originBuffer && !slot.write)
            buffers[i] = {upload.backing, 0, pBytes, slot.index};
        else if (slot.index == layout.gainBuffer && slot.write == layout.luma())
            buffers[i] = layout.luma() ?
                NativeCompute::GeneralBufferView{second.buffer.backing, second.offset, outputBytes, slot.index} :
                NativeCompute::GeneralBufferView{upload.backing, offsetof(TileParameters, weights),
                                                 (wBytes + 3u) & ~3u, slot.index};
        else return kIOReturnBadArgument;
    }
    // Attachment access comes from the render pass. The separate user
    // texture must carry its own shader usage, checked in the encoder.
    xMetalTexture *src = blur ? texture : attachment, *dst = blur ? attachment : texture;
    NativeCompute::GeneralSampleView sample{src.backing, storageFormat(src.pixelFormat), 0, 1,
        uint32_t(src.width), uint32_t(src.height), 1, 1, 0, src.bytesPerRow};
    sample.swizzle = xmetal::a8xx::identitySwizzle;
    NativeCompute::GeneralStorageView storage{};
    if (!layout.luma())
        storage = {dst.backing, storageFormat(dst.pixelFormat), 0, 2, uint32_t(dst.width),
                   uint32_t(dst.height), 0, dst.bytesPerRow};
    const NativeCompute::GeneralDispatch dispatch{buffers, 2, &sample, 1,
        layout.luma() ? nullptr : &storage, unsigned(!layout.luma()), nullptr, 0,
        {gx, gy, 1}, {local, local, 1}, {gx * local, gy * local, 1}};
    return NativeCompute::appendGeneral(batch, std::move(program), dispatch);
}

bool color(MTLPixelFormat format)
{
    return format == MTLPixelFormatBGRA8Unorm || format == MTLPixelFormatRGBA8Unorm;
}

template<class T> T *snapshot(T *object, T *defaults)
{
    const auto type = object_getClass(defaults);
    if (!type || object_getClass(object) != type) return nil;
    T *value = [object copy];
    return value != object && object_getClass(value) == type ? value : nil;
}

bool regular(xMetalTexture *t, xMetalDevice *device, MTLTextureUsage required)
{
    return object_getClass(t) == xMetalTexture.class && t.device == device && color(t.pixelFormat) &&
           t.textureType == MTLTextureType2D && t.depth == 1 && t.arrayLength == 1 && t.sampleCount == 1 &&
           t.mipmapLevelCount == 1 && t.width && t.height && t.width <= air::TextureLayout::maxDimension &&
           t.height <= air::TextureLayout::maxDimension && !t.buffer && !t.bufferOffset &&
           !t.mipRoot && !t.parentTexture && !t.isIOSurfaceBacked &&
           sampledSwizzle(t.swizzle) == xmetal::a8xx::identitySwizzle &&
           t.storageMode == MTLStorageModeShared && t.cpuCacheMode == MTLCPUCacheModeDefaultCache &&
           (t.usage & required) == required && t.backing && t.backing->contents();
}

bool validPass(MTLRenderPassDescriptor *descriptor, xMetalTexture *input, xMetalDevice *device, NSUInteger &size)
{
    auto defaults = [MTLRenderPassDescriptor renderPassDescriptor];
    auto p = snapshot(descriptor, defaults);
    if (!p || p.tileWidth != p.tileHeight ||
        ![xMetalTileCommandEncoder acceptsColorTexture:input device:device tileSide:p.tileWidth] ||
        p.imageblockSampleLength ||
        p.threadgroupMemoryLength || p.renderTargetArrayLength > 1 || p.defaultRasterSampleCount > 1 ||
        p.visibilityResultBuffer || p.rasterizationRateMap || [p getSamplePositions:nullptr count:0] ||
        (p.renderTargetWidth && p.renderTargetWidth != input.width) ||
        (p.renderTargetHeight && p.renderTargetHeight != input.height)) return false;
    auto a = p.colorAttachments[0];
    if (!a || a.texture || a.resolveTexture || a.loadAction != MTLLoadActionLoad ||
        a.storeAction != MTLStoreActionStore || a.level || a.slice || a.depthPlane) return false;
    const auto sample = p.sampleBufferAttachments[0];
    if (!sample || sample.sampleBuffer || sample.startOfVertexSampleIndex != MTLCounterDontSample ||
        sample.endOfVertexSampleIndex != MTLCounterDontSample ||
        sample.startOfFragmentSampleIndex != MTLCounterDontSample ||
        sample.endOfFragmentSampleIndex != MTLCounterDontSample) return false;
    size = defaults.tileWidth = defaults.tileHeight = p.tileWidth;
    defaults.defaultRasterSampleCount = p.defaultRasterSampleCount;
    defaults.renderTargetArrayLength = p.renderTargetArrayLength;
    defaults.renderTargetWidth = p.renderTargetWidth;
    defaults.renderTargetHeight = p.renderTargetHeight;
    defaults.colorAttachments[0].loadAction = MTLLoadActionLoad;
    defaults.colorAttachments[0].storeAction = MTLStoreActionStore;
    // Includes unused color slots, depth/stencil and all sample attachments.
    return [defaults isEqual:p];
}

void reject(NSError **error, MTLLibraryError code, NSString *description)
{
    if (error) *error = [NSError errorWithDomain:MTLLibraryErrorDomain code:code
                                         userInfo:@{NSLocalizedDescriptionKey:description}];
}

}

@interface xMetalTilePipelineState ()
- (instancetype)initWithFunction:(xMetalFunction *)fn format:(MTLPixelFormat)format
                           label:(NSString *)label matchesTile:(BOOL)matchesTile error:(NSError **)error;
- (air::TileLayout)layout;
- (LiveProgram)program;
- (BOOL)pinPrograms:(BorrowedResources::Programs &)pins;
@end

@implementation xMetalDevice (TileRender)
- (xMetalTilePipelineState *)newRenderPipelineStateWithTileDescriptor:(MTLTileRenderPipelineDescriptor *)descriptor
    options:(MTLPipelineOption)options reflection:(MTLAutoreleasedRenderPipelineReflection *)reflection
    error:(NSError **)error
{
    if (reflection) *reflection = nil;
    auto p = snapshot(descriptor, [MTLTileRenderPipelineDescriptor new]);
    if (!xMetalCanCompile(options,p.binaryArchives,error)) return nil;
    id fn = p.tileFunction;
    if (object_getClass(fn) != xMetalFunction.class || ![fn conformsToProtocol:@protocol(MTLFunction)]) {
        reject(error, MTLLibraryErrorCompileFailure, @"Invalid tile function");
        return nil;
    }
    auto state=[self newTilePipeline:p function:fn bound:YES error:error];
    if (state && options && reflection) {
        *reflection=xMetalRenderReflection(nil,nil,fn,nil,nil,options,error);
        if (!*reflection) return nil;
    }
    return state;
}
- (void)newRenderPipelineStateWithTileDescriptor:(MTLTileRenderPipelineDescriptor *)descriptor
    options:(MTLPipelineOption)options completionHandler:(xMetalTileCompletion)completion
{
    if (!completion) [NSException raise:NSInvalidArgumentException format:@"Missing tile completion"];
    auto p = snapshot(descriptor, [MTLTileRenderPipelineDescriptor new]);
    xMetalCompileAsync(^dispatch_block_t {
        NSError *error = nil;
        MTLRenderPipelineReflection *reflection=nil;
        auto state = [self newRenderPipelineStateWithTileDescriptor:p options:options reflection:&reflection error:&error];
        return ^{ completion(state, reflection, error); };
    });
}
- (xMetalTilePipelineState *)newRenderPipelineStateWithTileDescriptor:(MTLTileRenderPipelineDescriptor *)descriptor
                                                         tileFunction:(xMetalFunction *)function
                                                                error:(NSError **)error
{
    return [self newTilePipeline:snapshot(descriptor, [MTLTileRenderPipelineDescriptor new])
                       function:function bound:NO error:error];
}
- (xMetalTilePipelineState *)newTilePipeline:(MTLTileRenderPipelineDescriptor *)p
                                  function:(xMetalFunction *)function bound:(BOOL)bound error:(NSError **)error
{
    auto defaults = [MTLTileRenderPipelineDescriptor new];
    defaults.threadgroupSizeMatchesTileSize = p.threadgroupSizeMatchesTileSize;
    if (bound) defaults.tileFunction = p.tileFunction;
    defaults.binaryArchives = p.binaryArchives;
    if (p.label) defaults.label = p.label;
    if (p && color(p.colorAttachments[0].pixelFormat))
        defaults.colorAttachments[0].pixelFormat = p.colorAttachments[0].pixelFormat;
    auto *session = self.session;
    if (!session || !sm8850gpu::compute::supportedDevice(session->info()) ||
        object_getClass(function) != xMetalFunction.class || function.device != self ||
        function.functionType != MTLFunctionTypeKernel || function.functionConstantsDictionary.count ||
        !p || !xMetalValidArchives(self,p.binaryArchives) || (!bound && p.tileFunction) ||
        p.rasterSampleCount != 1 ||
        !color(p.colorAttachments[0].pixelFormat) || ![defaults isEqual:p]) {
        reject(error, MTLLibraryErrorCompileFailure, @"Unsupported implicit tile pipeline");
        return nil;
    }
    return [[xMetalTilePipelineState alloc] initWithFunction:function format:p.colorAttachments[0].pixelFormat
                                                     label:p.label matchesTile:p.threadgroupSizeMatchesTileSize
                                                     error:error];
}
@end

@implementation xMetalTilePipelineState {
    // Single immutable program, independent of the bytes for each dispatch.
    LiveProgram _base;
}
- (instancetype)initWithFunction:(xMetalFunction *)fn format:(MTLPixelFormat)format
                           label:(NSString *)label matchesTile:(BOOL)matchesTile error:(NSError **)error
{
    if (!(self = [super init])) return nil;
    _device = fn.device;
    _label = [label copy];
    _colorPixelFormat = format;
    _threadgroupSizeMatchesTileSize = matchesTile;
    try {
        auto created = std::make_shared<ProgramSet>();
        std::string error;
        created->primary = fn.library.catalog->compileTile(_device.chipID, fn.entryName.UTF8String,
                                                          storageFormat(format), {}, error);
        if (created->primary) {
            const auto &shader = *created->primary;
            const auto &layout = shader.textures().tile;
            if (layout.valid() && (!matchesTile || layout.localSide() == layout.tileSide()) &&
                (layout.general() ? NativeCompute::supportsGeneral(shader) : NativeCompute::supportsTextures(shader)) &&
                !created->prepare(_device.session)) _base = std::move(created);
        }
    } catch (const std::bad_alloc &) {
        reject(error, MTLLibraryErrorCompileFailure, @"Cannot allocate the implicit tile program");
        return nil;
    }
    if (!_base) {
        reject(error, MTLLibraryErrorCompileFailure, @"Could not validate, compile and upload the implicit tile");
        return nil;
    }
    return self;
}
- (MTLRenderPipelineReflection *)reflection { return objc_getAssociatedObject(self,@selector(reflection)); }
- (NSUInteger)maxTotalThreadsPerThreadgroup { const auto n = self.layout.localSide(); return n * n; }
- (air::TileLayout)layout { return _base->primary->textures().tile; }
- (LiveProgram)program { return _base; }
- (BOOL)pinPrograms:(BorrowedResources::Programs &)pins
{
    if (!_base) return NO;
    pins.push_back(_base);
    return YES;
}
@end

@interface xMetalTileDispatch : NSObject <xMetalRecordedWork>
- (instancetype)initWithState:(xMetalTilePipelineState *)state arguments:(air::TileArguments)args
                        origin:(TileBuffer)origin gain:(TileBuffer)gain
                         input:(xMetalTexture *)input output:(xMetalTexture *)output upload:(xMetalBuffer *)upload;
@end
@implementation xMetalTileDispatch {
    xMetalTilePipelineState *_state;
    air::TileArguments _arguments;
    TileBuffer _origin, _gain;
    xMetalBuffer *_upload;
    xMetalTexture *_input, *_output;
}
- (instancetype)initWithState:(xMetalTilePipelineState *)state arguments:(air::TileArguments)args
                        origin:(TileBuffer)origin gain:(TileBuffer)gain
                         input:(xMetalTexture *)input output:(xMetalTexture *)output upload:(xMetalBuffer *)upload
{
    if ((self = [super init])) {
        _state = state;
        _arguments = args;
        _origin = origin;
        _gain = gain;
        _upload = upload;
        _input = input;
        _output = output;
    }
    return self;
}
- (xMetalResolveWork)borrowResources:(BorrowedResources &)bindings
{
    if (_upload) bindings.keepUpload(_upload);
    const auto upload = bindings.bind(_upload);
    const auto input = bindings.bind(_input), output = bindings.bind(_output);
    const auto state = bindings.pipeline(_state);
    const auto origin = bindings.bind(_origin.buffer), gain = bindings.bind(_gain.buffer);
    const auto o = _origin.offset, g = _gain.offset;
    const auto args = _arguments;
    return ^id<xMetalRecordedWork>(NSArray *objects) {
        return [[xMetalTileDispatch alloc] initWithState:state(objects) arguments:args
                                                 origin:TileBuffer{origin(objects), o} gain:TileBuffer{gain(objects), g}
                                                  input:input(objects) output:output(objects) upload:upload(objects)];
    };
}
- (BOOL)maySplitBatch { return _upload && (_origin.buffer || (_gain.buffer && !_state.layout.luma())); }
- (IOReturn)appendToBatch:(Session::Batch &)batch
{
    if (_upload) return appendGeneralTile(batch, _state.program, _input, _output, _origin, _gain, _upload);
    const auto view = [](xMetalTexture *t, uint32_t index) {
        return NativeCompute::TextureView{t.backing, storageFormat(t.pixelFormat), index, shaderUsage(t.usage),
                                          uint32_t(t.width), uint32_t(t.height), t.bytesPerRow};
    };
    const NativeCompute::TextureView views[] = {view(_input, 0), view(_output, 1)};
    const auto program = _state.program;
    const auto scale = program->primary->textures().tile.scale();
    return NativeCompute::appendTextures(batch, *program->primary, views, 2, uint32_t(_input.width)/scale/threads,
                                         uint32_t(_input.height)/scale/threads, side, side, &_arguments,
                                         {_origin.uniform(4), _gain.uniform(2)});
}
@end

@interface xMetalTileCommandEncoder ()
- (instancetype)initWithBuffer:(xMetalCommandBuffer *)owner colorTexture:(xMetalTexture *)texture
                      tileSide:(NSUInteger)size;
@end
@implementation xMetalCommandBuffer (TileRender)
- (xMetalTileCommandEncoder *)tileRenderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)descriptor
                                                       colorTexture:(xMetalTexture *)texture
{
    NSUInteger size = 0;
    if (!validPass(descriptor, texture, self.device, size)) {
        [self beginNativeEncoding];
        [self recordWork:nil error:kIOReturnBadArgument];
        [self endNativeEncoding];
        return nil;
    }
    return [[xMetalTileCommandEncoder alloc] initWithBuffer:self colorTexture:texture tileSide:size];
}
@end

@implementation xMetalTileCommandEncoder {
    xMetalCommandBuffer *_owner;
    xMetalTilePipelineState *_state;
    NSMutableArray<NSString *> *_debugGroups;
    NSString *_signpost;
    xMetalTexture *_input, *_textures[32];
    TileBuffer _buffers[31];
    id _tables[31];
    xMetalSamplerState *_samplers[16];
    struct { float low,high; } _lod[16];
    uint8_t _bytes[31][64], _sizes[31];
    NSUInteger _side;
    bool _sent, _invalid, _nested;
}
+ (NSUInteger)tileSide { return side; }
+ (BOOL)acceptsColorTexture:(xMetalTexture *)texture device:(xMetalDevice *)device
{
    return [self acceptsColorTexture:texture device:device tileSide:side] &&
           (texture.usage & MTLTextureUsageShaderRead);
}
+ (BOOL)acceptsColorTexture:(xMetalTexture *)texture device:(xMetalDevice *)device tileSide:(NSUInteger)size
{
    return regular(texture, device, MTLTextureUsageRenderTarget) &&
           ((size == side && !(texture.width % side) && !(texture.height % side)) || size == 32);
}
- (instancetype)initWithinRenderPass:(xMetalCommandBuffer *)owner colorTexture:(xMetalTexture *)texture
                           tileSide:(NSUInteger)size
{
    if (![xMetalTileCommandEncoder acceptsColorTexture:texture device:owner.device tileSide:size]) return nil;
    if ((self = [super init])) {
        _nested = true;
        _side = size;
        _owner = owner;
        _input = texture;
        _device = owner.device;
    }
    return self;
}
- (instancetype)initWithBuffer:(xMetalCommandBuffer *)owner colorTexture:(xMetalTexture *)texture
                      tileSide:(NSUInteger)size
{
    if ((self=[self initWithinRenderPass:owner colorTexture:texture tileSide:size])) {
        _nested = false;
        [owner beginNativeEncoding];
    }
    return self;
}
- (NSUInteger)tileWidth { return _side; }
- (NSUInteger)tileHeight { return _side; }
- (void)checkActive
{
    if (!_owner) [NSException raise:NSInternalInconsistencyException format:@"Tile pass already ended"];
}
- (void)fail
{
    _invalid = true;
    [_owner recordWork:nil error:kIOReturnBadArgument];
}
- (void)setRenderPipelineState:(xMetalTilePipelineState *)state
{
    [self checkActive];
    if (_sent || object_getClass(state) != xMetalTilePipelineState.class || state.device != _device ||
        state.colorPixelFormat != _input.pixelFormat || state.layout.tileSide() != _side ||
        (!state.layout.general() && !(_input.usage & MTLTextureUsageShaderRead))) { [self fail]; return; }
    _state = state;
}
- (void)setTileTexture:(xMetalTexture *)texture atIndex:(NSUInteger)index
{
    [self checkActive];
    if (_sent || _invalid || index >= 32 || (texture && (!regular(texture, _device, MTLTextureUsageUnknown) ||
        !shaderUsage(texture.usage) ||
        texture.pixelFormat != _input.pixelFormat || texture.backing == _input.backing))) {
        [self fail];
        return;
    }
    _textures[index] = texture;
}
#include "System/EncoderCommands.inc"
#include "System/MeshTileBindings.inc"
- (void)setTileBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index
{
    [self checkActive];
    if (_sent || _invalid || index >= 31 || !length || length > sizeof(_bytes[0]) ||
        !copyInlineBytes(*_device.session, _bytes[index], bytes, length)) {
        [self fail];
        return;
    }
    _buffers[index] = {};
    _tables[index] = nil;
    _sizes[index] = uint8_t(length);
}
- (void)setTileBuffer:(xMetalBuffer *)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index
{
    [self checkActive];
    if (_sent || _invalid || index >= 31 || (!buffer && offset) ||
        (buffer && (object_getClass(buffer) != xMetalBuffer.class || buffer.device != _device ||
                    offset >= buffer.length))) { [self fail]; return; }
    _buffers[index] = {buffer, offset};
    _tables[index] = nil;
    _sizes[index] = 0;
}
- (void)setTileBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index
{
    [self checkActive];
    if (index >= 31 || !_buffers[index].buffer) { [self fail]; return; }
    [self setTileBuffer:_buffers[index].buffer offset:offset atIndex:index];
}
- (void)setTileBuffers:(const id<MTLBuffer> __unsafe_unretained *)buffers
               offsets:(const NSUInteger *)offsets withRange:(NSRange)r
{
    [self checkActive];
    if (![self validTileRange:r capacity:31 data:offsets ? buffers : nullptr]) return;
    for (NSUInteger i = 0; i < r.length; ++i)
        [self setTileBuffer:(xMetalBuffer *)buffers[i] offset:offsets[i] atIndex:r.location+i];
}
- (void)dispatchThreadsPerTile:(MTLSize)n
{
    [self checkActive];
    if (_sent || _invalid || !_state || n.depth != 1) {
        [self fail];
        return;
    }
    const auto layout = _state.layout;
    if (!layout.valid() || _side != layout.tileSide() || n.width != layout.localSide() || n.height != n.width) {
        [self fail];
        return;
    }
    auto *output = layout.luma() ? nil : _textures[layout.outputTexture];
    const auto usage = layout.weightCount ? MTLTextureUsageShaderRead : MTLTextureUsageShaderWrite;
    if (!layout.luma() && !(output.usage & usage)) { [self fail]; return; }
    if (layout.general()) {
        TileParameters params;
        auto snapshot = [&](unsigned slot, uint32_t bytes, uint32_t alignment, void *dst) {
            const auto &binding = _buffers[slot];
            if (binding.buffer) return binding.covers(bytes, alignment);
            if (_sizes[slot] < bytes) return false;
            std::memcpy(dst, _bytes[slot], bytes);
            return true;
        };
        if (!snapshot(layout.originBuffer, TileParameters::paramBytes(layout), layout.luma() ? 8 : 4,
                      params.params) ||
            !(layout.luma() ? _buffers[layout.gainBuffer].covers(8, 8) :
              snapshot(layout.gainBuffer, TileParameters::weightBytes(layout), 2, params.weights))) {
            [self fail];
            return;
        }
        auto *upload = [_device newBufferWithLength:sizeof(params) options:MTLResourceStorageModeShared];
        if (!upload.contents) { [_owner recordWork:nil error:kIOReturnNoMemory]; return; }
        std::memcpy(upload.contents, &params, sizeof(params));
        auto *work = [[xMetalTileDispatch alloc] initWithState:_state arguments:air::TileArguments{}
                                                      origin:_buffers[layout.originBuffer] gain:_buffers[layout.gainBuffer]
                                                       input:_input output:output upload:upload];
        [_owner recordWork:work error:work ? kIOReturnSuccess : kIOReturnNoMemory];
        _sent = !_nested;
        return;
    }
    if ((!_buffers[layout.originBuffer].buffer && _sizes[layout.originBuffer] != 4) ||
        (!_buffers[layout.gainBuffer].buffer && _sizes[layout.gainBuffer] != 2)) {
        [self fail];
        return;
    }
    air::TileArguments args;
    if (!_buffers[layout.originBuffer].buffer) {
        std::memcpy(&args.x, _bytes[layout.originBuffer], 2);
        std::memcpy(&args.y, _bytes[layout.originBuffer] + 2, 2);
    }
    if (!_buffers[layout.gainBuffer].buffer) std::memcpy(&args.gain, _bytes[layout.gainBuffer], 2);
    if (!output || !args.valid() || args.x + _input.width / layout.scale() > output.width ||
        args.y + _input.height / layout.scale() > output.height) { [self fail]; return; }

    auto *work = [[xMetalTileDispatch alloc] initWithState:_state arguments:args
                                                  origin:_buffers[layout.originBuffer] gain:_buffers[layout.gainBuffer]
                                                   input:_input output:output upload:nil];
    [_owner recordWork:work error:work ? kIOReturnSuccess : kIOReturnNoMemory];
    _sent = !_nested;
}
- (void)updateFence:(xMetalFence *)fence afterStages:(MTLRenderStages)stages
{
    [self checkActive];
    if (stages != MTLRenderStageTile) { [self fail]; return; }
    [_owner recordFence:fence update:YES];
}
- (void)waitForFence:(xMetalFence *)fence beforeStages:(MTLRenderStages)stages
{
    [self checkActive];
    if (stages != MTLRenderStageTile || _sent) { [self fail]; return; }
    [_owner recordFence:fence update:NO];
}
- (void)sampleCountersInBuffer:(id<MTLCounterSampleBuffer>)samples atSampleIndex:(NSUInteger)i withBarrier:(BOOL)wait
{
    [self checkActive];
    [_owner recordTimestamp:samples index:i barrier:wait];
}
- (void)endEncoding
{
    [self checkActive];
    if (!_nested) {
        if (!_sent) [self fail];
        [_owner recordEncoderLabel:self.label];
        [_owner endNativeEncoding];
    }
    _owner = nil;
    _state = nil;
    _input = nil;
    _debugGroups=nil;
    _signpost=nil;
    for (auto &t : _textures) t = nil;
    for (auto &u : _buffers) u = {};
    for (auto &t : _tables) t = nil;
    for (auto &s : _samplers) s = nil;
}
@end
