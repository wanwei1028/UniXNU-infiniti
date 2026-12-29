// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "System/VideoTrace.hpp"
#import "xMetalRender.h"
#import "System/Compilation.h"
#import "xMetalResourceID.h"
#import "xMetalTile.h"
#import "System/FunctionTables.h"
#include "System/DeviceCapabilities.hpp"
#include "System/DeviceContract.hpp"
#import <objc/runtime.h>
#import "RecordedWork.hpp"
#import "xMetalIndirect.h"
#include "NativeTransformed.hpp"
#include "NativeRenderScope.hpp"
#include "NativeSampler.hpp"
#include "NativeTextureFormat.hpp"
#include "NativePrograms.hpp"
#include "StageDiagnostics.hpp"
#include "NativeCompute.hpp"
#include "A840Compute.hpp"
#include "xMetalMesh.hpp"
#include "xMetalAir.hpp"
#include "xMetalAir2Nir.hpp"
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <mach-o/dyld.h>
#include <mutex>
#include <new>
#include <tuple>
#if defined(XMETAL_DRIVER_BUNDLE)
#include <os/log.h>
#endif

using namespace xmetal::driver;
namespace air = xmetal::air;
namespace profiles = xmetal::profiles;
namespace gpu = xmetal::a8xx;
using RenderFormats = std::array<MTLPixelFormat,gpu::maxColorTargets>;

@interface MTLRenderPassDescriptor (xMetalPassVisibility)
@property(nonatomic) BOOL fineGrainedBackgroundVisibilityEnabled;
@end

@interface xMetalDevice (DpuScanoutPolicy)
@property(nonatomic, readonly) BOOL xMetalDpuUbwcDisabled;
@end

@interface xMetalCommandBuffer (InlineArena)
- (void **)inlineArenaSlotWithDestroy:(void (*)(void *))destroy;
@end

@interface xMetalTexture (ViewFormatCompatibility)
+ (BOOL)format:(MTLPixelFormat)parentFmt compatibleWith:(MTLPixelFormat)targetFmt
       storage:(MTLStorageMode)mode optimized:(BOOL)optimized;
@end
@interface xMetalLibrary (RenderInputs)
- (const air::Library *)catalog;
@end
@interface xMetalFunction (RenderInputs)
@property(nonatomic, readonly) xMetalLibrary *library;
@property(nonatomic, readonly, copy) NSString *entryName;
@end
@interface xMetalRenderPipelineDescriptor ()
@property(nonatomic) MTLPrimitiveTopologyClass topology;
@property(nonatomic) gpu::BlendState blend;
@property(nonatomic) RenderFormats formats;
@property(nonatomic) BOOL supportIndirectCommandBuffers;
@end
@implementation xMetalRenderPipelineDescriptor
- (MTLPixelFormat)colorPixelFormat { return _formats[0]; }
- (void)setColorPixelFormat:(MTLPixelFormat)format { _formats[0] = format; }
- (MTLPixelFormat)secondaryColorPixelFormat { return _formats[1]; }
- (void)setSecondaryColorPixelFormat:(MTLPixelFormat)format { _formats[1] = format; }
- (instancetype)init
{
    if ((self = [super init])) _rasterSampleCount = 1;
    return self;
}
- (id)copyWithZone:(NSZone *)zone
{
    auto p = [[xMetalRenderPipelineDescriptor allocWithZone:zone] init];
    p.label = _label;
    p.vertexFunction = _vertexFunction;
    p.fragmentFunction = _fragmentFunction;
    p.vertexLinkedFunctions = _vertexLinkedFunctions;
    p.fragmentLinkedFunctions = _fragmentLinkedFunctions;
    p.vertexDescriptor = _vertexDescriptor;
    p.formats = _formats;
    p.depthAttachmentPixelFormat = _depthAttachmentPixelFormat;
    p.stencilAttachmentPixelFormat = _stencilAttachmentPixelFormat;
    p.rasterSampleCount = _rasterSampleCount;
    p.topology = _topology;
    p.blend = _blend;
    p.supportIndirectCommandBuffers = _supportIndirectCommandBuffers;
    return p;
}
@end
@implementation xMetalRenderPassDescriptor {
    RenderColors _colors;
}
- (const RenderColors &)colors { return _colors; }
- (void)setColorTexture:(xMetalTexture *)texture resolveTexture:(xMetalTexture *)resolve
             loadAction:(MTLLoadAction)load storeAction:(MTLStoreAction)store
             clearColor:(MTLClearColor)clear atIndex:(NSUInteger)index
{
    if (index>=_colors.size()) [NSException raise:NSRangeException format:@"Invalid color attachment %lu",index];
    _colors[index]={texture,resolve,load,store,clear};
}
- (xMetalTexture *)colorTexture { return _colors[0].texture; }
- (void)setColorTexture:(xMetalTexture *)t { _colors[0].texture=t; }
- (xMetalTexture *)resolveTexture { return _colors[0].resolve; }
- (void)setResolveTexture:(xMetalTexture *)t { _colors[0].resolve=t; }
- (MTLLoadAction)loadAction { return _colors[0].load; }
- (void)setLoadAction:(MTLLoadAction)a { _colors[0].load=a; }
- (MTLStoreAction)storeAction { return _colors[0].store; }
- (void)setStoreAction:(MTLStoreAction)a { _colors[0].store=a; }
- (MTLClearColor)clearColor { return _colors[0].clear; }
- (void)setClearColor:(MTLClearColor)c { _colors[0].clear=c; }
- (xMetalTexture *)secondaryColorTexture { return _colors[1].texture; }
- (void)setSecondaryColorTexture:(xMetalTexture *)t { _colors[1].texture=t; }
- (xMetalTexture *)secondaryResolveTexture { return _colors[1].resolve; }
- (void)setSecondaryResolveTexture:(xMetalTexture *)t { _colors[1].resolve=t; }
- (MTLLoadAction)secondaryLoadAction { return _colors[1].load; }
- (void)setSecondaryLoadAction:(MTLLoadAction)a { _colors[1].load=a; }
- (MTLStoreAction)secondaryStoreAction { return _colors[1].store; }
- (void)setSecondaryStoreAction:(MTLStoreAction)a { _colors[1].store=a; }
- (MTLClearColor)secondaryClearColor { return _colors[1].clear; }
- (void)setSecondaryClearColor:(MTLClearColor)c { _colors[1].clear=c; }
- (instancetype)init
{
    if ((self = [super init])) {
        _colors[1].load = MTLLoadActionLoad;
        _colors[1].store = MTLStoreActionStore;
        _depthLoadAction = _stencilLoadAction = MTLLoadActionClear;
        _depthStoreAction = _stencilStoreAction = MTLStoreActionDontCare;
        _clearDepth = 1;
    }
    return self;
}
- (id)copyWithZone:(NSZone *)zone
{
    auto p = [[xMetalRenderPassDescriptor allocWithZone:zone] init];
    p->_colors = _colors;
    p.imageblockSampleLength = _imageblockSampleLength;
    p.depthTexture = _depthTexture;
    p.stencilTexture = _stencilTexture;
    p.depthLoadAction = _depthLoadAction;
    p.depthStoreAction = _depthStoreAction;
    p.stencilLoadAction = _stencilLoadAction;
    p.stencilStoreAction = _stencilStoreAction;
    p.clearDepth = _clearDepth;
    p.clearStencil = _clearStencil;
    p.supportColorAttachmentMapping = _supportColorAttachmentMapping;
    p.executionMode = _executionMode;
#if XMETAL_ESTIMATED_FRAGMENTS
    p.estimatedFragments = _estimatedFragments;
#endif
    p.renderArea = _renderArea;
    p.targetExtent = _targetExtent;
    p.tileSide = _tileSide;
    p.visibilityBuffer = _visibilityBuffer;
    p.visibilityAccumulate = _visibilityAccumulate;
    return p;
}
@end

namespace {
using Color = NativeDraw::Color;
Color colorKind(MTLPixelFormat f)
{
    const auto format = renderFormat(f);
    return air::renderableTexture(format) ? format : Color::Invalid;
}
void reject(NSError **out, MTLLibraryError code, NSString *detail, [[maybe_unused]] unsigned line = __builtin_LINE())
{
#if defined(XMETAL_DRIVER_BUNDLE)
    static std::mutex logLock;
    static std::vector<std::pair<unsigned, std::string>> seen;
    {
        std::lock_guard<std::mutex> guard(logLock);
        const std::string text(detail ? detail.UTF8String : "");
        const auto key = std::make_pair(line, text);
        if (seen.size() < 16 && std::find(seen.begin(), seen.end(), key) == seen.end()) {
            seen.push_back(key);
            os_log_error(OS_LOG_DEFAULT, "xMetal pipeline rejected line=%{public}u code=%{public}lu detail=%{public}@",
                         line, (unsigned long)code, detail);
        }
    }
#endif
    if (out) *out = [NSError errorWithDomain:MTLLibraryErrorDomain code:code
                                    userInfo:@{NSLocalizedDescriptionKey:detail}];
}
#if defined(XMETAL_DRIVER_BUNDLE)
void logPipelineReject(id v, id f, const char *reason, NSUInteger slot, NSUInteger value,
                       MTLPixelFormat color0, MTLPixelFormat depth, MTLPixelFormat stencil,
                       NSUInteger samples)
{
    static std::atomic<uint32_t> logged{0};
    if (logged.fetch_add(1, std::memory_order_relaxed) >= 16) return;
    NSString *vsName = object_getClass(v) == xMetalFunction.class ? ((xMetalFunction *)v).name : nil;
    NSString *fsName = object_getClass(f) == xMetalFunction.class ? ((xMetalFunction *)f).name : nil;
    os_log_error(OS_LOG_DEFAULT,
        "xMetal pso nil vs=%{public}@ fs=%{public}@ reason=%{public}s slot=%{public}lu value=%{public}lu "
        "color0=%{public}lu depth=%{public}lu stencil=%{public}lu samples=%{public}lu",
        vsName ?: (v ? @"(foreign)" : @"(nil)"),
        fsName ?: (f ? @"(foreign)" : @"(nil)"),
        reason ?: "unknown", (unsigned long)slot, (unsigned long)value,
        (unsigned long)color0, (unsigned long)depth, (unsigned long)stencil, (unsigned long)samples);
}
#endif
// Whitelist the concrete class before sending copy or any getter. Public
// SDK descriptor factories may return class-cluster implementations.
template<class T>
T *snapshot(NSObject<NSCopying> *source, T *reference)
{
    Class type = object_getClass(reference);
    if (!type || object_getClass(source) != type) return nil;
    T *copy = [source copy];
    return object_getClass(copy) == type && copy != source ? copy : nil;
}

bool declared(id object, Protocol *protocol)
{
    for (Class cls = object_getClass(object); cls; cls = class_getSuperclass(cls))
        if (class_conformsToProtocol(cls, protocol)) return [object conformsToProtocol:protocol];
    return false;
}

// Only consume an SDK slot after independently checking the concrete
// class, the public protocol and actual device identity. Never cast a local
// resource to a Metal protocol or derive ownership from its label or name.
template<class T>
T *ownedSlot(id object, Class exact, Protocol *protocol, xMetalDevice *device)
{
    if (object_getClass(object) != exact) return nil;
    static const bool textureOk = [] {
        Class cls = xMetalTexture.class;
        for (Class c = cls; c; c = class_getSuperclass(c))
            if (class_conformsToProtocol(c, @protocol(MTLTexture))) return true;
        return false;
    }();
    static const bool bufferOk = [] {
        Class cls = xMetalBuffer.class;
        for (Class c = cls; c; c = class_getSuperclass(c))
            if (class_conformsToProtocol(c, @protocol(MTLBuffer))) return true;
        return false;
    }();
    static const bool deviceOk = [] {
        Class cls = xMetalDevice.class;
        for (Class c = cls; c; c = class_getSuperclass(c))
            if (class_conformsToProtocol(c, @protocol(MTLDevice))) return true;
        return false;
    }();
    const bool objDeclared = (exact == xMetalTexture.class && protocol == @protocol(MTLTexture))
                                 ? (textureOk && [object conformsToProtocol:protocol])
                                 : (exact == xMetalBuffer.class && protocol == @protocol(MTLBuffer))
                                       ? (bufferOk && [object conformsToProtocol:protocol])
                                       : declared(object, protocol);
    const bool devDeclared = deviceOk && object_getClass(device) == xMetalDevice.class
                                 ? [device conformsToProtocol:@protocol(MTLDevice)]
                                 : declared(device, @protocol(MTLDevice));
    if (!objDeclared || !devDeclared) return nil;
    T *value = object;
    return value.device == device ? value : nil;
}

bool simpleVertexLayout(MTLVertexDescriptor *layout)
{
    // The SDK can synthesize an empty descriptor on access. Check all
    // fields before treating it like an absent descriptor.
    if (!layout) return true;
    if (object_getClass(layout) != object_getClass([MTLVertexDescriptor vertexDescriptor])) return false;
    const bool attributes = layout.attributes[0].format != MTLVertexFormatInvalid;
    for (NSUInteger i = 0; i < 31; ++i) {
        const auto a = layout.attributes[i];
        const auto b = layout.layouts[i];
        const bool active = attributes && i < 2;
        if (!a || !b || a.bufferIndex || a.offset != (active ? 16 * i : 0) ||
            a.format != (active ? MTLVertexFormatFloat4 : MTLVertexFormatInvalid) ||
            b.stride != (attributes && !i ? 32u : 0u) ||
            b.stepFunction != MTLVertexStepFunctionPerVertex || b.stepRate != 1) return false;
    }
    return true;
}
// Keep the Metal attribute number and the source buffer number separate.
// Pipeline creation freezes the fields instead of retaining a mutable descriptor.
bool vertexLayout(MTLVertexDescriptor *layout, geometry::VertexLayout &out, uint32_t &dynamic, bool triangle)
{
    out = {};
    if (!layout) return !triangle;
    if (object_getClass(layout) != object_getClass([MTLVertexDescriptor vertexDescriptor])) return false;
    using Format = geometry::AttributeFormat;
    uint32_t used = 0;
    for (uint32_t i = 0; i < 31; ++i) {
        const auto a = layout.attributes[i];
        if (!a) return false;
        if (a.format == MTLVertexFormatInvalid) {
            if (a.bufferIndex || a.offset) return false;
            continue;
        }
        if (a.bufferIndex >= 31 || a.offset >= 4096 || out.count == out.attributes.size()) return false;
        Format format;
        switch (a.format) {
        case MTLVertexFormatFloat: format = Format::Float; break;
        case MTLVertexFormatFloat2: format = Format::Float2; break;
        case MTLVertexFormatFloat3: format = Format::Float3; break;
        case MTLVertexFormatFloat4: format = Format::Float4; break;
        case MTLVertexFormatHalf: format = Format::Half; break;
        case MTLVertexFormatHalf2: format = Format::Half2; break;
        case MTLVertexFormatHalf3: format = Format::Half3; break;
        case MTLVertexFormatHalf4: format = Format::Half4; break;
        case MTLVertexFormatShort: format = Format::Short; break;
        case MTLVertexFormatShort2: format = Format::Short2; break;
        case MTLVertexFormatShort3: format = Format::Short3; break;
        case MTLVertexFormatShort4: format = Format::Short4; break;
        case MTLVertexFormatShortNormalized: format = Format::ShortNormalized; break;
        case MTLVertexFormatShort2Normalized: format = Format::Short2Normalized; break;
        case MTLVertexFormatShort3Normalized: format = Format::Short3Normalized; break;
        case MTLVertexFormatShort4Normalized: format = Format::Short4Normalized; break;
        case MTLVertexFormatUShort: format = Format::UShort; break;
        case MTLVertexFormatUShort2: format = Format::UShort2; break;
        case MTLVertexFormatUShort3: format = Format::UShort3; break;
        case MTLVertexFormatUShort4: format = Format::UShort4; break;
        case MTLVertexFormatUShortNormalized: format = Format::UShortNormalized; break;
        case MTLVertexFormatUShort2Normalized: format = Format::UShort2Normalized; break;
        case MTLVertexFormatUShort3Normalized: format = Format::UShort3Normalized; break;
        case MTLVertexFormatUShort4Normalized: format = Format::UShort4Normalized; break;
        case MTLVertexFormatUChar4: format = Format::UChar4; break;
        case MTLVertexFormatUChar4Normalized: format = Format::UChar4Normalized; break;
        case MTLVertexFormatChar4: format = Format::Char4; break;
        case MTLVertexFormatChar4Normalized: format = Format::Char4Normalized; break;
        case MTLVertexFormatInt: format = Format::Int; break;
        case MTLVertexFormatInt2: format = Format::Int2; break;
        case MTLVertexFormatInt3: format = Format::Int3; break;
        case MTLVertexFormatInt4: format = Format::Int4; break;
        case MTLVertexFormatUInt: format = Format::UInt; break;
        case MTLVertexFormatUInt2: format = Format::UInt2; break;
        case MTLVertexFormatUInt3: format = Format::UInt3; break;
        case MTLVertexFormatUInt4: format = Format::UInt4; break;
        default: return false;
        }
        const auto b = layout.layouts[a.bufferIndex];
        if (!b) return false;
        if (triangle) {
            if (format!=Format::Float3 || b.stepFunction!=MTLVertexStepFunctionPerPatchControlPoint ||
                b.stepRate!=1 || b.stride>4095 ||
                !geometry::triangleControlPoints(out,i,uint32_t(a.bufferIndex),uint32_t(a.offset),
                                                 uint32_t(b.stride))) return false;
            continue;
        }
        const bool instanced = b.stepFunction == MTLVertexStepFunctionPerInstance;
        if (!instanced && b.stepFunction != MTLVertexStepFunctionPerVertex) return false;
        if (instanced ? (!b.stepRate || b.stepRate > UINT32_MAX) : (b.stepRate != 1)) return false;
        auto stride = b.stride;
        if (stride == MTLBufferLayoutStrideDynamic) {
            dynamic |= 1u << a.bufferIndex;
            // Validate the attribute encoding now. The VFD stride is fixed per draw.
            stride = 4092;
        }
        if (!stride || stride >= 4096 || a.offset >= stride) return false;
        used |= 1u << a.bufferIndex;
        out.attributes[out.count++] = {i, uint32_t(a.bufferIndex), uint32_t(a.offset), uint32_t(stride),
                                       format, instanced, uint32_t(b.stepRate)};
    }
    for (uint32_t i = 0; i < 31; ++i) {
        const auto b = layout.layouts[i];
        if (!b) return false;
        if (!(used & (1u << i))) continue;
        const bool instanced = b.stepFunction == MTLVertexStepFunctionPerInstance;
        if ((!instanced && b.stepFunction != MTLVertexStepFunctionPerVertex) ||
            (instanced ? (!b.stepRate || b.stepRate > UINT32_MAX) : (b.stepRate != 1)))
            return false;
    }
    return true;
}

bool emptyLinks(MTLLinkedFunctions *links)
{
    return !links.functions.count && !links.binaryFunctions.count &&
           !links.privateFunctions.count && !links.groups.count;
}

struct RasterTargets {
    MTLPixelFormat depth, stencil;
    NSUInteger samples;
    bool valid() const {
        return capabilities::sampleCount(samples) &&
            (depth == MTLPixelFormatInvalid || depth == MTLPixelFormatDepth32Float ||
             depth == MTLPixelFormatDepth16Unorm || depth == MTLPixelFormatDepth32Float_Stencil8) &&
            (stencil == MTLPixelFormatInvalid || stencil == MTLPixelFormatStencil8 ||
             stencil == MTLPixelFormatDepth32Float_Stencil8);
    }
};

struct PipelineReject {
    const char *reason = "unknown";
    NSUInteger slot = 0;
    NSUInteger value = 0;
};

// Apple descriptors use class clusters. Compare with a fresh public SDK
// instance and validate a copy before consuming any of the caller's state.
bool validSDKPipeline(xMetalDevice *device, MTLRenderPipelineDescriptor *p, MTLRenderPipelineDescriptor *defaults,
                      bool requireSlots, gpu::BlendState &blend, RenderFormats &formats,
                      PipelineReject *why = nullptr, bool hasExternalFragment = true)
{
    auto fail = [&](const char *reason, NSUInteger slot = 0, NSUInteger value = 0) {
        if (why) *why = {reason, slot, value};
        return false;
    };
    if (!p || object_getClass(p) != object_getClass(defaults)) return fail("descriptor-class");
    if (bool(p.vertexFunction) != requireSlots) return fail("vertex-function", 0, bool(p.vertexFunction));
    const bool hasDepthOrStencil = p.depthAttachmentPixelFormat != MTLPixelFormatInvalid ||
                                   p.stencilAttachmentPixelFormat != MTLPixelFormatInvalid;
    const bool hasFragment = requireSlots ? (p.fragmentFunction != nil) : hasExternalFragment;
    if (!requireSlots && p.fragmentFunction) return fail("fragment-function", 0, 1);
    if (!hasFragment && (!p.rasterizationEnabled || !hasDepthOrStencil || !emptyLinks(p.fragmentLinkedFunctions)))
        return fail("fragment-function", 0, 0);
    if (!RasterTargets{p.depthAttachmentPixelFormat,p.stencilAttachmentPixelFormat,p.rasterSampleCount}.valid())
        return fail("raster-targets", p.rasterSampleCount, p.depthAttachmentPixelFormat ?: p.stencilAttachmentPixelFormat);
    if ((p.alphaToCoverageEnabled || p.alphaToOneEnabled) && p.rasterSampleCount == 1)
        return fail("alpha-coverage", p.alphaToCoverageEnabled, p.alphaToOneEnabled);
    if (!p.rasterizationEnabled) return fail("rasterization-disabled");
    if (!capabilities::vertexAmplificationCount(p.maxVertexAmplificationCount))
        return fail("vertex-amplification", 0, p.maxVertexAmplificationCount);
    if (p.inputPrimitiveTopology != MTLPrimitiveTopologyClassUnspecified &&
        p.inputPrimitiveTopology != MTLPrimitiveTopologyClassPoint &&
        p.inputPrimitiveTopology != MTLPrimitiveTopologyClassTriangle)
        return fail("input-topology", 0, p.inputPrimitiveTopology);

    if (p.tessellationPartitionMode != defaults.tessellationPartitionMode)
        return fail("tessellation-partition-mode", 0, p.tessellationPartitionMode);
    if (p.maxTessellationFactor != defaults.maxTessellationFactor)
        return fail("max-tessellation-factor", 0, p.maxTessellationFactor);
    if (p.tessellationFactorScaleEnabled)
        return fail("tessellation-factor-scale", 0, 1);
    if (p.tessellationFactorFormat != defaults.tessellationFactorFormat)
        return fail("tessellation-factor-format", 0, p.tessellationFactorFormat);
    if (p.tessellationControlPointIndexType != defaults.tessellationControlPointIndexType)
        return fail("tessellation-control-point-index", 0, p.tessellationControlPointIndexType);
    if (p.tessellationFactorStepFunction != defaults.tessellationFactorStepFunction)
        return fail("tessellation-step-function", 0, p.tessellationFactorStepFunction);
    if (p.tessellationOutputWindingOrder != defaults.tessellationOutputWindingOrder)
        return fail("tessellation-winding-order", 0, p.tessellationOutputWindingOrder);
    if (!xMetalValidArchives(device,p.binaryArchives)) return fail("binary-archives", 0, p.binaryArchives.count);
    if (p.vertexPreloadedLibraries.count || p.fragmentPreloadedLibraries.count)
        return fail("preloaded-libraries", p.vertexPreloadedLibraries.count, p.fragmentPreloadedLibraries.count);
    if (p.vertexLinkedFunctions.binaryFunctions.count || p.vertexLinkedFunctions.groups.count)
        return fail("vertex-linked-functions", p.vertexLinkedFunctions.functions.count,
                    p.vertexLinkedFunctions.binaryFunctions.count);
    if (p.fragmentLinkedFunctions.binaryFunctions.count)
        return fail("fragment-linked-binary", 0, p.fragmentLinkedFunctions.binaryFunctions.count);
    if (p.supportAddingVertexBinaryFunctions || p.supportAddingFragmentBinaryFunctions)
        return fail("adding-binary-functions", p.supportAddingVertexBinaryFunctions, p.supportAddingFragmentBinaryFunctions);
    if (p.maxVertexCallStackDepth != defaults.maxVertexCallStackDepth ||
        p.maxFragmentCallStackDepth != defaults.maxFragmentCallStackDepth)
        return fail("call-stack-depth", p.maxVertexCallStackDepth, p.maxFragmentCallStackDepth);
    if (@available(macOS 15.0, iOS 18.0, *)) {
        const auto validation = p.shaderValidation;
        if (validation != MTLShaderValidationDefault && validation != MTLShaderValidationDisabled)
            return fail("shader-validation", 0, validation);
    }
    for (NSUInteger i = 0; i < 31; ++i) {
        if (p.vertexBuffers[i].mutability > MTLMutabilityImmutable)
            return fail("vertex-buffer-mutability", i, p.vertexBuffers[i].mutability);
        if (p.fragmentBuffers[i].mutability > MTLMutabilityImmutable)
            return fail("fragment-buffer-mutability", i, p.fragmentBuffers[i].mutability);
    }
    static_assert(unsigned(MTLBlendFactorSource1Color) == unsigned(gpu::BlendFactor::Source1) &&
                  unsigned(MTLBlendFactorOneMinusSource1Color) == unsigned(gpu::BlendFactor::InverseSource1) &&
                  unsigned(MTLBlendFactorSource1Alpha) == unsigned(gpu::BlendFactor::Source1Alpha) &&
                  unsigned(MTLBlendFactorOneMinusSource1Alpha) == unsigned(gpu::BlendFactor::InverseSource1Alpha));
    blend.coverage = hasFragment ? p.alphaToCoverageEnabled : false;
    blend.alphaOne = hasFragment ? p.alphaToOneEnabled : false;
    unsigned packed = 0;
    for (NSUInteger i = 0; i < 8; ++i) {
        const auto c = p.colorAttachments[i];
        if (!c) return fail("color-attachment-nil", i);
        if (c.pixelFormat == MTLPixelFormatInvalid) continue;
        if (colorKind(c.pixelFormat) == Color::Invalid)
            return fail("color-format", i, c.pixelFormat);
        if (c.writeMask > MTLColorWriteMaskAll)
            return fail("write-mask", i, c.writeMask);
        if (c.rgbBlendOperation > MTLBlendOperationMax)
            return fail("rgb-blend-op", i, c.rgbBlendOperation);
        if (c.alphaBlendOperation > MTLBlendOperationMax)
            return fail("alpha-blend-op", i, c.alphaBlendOperation);
        if (c.sourceRGBBlendFactor > MTLBlendFactorOneMinusSource1Alpha)
            return fail("src-rgb-blend-factor", i, c.sourceRGBBlendFactor);
        if (c.destinationRGBBlendFactor > MTLBlendFactorOneMinusSource1Alpha)
            return fail("dst-rgb-blend-factor", i, c.destinationRGBBlendFactor);
        if (c.sourceAlphaBlendFactor > MTLBlendFactorOneMinusSource1Alpha)
            return fail("src-alpha-blend-factor", i, c.sourceAlphaBlendFactor);
        if (c.destinationAlphaBlendFactor > MTLBlendFactorOneMinusSource1Alpha)
            return fail("dst-alpha-blend-factor", i, c.destinationAlphaBlendFactor);
        formats[i] = c.pixelFormat;
        auto &t = blend.targets[packed++];
        if (!hasFragment) {
            t.mask = 0;
            t.enabled = false;
        } else {
            const auto m = c.writeMask;
            t.mask = ((m & MTLColorWriteMaskRed) ? 1 : 0) | ((m & MTLColorWriteMaskGreen) ? 2 : 0) |
                     ((m & MTLColorWriteMaskBlue) ? 4 : 0) | ((m & MTLColorWriteMaskAlpha) ? 8 : 0);
            t.enabled = c.blendingEnabled;
            if (t.enabled) {
                t.rgb = {gpu::BlendFactor(c.sourceRGBBlendFactor), gpu::BlendFactor(c.destinationRGBBlendFactor),
                         gpu::BlendOp(c.rgbBlendOperation)};
                t.alpha = {gpu::BlendFactor(c.sourceAlphaBlendFactor), gpu::BlendFactor(c.destinationAlphaBlendFactor),
                           gpu::BlendOp(c.alphaBlendOperation)};
            }
        }
    }
    return (packed != 0 || hasDepthOrStencil) ? true : fail("no-active-color-attachment");
}

bool validAttachment(MTLRenderPassAttachmentDescriptor *a, id<MTLTexture> expected = nil,
                     id<MTLTexture> resolve = nil)
{
    // Reject legacy options as well, even on SDKs that no longer use them.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (a.storeActionOptions) return false;
#pragma clang diagnostic pop
    return a && a.texture == expected && a.resolveTexture == resolve && !a.level && !a.slice && !a.depthPlane &&
           !a.resolveLevel && !a.resolveSlice && !a.resolveDepthPlane;
}

static xMetalTexture *renderTargetAtLevel(NSUInteger level, xMetalTexture *t)
{
    if (!level) return t;
    if (object_getClass(t) != xMetalTexture.class) return nil;
    return [t renderViewAtLevel:level];
}

// The descriptor reserves a maximum per-sample capacity. The compiler
// currently lowers only the 20-byte explicit fragment layout. Its three
// private GMEM planes are allocated by the pass, independent of padding.
// The attachment planner also accounts for the public color/depth surfaces.
// No tile kernel may observe the three private planes.
static bool explicitFragmentBlock(NSUInteger bytes, NSUInteger width, NSUInteger height, NSUInteger samples)
{
    if ((samples != 1 && samples != 2 && samples != 4) ||
        width != height || (width && width != 16 && width != 32) || bytes < 20 || bytes % 4) return false;
    const auto *chip=gpu::device();
    const auto side=width ?: air::TileLayout::side;
    return chip && bytes <= chip->usableGmemBytes / side / side / samples;
}

static bool addFragmentBlockPlanes(xMetalRenderPassDescriptor *pass, xMetalDevice *device)
{
    auto target = pass.colorTexture;
    const auto samples = target.sampleCount;
    for (unsigned i = 1; i < 4; ++i) {
        const auto format = i == 3 ? MTLPixelFormatR32Float : MTLPixelFormatRG32Float;
        auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                    width:target.width height:target.height mipmapped:NO];
        d.storageMode = MTLStorageModeMemoryless;
        d.usage = MTLTextureUsageRenderTarget;
        if (samples > 1) {
            d.textureType = MTLTextureType2DMultisample;
            d.sampleCount = samples;
        }
        auto plane = [device newTextureWithDescriptor:d];
        if (!plane) return false;
        [pass setColorTexture:plane resolveTexture:nil loadAction:MTLLoadActionDontCare
                  storeAction:MTLStoreActionDontCare clearColor:MTLClearColorMake(0,0,0,0) atIndex:i];
    }
    return true;
}

struct SDKPassMeta {
    Class passClass = Nil;
    MTLLoadAction depthLoad = MTLLoadActionClear;
    MTLStoreAction depthStore = MTLStoreActionDontCare;
    double clearDepth = 1.0;
    MTLMultisampleDepthResolveFilter depthResolve = MTLMultisampleDepthResolveFilterSample0;
    MTLLoadAction stencilLoad = MTLLoadActionClear;
    MTLStoreAction stencilStore = MTLStoreActionDontCare;
    uint32_t clearStencil = 0;
    MTLMultisampleStencilResolveFilter stencilResolve = MTLMultisampleStencilResolveFilterSample0;
    struct ColorDefault {
        MTLLoadAction load = MTLLoadActionDontCare;
        MTLStoreAction store = MTLStoreActionDontCare;
        MTLClearColor clear{};
    } colors[gpu::maxColorTargets]{};
};

const SDKPassMeta &sdkPassMeta()
{
    static SDKPassMeta meta{};
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        MTLRenderPassDescriptor *defaults = [MTLRenderPassDescriptor renderPassDescriptor];
        meta.passClass = object_getClass(defaults);
        const auto d = defaults.depthAttachment;
        meta.depthLoad = d.loadAction;
        meta.depthStore = d.storeAction;
        meta.clearDepth = d.clearDepth;
        meta.depthResolve = d.depthResolveFilter;
        const auto s = defaults.stencilAttachment;
        meta.stencilLoad = s.loadAction;
        meta.stencilStore = s.storeAction;
        meta.clearStencil = s.clearStencil;
        meta.stencilResolve = s.stencilResolveFilter;
        for (NSUInteger i = 0; i < gpu::maxColorTargets; ++i) {
            const auto a = defaults.colorAttachments[i];
            meta.colors[i] = {a.loadAction, a.storeAction, a.clearColor};
        }
    });
    return meta;
}

bool validAttachmentNoLevel(MTLRenderPassAttachmentDescriptor *a, id<MTLTexture> expected,
                            id<MTLTexture> resolve, bool allowNonZeroLevel)
{
    // Reject legacy options as well, even on SDKs that no longer use them.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (a.storeActionOptions) return false;
#pragma clang diagnostic pop
    return a && a.texture == expected && a.resolveTexture == resolve &&
           (allowNonZeroLevel || !a.level) && !a.slice && !a.depthPlane &&
           !a.resolveLevel && !a.resolveSlice && !a.resolveDepthPlane;
}

bool extractSDKPass(MTLRenderPassDescriptor *p, xMetalTexture *texture, xMetalTexture *secondary,
                    xMetalDevice *owner, xMetalRenderPassDescriptor *local, bool recorded = false)
{
    auto fail = []([[maybe_unused]] const char *reason, [[maybe_unused]] NSUInteger slot = 0) {
#if defined(XMETAL_DRIVER_BUNDLE)
        static std::mutex logLock;
        static std::vector<std::pair<const char *, NSUInteger>> seen;
        {
            std::lock_guard<std::mutex> guard(logLock);
            bool dup = false;
            for (const auto &entry : seen) {
                if (entry.second == slot && std::strcmp(entry.first, reason) == 0) {
                    dup = true;
                    break;
                }
            }
            if (!dup && seen.size() < 16) {
                seen.push_back({reason, slot});
                os_log_error(OS_LOG_DEFAULT, "xMetal render pass rejected reason=%{public}s slot=%{public}lu",
                             reason, (unsigned long)slot);
            }
        }
#endif
        return false;
    };
    const auto &meta = sdkPassMeta();
    if (!p || object_getClass(p) != meta.passClass) return fail("descriptor-class");
    auto owned = [&](id<MTLTexture> value) -> xMetalTexture * {
        if (!owner) return nil;
        if (recorded) return object_getClass(value)==xMetalTexture.class && value.device==(id)owner ?
                             (xMetalTexture *)value : nil;
        return ownedSlot<xMetalTexture>(value,xMetalTexture.class,@protocol(MTLTexture),owner);
    };
    MTLRenderPassColorAttachmentDescriptor *colorDescs[gpu::maxColorTargets]{};
    xMetalTexture *resolvedColors[gpu::maxColorTargets]{};
    bool levelHandled[gpu::maxColorTargets]{};
    if (owner) {
        for (NSUInteger i = 0; i < gpu::maxColorTargets; ++i) {
            auto a = p.colorAttachments[i];
            colorDescs[i] = a;
            auto value = a.texture;
            if (!value) continue;
            auto t = owned(value);
            if (!t) return fail("color-owner", i);
            if (a.level) {
                if (t.storageMode == MTLStorageModeMemoryless && t.mipmapLevelCount == 1) {
                    // QuartzCore 24A446 (flags & 0x2000) can attach a non-zero mip level to
                    // single-level memoryless scratch surfaces; renderScope crops tile-only
                    // backing to the pass extent, so ignore the level without mutating caller state.
                    levelHandled[i] = true;
                } else {
                    t = renderTargetAtLevel(a.level, t);
                    if (!t) return fail("color-level", i);
                    levelHandled[i] = true;
                }
            }
            resolvedColors[i] = t;
            if (!texture) texture = t;
        }
    } else {
        for (NSUInteger i = 0; i < gpu::maxColorTargets; ++i)
            colorDescs[i] = p.colorAttachments[i];
        if (texture) {
            if (colorDescs[0].level) {
                texture = renderTargetAtLevel(colorDescs[0].level, texture);
                levelHandled[0] = texture != nil;
            }
            resolvedColors[0] = texture;
        }
        if (secondary) {
            if (colorDescs[1].level) {
                secondary = renderTargetAtLevel(colorDescs[1].level, secondary);
                levelHandled[1] = secondary != nil;
            }
            resolvedColors[1] = secondary;
        }
    }
    const auto d = p.depthAttachment;
    const auto s = p.stencilAttachment;
    xMetalTexture *depthTex = nil;
    xMetalTexture *stencilTex = nil;
    if (d.texture) {
        depthTex = owned(d.texture);
        if (!depthTex) return fail("depth-owner");
    }
    if (s.texture) {
        stencilTex = owned(s.texture);
        if (!stencilTex) return fail("stencil-owner");
    }
    xMetalTexture *anchor = texture ?: (depthTex ?: stencilTex);
    if (!anchor) return fail("color-target");
    if (object_getClass(anchor) != xMetalTexture.class ||
        (secondary && object_getClass(secondary) != xMetalTexture.class)) return fail("color-target");
    NSUInteger baseWidth = 0, baseHeight = 0;
    NSUInteger minMemW = NSUIntegerMax, minMemH = NSUIntegerMax;
    bool haveNonMem = false;
    auto observeExtent = [&](xMetalTexture *tex) {
        if (!tex || object_getClass(tex) != xMetalTexture.class) return;
        if (tex.storageMode != MTLStorageModeMemoryless) {
            if (!haveNonMem) {
                baseWidth = tex.width;
                baseHeight = tex.height;
                haveNonMem = true;
            }
        } else {
            minMemW = std::min(minMemW, tex.width);
            minMemH = std::min(minMemH, tex.height);
        }
    };
    if (owner) {
        for (NSUInteger i = 0; i < gpu::maxColorTargets; ++i)
            observeExtent(resolvedColors[i]);
        observeExtent(depthTex);
        observeExtent(stencilTex);
        if (!haveNonMem) {
            for (NSUInteger i = 0; i < gpu::maxColorTargets; ++i) {
                const auto a = colorDescs[i];
                if (a.resolveTexture &&
                    (a.storeAction == MTLStoreActionMultisampleResolve ||
                     a.storeAction == MTLStoreActionStoreAndMultisampleResolve ||
                     (a.storeAction == MTLStoreActionUnknown && a.texture && a.texture.sampleCount > 1)))
                    observeExtent(owned(a.resolveTexture));
            }
        }
    } else {
        observeExtent(texture);
        observeExtent(secondary);
    }
    if (!haveNonMem && minMemW != NSUIntegerMax) {
        baseWidth = minMemW;
        baseHeight = minMemH;
    }
    if (!baseWidth || !baseHeight) {
        baseWidth = anchor.width;
        baseHeight = anchor.height;
    }
    const auto tileWidth = p.tileWidth;
    const auto tileHeight = p.tileHeight;
    auto visibility = p.visibilityResultBuffer;
    if (visibility) {
        auto buffer = recorded || !owner ?
            (object_getClass(visibility)==xMetalBuffer.class ? (xMetalBuffer *)visibility : nil) :
            ownedSlot<xMetalBuffer>(visibility,xMetalBuffer.class,@protocol(MTLBuffer),owner);
        if (!buffer || buffer.device != anchor.device || !buffer.backing || buffer.length < 8 ||
            (buffer.storageMode != MTLStorageModeShared && buffer.storageMode != MTLStorageModePrivate) ||
            tileWidth || tileHeight) return fail("visibility-buffer");
    }
    if (p.rasterizationRateMap) return fail("rate-map");
    if (p.renderTargetArrayLength > 1) return fail("array");
    if (p.defaultRasterSampleCount > 1 && p.defaultRasterSampleCount != anchor.sampleCount) return fail("samples");
    const auto rtWidth = p.renderTargetWidth;
    const auto rtHeight = p.renderTargetHeight;
    if (rtWidth > baseWidth || rtHeight > baseHeight) return fail("extent");
    if (p.threadgroupMemoryLength) return fail("tile");
    const auto imageblockBytes = p.imageblockSampleLength;
    if (imageblockBytes) {
        if (!explicitFragmentBlock(imageblockBytes, tileWidth, tileHeight, anchor.sampleCount) ||
            (owner && !colorDescs[0].texture) || secondary) {
#if defined(XMETAL_DRIVER_BUNDLE)
            static std::atomic<unsigned> failures{};
            if (failures.load(std::memory_order_relaxed)<8 && failures.fetch_add(1,std::memory_order_relaxed)<8)
                os_log_error(OS_LOG_DEFAULT,
                    "xMetal explicit fragment imageblock rejected bytes=%{public}lu tile=%{public}lux%{public}lu "
                    "samples=%{public}lu c0=%{public}d c1=%{public}d resolve=%{public}d",
                    imageblockBytes,tileWidth,tileHeight,anchor.sampleCount,
                    int(!owner || colorDescs[0].texture),int(secondary!=nil),int(colorDescs[0].resolveTexture!=nil));
#endif
            return fail("fragment-block");
        }
        for (unsigned i=1;i<8;++i) if (colorDescs[i].texture) return fail("fragment-block-mrt",i);
    } else if (tileWidth || tileHeight) {
        if (!texture || tileWidth!=tileHeight || secondary || d.texture ||
            s.texture || colorDescs[0].resolveTexture ||
            (owner && !colorDescs[0].texture) ||
            (rtWidth && rtWidth!=texture.width) ||
            (rtHeight && rtHeight!=texture.height) ||
            ![xMetalTileCommandEncoder acceptsColorTexture:texture device:owner ?: texture.device
                                                 tileSide:tileWidth]) return fail("tile-size");
        for (unsigned i=1;i<8;++i)
            if (colorDescs[i].texture || colorDescs[i].resolveTexture) return fail("tile-mrt",i);
    }
    if ([p getSamplePositions:nullptr count:0]) return fail("sample-positions");
    bool visAccum = false;
    bool colorMap = false;
    if (@available(macOS 26.0, iOS 26.0, *)) {
        const auto visType = p.visibilityResultType;
        if (visType != MTLVisibilityResultTypeReset &&
            (!visibility || visType != MTLVisibilityResultTypeAccumulate))
            return fail("visibility");
        visAccum = visType == MTLVisibilityResultTypeAccumulate;
        colorMap = p.supportColorAttachmentMapping;
    }
    // A reused SDK descriptor can retain actions and clear values for an
    // unbound aspect. They have no storage to operate on. Keep actual
    // resolves separate: the color resolve path cannot preserve Z/S data.
    if (d.resolveTexture || s.resolveTexture)
        return fail("depth-stencil-resolve", d.resolveTexture ? 8 : 9);
    if (!validAttachment(d, d.texture)) return fail("depth-layout", 8);
    if (!validAttachment(s, s.texture)) return fail("stencil-layout", 9);
    // Min and Max select a sample only during depth resolve. Stencil's
    // DepthResolvedSample, in contrast, requires an actual depth resolve.
    if (d.depthResolveFilter > MTLMultisampleDepthResolveFilterMax) return fail("depth-filter", 8);
    if (s.stencilResolveFilter != meta.stencilResolve) return fail("stencil-filter", 9);
    auto inactiveActions = [](MTLRenderPassAttachmentDescriptor *a) {
        return a.loadAction <= MTLLoadActionClear && a.storeAction <= MTLStoreActionStore;
    };
    if (!depthTex && (!inactiveActions(d) || !(d.clearDepth >= 0 && d.clearDepth <= 1)))
        return fail("inactive-depth", 8);
    if (!stencilTex && !inactiveActions(s)) return fail("inactive-stencil", 9);

    xMetalTexture *resolvedResolves[gpu::maxColorTargets]{};
    for (NSUInteger i = 0; i < 8; ++i) {
        const auto a = colorDescs[i];
        const auto &def = meta.colors[i];
        const bool active = owner ? bool(a.texture) : (i == 0 || (i == 1 && secondary));
        if (active) {
            if ((a.loadAction != MTLLoadActionLoad && a.loadAction != MTLLoadActionClear &&
                 a.loadAction != MTLLoadActionDontCare) ||
                (a.storeAction != MTLStoreActionStore && a.storeAction != MTLStoreActionDontCare &&
                 a.storeAction != MTLStoreActionUnknown && a.storeAction != MTLStoreActionMultisampleResolve &&
                 a.storeAction != MTLStoreActionStoreAndMultisampleResolve))
                return fail("color-action", i);
            if (!owner && a.texture) return fail("color-layout", i);
            if (a.resolveTexture) {
                auto r = owned(a.resolveTexture);
                if (!r) return fail("resolve-owner", i);
                resolvedResolves[i] = r;
            }
            if (!owner && a.loadAction != MTLLoadActionClear) {
                const auto cc = a.clearColor;
                if (cc.red != def.clear.red || cc.green != def.clear.green ||
                    cc.blue != def.clear.blue || cc.alpha != def.clear.alpha)
                    return fail("color-layout", i);
            }
            if (!validAttachmentNoLevel(a, a.texture, a.resolveTexture, levelHandled[i]))
                return fail("color-layout", i);
        } else {
            const auto expectedStore = a.storeAction == MTLStoreActionDontCare ? MTLStoreActionDontCare : def.store;
            const auto expectedLoad = (owner && (a.loadAction == MTLLoadActionLoad || a.loadAction == MTLLoadActionClear))
                                          ? a.loadAction : def.load;
            if (!validAttachment(a, nil, nil) || a.loadAction != expectedLoad || a.storeAction != expectedStore)
                return fail("color-layout", i);
        }
    }
    const auto counter = p.sampleBufferAttachments[0];
    if (!counter || counter.sampleBuffer ||
        counter.startOfVertexSampleIndex != MTLCounterDontSample ||
        counter.endOfVertexSampleIndex != MTLCounterDontSample ||
        counter.startOfFragmentSampleIndex != MTLCounterDontSample ||
        counter.endOfFragmentSampleIndex != MTLCounterDontSample) return fail("counter");

    local.imageblockSampleLength = imageblockBytes;
    local.tileSide = tileWidth;
    local.visibilityBuffer = (id)visibility;
    local.visibilityAccumulate = visAccum;
    local.supportColorAttachmentMapping = colorMap;
    for (unsigned i = 0; i < gpu::maxColorTargets; ++i) {
        if (!resolvedColors[i]) continue;
        const auto a = colorDescs[i];
        [local setColorTexture:resolvedColors[i] resolveTexture:resolvedResolves[i]
                    loadAction:a.loadAction storeAction:a.storeAction clearColor:a.clearColor atIndex:i];
    }
    if (depthTex) {
        local.depthTexture = depthTex;
        local.depthLoadAction = d.loadAction;
        local.depthStoreAction = d.storeAction;
        local.clearDepth = d.clearDepth;
    }
    if (stencilTex) {
        local.stencilTexture = stencilTex;
        local.stencilLoadAction = s.loadAction;
        local.stencilStoreAction = s.storeAction;
        local.clearStencil = s.clearStencil;
    }
#if defined(XMETAL_DRIVER_BUNDLE)
    const bool idleDepth = !depthTex && (d.loadAction != meta.depthLoad || d.storeAction != meta.depthStore ||
                                        d.clearDepth != meta.clearDepth);
    const bool idleStencil = !stencilTex && (s.loadAction != meta.stencilLoad || s.storeAction != meta.stencilStore ||
                                            s.clearStencil != meta.clearStencil);
    if (idleDepth || idleStencil || d.depthResolveFilter != meta.depthResolve) {
        static std::atomic<unsigned> seen{0};
        const unsigned bit = 1u << (unsigned(idleDepth) | (unsigned(idleStencil) << 1) |
                                    (unsigned(d.depthResolveFilter != meta.depthResolve) << 2));
        if (!(seen.load(std::memory_order_relaxed) & bit) && !(seen.fetch_or(bit, std::memory_order_relaxed) & bit))
            os_log(OS_LOG_DEFAULT, "xMetal render pass normalized idleDepth=%{public}d idleStencil=%{public}d filter=%{public}lu samples=%{public}lu",
                   int(idleDepth), int(idleStencil), d.depthResolveFilter, anchor.sampleCount);
    }
#endif
    if (baseWidth && baseHeight) {
        const auto width = rtWidth ?: baseWidth;
        const auto height = rtHeight ?: baseHeight;
        if (width != baseWidth || height != baseHeight)
            local.targetExtent = gpu::Extent{uint32_t(width), uint32_t(height)};
    }
    return true;
}

LiveProgram emptyFragmentProgram(Session *session, uint32_t chip, std::string &detail)
{
    if (!session) return {};
    struct Entry {
        std::mutex build;
        std::weak_ptr<const ProgramSet> live;
    };
    struct Cache {
        std::mutex table;
        std::map<std::pair<const Session *, uint32_t>, std::shared_ptr<Entry>> entries;
        size_t sweep = 8;
    };
    static Cache cache;
    std::shared_ptr<Entry> slot;
    {
        std::lock_guard<std::mutex> guard(cache.table);
        auto &ref = cache.entries[{session, chip}];
        if (!ref) ref = std::make_shared<Entry>();
        slot = ref;
        if (cache.entries.size() >= cache.sweep) {
            for (auto it = cache.entries.begin(); it != cache.entries.end();) {
                if (it->second != slot && it->second.use_count() == 1 && it->second->live.expired())
                    it = cache.entries.erase(it);
                else
                    ++it;
            }
            cache.sweep = 2 * cache.entries.size() + 8;
        }
    }
    std::lock_guard<std::mutex> guard(slot->build);
    if (auto found = slot->live.lock()) return found;
    auto shader = air::Shader::compileEmptyFragment(chip, detail);
    if (!shader) return {};
    auto created = std::make_shared<ProgramSet>();
    created->primary = std::move(shader);
    created->directGraphics = true;
    slot->live = created;
    return created;
}

bool controlVariantsEnabled() noexcept;

enum class RenderStageProfile { Compact, Direct, Point };

#if defined(XMETAL_DRIVER_BUNDLE)
void logSlowRenderStage(air::Stage stage, RenderStageProfile profile, bool specialized,
                        bool ok, const NativeBuildTiming &timing, uint64_t catalogHits)
{
    if (stage==air::Stage::Fragment && profile==RenderStageProfile::Direct && specialized) {
        struct Usage { uint64_t requests=0, ready=0, waited=0, claimed=0, waitUs=0; };
        static Usage counts;
        static std::mutex lock;
        Usage t;
        {
            std::lock_guard<std::mutex> guard(lock);
            ++counts.requests;
            counts.ready+=timing.prefetchReady && !timing.wait.count();
            counts.waited+=timing.prefetchReady && timing.wait.count();
            counts.claimed+=timing.prefetchClaimed && !timing.prefetchReady;
            if (timing.prefetchReady) counts.waitUs+=timing.wait.count();
            t=counts;
        }
        if (!(t.requests&(t.requests-1)) || !(t.requests%32))
            os_log(OS_LOG_DEFAULT,
                "XMWARMUSE1 requests=%{public}llu ready=%{public}llu waited=%{public}llu "
                "claimed=%{public}llu wait_us=%{public}llu",
                t.requests,t.ready,t.waited,t.claimed,t.waitUs);
    }
    if (!timing.slow()) return;
    static SlowCompileReports reports;
    ReportBudget budget;
    if (!reports.take(&budget)) return;
    const char *profileName = profile == RenderStageProfile::Compact ? "compact" :
                              profile == RenderStageProfile::Point ? "point" : "direct";
    os_log(OS_LOG_DEFAULT,
        "xMetal slow render stage=%{public}s profile=%{public}s specialized=%{public}d "
        "result=%{public}s key_wait_us=%{public}lld compiler_call_us=%{public}lld "
        "catalog_hit_delta=%{public}lld serial=%{public}llu omitted=%{public}llu",
        stage == air::Stage::Vertex ? "vertex" : "fragment", profileName, int(specialized),
        !ok ? "failed" : timing.ran ? "compiler-return" : "memory",
        (long long)timing.wait.count(), (long long)timing.work.count(),
        timing.ran ? (long long)catalogHits : -1ll,
        (unsigned long long)budget.sequence,(unsigned long long)budget.omitted);
}
#endif

template<class Compile>
LiveProgram renderStage(NativePrograms &programs, const air::Library &catalog, air::Stage stage,
                        const std::string &name, RenderStageProfile profile,
                        const air::ConstantAssignments *bindings, Compile compile)
{
    auto lookup = [&](auto build, NativeBuildTiming *timing) {
        if (profile == RenderStageProfile::Compact) return programs.get(stage, name, build, timing);
        return programs.getDirectGraphics(stage, name, build, profile == RenderStageProfile::Point, timing);
    };
    profiles::Request request;
    NativeBuildTiming *timer=nullptr;
#if defined(XMETAL_DRIVER_BUNDLE)
    NativeBuildTiming timing;
    if (controlVariantsEnabled()) timer=&timing;
#endif
    auto result = lookup([&](ProgramSet &built) {
        request.ran=true;
        return compile(built);
    }, timer);
    const auto group = stage == air::Stage::Vertex ? profiles::Group::Vertex : profiles::Group::Fragment;
    [[maybe_unused]] const auto disk = request.finish(group, bindings != nullptr, bool(result));
#if defined(XMETAL_DRIVER_BUNDLE)
    if (timer) logSlowRenderStage(stage, profile, bindings != nullptr, bool(result), timing,
                                  disk.primaryHits + disk.fallbackHits);
#endif
    if (request.ran && result) profiles::capture([&] {
        const auto op = profile == RenderStageProfile::Compact ? profiles::Op::Compact :
                        profile == RenderStageProfile::Point ? profiles::Op::Point : profiles::Op::Graphics;
        const air::ConstantAssignments empty;
        return profiles::encode(catalog, name, op, bindings ? *bindings : empty);
    });
    return result;
}

LiveProgram compactStage(xMetalFunction *function, air::Stage stage, std::string &detail)
{
    xMetalLibrary *lib = function.library;
    const std::string name(function.entryName.UTF8String);
    return renderStage(*lib.nativePrograms, *lib.catalog, stage, name, RenderStageProfile::Compact, nullptr,
                       [&](ProgramSet &built) {
        built.primary = lib.catalog->compileCompact(function.device.chipID, name, stage, detail);
        return bool(built.primary);
    });
}

uint64_t libraryIdentity(xMetalLibrary *lib)
{
    static char key;
    static std::atomic<uint64_t> nextId{1};
    @synchronized (lib) {
        NSNumber *token = objc_getAssociatedObject(lib, &key);
        if (!token) {
            token = @(nextId.fetch_add(1, std::memory_order_relaxed));
            objc_setAssociatedObject(lib, &key, token, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return token.unsignedLongLongValue;
    }
}

std::vector<std::array<uint32_t, 6>> constantBindingKey(const air::ConstantAssignments &bindings)
{
    std::vector<std::array<uint32_t, 6>> key;
    key.reserve(bindings.size());
    for (const auto &v : bindings)
        key.push_back({v.index, uint32_t(v.type), v.bits, v.extra[0], v.extra[1], v.extra[2]});
    return key;
}

LiveProgram linkedGraphics(xMetalFunction *function, air::Stage stage, MTLLinkedFunctions *links,
                           NSMutableArray<xMetalFunction *> *exported, bool &hadDefinitions, NSError **error)
{
    hadDefinitions = false;
    const bool vertex = stage==air::Stage::Vertex;
    const auto group = vertex ? profiles::Group::Vertex : profiles::Group::Fragment;
#if defined(XMETAL_DRIVER_BUNDLE)
    auto logLinkedFail = [](const char *stage, xMetalFunction *entry, const char *visName,
                            const void *firstLib, const void *curLib, unsigned extra0, unsigned extra1,
                            const char *detail) {
        static std::atomic<unsigned> logged{0};
        if (logged.fetch_add(1, std::memory_order_relaxed) < 16) {
            os_log_error(OS_LOG_DEFAULT,
                "xMetal linkedGraphics nil stage=%{public}s entry=%{public}s vis=%{public}s "
                "lib0=%{public}p lib=%{public}p n0=%{public}u n1=%{public}u detail=%{public}s",
                stage, entry.entryName.UTF8String ?: "-", visName ?: "-",
                firstLib, curLib, extra0, extra1, detail ?: "-");
        }
    };
#endif
    auto exports = links.functions ?: @[];
    auto hidden = links.privateFunctions ?: @[];
    auto groups = links.groups;
    if (links.binaryFunctions.count || (vertex && groups.count)) {
#if defined(XMETAL_DRIVER_BUNDLE)
        logLinkedFail("limits", function, "-", (__bridge const void *)function.library, nullptr,
                      unsigned(exports.count + hidden.count),
                      unsigned(links.binaryFunctions.count), "unsupported-linkage");
#endif
        reject(error, MTLLibraryErrorUnsupported, @"Unsupported graphics linkage");
        return {};
    }
    NSMutableArray *publicList = [NSMutableArray arrayWithArray:exports];
    if (groups.count) {
        if (![groups isKindOfClass:NSDictionary.class]) {
            reject(error, MTLLibraryErrorCompileFailure, @"Invalid visible fragment groups");
            return {};
        }
        NSMutableArray<NSString *> *groupNames = [NSMutableArray arrayWithCapacity:groups.count];
        for (id key in groups) {
            if (![key isKindOfClass:NSString.class]) {
                reject(error, MTLLibraryErrorCompileFailure, @"Invalid visible fragment group name");
                return {};
            }
            [groupNames addObject:key];
        }
        [groupNames sortUsingSelector:@selector(compare:)];
        for (NSString *groupName in groupNames) {
            id list = groups[groupName];
            if (![list isKindOfClass:NSArray.class]) {
                reject(error, MTLLibraryErrorCompileFailure, @"Invalid visible fragment group list");
                return {};
            }
            [publicList addObjectsFromArray:(NSArray *)list];
        }
    }
    struct LinkedDefKey {
        uint64_t library = 0;
        std::string reference, function;
        std::vector<std::array<uint32_t, 6>> bindings;
        bool operator==(const LinkedDefKey &o) const {
            return std::tie(library, reference, function, bindings) ==
                   std::tie(o.library, o.reference, o.function, o.bindings);
        }
        bool operator<(const LinkedDefKey &o) const {
            return std::tie(library, reference, function, bindings) <
                   std::tie(o.library, o.reference, o.function, o.bindings);
        }
    };
    struct LinkedStageKey {
        uint64_t entryLibrary = 0;
        uint32_t chip = 0;
        air::Stage stage{};
        std::string entry;
        std::vector<std::array<uint32_t, 6>> entryBindings;
        std::vector<LinkedDefKey> links;
        bool operator<(const LinkedStageKey &o) const {
            return std::tie(entryLibrary, chip, stage, entry, entryBindings, links) <
                   std::tie(o.entryLibrary, o.chip, o.stage, o.entry, o.entryBindings, o.links);
        }
    };
    air::v2::VisibleLinks definitions;
    xMetalLibrary *lib = nil;
    const air::ConstantAssignments empty;
    const auto &entryBindings = function.variant ? function.variant->bindings : empty;
    LinkedStageKey cacheKey{};
    cacheKey.entryLibrary = libraryIdentity(function.library);
    cacheKey.chip = function.device.chipID;
    cacheKey.stage = stage;
    cacheKey.entry = function.entryName.UTF8String ?: "";
    cacheKey.entryBindings = constantBindingKey(entryBindings);
    auto appendList = [&](NSArray *items, bool isPublic) -> bool {
        for (id item in items) {
            xMetalFunction *f = item;
            if (object_getClass(f) != xMetalFunction.class || f.device != function.device ||
                f.functionType != MTLFunctionTypeVisible || f.functionConstantsDictionary.count ||
                !f.library || !f.library.catalog || !f.entryName.UTF8String ||
                !f.name.UTF8String || strlen(f.name.UTF8String) != [f.name lengthOfBytesUsingEncoding:NSUTF8StringEncoding]) {
#if defined(XMETAL_DRIVER_BUNDLE)
                const bool isFn = object_getClass(f) == xMetalFunction.class;
                logLinkedFail("visible-def", function, isFn ? f.name.UTF8String : "-",
                              (__bridge const void *)lib, isFn ? (__bridge const void *)f.library : nullptr,
                              isFn ? unsigned(f.functionType) : 0u,
                              isFn ? unsigned(f.functionConstantsDictionary.count) : 0u,
                              (isFn && f.functionConstantsDictionary.count) ? "unspecialized-visible" : "invalid-visible");
#endif
                reject(error, MTLLibraryErrorCompileFailure, @"Invalid visible graphics definition");
                return false;
            }
            if (!lib) lib = f.library;
            air::v2::VisibleLink link{};
            link.reference = f.name.UTF8String;
            link.function = f.entryName.UTF8String;
            link.sourceLibrary = f.library.catalog;
            if (f.variant) link.constants = f.variant->bindings;
            LinkedDefKey key{libraryIdentity(f.library), link.reference, link.function,
                             constantBindingKey(link.constants)};
            const bool duplicate = std::find(cacheKey.links.begin(), cacheKey.links.end(), key) != cacheKey.links.end();
            if (!duplicate) {
                if (definitions.size() >= 16) {
#if defined(XMETAL_DRIVER_BUNDLE)
                    logLinkedFail("limits", function, link.reference.c_str(),
                                  (__bridge const void *)function.library, (__bridge const void *)f.library,
                                  unsigned(definitions.size() + 1), unsigned(groups.count), "too-many-links");
#endif
                    reject(error, MTLLibraryErrorUnsupported, @"Unsupported graphics linkage");
                    return false;
                }
                cacheKey.links.push_back(std::move(key));
                definitions.push_back(std::move(link));
            }
            if (isPublic && exported && ![exported containsObject:f]) [exported addObject:f];
        }
        return true;
    };
    if (!appendList(publicList, true) || !appendList(hidden, false)) return {};
    if (definitions.empty()) return {};
    hadDefinitions = true;
    struct Entry {
        std::mutex build;
        std::weak_ptr<const ProgramSet> live;
    };
    struct Cache {
        std::mutex table;
        std::map<LinkedStageKey, std::shared_ptr<Entry>> entries;
        size_t sweep = 32;
    };
    static Cache cache;
    std::shared_ptr<Entry> slot;
    {
        std::lock_guard<std::mutex> guard(cache.table);
        auto &ref = cache.entries[cacheKey];
        if (!ref) ref = std::make_shared<Entry>();
        slot = ref;
        if (cache.entries.size() >= cache.sweep) {
            for (auto it = cache.entries.begin(); it != cache.entries.end();) {
                if (it->second != slot && it->second.use_count() == 1 && it->second->live.expired())
                    it = cache.entries.erase(it);
                else
                    ++it;
            }
            cache.sweep = 2 * cache.entries.size() + 32;
        }
    }
    std::lock_guard<std::mutex> guard(slot->build);
    profiles::Request request;
    const bool specialized=function.variant || std::any_of(definitions.begin(),definitions.end(),
        [](const auto &d){return !d.constants.empty();});
    if (auto found = slot->live.lock()) {
        request.finish(group,specialized,true);
        return found;
    }
    request.ran=true;
    std::string reason;
    auto result=std::make_shared<ProgramSet>();
    const auto *fallbackCatalog = lib ? lib.catalog : function.library.catalog;
    result->primary=function.library.catalog->compileLinkedGraphics(function.device.chipID,function.entryName.UTF8String,
        stage,entryBindings,definitions,*fallbackCatalog,reason);
    geometry::Pipeline pipeline{};
    // The VS input descriptor belongs to the pipeline, not the cache key.
    // compileStage verifies the live input layout even on a cache hit.
    if (!result->primary || (!vertex && !geometry::fragment(*result->primary,pipeline))) {
        request.finish(group,specialized,false);
#if defined(XMETAL_DRIVER_BUNDLE)
        logLinkedFail("compile", function, definitions.empty() ? "-" : definitions.front().reference.c_str(),
                      (__bridge const void *)function.library, (__bridge const void *)lib,
                      unsigned(definitions.size()), unsigned(result->primary != nullptr),
                      reason.empty() ? "layout" : reason.c_str());
#endif
        reject(error,MTLLibraryErrorCompileFailure,reason.empty()?@"Unsupported linked graphics layout":
               [NSString stringWithUTF8String:reason.c_str()]);
        return {};
    }
    request.finish(group,specialized,true);
    if (!vertex) profiles::capture([&] {
        return profiles::encode(*function.library.catalog,cacheKey.entry,profiles::Op::Linked,
                                entryBindings,profiles::linkedParams(definitions));
    });
    result->directGraphics=true;
    slot->live = result;
    return result;
}

bool isBackboarddProcess(const char *execPath, const char *progName) noexcept
{
    if (execPath && !std::strcmp(execPath, "/usr/libexec/backboardd")) return true;
    if (progName && !std::strcmp(progName, "backboardd")) return true;
    return false;
}
#if !defined(XMETAL_DRIVER_BUNDLE)
std::atomic<int> gControlVariantsTestOverride{-1};
#endif
bool controlVariantsEnabled() noexcept
{
#if defined(XMETAL_DRIVER_BUNDLE)
    static const bool enabled = [] {
        char path[512]{};
        uint32_t size = sizeof(path);
        const char *execPath = !_NSGetExecutablePath(path, &size) ? path : nullptr;
        return isBackboarddProcess(execPath, getprogname());
    }();
    return enabled;
#else
    const int forced = gControlVariantsTestOverride.load(std::memory_order_relaxed);
    if (forced >= 0) return forced != 0;
    if (const char *env = std::getenv("XMETAL_CONTROL_VARIANTS"))
        return std::strcmp(env, "0") != 0;
    return true;
#endif
}

LiveProgram compileStage(xMetalFunction *function, air::Stage stage,
                         geometry::VertexLayout *layout, NSError **error, bool points=false, LiveProgram linked={})
{
    std::string detail;
    xMetalLibrary *lib = function.library;
    const auto *catalog = lib.catalog;
    const auto chip = function.device.chipID;
    const std::string name(function.entryName.UTF8String);
    // A specialized program belongs to one immutable function. Keep it
    // alive until its per-variant cache has released the compilation lock.
    __attribute__((objc_precise_lifetime)) xMetalFunction *owner = function;
    const auto *variant = owner.variant;
    auto *programs = variant ? &variant->programs : lib.nativePrograms;
    const auto profile = points ? RenderStageProfile::Point : RenderStageProfile::Direct;
    auto generic = linked ? linked : renderStage(*programs, *catalog, stage, name, profile, variant ? &variant->bindings : nullptr, [&](ProgramSet &built) {
        const air::ConstantAssignments empty;
        const auto &constants = variant ? variant->bindings : empty;
        if (stage == air::Stage::Fragment && controlVariantsEnabled()) {
#if defined(XMETAL_DRIVER_BUNDLE)
            // One pass restores the ordinary shader and any control metadata.
            // Only old, unanalyzed hits need the asynchronous follow-up.
            built.primary = catalog->compileBaseFragment(chip, name, constants, built.controls,
                                                         built.controlsAnalyzed, detail, points);
#else
            built.primary = catalog->compileControlledFragment(chip, name, constants, {}, built.controls, detail, points);
            built.controlsAnalyzed = bool(built.primary);
#endif
            if (!built.controlsAnalyzed) built.controls.clear();
        }
        if (!built.primary)
            built.primary = points ? catalog->compilePointGraphics(chip, name, stage, constants, detail) :
                                     catalog->compileGraphics(chip, name, stage, constants, detail);
        return bool(built.primary);
    });
    if (generic) {
        const auto &shader = *generic->primary;
        geometry::Pipeline pipeline{};
        if (shader.interpolated().enabled()) {
            if (layout && stage == air::Stage::Vertex) {
                // A shared Metal descriptor can declare more fields than this VS reads.
                auto active = *layout;
                const auto &info = shader.interpolated();
                const auto &inputs = info.attributes;
                const bool noStageIn = !info.fetch.enabled() &&
                                       (info.constantPosition || info.descriptorCount() || info.rasterOutputs() ||
                                        info.instanceSource != UINT32_MAX || !info.vertexStreams.empty());
                if (inputs.size() < active.count && (!inputs.empty() || noStageIn)) {
                    auto begin = active.attributes.begin();
                    auto end = std::remove_if(begin, begin + active.count, [&](const auto &a) {
                        return std::none_of(inputs.begin(), inputs.end(),
                                            [&](const auto &input) { return input.index == a.index; });
                    });
                    active.count = uint32_t(end - begin);
                }
                if (geometry::vertex(shader, active, pipeline)) {
                    *layout = active;
                    return generic;
                }
                if (!inputs.empty()) {
                    reject(error, MTLLibraryErrorCompileFailure, @"Vertex descriptor does not match active inputs");
                    return {};
                }
            } else if (layout && geometry::fragment(shader, pipeline)) return generic;
        } else if (stage == air::Stage::Vertex ?
                   layout && !layout->count && sm8850gpu::graphics::detail::vertex(shader.binary()) :
                   !layout && shader.fragmentTexture().enabled() &&
                       sm8850gpu::graphics::detail::fragment(shader.binary(),true)) return generic;
    }
    LiveProgram result;
    if (!linked && !points && !variant && (stage == air::Stage::Vertex || !layout))
        result = compactStage(function, stage, detail);
    if (!result) {
        NSString *reason;
        if (generic) {
            const auto &b=generic->primary->binary();
            reason=[NSString stringWithFormat:@"%@ incompatible graphics ABI, %zu bytes, %u uniforms, %u textures",
                    function.entryName,b.code_bytes,b.uniform_count,b.texture_count];
        } else reason=[NSString stringWithFormat:@"%@ %s",function.entryName,
                       detail.empty() ? "graphics compilation failed" : detail.c_str()];
        reject(error, MTLLibraryErrorCompileFailure,reason);
    }
    return result;
}
}

#if defined(XMETAL_DRIVER_BUNDLE)
#include "OwnedSurface.hpp"
namespace {
bool displayProcess()
{
    static const bool enabled=[] {
        char name[256];
        uint32_t size=sizeof(name);
        return !_NSGetExecutablePath(name,&size) && (
            !std::strcmp(name,"/usr/libexec/backboardd") ||
            !std::strcmp(name,"/System/Library/ExtensionKit/Extensions/MercuryPosterExtension.appex/MercuryPosterExtension"));
    }();
    return enabled;
}
// Classify once per pipeline. Never log function names, handles or shader data.
uint8_t displayClass(NSString *name)
{
    if ([name isEqualToString:@"celosia::fragmentShader"]) return 1;
    if ([name isEqualToString:@"postFragment"]) return 2;
    if ([name hasPrefix:@"fixed_frag_"]) return 3;
    if ([name hasPrefix:@"inplace_copy_"]) return 4;
    if ([name hasPrefix:@"image_rect_blit_"]) return 5;
    if ([name hasPrefix:@"downsample_"]) return 6;
    if ([name hasPrefix:@"upsample_"]) return 7;
    if ([name hasPrefix:@"variable_blur_"] || [name containsString:@"variable_blur_"]) return 15;
    if ([name hasPrefix:@"glass_"] || [name containsString:@"glass_"]) return 12;
    if ([name hasPrefix:@"sdf_"] || [name containsString:@"sdf_"]) return 13;
    if ([name hasPrefix:@"brim_"] || [name containsString:@"brim_"]) return 14;
    if ([name containsString:@"blur_"]) return 8;
    if ([name hasPrefix:@"p3_clamp_"]) return 9;
    if ([name hasPrefix:@"edr_"] || [name hasPrefix:@"color_edr_"]) return 10;
    if ([name hasPrefix:@"alpha_linear_premultiply_"]) return 11;
    return 0;
}
}
#endif

@interface xMetalRenderPipelineState ()
#if defined(XMETAL_DRIVER_BUNDLE)
@property(nonatomic,readonly) uint8_t displayFamily;
#endif
@property(nonatomic, readonly) BOOL inheritsColorMap, dynamicDepthFormats;
@property(nonatomic, readonly) uint32_t vertexVisibleTables;
@property(nonatomic, readonly) uint32_t fragmentVisibleTables;
- (void)setSupportIndirectCommandBuffers:(BOOL)enabled;
- (BOOL)pinPrograms:(BorrowedResources::Programs &)programs;
- (instancetype)initWithVertex:(xMetalFunction *)v fragment:(xMetalFunction *)f
                   vertexLinks:(MTLLinkedFunctions *)vertexLinks links:(MTLLinkedFunctions *)links
                         label:(NSString *)label
                       formats:(const RenderFormats &)formats
                        raster:(RasterTargets)raster blend:(gpu::BlendState)blend
                        layout:(const geometry::VertexLayout &)layout dynamic:(uint32_t)dynamic
                        simple:(BOOL)simple topology:(MTLPrimitiveTopologyClass)topology error:(NSError **)error;
- (xMetalRenderPipelineState *)pointVariant;
- (const air::Shader *)vertex;
- (const air::Shader *)meshExport;
- (xMetalBuffer *)payloadForGroups:(NSUInteger)count;
- (uint32_t)meshChildGroups;
- (uint32_t)meshVertices;
- (const air::Shader *)fragment;
@property(nonatomic,readonly) xMetalBuffer *immutableLookup;
@property(nonatomic,readonly) xMetalBuffer *immutableVertexLookup;
- (gpu::BlendState)blend;
- (const geometry::VertexLayout *)geometry;
- (uint32_t)dynamicStrides;
- (const RenderFormats &)formats;
- (const geometry::Pipeline *)linkedPipeline;
- (NSUInteger)imageblockSampleLength;
- (LiveProgram)controlVariant:(const CapturedData (&)[31])bytes;
@end

namespace {
bool captureFace(MTLStencilDescriptor *face, gpu::StencilFace &out, bool &enabled)
{
    if (!face) return true;
    if (object_getClass(face) != object_getClass([MTLStencilDescriptor new]) ||
        face.stencilCompareFunction > MTLCompareFunctionAlways ||
        face.stencilFailureOperation > MTLStencilOperationDecrementWrap ||
        face.depthFailureOperation > MTLStencilOperationDecrementWrap ||
        face.depthStencilPassOperation > MTLStencilOperationDecrementWrap) return false;
    out = {gpu::Compare(face.stencilCompareFunction),gpu::StencilOp(face.stencilFailureOperation),
           gpu::StencilOp(face.depthFailureOperation),gpu::StencilOp(face.depthStencilPassOperation),
           uint8_t(face.readMask),uint8_t(face.writeMask)};
    enabled |= out.compare != gpu::Compare::Always || out.fail != gpu::StencilOp::Keep ||
               out.depthFail != gpu::StencilOp::Keep || out.pass != gpu::StencilOp::Keep;
    return true;
}
}

@interface xMetalDepthStencilState ()
- (instancetype)initWithDevice:(xMetalDevice *)device descriptor:(MTLDepthStencilDescriptor *)descriptor;
- (gpu::DepthStencil)tests;
@end
@implementation xMetalDepthStencilState {
    gpu::DepthStencil _tests;
}
- (gpu::DepthStencil)tests { return _tests; }
- (MTLResourceID)gpuResourceID { return xMetalIDForResource(_device,self); }
- (instancetype)initWithDevice:(xMetalDevice *)device descriptor:(MTLDepthStencilDescriptor *)descriptor
{
    if (!(self = [super init]) || !device) return nil;
    auto d = snapshot(descriptor, [MTLDepthStencilDescriptor new]);
    const char *badReason = nullptr;
    NSUInteger badValue = 0;
    if (!d) { badReason = "descriptor-class"; }
    else if (d.depthCompareFunction > MTLCompareFunctionAlways) { badReason = "depth-compare"; badValue = d.depthCompareFunction; }
    else if (!captureFace(d.frontFaceStencil,_tests.front,_tests.stencil)) { badReason = "front-stencil"; }
    else if (!captureFace(d.backFaceStencil,_tests.back,_tests.stencil)) { badReason = "back-stencil"; }
    else if (d.label && ![d.label isKindOfClass:NSString.class]) { badReason = "label"; }
    if (badReason) {
#if defined(XMETAL_DRIVER_BUNDLE)
        static std::mutex logLock;
        static std::vector<std::pair<const char *, NSUInteger>> seen;
        {
            std::lock_guard<std::mutex> guard(logLock);
            bool dup = false;
            for (const auto &entry : seen) {
                if (entry.second == badValue && std::strcmp(entry.first, badReason) == 0) {
                    dup = true;
                    break;
                }
            }
            if (!dup && seen.size() < 16) {
                seen.push_back({badReason, badValue});
                os_log_error(OS_LOG_DEFAULT, "xMetal depthStencil rejected reason=%{public}s value=%{public}lu",
                             badReason, (unsigned long)badValue);
            }
        }
#else
        (void)badValue;
#endif
        return nil;
    }
    _tests.compare = gpu::Compare(d.depthCompareFunction);
    _tests.write = d.isDepthWriteEnabled;
    _device = device;
    _label = [d.label copy];
    return self;
}
@end

@implementation xMetalDevice (NativeRender)
- (xMetalDepthStencilState *)newDepthStencilStateWithDescriptor:(MTLDepthStencilDescriptor *)descriptor
{
    return [[xMetalDepthStencilState alloc] initWithDevice:self descriptor:descriptor];
}
- (xMetalRenderPipelineState *)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)descriptor
                                                      vertexFunction:(xMetalFunction *)vertex
                                                    fragmentFunction:(xMetalFunction *)fragment
                                                               error:(NSError **)error
{
    MTLRenderPipelineDescriptor *defaults = [MTLRenderPipelineDescriptor new];
    auto p = snapshot(descriptor, defaults);
    gpu::BlendState blend;
    RenderFormats formats{};
    PipelineReject why{};
    if (!validSDKPipeline(self, p, defaults, false, blend, formats, &why, fragment != nil)) {
#if defined(XMETAL_DRIVER_BUNDLE)
        logPipelineReject(vertex, fragment, why.reason, why.slot, why.value,
                          p ? p.colorAttachments[0].pixelFormat : MTLPixelFormatInvalid,
                          p ? p.depthAttachmentPixelFormat : MTLPixelFormatInvalid,
                          p ? p.stencilAttachmentPixelFormat : MTLPixelFormatInvalid,
                          p ? p.rasterSampleCount : 0);
#endif
        reject(error, MTLLibraryErrorCompileFailure,
               [NSString stringWithFormat:@"Unsupported render pipeline state (%s slot=%lu value=%lu)",
                why.reason ?: "unknown", (unsigned long)why.slot, (unsigned long)why.value]);
        return nil;
    }
    auto local = [xMetalRenderPipelineDescriptor new];
    local.label = p.label;
    local.vertexFunction = vertex;
    local.fragmentFunction = fragment;
    local.vertexLinkedFunctions = p.vertexLinkedFunctions;
    local.fragmentLinkedFunctions = p.fragmentLinkedFunctions;
    local.vertexDescriptor = p.vertexDescriptor;
    local.formats = formats;
    local.depthAttachmentPixelFormat = p.depthAttachmentPixelFormat;
    local.stencilAttachmentPixelFormat = p.stencilAttachmentPixelFormat;
    local.rasterSampleCount = p.rasterSampleCount;
    local.topology = p.inputPrimitiveTopology;
    local.blend = blend;
    local.supportIndirectCommandBuffers = p.supportIndirectCommandBuffers;
    return [self newRenderPipelineStateWithDescriptor:local error:error];
}
- (xMetalRenderPipelineState *)newRenderPipelineStateWithDescriptor:(NSObject<NSCopying> *)desc
                                                             error:(NSError **)error
{
    if (error) *error = nil;
    xMetalFunction *v = nil, *f = nil;
    MTLLinkedFunctions *vertexLinks=nil, *links=nil;
    NSString *label = nil;
    RenderFormats formats{};
    RasterTargets raster{};
    gpu::BlendState blend;
    MTLVertexDescriptor *layout = nil;
    MTLPrimitiveTopologyClass topology = MTLPrimitiveTopologyClassUnspecified;
    BOOL indirect = NO;
    if (object_getClass(desc) == xMetalRenderPipelineDescriptor.class) {
        auto p = snapshot(desc, [xMetalRenderPipelineDescriptor new]);
        label = p.label;
        v = p.vertexFunction;
        f = p.fragmentFunction;
        topology = p.topology;
        indirect = p.supportIndirectCommandBuffers;
        vertexLinks = p.vertexLinkedFunctions;
        links = p.fragmentLinkedFunctions;
        formats = p.formats;
        blend = p.blend;
        raster = {p.depthAttachmentPixelFormat,p.stencilAttachmentPixelFormat,p.rasterSampleCount};
        layout = p.vertexDescriptor;
    } else {
        auto defaults = [MTLRenderPipelineDescriptor new];
        auto p = snapshot(desc, defaults);
        PipelineReject why{};
        if (!validSDKPipeline(self, p, defaults, true, blend, formats, &why)) {
#if defined(XMETAL_DRIVER_BUNDLE)
            logPipelineReject(p ? p.vertexFunction : nil, p ? p.fragmentFunction : nil,
                              why.reason, why.slot, why.value,
                              p ? p.colorAttachments[0].pixelFormat : MTLPixelFormatInvalid,
                              p ? p.depthAttachmentPixelFormat : MTLPixelFormatInvalid,
                              p ? p.stencilAttachmentPixelFormat : MTLPixelFormatInvalid,
                              p ? p.rasterSampleCount : 0);
            if (p && why.reason && !std::strcmp(why.reason, "fragment-function")) {
                unsigned colorMask = 0;
                for (unsigned i = 0; i < 8; ++i)
                    if (p.colorAttachments[i].pixelFormat != MTLPixelFormatInvalid) colorMask |= 1u << i;
                NSString *vsName = object_getClass(p.vertexFunction) == xMetalFunction.class
                                       ? ((xMetalFunction *)p.vertexFunction).name : nil;
                static std::atomic<uint32_t> loggedMissingFS{0};
                if (loggedMissingFS.fetch_add(1, std::memory_order_relaxed) < 8) {
                    os_log_error(OS_LOG_DEFAULT,
                                 "xMetal missing fragment pipeline vs=%{public}@ color0=%{public}lu colorMask=%{public}#x "
                                 "depth=%{public}lu stencil=%{public}lu raster=%{public}d samples=%{public}lu",
                                 vsName ?: @"(non-local)", (unsigned long)p.colorAttachments[0].pixelFormat,
                                 colorMask, (unsigned long)p.depthAttachmentPixelFormat,
                                 (unsigned long)p.stencilAttachmentPixelFormat,
                                 int(p.rasterizationEnabled), (unsigned long)p.rasterSampleCount);
                }
            }
#endif
            reject(error, MTLLibraryErrorUnsupported,
                   [NSString stringWithFormat:@"Invalid SDK pipeline or missing functions (%s slot=%lu value=%lu)",
                    why.reason, (unsigned long)why.slot, (unsigned long)why.value]);
            return nil;
        }
        topology = p.inputPrimitiveTopology;
        indirect = p.supportIndirectCommandBuffers;
        v = ownedSlot<xMetalFunction>(p.vertexFunction, xMetalFunction.class, @protocol(MTLFunction), self);
        label = p.label;
        f = p.fragmentFunction ? ownedSlot<xMetalFunction>(p.fragmentFunction, xMetalFunction.class, @protocol(MTLFunction), self) : nil;
        vertexLinks = p.vertexLinkedFunctions;
        links = p.fragmentLinkedFunctions;
        if (!v || (p.fragmentFunction && !f)) {
#if defined(XMETAL_DRIVER_BUNDLE)
            logPipelineReject(p.vertexFunction, p.fragmentFunction, "foreign-function", !v ? 0 : 1, 0,
                              formats[0], p.depthAttachmentPixelFormat, p.stencilAttachmentPixelFormat,
                              p.rasterSampleCount);
#endif
            reject(error, MTLLibraryErrorUnsupported, @"Expected this device's conforming Metal functions");
            return nil;
        }
        raster = {p.depthAttachmentPixelFormat,p.stencilAttachmentPixelFormat,p.rasterSampleCount};
        layout = p.vertexDescriptor;
    }
    geometry::VertexLayout captured{};
    uint32_t dynamic=0;
    const bool hasDepthOrStencil = raster.depth != MTLPixelFormatInvalid || raster.stencil != MTLPixelFormatInvalid;
    const char *badReason = nullptr;
    NSUInteger badSlot = 0, badValue = 0;
    if (topology != MTLPrimitiveTopologyClassUnspecified && topology != MTLPrimitiveTopologyClassTriangle &&
        topology != MTLPrimitiveTopologyClassPoint) {
        badReason = "topology"; badValue = topology;
    } else if (topology == MTLPrimitiveTopologyClassPoint && (!emptyLinks(links) || !emptyLinks(vertexLinks))) {
        badReason = "point-links";
    } else if (label && ![label isKindOfClass:NSString.class]) {
        badReason = "label";
    } else if (object_getClass(v) != xMetalFunction.class || v.functionType != MTLFunctionTypeVertex || v.device != self) {
        badReason = "vertex-fn"; badValue = object_getClass(v) == xMetalFunction.class ? v.functionType : 0;
    } else if (f ? (object_getClass(f) != xMetalFunction.class || f.functionType != MTLFunctionTypeFragment || f.device != self)
                 : (!hasDepthOrStencil || !emptyLinks(links))) {
        badReason = "fragment-fn"; badValue = f && object_getClass(f) == xMetalFunction.class ? f.functionType : 0;
    } else {
        for (NSUInteger i = 0; i < formats.size(); ++i) {
            if (formats[i] == MTLPixelFormatRG11B10Float && raster.samples != 1) {
                badReason = "rg11b10-samples"; badSlot = i; badValue = raster.samples;
                break;
            }
            if (formats[i] != MTLPixelFormatInvalid && colorKind(formats[i]) == Color::Invalid) {
                badReason = "color-format"; badSlot = i; badValue = formats[i];
                break;
            }
        }
        if (!badReason && !raster.valid()) {
            badReason = "raster-targets"; badSlot = raster.samples; badValue = raster.depth ?: raster.stencil;
        } else if (!badReason && !vertexLayout(layout, captured, dynamic, v.patchType==MTLPatchTypeTriangle)) {
            badReason = "vertex-layout";
        }
    }
    if (badReason) {
#if defined(XMETAL_DRIVER_BUNDLE)
        logPipelineReject(v, f, badReason, badSlot, badValue, formats[0], raster.depth, raster.stencil, raster.samples);
#else
        (void)badSlot;
        (void)badValue;
#endif
        reject(error, MTLLibraryErrorCompileFailure, @"Invalid functions, device, vertex layout or color format");
        return nil;
    }
    if (!f) {
        blend.coverage = false;
        blend.alphaOne = false;
        unsigned activeColors = 0;
        for (auto fmt : formats)
            if (fmt != MTLPixelFormatInvalid) ++activeColors;
        for (unsigned i = 0; i < blend.targets.size(); ++i) {
            blend.targets[i] = {};
            if (i < activeColors) blend.targets[i].mask = 0;
        }
    }
    if (v.functionConstantsDictionary.count || (f && f.functionConstantsDictionary.count)) {
#if defined(XMETAL_DRIVER_BUNDLE)
        logPipelineReject(v, f, "unspecialized-constants", v.functionConstantsDictionary.count ? 0 : 1,
                          v.functionConstantsDictionary.count ?: f.functionConstantsDictionary.count,
                          formats[0], raster.depth, raster.stencil, raster.samples);
#endif
        reject(error, MTLLibraryErrorUnsupported, @"Function specialization required");
        return nil;
    }
    // An optional attribute can remain declared when its last consumer is
    // specialized away. Do not fetch that slot or pin its buffer. The IR3
    // linker still verifies every surviving location against the shader.
    if (v.variant) {
        uint32_t inactive = 0;
        for (MTLVertexAttribute *a in v.vertexAttributes)
            if (!a.isActive && a.attributeIndex < 31) inactive |= 1u << a.attributeIndex;
        uint32_t kept = 0;
        for (uint32_t i = 0; i < captured.count; ++i) {
            const auto &a = captured.attributes[i];
            if (!(inactive & (1u << a.index))) captured.attributes[kept++] = a;
        }
        captured.count = kept;
    }
    // Scalar attributes used for point sizes must match a live scalar in
    // the specialized vertex interface. Never silently discard an extra slot.
    for (uint32_t i=0;i<captured.count;++i) {
        const auto &a=captured.attributes[i];
        if (a.format!=geometry::AttributeFormat::Float) continue;
        bool present=false;
        for (MTLVertexAttribute *field in v.vertexAttributes)
            if (field.attributeIndex==a.index && field.isActive && field.attributeType==MTLDataTypeFloat)
                present=true;
        if (!present) {
#if defined(XMETAL_DRIVER_BUNDLE)
            logPipelineReject(v, f, "missing-scalar-attr", a.index, 0,
                              formats[0], raster.depth, raster.stencil, raster.samples);
#endif
            reject(error, MTLLibraryErrorCompileFailure, @"Missing scalar vertex attribute");
            return nil;
        }
    }
    auto state = [[xMetalRenderPipelineState alloc] initWithVertex:v fragment:f vertexLinks:vertexLinks links:links
                   label:label formats:formats raster:raster blend:blend layout:captured dynamic:dynamic
                   simple:simpleVertexLayout(layout) topology:topology error:error];
    [state setSupportIndirectCommandBuffers:indirect];
    return state;
}
@end

#include "ControlVariants.inc"

// A single Metal pipeline with unspecified topology may switch between
// triangles and points. Keep the original unpruned vertex descriptor for the
// first point draw. Point-only attributes and uniforms need not be bound by
// triangle draws using this same pipeline.
struct PointVariant {
    xMetalFunction *vertex=nil, *fragment=nil;
    geometry::VertexLayout layout{};
    uint32_t dynamic=0;
    std::mutex lock;
    xMetalRenderPipelineState *pipeline=nil;
};

@implementation xMetalRenderPipelineState {
    LiveProgram _vs, _fs;
    LiveProgram _mesh;
    xMetalBuffer *_meshPayload;
    uint32_t _meshGroups,_meshVertices;
    BOOL _supportsIndirectCommands;
    gpu::BlendState _blend;
    RenderFormats _formats;
    geometry::VertexLayout _layout;
    geometry::Pipeline _linkedPipeline;
    bool _hasLinkedPipeline;
    uint32_t _dynamicStrides;
    std::shared_ptr<ControlVariants> _controls;
    std::unique_ptr<PointVariant> _points;
}
- (void)configureMetal4Mapping:(BOOL)inherited
{
    _inheritsColorMap=inherited;
    _dynamicDepthFormats=YES;
}
- (void)configureMetal4Indirect:(BOOL)enabled
{
    [self setSupportIndirectCommandBuffers:enabled];
}
- (void)setSupportIndirectCommandBuffers:(BOOL)enabled { _supportsIndirectCommands=enabled; }
- (MTLResourceID)gpuResourceID { return xMetalIDForResource(self.device,self); }
- (instancetype)initWithVertex:(xMetalFunction *)v fragment:(xMetalFunction *)f
                   vertexLinks:(MTLLinkedFunctions *)vertexLinks links:(MTLLinkedFunctions *)links
                         label:(NSString *)label
                       formats:(const RenderFormats &)formats
                        raster:(RasterTargets)raster blend:(gpu::BlendState)blend
                        layout:(const geometry::VertexLayout &)requested dynamic:(uint32_t)dynamic
                        simple:(BOOL)simple topology:(MTLPrimitiveTopologyClass)topology error:(NSError **)error
{
    if (!(self = [super init])) return nil;
    auto layout = requested;
    const bool points = topology == MTLPrimitiveTopologyClassPoint;
    _device = v.device;
    _label = [label copy];
    _formats = formats;
    _colorPixelFormat = formats[0];
    _secondaryColorPixelFormat = formats[1];
    gpu::ColorSlots slots{};
    uint16_t planarMask=0;
    for (unsigned i=0;i<formats.size();++i) {
        if (formats[i]!=MTLPixelFormatInvalid) slots.mask |= 1u<<i;
        if (formats[i]==video420::rgb10Format) {
            planarMask |= 1u<<i;
            auto &target=blend.targets[slots.count()-1];
            if (!target.enabled && !blend.coverage && !blend.alphaOne && (target.mask&7)) {
                planarMask |= 1u<<(8+i);
                target.mask |= 8;
            }
        }
    }
    _depthAttachmentPixelFormat = raster.depth;
    _stencilAttachmentPixelFormat = raster.stencil;
    _rasterSampleCount = raster.samples;
#if defined(XMETAL_DRIVER_BUNDLE)
    if (displayProcess()) _displayFamily=displayClass(f.entryName);
#endif
    _blend = blend;
#if defined(XMETAL_DRIVER_BUNDLE)
    auto logFail = [&](const char *reason, NSUInteger slot = 0, NSUInteger value = 0) {
        logPipelineReject(v, f, reason, slot, value, formats[0], raster.depth, raster.stencil, raster.samples);
    };
#else
    auto logFail = [](const char *, NSUInteger = 0, NSUInteger = 0) {};
#endif
    try {
        LiveProgram linkedVertex;
        if (!emptyLinks(vertexLinks)) {
            NSMutableArray<xMetalFunction *> *exported = [NSMutableArray array];
            bool used = false;
            linkedVertex = linkedGraphics(v,air::Stage::Vertex,vertexLinks,exported,used,error);
            if (!linkedVertex || !used) {
                logFail("linked-vertex");
                return nil;
            }
            if (exported.count) xMetalExportVertexFunctions(self,exported);
        }
        bool linkedUsed = false;
        if (planarMask && (raster.samples!=1 || !emptyLinks(links))) {
            reject(error,MTLLibraryErrorCompileFailure,@"Planar color requires a single-sample direct fragment");
            return nil;
        }
        if (f && !emptyLinks(links)) {
            NSMutableArray<xMetalFunction *> *exported = [NSMutableArray array];
            NSError *linkError = nil;
            _fs = linkedGraphics(f, air::Stage::Fragment, links, exported, linkedUsed, &linkError);
            if (!_fs && (linkedUsed || linkError)) {
                if (error && linkError) *error = linkError;
                logFail("linked-fragment");
                return nil;
            }
            if (_fs && exported.count) xMetalExportFragmentFunctions(self, exported);
        }
        if (!planarMask && !linkedVertex && !linkedUsed && !points && f && simple && layout.count == 2 && slots.mask == 1 &&
            !v.variant && !f.variant && !_blend.dualSource()) {
            std::string detail;
            auto vs = compactStage(v, air::Stage::Vertex, detail);
            if (vs) {
                auto fs = compactStage(f, air::Stage::Fragment, detail);
                if (fs && NativeDraw::supports(*vs->primary, *fs->primary)) {
                    _vs = std::move(vs);
                    _fs = std::move(fs);
                }
            }
        }
        if (!_vs) _vs = compileStage(v, air::Stage::Vertex, &layout, error, points, linkedVertex);
        if (!_vs) { logFail("compile-vs"); return nil; }
        const auto &binary = _vs->primary->binary();
        const bool transformed = _vs->primary->interpolated().enabled();
        const auto &inputs = _vs->primary->interpolated();
        if (points != inputs.pointSize) {
            logFail("point-size", points, inputs.pointSize);
            reject(error, MTLLibraryErrorCompileFailure, @"Incompatible vertex point size");
            return nil;
        }
        if (topology==MTLPrimitiveTopologyClassUnspecified && inputs.declaresPointSize && !linkedVertex && emptyLinks(links)) {
            _points=std::make_unique<PointVariant>();
            _points->vertex=v;
            _points->fragment=f;
            _points->layout=requested;
            _points->dynamic=dynamic;
        }
        const auto streams = inputs.instanceSource != UINT32_MAX ? inputs.inputCount() : inputs.vertexStreams.size();
        if (binary.attribute_count != layout.count + streams ||
            (!transformed && (!simple || slots.mask != 1 ||
             bool(layout.count) != (binary.vertex_id_reg == XMETAL_IR3_NO_REG)))) {
            logFail("vertex-layout-mismatch", binary.attribute_count, layout.count + streams);
            reject(error, MTLLibraryErrorCompileFailure, @"Vertex function and layout disagree");
            return nil;
        }
        if (!_fs) {
            if (f) {
                LiveProgram planar;
                if (planarMask) {
                    const auto *variant=f.variant;
                    auto *programs=variant ? &variant->programs : f.library.nativePrograms;
                    const std::string name(f.entryName.UTF8String);
                    std::string reason;
                    planar=programs->getDirectGraphics(air::Stage::Fragment,name,[&](ProgramSet &built) {
                        const air::ConstantAssignments empty;
                        built.primary=f.library.catalog->compilePlanarFragment(_device.chipID,name,
                            variant ? variant->bindings : empty,planarMask,points,reason);
                        return bool(built.primary);
                    },points,nullptr,planarMask);
                    if (!planar) {
                        reject(error,MTLLibraryErrorCompileFailure,[NSString stringWithUTF8String:reason.c_str()]);
                        return nil;
                    }
                }
                _fs = compileStage(f, air::Stage::Fragment, transformed ? &layout : nullptr, error, points, planar);
            } else {
                std::string detail;
                _fs = emptyFragmentProgram(_device.session, _device.chipID, detail);
                if (!_fs) {
                    reject(error, MTLLibraryErrorCompileFailure,
                           detail.empty() ? @"Could not compile empty fragment shader"
                                          : [NSString stringWithUTF8String:detail.c_str()]);
                }
            }
        }
        if (!_fs) { logFail(f ? "compile-fs" : "compile-empty-fs"); return nil; }
        if (raster.samples!=1 && f && _fs->primary->interpolated().framebufferMask &&
            !points && emptyLinks(links) && transformed) {
            // Never reuse the single-sample stage (sample index folded to zero).
            // Both 2x and 4x use the hardware sample ID and a GMEM descriptor.
            const auto *variant=f.variant;
            auto *programs=variant ? &variant->programs : f.library.nativePrograms;
            const std::string name(f.entryName.UTF8String);
            std::string reason;
            _fs=programs->getMultisampleFetch(name,[&](ProgramSet &built) {
                const air::ConstantAssignments empty;
                built.primary=f.library.catalog->compileMultisampleFetch(_device.chipID,name,
                    variant ? variant->bindings : empty,reason);
                return bool(built.primary);
            });
            if (!_fs) {
                logFail("multisample-fetch");
                reject(error,MTLLibraryErrorCompileFailure,reason.empty() ? @"Invalid per-sample attachment input" :
                       [NSString stringWithUTF8String:reason.c_str()]);
                return nil;
            }
        }
        if (_fs->primary->interpolated().triangleBasis()) {
            if (!transformed || points || linkedVertex || !emptyLinks(links) || inputs.trianglePatch ||
                (topology!=MTLPrimitiveTopologyClassTriangle && topology!=MTLPrimitiveTopologyClassUnspecified)) {
                reject(error,MTLLibraryErrorCompileFailure,@"Unsupported barycentric pipeline");
                return nil;
            }
            const air::ConstantAssignments empty;
            const auto *variant=v.variant;
            auto basis=std::make_shared<ProgramSet>();
            std::string reason;
            basis->primary=v.library.catalog->compileTriangleBasisVertex(_device.chipID,v.entryName.UTF8String,
                variant ? variant->bindings : empty,reason);
            if (!basis->primary || !basis->primary->interpolated().triangleBasis()) {
                reject(error,MTLLibraryErrorCompileFailure,reason.empty() ? @"Cannot generate triangle barycentric basis" :
                       [NSString stringWithUTF8String:reason.c_str()]);
                return nil;
            }
            basis->specialization=_vs->specialization;
            basis->directGraphics=true;
            _vs=std::move(basis);
        }
        // Linked tables lower to ordinary read-only GPU loads. Preserve the
        // AIR resource type separately, before draw-time buffer validation.
        for (bool vertex:{true,false}) {
            auto entry=vertex ? v : f;
            auto definitions=vertex ? vertexLinks : links;
            if (!entry || emptyLinks(definitions)) continue;
            const auto &layout=(vertex ? _vs : _fs)->primary->interpolated();
            auto &mask=vertex ? _vertexVisibleTables : _fragmentVisibleTables;
            const uint32_t vt=layout.visibleTables;
            if (vt && definitions.privateFunctions.count) {
                logFail(vertex ? "vertex-function-table" : "fragment-function-table",__builtin_ctz(vt));
                reject(error,MTLLibraryErrorCompileFailure,@"Invalid graphics function table");
                return nil;
            }
            mask=vt;
        }
        // The API exposes just color(0). Keep the three imageblock planes
        // private even when a user pipeline has matching attachment formats.
        auto physical=formats;
        if (_fs->primary->interpolated().imageblockBytes) {
            if (!transformed || slots.mask!=1 ||
                _fs->primary->interpolated().imageblockBytes!=20 || _blend.dualSource()) {
                reject(error,MTLLibraryErrorCompileFailure,@"Incompatible imageblock attachments");
                return nil;
            }
            slots.mask=15;
            for (unsigned i=1;i<4;++i) {
                physical[i]=i==3 ? MTLPixelFormatR32Float : MTLPixelFormatRG32Float;
                _blend.targets[i]={};
                _blend.targets[i].mask=15;
            }
        }
        const bool emptyFs = _fs->primary->interpolated().emptyFragment;
        if (const auto &outputs=_fs->primary->interpolated(); outputs.storageCount()) {
            if (slots.mask!=outputs.framebufferMask || raster.samples!=1 || raster.depth!=MTLPixelFormatInvalid ||
                raster.stencil!=MTLPixelFormatInvalid || _blend.targets[0].enabled ||
                (slots.count()>1 && _blend.targets[1].enabled) ||
                _blend.coverage || _blend.alphaOne) {
                logFail("fragment-storage", slots.mask, outputs.framebufferMask);
                reject(error,MTLLibraryErrorCompileFailure,@"Fragment texture writes require matching unblended color inputs");
                return nil;
            }
            for (unsigned i=0;i<slots.count();++i) _blend.targets[i].mask=0;
        }
        const auto integerTargets=_fs->primary->interpolated().unsignedTargets;
        for (unsigned i=0;i<slots.count();++i) {
            const auto slot=slots.logical(i);
            const auto kind=colorKind(physical[slot]);
            const auto integer=air::unsignedColor(kind);
            if (raster.samples!=1 && air::unormWriteMask(kind)!=15) {
                logFail("msaa-narrow", slot, physical[slot]);
                reject(error, MTLLibraryErrorCompileFailure, @"Multisample R8 and RG8 are unavailable");
                return nil;
            }
            _blend.targets[i].mask &= air::unormWriteMask(kind);
            if (!emptyFs && (integer!=bool(integerTargets&(1u<<slot)) || (integer &&
                (_blend.targets[i].enabled || raster.samples!=1 || _blend.alphaOne || _blend.coverage)))) {
                logFail("unsigned-color", slot, physical[slot]);
                reject(error, MTLLibraryErrorCompileFailure, @"Incompatible unsigned color attachment");
                return nil;
            }
        }
        if (transformed) {
            geometry::Pipeline pipeline{};
            const auto fetch = _fs->primary->interpolated().framebufferMask;
            if (!geometry::link(*_vs->primary, *_fs->primary, layout, pipeline) ||
                (fetch && (_fs->primary->binary().sample_shading!=(raster.samples!=1) || (fetch & ~slots.mask)))) {
                logFail("stage-link", pipeline.targetCount, slots.count());
                NSMutableString *reason=[NSMutableString stringWithFormat:@"Cannot link %@ to %@, targets %u/%u",
                    v.name,f ? f.name : @"(none)",pipeline.targetCount,slots.count()];
                for (const auto &a:_vs->primary->interpolated().varyings)
                    [reason appendFormat:@" out(%s,%u)",a.key.c_str(),a.lanes];
                for (const auto &a:_fs->primary->interpolated().varyings)
                    [reason appendFormat:@" in(%s,%u)",a.key.c_str(),a.lanes];
                reject(error, MTLLibraryErrorCompileFailure, reason);
                return nil;
            }
            const bool dualBlend = _blend.dualSource();
            if ((dualBlend && (!pipeline.dualSource || slots.mask != 1)) ||
                (pipeline.dualSource && slots.mask != 1)) {
                logFail("dual-source-blend", unsigned(pipeline.dualSource), slots.mask);
                reject(error, MTLLibraryErrorCompileFailure,
                       @"Dual-source blending requires a single color attachment and dual-source fragment output");
                return nil;
            }
            unsigned written=0;
            for (unsigned i = 0; i < slots.count(); ++i) {
                const auto slot=slots.logical(i);
                const auto kind=colorKind(physical[slot]);
                const auto channels=(kind==Color::R32Float || kind==Color::R16Float || kind==Color::R16Unorm) ? 1u :
                                    (kind==Color::RG16Float || kind==Color::RG32Float || kind==Color::RG16Unorm || air::unsignedColor(kind)) ? 3u : 15u;
                const auto index=geometry::outputIndex(_fs->primary->binary(),slot);
                const auto mask=index==UINT32_MAX ? 0u : _fs->primary->binary().outputs[index].mask;
                if (mask==7 && !geometry::acceptsRGBExport(kind)) {
                    logFail("rgb-target", slot, unsigned(kind));
                    reject(error, MTLLibraryErrorCompileFailure, @"RGB shader output requires a compatible color attachment");
                    return nil;
                }
                _blend.targets[i].mask &= channels & mask;
                written+=index!=UINT32_MAX;
            }
            // Metal permits a multi-output function to be used with a subset
            // of its color slots. Keep the cached shader immutable. The draw
            // encodes only registers for the descriptor's bound logical slots.
            if (pipeline.targetCount && !written) {
                logFail("missing-color-output", pipeline.targetCount, slots.mask);
                reject(error, MTLLibraryErrorCompileFailure, @"Missing fragment color attachment");
                return nil;
            }
            _linkedPipeline = pipeline;
            _hasLinkedPipeline = true;
            _layout = layout;
            const auto &vertexConstants=_vs->primary->interpolated().immutableLookup;
            if (!vertexConstants.empty()) {
                _immutableVertexLookup=[_device newBufferWithBytes:vertexConstants.data() length:vertexConstants.size()
                                                           options:MTLResourceStorageModeShared];
                if (!_immutableVertexLookup) {
                    reject(error,MTLLibraryErrorInternal,@"Could not upload vertex lookup table");
                    return nil;
                }
            }
            const auto &constants=_fs->primary->interpolated().immutableLookup;
            if (!constants.empty()) {
                _immutableLookup=[_device newBufferWithBytes:constants.data() length:constants.size()
                                                    options:MTLResourceStorageModeShared];
                if (!_immutableLookup) {
                    logFail("immutable-lookup", 0, constants.size());
                    reject(error,MTLLibraryErrorInternal,@"Could not upload fragment lookup table");
                    return nil;
                }
            }
            for (unsigned i=0; i<layout.count; ++i)
                _dynamicStrides |= dynamic & (1u << layout.attributes[i].buffer);
#if defined(XMETAL_DRIVER_BUNDLE)
            // The control-specialized cache currently contains pixel-frequency programs only.
            if (f && !planarMask && !linkedUsed && !_fs->primary->binary().sample_shading && controlVariantsEnabled()) {
                _controls = std::make_shared<ControlVariants>(f, _vs, _fs, layout);
                _controls->startAnalysisAsync();
            }
#else
            if (f && !planarMask && !linkedUsed && !_fs->primary->binary().sample_shading && controlVariantsEnabled() && !_fs->controls.empty())
                _controls = std::make_shared<ControlVariants>(f, _vs, _fs, layout);
#endif
        } else if (_blend.dualSource() || !NativeDraw::supports(*_vs->primary, *_fs->primary)) {
            logFail("native-draw-link");
            reject(error, MTLLibraryErrorCompileFailure, @"Unsupported vertex and fragment linkage");
            return nil;
        }
        auto status = _vs->prepare(_device.session);
        if (!status) status = _fs->prepare(_device.session);
        if (status) {
            logFail("program-upload", 0, unsigned(status));
            reject(error, MTLLibraryErrorInternal,
                   [NSString stringWithFormat:@"Could not upload render program (0x%x)", unsigned(status)]);
            return nil;
        }
#if defined(XMETAL_CAPTURE_QUARTZCORE_FRAGMENTS) || defined(XMETAL_TRACE_QUARTZCORE_PRESETS)
        if (f && !points && !linkedUsed && !linkedVertex && emptyLinks(links) &&
            raster.samples==1 && _fs->directGraphics && f.variant && !f.variant->bindings.empty())
            profiles::captureQuartz([&] {
                return profiles::encode(*f.library.catalog,f.entryName.UTF8String,profiles::Op::Graphics,
                                        f.variant->bindings);
            });
#endif
    } catch (const std::bad_alloc &) {
        logFail("oom");
        reject(error, MTLLibraryErrorInternal, @"A840 shader allocation failed");
        return nil;
    }
    return self;
}
#include "System/MeshPipeline.inc"
- (const RenderFormats &)formats { return _formats; }
- (const geometry::Pipeline *)linkedPipeline { return _hasLinkedPipeline ? &_linkedPipeline : nullptr; }
- (NSUInteger)imageblockSampleLength { return _fs ? _fs->primary->interpolated().imageblockBytes : 0; }
- (NSUInteger)imageblockMemoryLengthForDimensions:(MTLSize)d
{
    const auto bytes=self.imageblockSampleLength;
    const auto samples=self.rasterSampleCount;
    if (!bytes || !samples || !d.width || !d.height || d.depth!=1 ||
        d.width > NSUIntegerMax / bytes / samples / d.height) return 0;
    return d.width * d.height * bytes * samples;
}
- (LiveProgram)controlVariant:(const CapturedData (&)[31])bytes
{
    return _controls ? _controls->select(bytes) : LiveProgram{};
}
#if !defined(XMETAL_DRIVER_BUNDLE)
+ (BOOL)controlVariantsEnabledForProcess:(const char *)execPath progName:(const char *)progName
{
    return isBackboarddProcess(execPath, progName);
}
+ (void)setControlVariantsTestOverride:(int)mode
{
    gControlVariantsTestOverride.store(mode, std::memory_order_relaxed);
}
- (BOOL)hasControlVariants
{
    return _controls != nullptr;
}
#endif
- (xMetalRenderPipelineState *)pointVariant
{
    if (_vs && _vs->primary->interpolated().pointSize) return self;
    if (!_points) return nil;
    auto &p=*_points;
    std::lock_guard<std::mutex> hold(p.lock);
    if (!p.pipeline) {
        const RasterTargets raster{_depthAttachmentPixelFormat,_stencilAttachmentPixelFormat,_rasterSampleCount};
        NSError *error=nil;
        p.pipeline=[[xMetalRenderPipelineState alloc] initWithVertex:p.vertex fragment:p.fragment
                vertexLinks:nil links:nil label:_label formats:_formats raster:raster blend:_blend
                layout:p.layout dynamic:p.dynamic simple:NO topology:MTLPrimitiveTopologyClassPoint error:&error];
#if defined(XMETAL_DRIVER_BUNDLE)
        static std::atomic<uint32_t> reports{0};
        if (reports.fetch_add(1,std::memory_order_relaxed)<8)
            os_log(OS_LOG_DEFAULT,"xMetal point variant vs=%{public}@ fs=%{public}@ ready=%{public}d coord=%{public}d",
                   p.vertex.entryName,p.fragment.entryName ?: @"(empty)",!!p.pipeline,
                   int(p.pipeline && p.pipeline.fragment->interpolated().pointCoord));
#endif
    }
    return p.pipeline;
}
- (NSUInteger)allocatedSize
{
    NSUInteger pointBytes=0;
    if (_points) {
        std::lock_guard<std::mutex> hold(_points->lock);
        pointBytes=[_points->pipeline allocatedSize];
    }
    return pointBytes + _vs->allocatedSize() + _fs->allocatedSize() + _immutableLookup.allocatedSize +
           _immutableVertexLookup.allocatedSize +
           (_mesh ? _mesh->allocatedSize()+_meshPayload.allocatedSize : 0) +
           (_controls ? _controls->allocatedSize() : 0);
}
#if defined(XMETAL_DRIVER_BUNDLE)
#include "System/RenderQueries.inc"
#endif
- (BOOL)pinPrograms:(BorrowedResources::Programs &)programs
{
    if (!_vs || !_fs) return NO;
    programs.push_back(_vs);
    programs.push_back(_fs);
    if (_mesh) programs.push_back(_mesh);
    return YES;
}
- (const geometry::VertexLayout *)geometry { return !_mesh && _vs->primary->interpolated().enabled() ? &_layout : nullptr; }
- (uint32_t)dynamicStrides { return _dynamicStrides; }
- (const air::Shader *)vertex { return _vs->primary.get(); }
- (const air::Shader *)fragment { return _fs->primary.get(); }
- (gpu::BlendState)blend { return _blend; }
@end

namespace {
struct FragmentResources {
    xMetalTexture *source = nil;
    xMetalBuffer *buffer = nil;
    NSUInteger offset = 0;
    air::FragmentLevel value{};
    RenderToken scope{};
    std::optional<xmetal::a8xx::Rect> scissor{};
    gpu::DepthStencil tests{};
    RasterState raster{};
    gpu::BlendState blend{};
    xMetalBuffer *meshGrid=nil;
    NSUInteger gridOffset=0;
    xMetalBuffer *payload=nil;
    uint32_t meshGroups=0;
    bool inPassBarrier=false;
    QueryToken query{};
};
}

@interface xMetalDraw : NSObject <xMetalRecordedWork>
- (instancetype)initWithState:(xMetalRenderPipelineState *)state texture:(xMetalTexture *)texture
                     vertices:(xMetalBuffer *)vertices offset:(NSUInteger)offset first:(uint32_t)first strip:(BOOL)strip
                    resources:(const FragmentResources &)resources;
@end

@implementation xMetalDraw {
    xMetalRenderPipelineState *_state;
    xMetalTexture *_target;
    xMetalBuffer *_vertices;
    NSUInteger _offset;
    uint32_t _first;
    BOOL _strip;
    FragmentResources _inputs;
}
- (instancetype)initWithState:(xMetalRenderPipelineState *)state texture:(xMetalTexture *)texture
                     vertices:(xMetalBuffer *)vertices offset:(NSUInteger)offset first:(uint32_t)first strip:(BOOL)strip
                    resources:(const FragmentResources &)resources
{
    if ((self = [super init])) {
        _state = state;
        _target = texture;
        _vertices = vertices;
        _offset = offset;
        _first = first;
        _strip = strip;
        _inputs = resources;
    }
    return self;
}
- (xMetalResolveWork)borrowResources:(BorrowedResources &)bindings
{
    const auto target = bindings.bind(_target), source = bindings.bind(_inputs.source);
    auto generated=_state.meshExport ? _vertices : nil;
    const auto vertices=bindings.bind(generated ? nil : _vertices), constants=bindings.bind(_inputs.buffer);
    const auto grid=bindings.bind(_inputs.meshGrid);
    const auto gridOffset=_inputs.gridOffset;
    auto payload=_inputs.payload;
    auto meshGroups=_inputs.meshGroups;
    const auto state = bindings.pipeline(_state);
    const auto offset = _offset, constantOffset = _inputs.offset;
    const auto first = _first;
    const auto strip = _strip;
    const auto level = _inputs.value;
    const auto scope = _inputs.scope;
    const auto clip = _inputs.scissor;
    const auto tests = _inputs.tests;
    const auto raster = _inputs.raster;
    const auto blend = _inputs.blend;
    const auto inPassBarrier = _inputs.inPassBarrier;
    const auto query = _inputs.query;
    return ^id<xMetalRecordedWork>(NSArray *objects) {
        const FragmentResources inputs{source(objects),constants(objects),constantOffset,level,scope,clip,tests,raster,blend,
                                       grid(objects),gridOffset,payload,meshGroups,inPassBarrier,query};
        return [[xMetalDraw alloc] initWithState:state(objects) texture:target(objects) vertices:generated ?: vertices(objects)
                                           offset:offset first:first strip:strip resources:inputs];
    };
}
- (NativeDraw::Pass)drawPass
{
    const Buffer *color = (_inputs.scope && _inputs.scope->colorBackings[0])
        ? _inputs.scope->colorBackings[0] : _target.backing;
    const uint32_t pitch = (_inputs.scope && _inputs.scope->colorRows[0])
        ? _inputs.scope->colorRows[0] : uint32_t(_target.bytesPerRow);
    const uint32_t width = _inputs.scope ? _inputs.scope->pass.size.width : uint32_t(_target.width);
    const uint32_t height = _inputs.scope ? _inputs.scope->pass.size.height : uint32_t(_target.height);
    NativeDraw::Pass pass{_vertices ? _vertices.backing : nullptr, _offset, _first, *color,
        width, height, pitch,
        colorKind(_target.pixelFormat), bool(_strip)};
    if (auto source = _inputs.source) {
        const auto &layout = _state.fragment->fragmentTexture();
        pass.fragment = {source.backing, _inputs.buffer ? _inputs.buffer.backing : nullptr,
            _inputs.offset, layout.textureIndex, layout.levelBufferIndex,
            uint32_t(source.width), uint32_t(source.height),
            wholeBufferTexture(source) ? 1u : shaderUsage(source.usage), source.bytesPerRow,
            sampledFormat(source.pixelFormat), _inputs.value, source.bufferOffset};
        pass.fragment.swizzle = sampledSwizzle(source.swizzle);
    }
    pass.scope = _inputs.scope;
    pass.scissor = _inputs.scissor;
    pass.tests = _inputs.tests;
    pass.raster = _inputs.raster;
    pass.blend = _inputs.blend;
    pass.inPassBarrier = _inputs.inPassBarrier;
    pass.query = _inputs.query;
    return pass;
}
- (IOReturn)appendToBatch:(Session::Batch &)batch
{
    auto pass=[self drawPass];
    if (auto *mesh=_state.meshExport) {
        auto total=_inputs.meshGroups;
        if (_inputs.meshGrid) {
            uint32_t groups[3]{};
            if (!batch.readBuildInput(_inputs.meshGrid.backing,_inputs.gridOffset,groups,sizeof(groups)) ||
                !groups[0] || groups[0]>total/_state.meshChildGroups || groups[1]!=1 || groups[2]!=1)
                return kIOReturnUnsupported;
            total=groups[0]*_state.meshChildGroups;
        }
        if (auto status=NativeCompute::append(batch,*mesh,*_inputs.payload.backing,0,*_vertices.backing,0,total))
            return status;
        batch.encoderBoundary();
        pass.triangleVertices=total*_state.meshVertices;
    }
    return NativeDraw::append(batch, *_state.vertex, *_state.fragment, pass);
}
@end

#include "xMetalTransformed.inc"

#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
@interface xMetalUbwcMirror : NSObject <xMetalRecordedWork>
- (instancetype)initWithSource:(xMetalTexture *)source companion:(xMetalBuffer *)companion;
@end
@implementation xMetalUbwcMirror {
    xMetalTexture *_source;
    xMetalBuffer *_companion;
}
- (instancetype)initWithSource:(xMetalTexture *)source companion:(xMetalBuffer *)companion
{
    if ((self = [super init])) {
        _source = source;
        _companion = companion;
    }
    return self;
}
- (xMetalResolveWork)borrowResources:(BorrowedResources &)bindings
{
    const auto source = bindings.bind(_source);
    const auto companion = bindings.bind(_companion);
    return ^id<xMetalRecordedWork>(NSArray *objects) {
        return [[xMetalUbwcMirror alloc] initWithSource:source(objects) companion:companion(objects)];
    };
}
- (IOReturn)appendToBatch:(Session::Batch &)batch
{
    using namespace xmetal::a8xx;
    const uint32_t width = uint32_t(_source.width), height = uint32_t(_source.height);
    const xmetal::a8xx::Rect full{0, 0, width, height};
    // Copy the stored codes even for sRGB. FDL selects WXYZ for linear BGRA
    // and WZYX for its non-mutable tiled target, matching DPU's RGBA unpack.
    const ImageSpec linear{Format::BGRA8Unorm, Placement::Linear, width, height,
                           Sampled, 1, uint32_t(_source.bytesPerRow), 0, 1, 0, 1};
    const ImageSpec compressed{Format::BGRA8Unorm, Placement::PreferCompressed, width, height,
                               xmetal::a8xx::Color, 1, 0, 0, 1, 0, 1};
    return NativeDraw::copyRegion(batch, *_source.backing, *_companion.backing,
                                  ImageRegion{linear, full}, ImageRegion{compressed, full});
}
@end
#endif

@interface xMetalClearOperation : NSObject <xMetalRecordedWork>
- (instancetype)initWithTarget:(xMetalTexture *)target secondary:(xMetalTexture *)secondary
                         scope:(const RenderToken &)scope;
@end
@implementation xMetalClearOperation {
    xMetalTexture *_target, *_secondary;
    RenderToken _scope;
}
- (instancetype)initWithTarget:(xMetalTexture *)target secondary:(xMetalTexture *)secondary
                         scope:(const RenderToken &)scope
{
    if ((self = [super init])) {
        _target = target;
        _secondary = secondary;
        _scope = scope;
    }
    return self;
}
- (xMetalResolveWork)borrowResources:(BorrowedResources &)bindings
{
    const auto target = bindings.bind(_target), secondary = bindings.bind(_secondary);
    const auto scope = _scope;
    return ^id<xMetalRecordedWork>(NSArray *objects) {
        return [[xMetalClearOperation alloc] initWithTarget:target(objects) secondary:secondary(objects) scope:scope];
    };
}
- (IOReturn)appendToBatch:(Session::Batch &)batch
{
    const Buffer *primary = (_scope && _scope->colorBackings[0]) ? _scope->colorBackings[0] : _target.backing;
    const Buffer *secondary = (_scope && _scope->colorBackings[1]) ? _scope->colorBackings[1]
        : (_secondary ? _secondary.backing : nullptr);
    return NativeDraw::clear(batch, _scope, *primary, secondary);
}
@end

// A selected slot with no draws resets to zero in Reset mode. Use an
// ordered GPU copy even for a private destination, preserving other slots.
@interface xMetalVisibilityReset : NSObject <xMetalRecordedWork>
- (instancetype)initWithZero:(xMetalBuffer *)zero result:(xMetalBuffer *)result offset:(NSUInteger)offset;
@end
@implementation xMetalVisibilityReset {
    xMetalBuffer *_zero, *_result;
    NSUInteger _offset;
}
- (instancetype)initWithZero:(xMetalBuffer *)zero result:(xMetalBuffer *)result offset:(NSUInteger)offset
{
    if ((self = [super init])) { _zero = zero; _result = result; _offset = offset; }
    return self;
}
- (xMetalResolveWork)borrowResources:(BorrowedResources &)bindings
{
    const auto result = bindings.bind(_result);
    const auto offset = _offset;
    auto zero = _zero;
    return ^id<xMetalRecordedWork>(NSArray *objects) {
        return [[xMetalVisibilityReset alloc] initWithZero:zero result:result(objects) offset:offset];
    };
}
- (IOReturn)appendToBatch:(Session::Batch &)batch
{
    Copy copy{_zero.backing,0,_result.backing,_offset,8};
    batch.encoderBoundary();
    return batch.blit(&copy,1);
}
@end

@interface xMetalRenderBarrier : NSObject <xMetalRecordedWork>
@end
@implementation xMetalRenderBarrier
- (xMetalResolveWork)borrowResources:(BorrowedResources &)bindings
{
    return ^id<xMetalRecordedWork>(NSArray *) { return [xMetalRenderBarrier new]; };
}
- (IOReturn)appendToBatch:(Session::Batch &)batch
{
    batch.encoderBoundary();
    return kIOReturnSuccess;
}
@end

namespace {
constexpr gpu::Format linearCopyFormat(gpu::Format format)
{
    switch (format) {
    case gpu::Format::BGRA8Unorm_sRGB: return gpu::Format::BGRA8Unorm;
    case gpu::Format::RGBA8Unorm_sRGB: return gpu::Format::RGBA8Unorm;
    case gpu::Format::R8Unorm_sRGB:
    case gpu::Format::R8Snorm:
    case gpu::Format::A8Unorm: return gpu::Format::R8Unorm;
    case gpu::Format::RG8Unorm_sRGB: return gpu::Format::RG8Unorm;
    default: return format;
    }
}
constexpr bool narrowSnapshot(MTLPixelFormat format)
{
    return format == MTLPixelFormatR8Unorm || format == MTLPixelFormatR8Snorm ||
           format == MTLPixelFormatA8Unorm ||
           format == MTLPixelFormatR8Unorm_sRGB || format == MTLPixelFormatRG8Unorm ||
           format == MTLPixelFormatRG8Unorm_sRGB;
}
bool snapshotImageSpec(xMetalTexture *t, gpu::Format format, gpu::ImageSpec &out)
{
    if (!t || !t.backing || t.sampleCount != 1) return false;
    if (t.mipRoot) {
        out = mipImage(t);
        out.format = format;
        out.usage = out.placement == gpu::Placement::Linear ? gpu::Sampled : gpu::Color;
        return true;
    }
    if (t.storageMode == MTLStorageModeShared) {
        if (t.textureType != MTLTextureType2D || t.bufferOffset || t.bufferBytesPerRow ||
            t.width > 16384 || t.height > 16384 || t.bytesPerRow > UINT32_MAX)
            return false;
        out = {format, gpu::Placement::Linear, uint32_t(t.width), uint32_t(t.height),
               gpu::Sampled, 1, uint32_t(t.bytesPerRow), 0, 1, 0, 1};
        return true;
    }
    gpu::ImageLayout layout{};
    if (!colorSurface(t, out, layout)) return false;
    out.format = format;
    out.usage = gpu::Color;
    return true;
}
}

@interface xMetalRenderSnapshot : NSObject <xMetalRecordedWork>
- (instancetype)initWithSource:(xMetalTexture *)source copy:(xMetalTexture *)copy;
- (instancetype)initWithSource:(xMetalTexture *)source copy:(xMetalTexture *)copy
                       srcBase:(uint32_t)srcBase dstBase:(uint32_t)dstBase levelCount:(uint32_t)levelCount;
@end
@implementation xMetalRenderSnapshot {
    xMetalTexture *_source, *_copy;
    uint32_t _srcBase, _dstBase, _levelCount;
}
- (instancetype)initWithSource:(xMetalTexture *)source copy:(xMetalTexture *)copy
{
    return [self initWithSource:source copy:copy srcBase:uint32_t(source.mipBase) dstBase:0
                     levelCount:uint32_t(source.mipmapLevelCount)];
}
- (instancetype)initWithSource:(xMetalTexture *)source copy:(xMetalTexture *)copy
                       srcBase:(uint32_t)srcBase dstBase:(uint32_t)dstBase levelCount:(uint32_t)levelCount
{
    if ((self = [super init])) {
        _source = source;
        _copy = copy;
        _srcBase = srcBase;
        _dstBase = dstBase;
        _levelCount = levelCount;
    }
    return self;
}
- (xMetalResolveWork)borrowResources:(BorrowedResources &)bindings
{
    const auto source = bindings.bind(_source), dest = bindings.bind(_copy);
    const auto srcBase = _srcBase, dstBase = _dstBase, levelCount = _levelCount;
    return ^id<xMetalRecordedWork>(NSArray *objects) {
        return [[xMetalRenderSnapshot alloc] initWithSource:source(objects) copy:dest(objects)
                                                    srcBase:srcBase dstBase:dstBase levelCount:levelCount];
    };
}
- (IOReturn)appendToBatch:(Session::Batch &)batch
{
    if (!_source || !_copy || !_source.backing || !_copy.backing || _source.backing == _copy.backing || !_levelCount)
        return kIOReturnBadArgument;
    const auto rawSrcFmt = colorImageFormat(_source.pixelFormat);
    const auto rawDstFmt = colorImageFormat(_copy.pixelFormat);
    if (rawSrcFmt == gpu::Format::Invalid || rawDstFmt == gpu::Format::Invalid) return kIOReturnBadArgument;
    const auto copyFmt = linearCopyFormat(rawSrcFmt);
    const bool linearShared = _levelCount == 1 && !_srcBase && !_dstBase && !_source.mipRoot && !_copy.mipRoot &&
        _source.storageMode == MTLStorageModeShared && _copy.storageMode == MTLStorageModeShared;
    if (copyFmt != linearCopyFormat(rawDstFmt) &&
        !(linearShared && [xMetalTexture format:_source.pixelFormat compatibleWith:_copy.pixelFormat
                                        storage:MTLStorageModeShared optimized:NO]))
        return kIOReturnBadArgument;
    if (linearShared) {
        if (!_source.width || !_source.height || _source.width != _copy.width || _source.height != _copy.height ||
            _source.bufferOffset || _copy.bufferOffset)
            return kIOReturnBadArgument;
        gpu::ImageSpec spec{copyFmt, gpu::Placement::Linear, uint32_t(_source.width), uint32_t(_source.height),
                            gpu::Sampled, 1, uint32_t(_source.bytesPerRow), 0, 1, 0, 1};
        gpu::ImageLayout layout{};
        if (!gpu::layoutImage(spec, layout) || !layout.bytesPerPixel) return kIOReturnBadArgument;
        const uint64_t rowBytes = uint64_t(_source.width) * layout.bytesPerPixel;
        const uint64_t sp = _source.bytesPerRow, dp = _copy.bytesPerRow;
        if (sp < rowBytes || dp < rowBytes) return kIOReturnBadArgument;
        if (sp == dp) {
            const uint64_t total = uint64_t(_source.height - 1) * sp + rowBytes;
            const Copy copy{_source.backing, 0, _copy.backing, 0, total};
            return batch.blit(&copy, 1);
        }
        std::vector<Copy> copies;
        try {
            copies.reserve(_source.height);
            for (NSUInteger y = 0; y < _source.height; ++y)
                copies.push_back({_source.backing, uint64_t(y) * sp, _copy.backing, uint64_t(y) * dp, rowBytes});
        } catch (const std::bad_alloc &) {
            return kIOReturnNoMemory;
        }
        return batch.blit(copies.data(), copies.size());
    }
    if (gpu::privateMipFormat(copyFmt)) {
        gpu::ImageSpec src{}, dst{};
        if (!snapshotImageSpec(_source, copyFmt, src) || !snapshotImageSpec(_copy, copyFmt, dst))
            return kIOReturnBadArgument;
        return NativeDraw::copyLevels(batch, *_source.backing, *_copy.backing, src, dst, _srcBase, _dstBase, _levelCount);
    }
    if (_levelCount != 1 || _srcBase || _dstBase || _source.mipRoot || _copy.mipRoot)
        return kIOReturnBadArgument;
    gpu::ImageSpec src{}, dst{};
    gpu::ImageLayout layout{};
    if (!colorSurface(_copy, dst, layout)) return kIOReturnBadArgument;
    if (_source.storageMode == MTLStorageModeShared) {
        if (_source.textureType != MTLTextureType2D || _source.sampleCount != 1 || _source.bufferOffset ||
            _source.bufferBytesPerRow || _source.width != _copy.width || _source.height != _copy.height ||
            _source.bytesPerRow > UINT32_MAX)
            return kIOReturnBadArgument;
        src = {copyFmt, gpu::Placement::Linear, uint32_t(_source.width), uint32_t(_source.height),
               gpu::Color, 1, uint32_t(_source.bytesPerRow), 0, 1, 0, 1};
    } else if (!colorSurface(_source, src, layout)) {
        return kIOReturnBadArgument;
    }
    return NativeDraw::copyImage(batch, *_source.backing, *_copy.backing, src, dst, {0, 0, src.width, src.height});
}
@end

@interface xMetalRenderCommandEncoder ()
- (instancetype)initWithBuffer:(xMetalCommandBuffer *)command pass:(xMetalRenderPassDescriptor *)pass
                         scope:(const std::shared_ptr<RenderScope> &)scope deferred:(bool)deferred child:(bool)child;
- (instancetype)initWithBuffer:(xMetalCommandBuffer *)command pass:(xMetalRenderPassDescriptor *)pass
                         scope:(const std::shared_ptr<RenderScope> &)scope deferred:(bool)deferred child:(bool)child
               imageblockPlanes:(bool)imageblockPlanes;
- (xMetalRenderCommandEncoder *)newParallelChild;
- (void)finishChildren:(NSArray<xMetalRenderCommandEncoder *> *)children;
@end
@interface xMetalParallelRenderCommandEncoder : NSObject <MTLParallelRenderCommandEncoder>
- (instancetype)initWithRoot:(xMetalRenderCommandEncoder *)root;
@end
@implementation xMetalCommandBuffer (NativeRender)
- (xMetalRenderCommandEncoder *)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)descriptor
                                                       colorTexture:(xMetalTexture *)texture
{
    return [self renderCommandEncoderWithDescriptor:descriptor colorTexture:texture secondaryTexture:nil];
}
- (xMetalRenderCommandEncoder *)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)descriptor
                                                       colorTexture:(xMetalTexture *)texture
                                                   secondaryTexture:(xMetalTexture *)secondary
{
    auto local = [xMetalRenderPassDescriptor new];
    if (!extractSDKPass(descriptor, texture, secondary, nil, local)) local = nil;
    return [self beginRenderPassLocal:local parallel:NO];
}
- (xMetalRenderCommandEncoder *)renderCommandEncoderWithDescriptor:(NSObject<NSCopying> *)pass
{
    return [self beginRenderPass:pass parallel:NO];
}
- (xMetalRenderCommandEncoder *)replayRenderPass:(MTLRenderPassDescriptor *)pass
{
    auto local = [xMetalRenderPassDescriptor new];
    if (!extractSDKPass(pass, nil, nil, self.device, local, true)) local = nil;
    return [self beginRenderPassLocal:local parallel:NO];
}
- (id<MTLParallelRenderCommandEncoder>)parallelRenderCommandEncoderWithDescriptor:(NSObject<NSCopying> *)pass
{
    auto root=[self beginRenderPass:pass parallel:YES];
    return root ? [[xMetalParallelRenderCommandEncoder alloc] initWithRoot:root] : nil;
}
#if defined(XMETAL_DRIVER_BUNDLE)
namespace {
void logRenderScopeFailure(const char *phase, xMetalRenderPassDescriptor *local, const RenderScopeDiag &diag)
{
    if (!local) return;
    const auto &colors = local.colors;
    const auto &c0 = colors[0];
    xMetalTexture *c0Tex = c0.texture;
    const bool failIsColor = diag.slot < colors.size();
    const auto failColor = failIsColor ? colors[diag.slot] : RenderColor{};
    xMetalTexture *failTex = failIsColor ? failColor.texture :
                             diag.slot == 8u ? local.depthTexture :
                             diag.slot == 9u ? local.stencilTexture : nil;
    auto resolve=object_getClass(failColor.resolve)==xMetalTexture.class ? failColor.resolve : nil;
    const auto depth = local.depthTexture;
    const auto stencil = local.stencilTexture;
    uint64_t key = 14695981039346656037ull;
    auto mix = [&](uint64_t v) { key = (key ^ v) * 1099511628211ull; };
    for (const char *p = phase ?: ""; *p; ++p) mix(uint8_t(*p));
    for (const char *p = diag.why ?: ""; *p; ++p) mix(uint8_t(*p));
    mix(diag.slot);
    mix(diag.mask);
    mix(diag.mode);
    mix(diag.needsTiles);
    mix(resolve.usage);
    mix(resolve.storageMode);
    mix(resolve.bytesPerRow);
    mix(diag.exactLinear);
    mix(c0Tex ? uint64_t(c0Tex.pixelFormat) : 0ull);
    mix(c0Tex ? uint64_t(c0Tex.storageMode) : 0ull);
    mix(failTex ? uint64_t(failTex.pixelFormat) : 0ull);
    mix(failTex ? uint64_t(failTex.storageMode) : 0ull);
    mix(depth ? uint64_t(depth.pixelFormat) : 0ull);
    mix(stencil ? uint64_t(stencil.pixelFormat) : 0ull);
    static std::mutex logLock;
    static std::vector<uint64_t> seen;
    {
        std::lock_guard<std::mutex> guard(logLock);
        if (seen.size() >= 24 || std::find(seen.begin(), seen.end(), key) != seen.end()) return;
        seen.push_back(key);
    }
    const unsigned failLoad = failIsColor ? unsigned(failColor.load) :
                              diag.slot == 8u ? unsigned(local.depthLoadAction) :
                              diag.slot == 9u ? unsigned(local.stencilLoadAction) : 0u;
    const unsigned failStore = failIsColor ? unsigned(failColor.store) :
                               diag.slot == 8u ? unsigned(local.depthStoreAction) :
                               diag.slot == 9u ? unsigned(local.stencilStoreAction) : 0u;
    os_log_error(OS_LOG_DEFAULT,
        "xMetal render scope rejected phase=%{public}s why=%{public}s slot=%{public}u mask=%{public}x "
        "c0=%{public}lu:%{public}lux%{public}lu/s%{public}lu/u%{public}lx/n%{public}lu/l%{public}u/st%{public}u/io%{public}d/m%{public}lu "
        "fail=%{public}lu:%{public}lux%{public}lu/s%{public}lu/u%{public}lx/n%{public}lu/l%{public}u/st%{public}u "
        "resolve=%{public}lu:%{public}lux%{public}lu/s%{public}lu/u%{public}lx/r%{public}lu/io%{public}d "
        "d=%{public}lu/%{public}lu/%{public}u/%{public}u st=%{public}lu/%{public}lu/%{public}u/%{public}u "
        "mode=%{public}u tiles=%{public}u ex=%{public}u ext=%{public}ux%{public}u d0=%{public}u d1=%{public}u",
        phase ?: "?", diag.why ?: "unknown", diag.slot, diag.mask,
        (unsigned long)(c0Tex ? c0Tex.pixelFormat : MTLPixelFormatInvalid),
        (unsigned long)(c0Tex ? c0Tex.width : 0), (unsigned long)(c0Tex ? c0Tex.height : 0),
        (unsigned long)(c0Tex ? c0Tex.storageMode : 0), (unsigned long)(c0Tex ? c0Tex.usage : 0),
        (unsigned long)(c0Tex ? c0Tex.sampleCount : 0), unsigned(c0.load), unsigned(c0.store),
        c0Tex ? c0Tex.isIOSurfaceBacked : 0, (unsigned long)(c0Tex ? c0Tex.mipmapLevelCount : 0),
        (unsigned long)(failTex ? failTex.pixelFormat : MTLPixelFormatInvalid),
        (unsigned long)(failTex ? failTex.width : 0), (unsigned long)(failTex ? failTex.height : 0),
        (unsigned long)(failTex ? failTex.storageMode : 0), (unsigned long)(failTex ? failTex.usage : 0),
        (unsigned long)(failTex ? failTex.sampleCount : 0), failLoad, failStore,
        resolve.pixelFormat,resolve.width,resolve.height,resolve.storageMode,resolve.usage,resolve.bytesPerRow,
        int(resolve.isIOSurfaceBacked),
        (unsigned long)(depth ? depth.pixelFormat : MTLPixelFormatInvalid),
        (unsigned long)(depth ? depth.storageMode : 0), unsigned(local.depthLoadAction), unsigned(local.depthStoreAction),
        (unsigned long)(stencil ? stencil.pixelFormat : MTLPixelFormatInvalid),
        (unsigned long)(stencil ? stencil.storageMode : 0), unsigned(local.stencilLoadAction), unsigned(local.stencilStoreAction),
        diag.mode, unsigned(diag.needsTiles), unsigned(diag.exactLinear),
        diag.extent.width, diag.extent.height, diag.detail0, diag.detail1);
}
}
#endif
- (xMetalRenderCommandEncoder *)beginRenderPass:(NSObject<NSCopying> *)pass parallel:(BOOL)parallel
{
    xMetalRenderPassDescriptor *local = nil;
    if (object_getClass(pass) == xMetalRenderPassDescriptor.class) {
        local = snapshot(pass, [xMetalRenderPassDescriptor new]);
    } else if (pass && object_getClass(pass) == sdkPassMeta().passClass) {
        auto *p = (MTLRenderPassDescriptor *)pass;
        if (!(parallel && (p.tileWidth || p.tileHeight))) {
            auto candidate = [xMetalRenderPassDescriptor new];
            if (extractSDKPass(p, nil, nil, self.device, candidate)) local = candidate;
        }
    }
    return [self beginRenderPassLocal:local parallel:parallel];
}
- (xMetalRenderCommandEncoder *)beginRenderPassLocal:(xMetalRenderPassDescriptor *)local parallel:(BOOL)parallel
{
    bool hasImageblockPlanes = false;
    if (local.imageblockSampleLength) {
        auto target=local.colorTexture;
        const auto samples = target ? target.sampleCount : 0;
        bool ok = !parallel && target && !local.supportColorAttachmentMapping &&
                  explicitFragmentBlock(local.imageblockSampleLength, local.tileSide, local.tileSide, samples);
        for (unsigned i=1;i<local.colors.size();++i)
            ok=ok && !local.colors[i].texture && !local.colors[i].resolve;
        if (ok && samples == 1 && !local.resolveTexture) {
            ok = addFragmentBlockPlanes(local, self.device);
            hasImageblockPlanes = ok;
        }
        if (!ok) local=nil;
    }
    if (auto buffer = local.visibilityBuffer) {
        if (object_getClass(buffer) != xMetalBuffer.class || buffer.device != self.device ||
            buffer.length < 8 || !buffer.backing || local.tileSide) local = nil;
    }
    bool deferred=false;
    CachedPassPlan cachedPlan{};
#if defined(XMETAL_DRIVER_BUNDLE)
    RenderScopeDiag diag{};
    auto scope=renderScope(local,self.device,&deferred,&diag,&cachedPlan);
#else
    auto scope=renderScope(local,self.device,&deferred,nullptr,&cachedPlan);
#endif
    if (scope && cachedPlan.hasCachedPlan) {
        scope->hasCachedPlan = true;
        scope->cachedPlan = cachedPlan.plan;
    }
    if (!scope) {
#if defined(XMETAL_DRIVER_BUNDLE)
        logRenderScopeFailure("begin", local, diag);
#endif
        xmetal::videotrace::note(xmetal::videotrace::PassRejected);
        [self beginNativeEncoding];
        [self recordEncodeError:kIOReturnBadArgument source:"render-pass"];
        [self endNativeEncoding];
        return nil;
    }
    auto encoder = [[xMetalRenderCommandEncoder alloc] initWithBuffer:self pass:local scope:scope deferred:deferred
                                                                child:false imageblockPlanes:hasImageblockPlanes];
    if (encoder) {
        xmetal::videotrace::note(xmetal::videotrace::EncoderReady);
        for (unsigned i=0;i<scope->colors.count();++i) {
            const auto &c=local.colors[scope->colors.logical(i)];
            if (i>=2) [self trackRenderAttachment:c.texture];
            if (scope->attachments[PassAttachments::resolve(i)]) [self trackRenderAttachment:c.resolve];
        }
        if (local.visibilityBuffer) [self trackEncoderResource:local.visibilityBuffer];
        [self trackRenderAttachment:local.depthTexture];
        if (local.stencilTexture != local.depthTexture) [self trackRenderAttachment:local.stencilTexture];
    }
    return encoder;
}
@end
namespace {
struct MeshBindings : StageSamples {
    StageBindings inputs;
};
struct ObjectBindings : MeshBindings {
    NSUInteger memory[31]{}, total=0;
};
struct FeedbackView {
    std::array<gpu::Swizzle, 4> swizzle = gpu::identitySwizzle;
    xMetalTexture *view = nil;
};
struct FeedbackSlot {
    uint8_t targetIndex = 0;
    uint8_t mipBase = 0, mipCount = 0;
    MTLPixelFormat format = MTLPixelFormatInvalid;
    xMetalTexture *copy = nil;
    std::vector<FeedbackView> views;
    bool overlapsTarget = false;
    bool valid = false;
    bool initialized = false;
};
template<class T>
T *stage(std::unique_ptr<T> &slot, xMetalCommandBuffer *owner)
{
    if (!slot) {
        slot.reset(new (std::nothrow) T{});
        if (!slot) [owner recordEncoderError:kIOReturnNoMemory];
    }
    return slot.get();
}
}

@implementation xMetalRenderCommandEncoder {
    std::shared_ptr<RenderScope> _scope;
    xMetalRenderPassDescriptor *_pass;
    bool _deferred;
    bool _hasDraw;
    bool _barrierPending;
    bool _inPassBarrierPending;
    std::shared_ptr<VisibilityQuery> _visibility;
    std::vector<QueryToken> _visibilityQueries;
    NSMutableArray<xMetalIndirectWork *> *_indirectOnly;
    NSMutableArray<id<xMetalRecordedWork>> *_childWork;
    std::atomic<bool> _childEnded;
    RasterState _raster;
    std::array<float,4> _blendColor;
    NSMutableArray<NSString *> *_debugGroups;
    NSString *_signpost;
    std::optional<xmetal::a8xx::Rect> _scissor;
    xMetalCommandBuffer *_owner;
    xMetalRenderPipelineState *_state;
    xMetalTileCommandEncoder *_tiles;
    xMetalDepthStencilState *_depthStencil;
    float _minBound,_maxBound;
    MTLLogicalToPhysicalColorAttachmentMap *_colorMap;
    uint8_t _frontReference, _backReference;
    RenderTextures _targets;
    xMetalTexture *_feedbackCopy;
    std::vector<FeedbackView> _feedbackCopyViews;
    std::vector<FeedbackSlot> _feedbackSlots;
    bool _depthWritten, _stencilWritten;
    uint8_t _memorylessColorMask;
    bool _memorylessDepth, _memorylessStencil;
    bool _hasImageblockPlanes;
    RenderTextures _colorSpill;
    xMetalTexture *_depthSpill, *_stencilSpill;
    RenderFormats _formats;
    StageBindings _vs, _fs;
    std::unique_ptr<StageSamples> _vertexSamples;
    xMetalBuffer *_triangleFactors;
    NSUInteger _triangleOffset;
    NSMutableOrderedSet *_stageResidents[2];
    std::unique_ptr<ObjectBindings> _object;
    std::unique_ptr<MeshBindings> _mesh;
    VertexStrides _strides;
    SamplerClamps _clamps;
    xMetalTexture *_fragmentTextures[32];
    uint32_t _fragmentTextureMask;
    uint32_t _rejectedFragmentTextures;
    xMetalSamplerState *_samplers[16];
    uint16_t _samplerMask;
    bool _directEncoder;
    CachedFragTexture _cachedFragTextures[32];
    CachedFragSampler _cachedSamplers[16];
    void **_inlineArenaSlot;
    void *_localInlineArena;
    air::FragmentLevel _levels[31];
}
- (void)dealloc
{
    if (_localInlineArena) {
        destroyInlineArena(_localInlineArena);
        _localInlineArena = nullptr;
    }
}
- (void)resetRenderViewport
{
    _raster={};
    _scissor.reset();
    const auto extent=_pass.targetExtent;
    if (extent.width) {
        _scissor=gpu::Rect{0,0,extent.width,extent.height};
        _raster.width=float(extent.width);
        _raster.height=float(extent.height);
    }
}
- (instancetype)initWithBuffer:(xMetalCommandBuffer *)command pass:(xMetalRenderPassDescriptor *)pass
                         scope:(const std::shared_ptr<RenderScope> &)scope deferred:(bool)deferred child:(bool)child
{
    return [self initWithBuffer:command pass:pass scope:scope deferred:deferred child:child imageblockPlanes:false];
}
- (instancetype)initWithBuffer:(xMetalCommandBuffer *)command pass:(xMetalRenderPassDescriptor *)pass
                         scope:(const std::shared_ptr<RenderScope> &)scope deferred:(bool)deferred child:(bool)child
              imageblockPlanes:(bool)imageblockPlanes
{
    if ((self = [super init])) {
        _scope = scope;
        _pass = pass;
        _deferred = deferred;
        _hasImageblockPlanes = imageblockPlanes;
        _maxBound=1;
        [self resetRenderViewport];
        if (child) {
            _childWork=[NSMutableArray array];
            _childEnded=false;
        } else [command beginNativeEncoding];
        _owner = command;
        _device = command.device;
        _directEncoder = true;
        _inlineArenaSlot = (!child && object_getClass(command) == xMetalCommandBuffer.class &&
                            command.retainedReferences)
                               ? [command inlineArenaSlotWithDestroy:destroyInlineArena]
                               : &_localInlineArena;
        for (unsigned i=0;i<scope->colors.count();++i) {
            const auto slot=scope->colors.logical(i);
            _targets[i]=pass.colors[slot].texture;
            if (!pass.imageblockSampleLength || !slot) _formats[slot]=_targets[i].pixelFormat;
            if (_targets[i].storageMode == MTLStorageModeMemoryless) _memorylessColorMask |= uint8_t(1u << slot);
        }
        _memorylessDepth = pass.depthTexture && pass.depthTexture.storageMode == MTLStorageModeMemoryless;
        _memorylessStencil = pass.stencilTexture && pass.stencilTexture.storageMode == MTLStorageModeMemoryless;
    }
    return self;
}
- (void)checkActive
{
    if (!_owner) [NSException raise:NSInternalInconsistencyException format:@"Render encoder already ended"];
}
- (xMetalRenderCommandEncoder *)newParallelChild
{
    [self checkActive];
    return [[xMetalRenderCommandEncoder alloc] initWithBuffer:_owner pass:[_pass copy] scope:_scope
                                                    deferred:false child:true];
}
- (void)finishChildren:(NSArray<xMetalRenderCommandEncoder *> *)children
{
    [self checkActive];
    for (xMetalRenderCommandEncoder *child in children)
        if (!child->_childEnded.load())
            [NSException raise:NSInternalInconsistencyException format:@"Parallel render encoder still active"];
    for (xMetalRenderCommandEncoder *child in children) {
        for (id<xMetalRecordedWork> draw in child->_childWork) {
            [_owner recordWork:draw error:kIOReturnSuccess];
            _hasDraw=true;
        }
        child->_childWork=nil;
    }
    [self endEncoding];
}
- (void)appendDraw:(id<xMetalRecordedWork>)work
{
    if (!work) [_owner recordEncoderError:kIOReturnNoMemory];
    else if (!_childWork) [_owner recordWork:work error:kIOReturnSuccess];
    else if (_childWork.count>=xmetal::maxCommandOperations) [_owner recordEncoderError:kIOReturnNoSpace];
    else [_childWork addObject:work];
}
#include "System/RenderCommands.inc"
- (xMetalTexture *)snapshotTargetAfterDraw:(BOOL)prior swizzle:(MTLTextureSwizzleChannels)swizzle
{
    auto target = _targets[0];
    if (_childWork || _indirectOnly || _tiles || _scope->pass.count != 1 || target.mipRoot ||
        target.sampleCount != 1 || !gpu::privateMipFormat(colorImageFormat(target.pixelFormat)) ||
        !fragmentInput(_device,target) || (!prior && _scope->pass.attachments[0].load == gpu::LoadOp::DontCare))
        return nil;
    if (!_feedbackCopy) {
        auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:target.pixelFormat
            width:target.width height:target.height mipmapped:NO];
        d.storageMode = MTLStorageModePrivate;
        d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        _feedbackCopy = [_device newTextureWithDescriptor:d];
        if (!_feedbackCopy) { [_owner recordEncodeError:kIOReturnNoMemory source:"feedback-alloc"]; return nil; }
        [_owner keepInternalResource:_feedbackCopy];
    }
    xMetalTexture *sampled = _feedbackCopy;
    const auto swiz = sampledSwizzle(swizzle);
    if (swiz != gpu::identitySwizzle) {
        sampled = nil;
        for (const auto &v : _feedbackCopyViews) {
            if (v.swizzle == swiz) { sampled = v.view; break; }
        }
        if (!sampled) {
            sampled = [_feedbackCopy newTextureViewWithPixelFormat:target.pixelFormat
                                                       textureType:MTLTextureType2D
                                                            levels:NSMakeRange(0, 1)
                                                            slices:NSMakeRange(0, 1)
                                                           swizzle:swizzle];
            if (!sampled) { [_owner recordEncodeError:kIOReturnUnsupported source:"feedback-swizzle"]; return nil; }
            [_owner keepInternalResource:sampled];
            try { _feedbackCopyViews.push_back({swiz, sampled}); }
            catch (const std::bad_alloc &) { [_owner recordEncodeError:kIOReturnNoMemory source:"feedback-oom"]; return nil; }
        }
    }
    if (!prior && _scope->pass.attachments[0].load == gpu::LoadOp::Clear) {
        auto clear = [[xMetalClearOperation alloc] initWithTarget:target secondary:nil scope:_scope];
        [self appendDraw:clear];
        prior = YES;
    }
    if (prior && ![self resumeAfterBarrier]) return nil;
    [self appendDraw:[[xMetalRenderSnapshot alloc] initWithSource:target copy:_feedbackCopy]];
    [self appendDraw:[xMetalRenderBarrier new]];
    return sampled;
}
- (BOOL)prepareFeedbackSnapshotsForInputs:(TransformInputs &)inputs prior:(BOOL)prior
{
    const unsigned targetCount = _scope->colors.count();
    if (!targetCount) return YES;
    std::array<size_t, Transformed::maxSamples> slotIndex{};
    slotIndex.fill(SIZE_MAX);
    std::array<xMetalTexture *, Transformed::maxSamples> sources{};
    std::array<xMetalTexture *, Transformed::maxSamples> sampledViews{};
    bool hasAlias = false;
    uint32_t needOverlapMask = 0;
    bool anySnapshotNeeded = false;
    for (unsigned i = 0; i < Transformed::maxSamples; ++i) {
        auto src = inputs.textures[i];
        if (!src || !src.backing) continue;
        unsigned t = targetCount;
        for (unsigned k = 0; k < targetCount; ++k) {
            if (_targets[k] && _targets[k].backing == src.backing) {
                t = k;
                break;
            }
        }
        if (t == targetCount) continue;
        auto target = _targets[t];
        if (_childWork || _indirectOnly || _tiles ||
            target.sampleCount != 1 || target.storageMode == MTLStorageModeMemoryless)
            return NO;
        hasAlias = true;
        const uint8_t mipBase = uint8_t(src.mipBase);
        const uint8_t mipCount = uint8_t(src.mipmapLevelCount);
        const MTLPixelFormat format = src.pixelFormat;
        const bool overlaps = !target.mipRoot ||
            (target.mipBase >= src.mipBase && target.mipBase < src.mipBase + src.mipmapLevelCount);
        if (overlaps && !prior && _scope->pass.attachments[t].load == gpu::LoadOp::DontCare && !target.mipRoot)
            return NO;
        size_t idx = SIZE_MAX;
        for (size_t j = 0; j < _feedbackSlots.size(); ++j) {
            const auto &s = _feedbackSlots[j];
            if (s.targetIndex == t && s.mipBase == mipBase && s.mipCount == mipCount && s.format == format) {
                idx = j;
                break;
            }
        }
        if (idx == SIZE_MAX) {
            auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                width:src.width height:src.height mipmapped:(mipCount > 1)];
            d.mipmapLevelCount = mipCount;
            const bool crossKindShared = target.storageMode == MTLStorageModeShared && !target.mipRoot &&
                linearCopyFormat(colorImageFormat(target.pixelFormat)) != linearCopyFormat(colorImageFormat(format));
            if ((narrowSnapshot(format) && mipCount == 1) ||
                format == MTLPixelFormatBGR10A2Unorm || format == MTLPixelFormatRGB10A2Unorm ||
                crossKindShared) {
                d.storageMode = MTLStorageModeShared;
                d.usage = MTLTextureUsageShaderRead;
                d.allowGPUOptimizedContents = NO;
            } else {
                d.storageMode = MTLStorageModePrivate;
                d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
                d.allowGPUOptimizedContents = (mipCount > 1 && src.mipRoot)
                                                  ? src.mipRoot.allowGPUOptimizedContents : YES;
            }
            auto copy = [_device newTextureWithDescriptor:d];
            if (!copy) {
                [_owner recordEncodeError:kIOReturnNoMemory source:"feedback-alloc"];
                return NO;
            }
            [_owner keepInternalResource:copy];
            try {
                idx = _feedbackSlots.size();
                _feedbackSlots.push_back({uint8_t(t), mipBase, mipCount, format, copy, {}, overlaps, false, false});
            } catch (const std::bad_alloc &) {
                [_owner recordEncodeError:kIOReturnNoMemory source:"feedback-oom"];
                return NO;
            }
        }
        auto &slot = _feedbackSlots[idx];
        xMetalTexture *view = slot.copy;
        const auto swiz = sampledSwizzle(src.swizzle);
        if (swiz != gpu::identitySwizzle) {
            view = nil;
            for (const auto &v : slot.views) {
                if (v.swizzle == swiz) { view = v.view; break; }
            }
            if (!view) {
                view = [slot.copy newTextureViewWithPixelFormat:format
                                                    textureType:MTLTextureType2D
                                                         levels:NSMakeRange(0, mipCount)
                                                         slices:NSMakeRange(0, 1)
                                                        swizzle:src.swizzle];
                if (!view) {
                    [_owner recordEncodeError:kIOReturnUnsupported source:"feedback-swizzle"];
                    return NO;
                }
                [_owner keepInternalResource:view];
                try {
                    slot.views.push_back({swiz, view});
                } catch (const std::bad_alloc &) {
                    [_owner recordEncodeError:kIOReturnNoMemory source:"feedback-oom"];
                    return NO;
                }
            }
        }
        slotIndex[i] = idx;
        sources[i] = src;
        sampledViews[i] = view;
        if (!slot.valid) {
            anySnapshotNeeded = true;
            if (slot.overlapsTarget) needOverlapMask |= 1u << t;
        }
    }
    if (!hasAlias) return YES;
    if (anySnapshotNeeded) {
        if (prior) {
            if (![self resumeAfterBarrier]) return NO;
        } else {
            uint32_t clearMask = 0;
            for (unsigned t = 0; t < targetCount; ++t) {
                if ((needOverlapMask & (1u << t)) &&
                    _scope->pass.attachments[t].load == gpu::LoadOp::Clear)
                    clearMask |= 1u << t;
            }
            if (clearMask) {
                if (_scope->pass.count == 1) {
                    auto clear = [[xMetalClearOperation alloc] initWithTarget:_targets[0] secondary:nil scope:_scope];
                    [self appendDraw:clear];
                    if (![self resumeAfterBarrier]) return NO;
                } else {
                    xMetalRenderPassDescriptor *tail = [_pass copy];
                    if (!tail) return NO;
                    std::array<std::shared_ptr<RenderScope>, gpu::maxColorTargets> clearScopes{};
                    for (unsigned t = 0; t < targetCount; ++t) {
                        if (!(clearMask & (1u << t))) continue;
                        const unsigned cSlot = _scope->colors.logical(t);
                        const auto c = _pass.colors[cSlot];
                        auto clearPass = [xMetalRenderPassDescriptor new];
                        [clearPass setColorTexture:c.texture resolveTexture:nil loadAction:MTLLoadActionClear
                                       storeAction:MTLStoreActionStore clearColor:c.clear atIndex:cSlot];
                        clearPass.executionMode = _pass.executionMode;
                        clearPass.renderArea = _pass.renderArea;
                        clearPass.targetExtent = _pass.targetExtent;
                        clearScopes[t] = renderScope(clearPass, _device);
                        if (!clearScopes[t]) return NO;
                        [tail setColorTexture:c.texture resolveTexture:c.resolve loadAction:MTLLoadActionLoad
                                  storeAction:c.store clearColor:c.clear atIndex:cSlot];
                    }
                    bool tailDeferred = false;
                    auto tailScope = renderScope(tail, _device, &tailDeferred);
                    if (!tailScope) return NO;
                    for (unsigned t = 0; t < targetCount; ++t) {
                        if (!(clearMask & (1u << t))) continue;
                        auto clear = [[xMetalClearOperation alloc] initWithTarget:_targets[t] secondary:nil
                                                                            scope:clearScopes[t]];
                        [self appendDraw:clear];
                        [self appendDraw:[xMetalRenderBarrier new]];
                    }
                    _pass = tail;
                    _scope = std::move(tailScope);
                    _deferred = tailDeferred;
                }
            }
        }
        bool emitted = false;
        for (unsigned i = 0; i < Transformed::maxSamples; ++i) {
            const size_t idx = slotIndex[i];
            if (idx == SIZE_MAX) continue;
            auto &slot = _feedbackSlots[idx];
            if (slot.valid) continue;
            auto target = _targets[slot.targetIndex];
            const bool incremental = slot.initialized && slot.overlapsTarget && slot.mipCount > 1;
            const uint32_t srcBase = incremental ? uint32_t(target.mipBase) : uint32_t(slot.mipBase);
            const uint32_t dstBase = incremental ? uint32_t(target.mipBase - slot.mipBase) : 0u;
            const uint32_t count = incremental ? 1u : uint32_t(slot.mipCount);
            xMetalTexture *snapSource = sources[i].mipRoot ? sources[i] : target;
            auto snap = [[xMetalRenderSnapshot alloc] initWithSource:snapSource copy:slot.copy
                                                             srcBase:srcBase dstBase:dstBase levelCount:count];
            [self appendDraw:snap];
            slot.valid = true;
            slot.initialized = true;
            emitted = true;
        }
        if (emitted) [self appendDraw:[xMetalRenderBarrier new]];
    }
    for (unsigned i = 0; i < Transformed::maxSamples; ++i)
        if (slotIndex[i] != SIZE_MAX) inputs.textures[i] = sampledViews[i];
    return YES;
}
#include "System/MeshBindings.inc"
#include "System/TableBindings.inc"
#include "System/IndirectRender.inc"
#include "System/Compositor.inc"
- (void)setScissorRect:(MTLScissorRect)rect
{
    [self checkActive];
    const auto extent = _pass.targetExtent;
    const auto size = extent.width ? extent : _scope->pass.size;
    if (rect.x > size.width || rect.width > size.width - rect.x ||
        rect.y > size.height || rect.height > size.height - rect.y) {
        [_owner recordEncodeError:kIOReturnBadArgument source:"scissor"];
        return;
    }
    _scissor = xmetal::a8xx::Rect{uint32_t(rect.x), uint32_t(rect.y), uint32_t(rect.width), uint32_t(rect.height)};
}
- (BOOL)prepareMultisampleImageblock
{
    // Ordinary shaders can use a reservation without adding render targets.
    // Once rasterization starts, the pass layout and its GMEM offsets are fixed.
    if (_hasDraw || _childWork || !_pass.imageblockSampleLength || _pass.colorTexture.sampleCount == 1)
        return NO;
    xMetalRenderPassDescriptor *pass = [_pass copy];
    if (!addFragmentBlockPlanes(pass, _device)) return NO;
    bool deferred = false;
    CachedPassPlan cachedPlan{};
    auto scope = renderScope(pass, _device, &deferred, nullptr, &cachedPlan);
    if (!scope) return NO;
    scope->hasCachedPlan = cachedPlan.hasCachedPlan;
    scope->cachedPlan = cachedPlan.plan;
    _pass = pass;
    _scope = std::move(scope);
    _deferred = deferred;
    _hasImageblockPlanes = true;
    for (unsigned i = 1; i < 4; ++i) {
        _targets[i] = pass.colors[i].texture;
        _memorylessColorMask |= uint8_t(1u << i);
        [_owner trackRenderAttachment:_targets[i]];
    }
    return YES;
}
- (void)setRenderPipelineState:(xMetalRenderPipelineState *)state
{
    [self checkActive];
    if (object_getClass(state)==xMetalTilePipelineState.class) {
        _state=nil;
        [[self tileBindings] setRenderPipelineState:(id)state];
        return;
    }
    if (![state isMemberOfClass:xMetalRenderPipelineState.class] || state.device != _device ||
        state.imageblockSampleLength > _pass.imageblockSampleLength ||
        (state.inheritsColorMap ? !_pass.supportColorAttachmentMapping : state.formats!=_formats) ||
        state.rasterSampleCount != _scope->pass.attachments[0].image.samples ||
        (!state.dynamicDepthFormats &&
         (state.depthAttachmentPixelFormat != (_pass.depthTexture ? _pass.depthTexture.pixelFormat : MTLPixelFormatInvalid) ||
          state.stencilAttachmentPixelFormat != (_pass.stencilTexture ? _pass.stencilTexture.pixelFormat : MTLPixelFormatInvalid)))) {
        [_owner recordEncodeError:kIOReturnBadArgument source:"pipeline-state"];
        return;
    }
    if (state.imageblockSampleLength && !_hasImageblockPlanes && ![self prepareMultisampleImageblock]) {
        [_owner recordEncodeError:kIOReturnBadArgument source:"imageblock-layout"];
        return;
    }
    _state = state;
}
- (void)setDepthStencilState:(xMetalDepthStencilState *)state
{
    [self checkActive];
    if (state && (object_getClass(state) != xMetalDepthStencilState.class || state.device != _device)) {
        [_owner recordEncodeError:kIOReturnBadArgument source:"depth-stencil"];
        return;
    }
    _depthStencil = state;
}
- (void)setStencilReferenceValue:(uint32_t)reference
{
    [self setStencilFrontReferenceValue:reference backReferenceValue:reference];
}
- (void)setBlendColorRed:(float)red green:(float)green blue:(float)blue alpha:(float)alpha
{
    [self checkActive];
    if (!std::isfinite(red) || !std::isfinite(green) || !std::isfinite(blue) || !std::isfinite(alpha)) {
        [_owner recordEncodeError:kIOReturnBadArgument source:"blend-color"];
        return;
    }
    _blendColor = {red,green,blue,alpha};
}
- (void)setStencilFrontReferenceValue:(uint32_t)front backReferenceValue:(uint32_t)back
{
    [self checkActive];
    _frontReference = uint8_t(front);
    _backReference = uint8_t(back);
}
- (void)setVertexBuffer:(xMetalBuffer *)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index
{
    [self checkActive];
    if (!_vs.bind(_device, buffer, offset, index)) [_owner recordEncodeError:kIOReturnBadArgument source:"vertex-bind"];
    else _strides[index]=0;
}
- (void)setVertexBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index
{
    [self checkActive];
    if (index >= 31 || !_vs.buffers[index]) {
        [_owner recordEncodeError:kIOReturnBadArgument source:"vertex-bind"];
        return;
    }
    if (!_vs.bind(_device,_vs.buffers[index],offset,index)) [_owner recordEncodeError:kIOReturnBadArgument source:"vertex-bind"];
}
- (void)setVertexBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index
{
    [self checkActive];
    if (auto status = _vs.capture(_device.session, bytes, length, index, encoderInlineArena(_inlineArenaSlot)))
        [_owner recordEncodeError:status source:"vertex-bind"];
    else _strides[index]=0;
}
- (void)setFragmentSamplerState:(xMetalSamplerState *)sampler atIndex:(NSUInteger)index
{
    [self checkActive];
    if (index >= 16 || (sampler && (object_getClass(sampler) != xMetalSamplerState.class ||
                                    sampler.device != _device))) {
        [_owner recordEncodeError:kIOReturnBadArgument source:"fragment-bind"];
        return;
    }
    _samplers[index] = sampler;
    _clamps[index] = {};
    if (sampler) {
        _samplerMask |= uint16_t(1u << index);
        auto &cache = _cachedSamplers[index];
        cache.sampler = (__bridge const void *)sampler;
        cache.valid = fragmentSampler(_device, sampler, index, cache.state);
    } else {
        _samplerMask &= uint16_t(~(1u << index));
        _cachedSamplers[index] = {};
    }
}
- (void)setFragmentTexture:(xMetalTexture *)texture atIndex:(NSUInteger)index
{
    [self checkActive];
    if (index >= 32) {
        [_owner recordEncodeError:kIOReturnBadArgument source:"fragment-bind"];
        return;
    }
    const char *inputWhy = texture ? fragmentInputReason(_device, texture) : nullptr;
    const bool out16F = texture && inputWhy && fragmentOutput(_device, texture);
    const bool outR16U = texture && inputWhy && !out16F && fragmentOutput(_device, texture, MTLPixelFormatR16Uint);
    if (texture && inputWhy && !out16F && !outR16U) {
        _rejectedFragmentTextures |= 1u << index;
#if defined(XMETAL_DRIVER_BUNDLE)
        static std::atomic<uint32_t> logged{0};
        if (logged.fetch_add(1, std::memory_order_relaxed) < 8) {
            const bool isLocal = object_getClass(texture) == xMetalTexture.class;
            os_log_error(OS_LOG_DEFAULT, "xMetal bind fragment texture rejected index=%{public}lu reason=%{public}s "
                         "format=%{public}lu type=%{public}lu usage=%{public}lx fbOnly=%{public}d storage=%{public}lu samples=%{public}lu",
                         (unsigned long)index, inputWhy,
                         (unsigned long)(isLocal ? texture.pixelFormat : 0),
                         (unsigned long)(isLocal ? texture.textureType : 0),
                         (unsigned long)(isLocal ? texture.usage : 0),
                         isLocal ? texture.isFramebufferOnly : 0,
                         (unsigned long)(isLocal ? texture.storageMode : 0),
                         (unsigned long)(isLocal ? texture.sampleCount : 0));
        }
#endif
        [_owner recordEncodeError:kIOReturnBadArgument source:"fragment-bind"];
        return;
    }
    _rejectedFragmentTextures &= ~(1u << index);
    _fragmentTextures[index] = texture;
    if (texture) {
        _fragmentTextureMask |= 1u << index;
        auto &cache = _cachedFragTextures[index];
        cache.texture = (__bridge const void *)texture;
        cache.backing = texture.backing;
        cache.inputReason = inputWhy;
        cache.validInput = !inputWhy;
        cache.validOutput16F = !inputWhy ? fragmentOutput(_device, texture) : out16F;
        cache.validOutputR16U = !inputWhy ? fragmentOutput(_device, texture, MTLPixelFormatR16Uint) : outR16U;
        cache.valid = true;
    } else {
        _fragmentTextureMask &= ~(1u << index);
        _cachedFragTextures[index] = {};
    }
}
- (void)setFragmentBuffer:(xMetalBuffer *)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index
{
    [self checkActive];
    if (!_fs.bind(_device, buffer, offset, index)) {
        [_owner recordEncodeError:kIOReturnBadArgument source:"fragment-bind"];
        return;
    }
    _levels[index] = {};
}
- (void)setFragmentBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index
{
    [self checkActive];
    if (index >= 31 || !_fs.buffers[index]) {
        [_owner recordEncodeError:kIOReturnBadArgument source:"fragment-bind"];
        return;
    }
    [self setFragmentBuffer:_fs.buffers[index] offset:offset atIndex:index];
}
- (void)setFragmentBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index
{
    [self checkActive];
    if (auto status = _fs.capture(_device.session, bytes, length, index, encoderInlineArena(_inlineArenaSlot))) {
        [_owner recordEncodeError:status source:"fragment-bind"];
        return;
    }
    _levels[index] = {};
    if (length == sizeof(uint32_t) &&
        !_levels[index].capture(uint32_t(index), _fs.bytes[index]->data(), length, 0))
        [_owner recordEncodeError:kIOReturnBadArgument source:"fragment-bind"];
}
- (void)drawPrimitives:(MTLPrimitiveType)type vertexStart:(NSUInteger)first vertexCount:(NSUInteger)count
          instanceCount:(NSUInteger)instances baseInstance:(NSUInteger)base
{
    [self recordDraw:type start:first count:count instances:instances base:base
             indices:nil width:0 offset:0 vertex:0 meshGroups:0 grid:nil gridOffset:0 patch:NO];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)type indexCount:(NSUInteger)count indexType:(MTLIndexType)format
                  indexBuffer:(xMetalBuffer *)buffer indexBufferOffset:(NSUInteger)offset instanceCount:(NSUInteger)instances
                   baseVertex:(NSInteger)vertex baseInstance:(NSUInteger)base
{
    const uint32_t width = format == MTLIndexTypeUInt16 ? 2 : format == MTLIndexTypeUInt32 ? 4 : UINT32_MAX;
    [self recordDraw:type start:0 count:count instances:instances base:base
             indices:buffer width:width offset:offset vertex:vertex meshGroups:0 grid:nil gridOffset:0 patch:NO];
}
#include "System/MeshDraw.inc"
- (void)recordDraw:(MTLPrimitiveType)type start:(NSUInteger)first count:(NSUInteger)count
         instances:(NSUInteger)instances base:(NSUInteger)base indices:(xMetalBuffer *)indices
             width:(uint32_t)width offset:(NSUInteger)offset vertex:(NSInteger)vertex
        meshGroups:(uint32_t)mesh grid:(xMetalBuffer *)grid gridOffset:(NSUInteger)gridOffset patch:(BOOL)patch
{
    [self checkActive];
    if (bool(_state.meshExport)!=bool(mesh)) { [_owner recordEncoderError:kIOReturnBadArgument]; return; }
    if (!instances || !count) return;
    if (instances > 65535 || base > UINT32_MAX - (instances - 1) ||
        ((width || instances != 1 || base) && !_state.geometry)) {
        [_owner recordEncodeError:kIOReturnUnsupported source:"draw-args"];
        return;
    }
    if (width && ((width != 2 && width != 4) || object_getClass(indices) != xMetalBuffer.class ||
                  indices.device != _device || vertex < INT32_MIN || vertex > INT32_MAX ||
                  offset % width || offset > indices.length || count > (indices.length - offset) / width)) {
        [_owner recordEncodeError:kIOReturnBadArgument source:"index-buffer"];
        return;
    }
    const bool prior = _hasDraw && !_barrierPending;
    if (_barrierPending && (_childWork || _indirectOnly || ![self resumeAfterBarrier])) {
        [_owner recordEncodeError:kIOReturnUnsupported source:"barrier-resume"];
        return;
    }
    const bool inPassBarrier = _inPassBarrierPending;
    _inPassBarrierPending = false;
    _indirectOnly=nil;
    _hasDraw = true;
    auto tests = _depthStencil ? _depthStencil.tests : gpu::DepthStencil{};
    tests.minBound=_minBound;
    tests.maxBound=_maxBound;
    gpu::ColorSlots slots{};
    gpu::BlendState blend{};
    if (_state && ![self mapColors:slots blend:blend]) {
        [_owner recordEncodeError:kIOReturnBadArgument source:"color-map"];
        return;
    }
    if (_hasImageblockPlanes && !_state.imageblockSampleLength) {
        for (unsigned i = 1; i < 4; ++i) blend.targets[i].mask = 0;
    }
    if ((tests.stencil && !_scope->attachments[PassAttachments::stencil]) ||
        ((tests.write || tests.bounded() || tests.compare != gpu::Compare::Always) && !_scope->attachments[PassAttachments::depth])) {
        [_owner recordEncodeError:kIOReturnBadArgument source:"depth-stencil"];
        return;
    }
    tests.front.reference = _frontReference;
    tests.back.reference = _backReference;
    auto pipeline = type==MTLPrimitiveTypePoint ? [_state pointVariant] : _state;
    if (pipeline && pipeline.vertex->interpolated().trianglePatch!=bool(patch)) {
        [_owner recordEncodeError:kIOReturnBadArgument source:"patch-pipeline"];
        return;
    }
    if (!pipeline || (type!=MTLPrimitiveTypePoint && pipeline.vertex->interpolated().pointSize)) {
        [_owner recordEncodeError:kIOReturnBadArgument source:"draw-topology"];
        return;
    }
    tests.discard = pipeline.fragment->binary().has_kill || pipeline.blend.coverage;
    tests.writesDepth = pipeline.fragment->interpolated().writesDepth;
    if (pipeline.geometry) {
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        const bool directRetained = !_childWork && object_getClass(_owner) == xMetalCommandBuffer.class &&
                                    _owner.retainedReferences;
        if (directRetained) {
            struct DirectDrawCtx {
                __unsafe_unretained xMetalRenderCommandEncoder *self;
                MTLPrimitiveType type;
                NSUInteger first, count, instances, base, offset, gridOffset;
                uint32_t width;
                NSInteger vertex;
                __unsafe_unretained xMetalBuffer *indices;
                BOOL patch;
                gpu::DepthStencil tests;
                gpu::BlendState blend;
                gpu::ColorSlots slots;
                bool inPassBarrier;
                bool ran = false;
                bool ok = false;
                bool feedbackNeeded = false;
                bool discard = false;
                const char *reason = "unknown";
            };
            DirectDrawCtx ctx{self, type, first, count, instances, base, offset, gridOffset,
                              width, vertex, indices, patch, tests, blend, slots, inPassBarrier};
            auto buildFn = [](void *raw, xMetalRenderPipelineState *st,
                              TransformInputs &inputs, NativeDraw::Transformed &draw) {
                auto &c = *static_cast<DirectDrawCtx *>(raw);
                c.ran = true;
                auto *enc = c.self;
                draw.instanceCount = uint32_t(c.instances);
                draw.baseInstance = uint32_t(c.base);
                draw.baseVertex = int32_t(c.vertex);
                draw.indexWidth = c.width;
                draw.indices.offset = c.offset;
                inputs.indices = c.indices;
                if (c.patch) {
                    inputs.triangleFactors = enc->_triangleFactors;
                    inputs.triangleOffset = enc->_triangleOffset;
                }
                for (unsigned i = 0; i < 2; ++i) {
                    const auto &layout = (i ? st.fragment : st.vertex)->interpolated();
                    if (layout.argumentReads.empty() && layout.argumentTextures.empty() &&
                        layout.sampleTables.empty() && !layout.graphicsTable.enabled()) continue;
                    for (id item in enc->_stageResidents[i]) {
                        if (object_getClass(item) == xMetalBuffer.class) inputs.indirect[i].buffers.push_back(item);
                        else if (object_getClass(item) == xMetalTexture.class) inputs.indirect[i].textures.push_back(item);
                    }
                }
                const unsigned targetCount = enc->_scope->colors.count();
                if (!captureDraw(st, enc->_targets, targetCount, enc->_vs, enc->_fs, enc->_vertexSamples.get(),
                                 enc->_fragmentTextures, enc->_samplers, enc->_strides, enc->_clamps,
                                 c.type, c.first, c.count, inputs, draw, &c.reason, enc->_rejectedFragmentTextures,
                                 enc->_cachedFragTextures, enc->_cachedSamplers)) {
                    c.discard = true;
                    return;
                }
                if (targetCount) {
                    for (unsigned i = 0; i < Transformed::maxSamples; ++i) {
                        auto src = inputs.textures[i];
                        if (!src || !src.backing) continue;
                        for (unsigned k = 0; k < targetCount; ++k) {
                            if (enc->_targets[k] && enc->_targets[k].backing == src.backing) {
                                c.ok = true;
                                c.feedbackNeeded = true;
                                c.discard = true;
                                return;
                            }
                        }
                    }
                }
                draw.scope = enc->_scope;
                draw.scissor = enc->_scissor;
                draw.tests = c.tests;
                draw.raster = enc->_raster;
                draw.blend = c.blend;
                draw.colors = c.slots;
                draw.blend.constant = enc->_blendColor;
                draw.inPassBarrier = c.inPassBarrier;
                if (enc->_visibility) draw.query = enc->_visibility;
                c.ok = true;
            };
            TransformCapture capture{pipeline, nullptr, nullptr, buildFn, &ctx, &ctx.discard};
            [_owner recordTransform:capture];
            if (!ctx.ran) return;
            if (!ctx.ok) {
#if defined(XMETAL_DRIVER_BUNDLE)
                static std::mutex rejectLock;
                static std::vector<std::string> seenReasons;
                {
                    std::lock_guard<std::mutex> guard(rejectLock);
                    const std::string key(ctx.reason ?: "unknown");
                    if (seenReasons.size() < 8 && std::find(seenReasons.begin(), seenReasons.end(), key) == seenReasons.end()) {
                        seenReasons.push_back(key);
                        os_log_error(OS_LOG_DEFAULT,
                            "xMetal draw rejected primitive=%{public}lu vertices=%{public}lu instances=%{public}lu reason=%{public}s",
                            (unsigned long)type, (unsigned long)count, (unsigned long)instances, ctx.reason ?: "unknown");
                    }
                }
#endif
                [_owner recordEncodeError:kIOReturnBadArgument source:"draw-capture"];
                return;
            }
            if (!ctx.feedbackNeeded) {
                if (_visibility) ++_visibility->draws;
                for (auto &slot : _feedbackSlots)
                    if (slot.overlapsTarget) slot.valid = false;
                _depthWritten |= tests.write;
                _stencilWritten |= tests.stencil;
                return;
            }
        }
#endif
        TransformInputs inputs{};
        NativeDraw::Transformed draw{};
        draw.instanceCount = uint32_t(instances);
        draw.baseInstance = uint32_t(base);
        draw.baseVertex = int32_t(vertex);
        draw.indexWidth = width;
        draw.indices.offset = offset;
        inputs.indices = indices;
        if (patch) {
            inputs.triangleFactors=_triangleFactors;
            inputs.triangleOffset=_triangleOffset;
        }
        for (unsigned i=0;i<2;++i) {
            const auto &layout=(i ? pipeline.fragment : pipeline.vertex)->interpolated();
            if (layout.argumentReads.empty() && layout.argumentTextures.empty() &&
                layout.sampleTables.empty() && !layout.graphicsTable.enabled()) continue;
            for (id item in _stageResidents[i]) {
                if (object_getClass(item)==xMetalBuffer.class) inputs.indirect[i].buffers.push_back(item);
                else if (object_getClass(item)==xMetalTexture.class) inputs.indirect[i].textures.push_back(item);
            }
        }
        const char *reason = "unknown";
        if (!captureDraw(pipeline, _targets, _scope->colors.count(), _vs, _fs, _vertexSamples.get(),
                         _fragmentTextures, _samplers, _strides, _clamps,
                         type, first, count, inputs, draw, &reason, _rejectedFragmentTextures,
                         _cachedFragTextures, _cachedSamplers)) {
#if defined(XMETAL_DRIVER_BUNDLE)
            static std::mutex rejectLock;
            static std::vector<std::string> seenReasons;
            {
                std::lock_guard<std::mutex> guard(rejectLock);
                const std::string key(reason ?: "unknown");
                if (seenReasons.size() < 8 && std::find(seenReasons.begin(), seenReasons.end(), key) == seenReasons.end()) {
                    seenReasons.push_back(key);
                    const unsigned targetCount = _scope->colors.count();
                    xMetalTexture *t0 = targetCount > 0 ? _targets[0] : nil;
                    xMetalTexture *t1 = targetCount > 1 ? _targets[1] : nil;
                    xMetalTexture *srcTex = nil;
                    const auto &live = (inputs.variant ? *inputs.variant->primary : *pipeline.fragment).interpolated();
                    for (unsigned i = 0; i < live.sampleCount() && i < Transformed::maxSamples; ++i) {
                        const auto slot = live.sample(i);
                        xMetalTexture *cand = inputs.textures[i] ?: (slot.valid() && slot.textureIndex < 32 ? _fragmentTextures[slot.textureIndex] : nil);
                        if (!cand) continue;
                        if (!srcTex) srcTex = cand;
                        for (unsigned k = 0; k < targetCount; ++k) {
                            if (_targets[k] && _targets[k].backing == cand.backing) {
                                srcTex = cand;
                                i = Transformed::maxSamples;
                                break;
                            }
                        }
                    }
                    os_log_error(OS_LOG_DEFAULT,
                        "xMetal draw rejected primitive=%{public}lu vertices=%{public}lu instances=%{public}lu "
                        "reason=%{public}s targets=%{public}u "
                        "t0=%{public}lu:%{public}lux%{public}lu/s%{public}lu/r%{public}lu "
                        "t1=%{public}lu:%{public}lux%{public}lu/s%{public}lu "
                        "src=%{public}lu:%{public}lux%{public}lu/s%{public}lu/r%{public}lu/m%{public}lu+%{public}lu/b%{public}lu",
                        (unsigned long)type, (unsigned long)count, (unsigned long)instances, reason ?: "unknown",
                        targetCount,
                        (unsigned long)(t0 ? t0.pixelFormat : MTLPixelFormatInvalid),
                        (unsigned long)(t0 ? t0.width : 0), (unsigned long)(t0 ? t0.height : 0),
                        (unsigned long)(t0 ? t0.storageMode : 0), (unsigned long)(t0 ? t0.bytesPerRow : 0),
                        (unsigned long)(t1 ? t1.pixelFormat : MTLPixelFormatInvalid),
                        (unsigned long)(t1 ? t1.width : 0), (unsigned long)(t1 ? t1.height : 0),
                        (unsigned long)(t1 ? t1.storageMode : 0),
                        (unsigned long)(srcTex ? srcTex.pixelFormat : MTLPixelFormatInvalid),
                        (unsigned long)(srcTex ? srcTex.width : 0), (unsigned long)(srcTex ? srcTex.height : 0),
                        (unsigned long)(srcTex ? srcTex.storageMode : 0), (unsigned long)(srcTex ? srcTex.bytesPerRow : 0),
                        (unsigned long)(srcTex ? srcTex.mipBase : 0), (unsigned long)(srcTex ? srcTex.mipmapLevelCount : 0),
                        (unsigned long)(srcTex ? srcTex.bufferOffset : 0));
                }
            }
#endif
            [_owner recordEncodeError:kIOReturnBadArgument source:"draw-capture"];
            return;
        }
        if (![self prepareFeedbackSnapshotsForInputs:inputs prior:prior]) {
            [_owner recordEncodeError:kIOReturnUnsupported source:"feedback-snapshot"];
            return;
        }
        draw.scope = _scope;
        draw.scissor = _scissor;
        draw.tests = tests;
        draw.raster = _raster;
        draw.blend = blend;
        draw.colors = slots;
        draw.blend.constant = _blendColor;
        draw.inPassBarrier = inPassBarrier;
        if (_visibility) { draw.query = _visibility; ++_visibility->draws; }
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        // Indirect replay substitutes its own recording sink for _owner.
        if (!_childWork && object_getClass(_owner) == xMetalCommandBuffer.class && _owner.retainedReferences) {
            const TransformCapture capture{pipeline, &inputs, &draw};
            [_owner recordTransform:capture];
        } else
#endif
        {
            auto work = [[xMetalTransformDraw alloc] initWithState:pipeline inputs:inputs draw:draw];
            [self appendDraw:work];
        }
        for (auto &slot : _feedbackSlots)
            if (slot.overlapsTarget) slot.valid = false;
        _depthWritten |= tests.write;
        _stencilWritten |= tests.stencil;
        return;
    }
    const auto _vertices = mesh ? [_device newBufferWithLength:mesh*air::MeshProgram::bufferBytes
                                                       options:MTLResourceStorageModeShared] : _vs.buffers[0];
    if (mesh && !_vertices) { [_owner recordEncoderError:kIOReturnNoMemory]; return; }
    const auto _offset = mesh ? 0 : _vs.offsets[0];
    const bool id = _state && _state.vertex->binary().vertex_id_reg != XMETAL_IR3_NO_REG;
    const bool strip = id && type == MTLPrimitiveTypeTriangleStrip && count == 4;
    const bool triangle = type == MTLPrimitiveTypeTriangle && count == 3;
    if (!_state || (!triangle && !strip) ||
        (id ? first != 0 : (!_vertices || first > UINT32_MAX / 32 - 3 || _offset > _vertices.length ||
                            (first + count) * 32 > _vertices.length - _offset))) {
        [_owner recordEncodeError:kIOReturnBadArgument source:"compact-draw"];
        return;
    }
    FragmentResources inputs;
    inputs.meshGrid=grid;
    inputs.gridOffset=gridOffset;
    if (mesh) {
        inputs.meshGroups=mesh;
        inputs.payload=[_state payloadForGroups:mesh];
        if (!inputs.payload) { [_owner recordEncoderError:kIOReturnNoMemory]; return; }
    }
    const auto &layout = _state.fragment->fragmentTexture();
    if (layout.enabled()) {
        const auto slot = layout.levelBufferIndex;
        inputs.source = _fragmentTextures[layout.textureIndex];
        inputs.buffer = _fs.buffers[slot];
        inputs.offset = _fs.offsets[slot];
        inputs.value = _levels[slot];
        if (!inputs.buffer && (inputs.value.index() != slot || inputs.value.value())) {
            [_owner recordEncodeError:kIOReturnBadArgument source:"compact-level"];
            return;
        }
        if (displayFeedback(_targets[0], inputs.source))
            inputs.source = [self snapshotTargetAfterDraw:prior swizzle:inputs.source.swizzle];
        if (!inputs.source || inputs.source.textureType!=MTLTextureType2D ||
            inputs.source.mipRoot || inputs.source.backing == _targets[0].backing ||
            inputs.source.width < _scope->pass.size.width || inputs.source.height < _scope->pass.size.height) {
            [_owner recordEncodeError:kIOReturnBadArgument source:"compact-feedback"];
            return;
        }
    }
    // An unused binding left from a different pipeline is never mapped.
    inputs.scope = _scope;
    inputs.scissor = _scissor;
    inputs.tests = tests;
    inputs.raster = _raster;
    inputs.blend = blend;
    inputs.blend.constant = _blendColor;
    inputs.inPassBarrier = inPassBarrier;
    if (_visibility) { inputs.query = _visibility; ++_visibility->draws; }
    xMetalDraw *work = [[xMetalDraw alloc] initWithState:_state texture:_targets[0]
                                                      vertices:(id ? nil : _vertices)
                                                        offset:(id ? 0 : _offset) first:uint32_t(first) strip:strip
                                                      resources:inputs];
    [self appendDraw:work];
    for (auto &slot : _feedbackSlots)
        if (slot.overlapsTarget) slot.valid = false;
    _depthWritten |= tests.write;
    _stencilWritten |= tests.stencil;
}
- (void)updateFence:(xMetalFence *)fence afterStages:(MTLRenderStages)stages
{
    [self checkActive];
    const MTLRenderStages supported = [self renderFenceStages];
    if (!stages || (stages & ~supported)) {
        [_owner recordEncodeError:kIOReturnUnsupported source:"fence-stages"];
        return;
    }
    [_owner recordFence:fence update:YES];
}
- (void)waitForFence:(xMetalFence *)fence beforeStages:(MTLRenderStages)stages
{
    [self checkActive];
    const MTLRenderStages supported = [self renderFenceStages];
    if (!stages || (stages & ~supported)) {
        [_owner recordEncodeError:kIOReturnUnsupported source:"fence-stages"];
        return;
    }
    [_owner recordFence:fence update:NO];
}
#include "System/MeshTilePass.inc"
- (void)finishPass
{
    if (_deferred) {
        for (unsigned i=0;i<_pass.colors.size();++i) {
            const auto c=_pass.colors[i];
            if (c.resolve && (c.store==MTLStoreActionStore || c.store==MTLStoreActionDontCare))
                [_pass setColorTexture:c.texture resolveTexture:nil loadAction:c.load storeAction:c.store
                            clearColor:c.clear atIndex:i];
        }
#if defined(XMETAL_DRIVER_BUNDLE)
        RenderScopeDiag diag{};
        auto finalScope=renderScope(_pass,_device,nullptr,&diag);
#else
        auto finalScope=renderScope(_pass,_device);
#endif
        if (!finalScope) {
#if defined(XMETAL_DRIVER_BUNDLE)
            logRenderScopeFailure("finish", _pass, diag);
#endif
            [_owner recordEncodeError:kIOReturnBadArgument source:"render-pass"];
            _scope.reset();
        } else {
            // Draws share the same token. Freeze its final store masks before submission.
            *_scope=*finalScope;
        }
    }
    // A planar store resolves on retirement. A following encoder in the
    // same command buffer can require a continuation even after a clear.
    if (_scope && _scope->planarStore && object_getClass(_owner) == xMetalCommandBuffer.class)
        [_owner requireSegmentGate];
    if ((!_hasDraw || _indirectOnly) && _scope) {
        for (unsigned i = 0; i < _scope->pass.count; ++i) {
            const auto &a = _scope->pass.attachments[i];
            const bool storedClear = a.load == gpu::LoadOp::Clear && a.store != gpu::StoreOp::DontCare;
            const bool loadedResolve = a.load == gpu::LoadOp::Load &&
                (a.store == gpu::StoreOp::Resolve || a.store == gpu::StoreOp::StoreAndResolve);
            if (!storedClear && !loadedResolve) continue;
            auto primary = _targets[0] ?: (_pass.depthTexture ?: _pass.stencilTexture);
            auto clear = [[xMetalClearOperation alloc] initWithTarget:primary secondary:_targets[1] scope:_scope];
            if (_indirectOnly) {
                auto pending=_indirectOnly;
                [self appendDraw:[xMetalIndirectWork replay:^IOReturn(xMetalIndirectWork *sink,Session::Batch &) {
                    for (xMetalIndirectWork *work in pending) if (work.emitted) return kIOReturnSuccess;
                    [sink recordWork:clear error:kIOReturnSuccess];
                    return kIOReturnSuccess;
                }]];
            } else [_owner recordWork:clear error:clear ? kIOReturnSuccess : kIOReturnNoMemory];
            break;
        }
    }
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    if (_scope && _scope->colors.count() >= 1 && _targets[0] &&
        _scope->pass.attachments[0].store == gpu::StoreOp::Store &&
        !_device.xMetalDpuUbwcDisabled) {
        xMetalBuffer *companion = _targets[0].ubwcCompanion;
        const auto load = _scope->pass.attachments[0].load;
        if (!companion && (!_scope->pass.area.width || load == gpu::LoadOp::Load) &&
            (load == gpu::LoadOp::Clear || load == gpu::LoadOp::DontCare || load == gpu::LoadOp::Load)) {
            companion = [_targets[0] prepareUbwcCompanion];
        }
        if (companion) {
            auto mirror = [[xMetalUbwcMirror alloc] initWithSource:_targets[0] companion:companion];
            [_owner recordWork:mirror error:mirror ? kIOReturnSuccess : kIOReturnNoMemory];
        }
    }
#endif
    xMetalBuffer *zero = nil;
    for (const auto &query : _visibilityQueries) {
        if (query->draws || query->accumulate) continue;
        if (!zero) {
            const uint64_t value = 0;
            zero = [_device newBufferWithBytes:&value length:sizeof(value) options:0];
        }
        auto work = zero ? [[xMetalVisibilityReset alloc] initWithZero:zero result:_pass.visibilityBuffer
                                                               offset:query->offset] : nil;
        [_owner recordWork:work error:work ? kIOReturnSuccess : kIOReturnNoMemory];
    }
    [_owner recordEncoderLabel:self.label];
    [_owner endNativeEncoding];
}
- (void)clearRenderBindings
{
    _state = nil;
    _depthStencil = nil;
    _debugGroups = nil;
    _signpost = nil;
    _vs.clear();
    _fs.clear();
    _vertexSamples.reset();
    _triangleFactors=nil;
    _stageResidents[0]=_stageResidents[1]=nil;
    _object.reset();
    _mesh.reset();
    if (_directEncoder) {
        for (uint32_t m = _fragmentTextureMask; m; m &= m - 1) {
            const unsigned i = __builtin_ctz(m);
            _fragmentTextures[i] = nil;
            _cachedFragTextures[i] = {};
        }
        for (uint16_t m = _samplerMask; m; m &= m - 1) {
            const unsigned i = __builtin_ctz(m);
            _samplers[i] = nil;
            _cachedSamplers[i] = {};
        }
        _fragmentTextureMask = 0;
        _samplerMask = 0;
    } else {
        for (auto &binding : _fragmentTextures) binding = nil;
        for (auto &binding : _samplers) binding = nil;
        for (auto &cache : _cachedFragTextures) cache = {};
        for (auto &cache : _cachedSamplers) cache = {};
        _fragmentTextureMask = 0;
        _samplerMask = 0;
    }
}
- (void)resumeMetal4Render
{
    // A new encoder starts with default raster, pipeline and binding state.
    // Keep the same render scope, spill/feedback history, pending barriers,
    // deferred stores and draw list through the final resuming encoder.
    [self checkActive];
    [_tiles endEncoding];
    _tiles=nil;
    [_owner recordEncoderLabel:self.label];
    [self clearRenderBindings];
    [self resetRenderViewport];
    setIndirectResidency4(self,nil);
    _blendColor={};
    _minBound=0;
    _maxBound=1;
    _colorMap=nil;
    _frontReference=_backReference=0;
    _triangleOffset=0;
    _strides={};
    _clamps={};
    _rejectedFragmentTextures=0;
    for (auto &level : _levels) level={};
    for (auto &offset : _vs.offsets) offset=0;
    for (auto &offset : _fs.offsets) offset=0;
}
- (void)endEncoding
{
    [self checkActive];
    [_tiles endEncoding];
    _tiles=nil;
    if (!_childWork) [self finishPass];
    else if (_deferred) [_owner recordEncoderError:kIOReturnUnsupported];
    _scope.reset();
    _pass = nil;
    _visibility.reset();
    _visibilityQueries.clear();
    _owner = nil;
    [self clearRenderBindings];
    _targets = {};
    _feedbackCopy = nil;
    _feedbackCopyViews.clear();
    _feedbackSlots.clear();
    _colorSpill = {};
    _depthSpill = nil;
    _stencilSpill = nil;
    _depthWritten = false;
    _stencilWritten = false;
    _memorylessColorMask = 0;
    _memorylessDepth = false;
    _memorylessStencil = false;
    _indirectOnly=nil;
    if (_childWork) _childEnded.store(true);
}
@end

#include "System/ParallelRender.inc"

#include "xMetalSampler.inc"

#include "xMetalRenderFactories.inc"
