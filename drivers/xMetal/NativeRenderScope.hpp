// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import "xMetalRender.h"
#include "NativeDraw.hpp"
#include "NativeImage.hpp"
#include "A840RenderPass.hpp"
#import <objc/runtime.h>
#include <cmath>

namespace xmetal::driver {
struct RenderColor {
    xMetalTexture *texture=nil, *resolve=nil;
    MTLLoadAction load=MTLLoadActionDontCare;
    MTLStoreAction store=MTLStoreActionDontCare;
    MTLClearColor clear{};
};
using RenderColors = std::array<RenderColor,a8xx::maxColorTargets>;
using RenderTextures = std::array<xMetalTexture *,a8xx::maxColorTargets>;
}
@interface xMetalRenderPassDescriptor ()
@property(nonatomic) xmetal::a8xx::Extent targetExtent;
@property(nonatomic) NSUInteger tileSide;
@property(nonatomic,strong) xMetalBuffer *visibilityBuffer;
@property(nonatomic) BOOL visibilityAccumulate;
- (const xmetal::driver::RenderColors &)colors;
@end

namespace xmetal::driver {
struct RenderScopeDiag {
    const char *why = nullptr;
    uint32_t slot = UINT32_MAX;
    uint32_t mask = 0;
    uint32_t mode = 0;
    uint32_t detail0 = 0;
    uint32_t detail1 = 0;
    uint8_t needsTiles = 0;
    uint8_t exactLinear = 0;
    a8xx::Extent extent{};
};

inline void copyActions(MTLRenderPassDescriptor *p, xMetalRenderPassDescriptor *local)
{
    local.imageblockSampleLength=p.imageblockSampleLength;
    local.tileSide=p.tileWidth;
    local.visibilityBuffer=(id)p.visibilityResultBuffer;
    if (@available(macOS 26.0, iOS 26.0, *))
        local.visibilityAccumulate=p.visibilityResultType==MTLVisibilityResultTypeAccumulate;
    if (@available(macOS 26.0, iOS 26.0, *)) local.supportColorAttachmentMapping=p.supportColorAttachmentMapping;
    NSUInteger baseWidth = 0, baseHeight = 0;
    NSUInteger minMemW = NSUIntegerMax, minMemH = NSUIntegerMax;
    bool haveNonMem = false;
    auto observe = [&](xMetalTexture *tex) {
        if (!tex) return;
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
    for (unsigned i=0;i<a8xx::maxColorTargets;++i) {
        const auto a=p.colorAttachments[i];
        auto texture=a.texture ? (xMetalTexture *)a.texture : local.colors[i].texture;
        if (!texture) continue;
        observe(texture);
        [local setColorTexture:texture resolveTexture:(xMetalTexture *)a.resolveTexture
                    loadAction:a.loadAction storeAction:a.storeAction clearColor:a.clearColor atIndex:i];
    }
    const auto d = p.depthAttachment;
    local.depthTexture = (xMetalTexture *)d.texture;
    local.depthLoadAction = d.loadAction;
    local.depthStoreAction = d.storeAction;
    local.clearDepth = d.clearDepth;
    observe(local.depthTexture);
    const auto s = p.stencilAttachment;
    local.stencilTexture = (xMetalTexture *)s.texture;
    local.stencilLoadAction = s.loadAction;
    local.stencilStoreAction = s.storeAction;
    local.clearStencil = s.clearStencil;
    observe(local.stencilTexture);
    if (!haveNonMem) {
        for (unsigned i=0;i<a8xx::maxColorTargets;++i) {
            const auto &c = local.colors[i];
            if (c.resolve &&
                (c.store == MTLStoreActionMultisampleResolve ||
                 c.store == MTLStoreActionStoreAndMultisampleResolve ||
                 (c.store == MTLStoreActionUnknown && c.texture && c.texture.sampleCount > 1)))
                observe(c.resolve);
        }
    }
    if (!haveNonMem && minMemW != NSUIntegerMax) {
        baseWidth = minMemW;
        baseHeight = minMemH;
    }
    if (baseWidth && baseHeight) {
        const auto width = p.renderTargetWidth ?: baseWidth;
        const auto height = p.renderTargetHeight ?: baseHeight;
        if (width != baseWidth || height != baseHeight)
            local.targetExtent = a8xx::Extent{uint32_t(width),uint32_t(height)};
    }
}

struct CachedPassPlan {
    bool hasCachedPlan = false;
    a8xx::PassPlan plan{};
};

// Snapshot Metal actions and shapes once per encoder. Do not retain any
// texture in this value: the command's retained/unretained policy owns them.
inline std::shared_ptr<RenderScope> renderScope(xMetalRenderPassDescriptor *src,xMetalDevice *device=nil,
                                                bool *deferred=nullptr,RenderScopeDiag *diag=nullptr,
                                                CachedPassPlan *cachedPlan=nullptr)
{
    using namespace a8xx;
    std::shared_ptr<RenderScope> scope;
    bool needsTiles = false, preferTiles = false, compressed = false, allColorStore = true, exactLinearColor = false;
    auto fail = [&](const char *why, uint32_t slot = UINT32_MAX, uint32_t d0 = 0,
                    uint32_t d1 = 0) -> std::shared_ptr<RenderScope> {
        if (diag) {
            diag->why = why;
            diag->slot = slot;
            diag->mask = scope ? scope->colors.mask : 0u;
            diag->mode = scope ? uint32_t(scope->pass.mode) : (src ? uint32_t(src.executionMode) : 0u);
            diag->detail0 = d0;
            diag->detail1 = d1;
            diag->needsTiles = uint8_t(needsTiles);
            diag->exactLinear = uint8_t(exactLinearColor);
            diag->extent = scope ? scope->pass.size : Extent{};
        }
        return {};
    };
    if (!src || src.executionMode > xMetalRenderModeGmemCompressed) return fail("null-or-mode");
    try { scope = std::make_shared<RenderScope>(); }
    catch (const std::bad_alloc &) { return fail("oom"); }
    auto &p = scope->pass;
    p.mode = RenderMode(src.executionMode);
    const auto &colors=src.colors;
    for (unsigned slot=0;slot<colors.size();++slot) {
        const auto &c=colors[slot];
        if (!c.texture) {
            if (c.resolve) return fail("orphan-resolve", slot);
            continue;
        }
        auto t=c.texture;
        if (object_getClass(t)!=xMetalTexture.class || !t.backing || (device && t.device!=device))
            return fail("color-class-or-device", slot);
        if (!device) device=t.device;
        for (unsigned j=0;j<slot;++j) if (colors[j].texture.backing==t.backing) return fail("color-alias", slot, j);
        scope->colorBackings[p.count] = t.backing;
        scope->colorRows[p.count] = uint32_t(t.bytesPerRow);
        if (p.count>=2) scope->attachments.set(PassAttachments::extraColor(p.count),t.backing);
        scope->colors.mask|=1u<<slot;
        ++p.count;
    }
    const auto logical = src.targetExtent;
    if (logical.width) {
        p.area = {0,0,logical.width,logical.height};
        p.allowClippedStores = true;
    }
    auto attach = [&](xMetalTexture *t,unsigned slot,ImageSpec &image,Usage usage) {
        ImageLayout layout{};
        if (object_getClass(t) != xMetalTexture.class || t.device != device ||
            !resolveSurface(t,image,layout) || image.usage != usage) return false;
        for (auto &c:colors) if (t.backing==c.texture.backing) return false;
        for (auto other:scope->attachments) if (t.backing == other) return false;
        scope->attachments.set(slot,t.backing);
        compressed |= layout.compressed;
        needsTiles = true;
        return true;
    };
    auto actions = [&](Attachment &a,MTLLoadAction load,MTLStoreAction store,bool resolve=false) {
        switch (load) {
        case MTLLoadActionLoad: a.load = LoadOp::Load; break;
        case MTLLoadActionClear: a.load = LoadOp::Clear; break;
        case MTLLoadActionDontCare: a.load = LoadOp::DontCare; break;
        default: return false;
        }
        switch (store) {
        case MTLStoreActionUnknown:
            if (!deferred) return false;
            *deferred=true;
            a.store=resolve ? StoreOp::Resolve : a.memoryless ? StoreOp::DontCare : StoreOp::Store;
            break;
        case MTLStoreActionStore: a.store = StoreOp::Store; break;
        case MTLStoreActionDontCare: a.store = StoreOp::DontCare; break;
        case MTLStoreActionMultisampleResolve: a.store = StoreOp::Resolve; break;
        case MTLStoreActionStoreAndMultisampleResolve: a.store = StoreOp::StoreAndResolve; break;
        default: return false;
        }
        return true;
    };
    for (unsigned i = 0; i < p.count; ++i) {
        const unsigned logicalSlot = scope->colors.logical(i);
        const auto &color=colors[logicalSlot];
        const auto texture=color.texture;
        auto &a = p.attachments[i];
        auto &image = a.image;
        ImageLayout layout{};
        if (!attachmentSurface(texture,image,layout) || image.usage != Color)
            return fail("color-surface", logicalSlot, uint32_t(texture.pixelFormat), uint32_t(texture.storageMode));
        a.memoryless = texture.storageMode == MTLStorageModeMemoryless;
        if (a.memoryless) {
            const uint32_t rowAlign = std::max(64u, 16u * layout.bytesPerPixel);
            scope->colorRows[i] = (layout.rowBytes + rowAlign - 1u) & ~(rowAlign - 1u);
        }
        needsTiles |= image.placement != Placement::Linear || a.memoryless;
        exactLinearColor |= image.exactLinearHeight;
        compressed |= layout.compressed;
        const bool planar=texture.pixelFormat==video420::rgb10Format || texture.pixelFormat==video420::rgb8Format;
        if (planar && color.store==MTLStoreActionStore) scope->planarStore=true;
        if (!actions(a,color.load,color.store,color.resolve!=nil && texture.sampleCount>1))
            return fail("color-actions", logicalSlot, uint32_t(color.load), uint32_t(color.store));
        if (logical.width && image.placement == Placement::Linear &&
            a.load == LoadOp::DontCare && a.store == StoreOp::Store) a.load = LoadOp::Load;
        const bool resolving = a.store == StoreOp::Resolve || a.store == StoreOp::StoreAndResolve;
        auto resolve = resolving ? color.resolve : nil;
        if (resolve && (!attach(resolve,PassAttachments::resolve(i),a.resolve,Color) ||
                        resolve.storageMode == MTLStorageModeMemoryless))
            return fail("color-resolve", logicalSlot, uint32_t(resolve.pixelFormat), uint32_t(resolve.storageMode));
        if (a.load == LoadOp::Clear) {
            const auto c = color.clear;
            const double channels[]{c.red,c.green,c.blue,c.alpha};
            for (unsigned j = 0; j < 4; ++j) {
                const auto value = channels[j];
                if (!std::isfinite(value) || (floatChannels(image.format) && !std::isfinite(float(value))))
                    return fail("color-clear", logicalSlot, j);
                scope->clear[i][j] = planar ? double(_Float16(std::min(1.,std::max(0.,double(value))))) : value;
            }
        }
        preferTiles |= a.load != LoadOp::Load || a.store != StoreOp::Store;
        allColorStore &= a.store == StoreOp::Store;
    }
    if (auto depth = src.depthTexture) {
        auto &a = p.attachments[p.count++];
        ImageLayout layout{};
        if (object_getClass(depth) != xMetalTexture.class || !depth.backing || (device && depth.device != device) ||
            !depthStencilSurface(depth,Depth,a.image,layout))
            return fail("depth-surface", 8u, uint32_t(depth.pixelFormat), uint32_t(depth.storageMode));
        if (!device) device = depth.device;
        for (auto &c:colors) if (depth.backing==c.texture.backing) return fail("depth-alias", 8u);
        for (auto other:scope->attachments) if (depth.backing == other) return fail("depth-alias", 8u);
        scope->attachments.set(PassAttachments::depth,depth.backing);
        compressed |= layout.compressed;
        needsTiles = true;
        a.memoryless = depth.storageMode == MTLStorageModeMemoryless;
        if (!actions(a,src.depthLoadAction,src.depthStoreAction))
            return fail("depth-actions", 8u, uint32_t(src.depthLoadAction), uint32_t(src.depthStoreAction));
        if (a.load == LoadOp::Clear) {
            if (!(src.clearDepth >= 0 && src.clearDepth <= 1)) return fail("depth-clear", 8u);
            scope->clearDepth = float(src.clearDepth);
        }
    }
    if (auto stencil = src.stencilTexture) {
        auto &a = p.attachments[p.count++];
        ImageLayout layout{};
        if (object_getClass(stencil) != xMetalTexture.class || !stencil.backing || (device && stencil.device != device) ||
            !depthStencilSurface(stencil,Stencil,a.image,layout))
            return fail("stencil-surface", 9u, uint32_t(stencil.pixelFormat), uint32_t(stencil.storageMode));
        if (!device) device = stencil.device;
        for (auto &c:colors) if (stencil.backing==c.texture.backing) return fail("stencil-alias", 9u);
        const auto depthTex = src.depthTexture;
        const bool combinedSame = depthTex &&
            stencil.backing == scope->attachments[PassAttachments::depth] &&
            depthTex.pixelFormat == MTLPixelFormatDepth32Float_Stencil8 &&
            stencil.pixelFormat == MTLPixelFormatDepth32Float_Stencil8 &&
            stencil.width == depthTex.width && stencil.height == depthTex.height &&
            stencil.sampleCount == depthTex.sampleCount && stencil.storageMode == depthTex.storageMode;
        for (unsigned j = 0; j < scope->attachments.count; ++j) {
            if (combinedSame && j == PassAttachments::depth) continue;
            if (stencil.backing == scope->attachments[j]) return fail("stencil-alias", 9u, j);
        }
        scope->attachments.set(PassAttachments::stencil,stencil.backing);
        compressed |= layout.compressed;
        needsTiles = true;
        a.memoryless = stencil.storageMode == MTLStorageModeMemoryless;
        if (!actions(a,src.stencilLoadAction,src.stencilStoreAction))
            return fail("stencil-actions", 9u, uint32_t(src.stencilLoadAction), uint32_t(src.stencilStoreAction));
        scope->clearStencil = uint8_t(src.clearStencil);
    }
    if (!p.count) return fail("no-attachments");
    auto attExtent = [](const ImageSpec &img) -> Extent {
        return {std::max(1u, img.width >> img.baseLevel), std::max(1u, img.height >> img.baseLevel)};
    };
    bool haveBase = false;
    for (uint32_t i = 0; i < p.count; ++i) {
        if (!p.attachments[i].memoryless) {
            p.size = attExtent(p.attachments[i].image);
            haveBase = true;
            break;
        }
    }
    if (!haveBase) {
        for (uint32_t i = 0; i < scope->colors.count(); ++i) {
            if (p.attachments[i].resolve.format != Format::Invalid) {
                p.size = attExtent(p.attachments[i].resolve);
                haveBase = true;
                break;
            }
        }
    }
    if (!haveBase) {
        p.size = {UINT32_MAX, UINT32_MAX};
        for (uint32_t i = 0; i < p.count; ++i) {
            const auto ext = attExtent(p.attachments[i].image);
            p.size.width = std::min(p.size.width, ext.width);
            p.size.height = std::min(p.size.height, ext.height);
        }
    }
    if (!p.size.width || !p.size.height || p.size.width == UINT32_MAX || p.size.height == UINT32_MAX)
        return fail("no-extent");
    for (uint32_t i = 0; i < p.count; ++i) {
        auto &a = p.attachments[i];
        const auto ext = attExtent(a.image);
        const uint32_t diagSlot = i < scope->colors.count() ? scope->colors.logical(i)
                                                            : (a.image.usage == Depth ? 8u : 9u);
        if (a.memoryless) {
            if (ext.width < p.size.width || ext.height < p.size.height)
                return fail("memoryless-undersized", diagSlot, ext.width, ext.height);
            if (ext.width > p.size.width || ext.height > p.size.height) {
                a.image.width = p.size.width;
                a.image.height = p.size.height;
                a.image.levels = 1;
                a.image.baseLevel = 0;
                a.image.viewLevels = 0;
                a.image.rowBytes = 0;
                a.image.offset = 0;
                a.image.placement = Placement::Tiled;
                ImageLayout croppedLayout{};
                if (!layoutImage(a.image, croppedLayout))
                    return fail("memoryless-crop-layout", diagSlot, p.size.width, p.size.height);
                if (i < scope->colors.count()) {
                    const uint32_t rowAlign = std::max(64u, 16u * croppedLayout.bytesPerPixel);
                    scope->colorRows[i] = (croppedLayout.rowBytes + rowAlign - 1u) & ~(rowAlign - 1u);
                }
            }
        } else if (ext.width != p.size.width || ext.height != p.size.height) {
            return fail("size-mismatch", diagSlot, ext.width, ext.height);
        }
    }
    const auto area = src.renderArea;
    const auto o = area.origin;
    const auto s = area.size;
    if (o.x || o.y || o.z || s.depth || s.width || s.height) {
        if (o.z || s.depth != 1 || o.x >= p.size.width || o.y >= p.size.height ||
            !s.width || s.width > p.size.width-o.x || !s.height || s.height > p.size.height-o.y)
            return fail("render-area", UINT32_MAX, uint32_t(s.width), uint32_t(s.height));
        p.area = {uint32_t(o.x),uint32_t(o.y),uint32_t(s.width),uint32_t(s.height)};
        p.allowClippedStores = false;
        needsTiles = true;
    }
    const bool requestedAutomatic = p.mode == RenderMode::Automatic;
    if (exactLinearColor && !needsTiles && p.mode == RenderMode::Automatic)
        p.mode = RenderMode::Sysmem;
    scope->sysmemEligibleClear = requestedAutomatic && !needsTiles && !compressed && !p.area.width &&
        p.count == scope->colors.count() && allColorStore && preferTiles;
    if (needsTiles) {
        if (p.mode == RenderMode::Sysmem) return fail("sysmem-needs-tiles");
        if (p.mode == RenderMode::Automatic)
            p.mode = compressed ? RenderMode::GmemCompressed : RenderMode::Gmem;
    } else if (preferTiles && p.mode == RenderMode::Automatic) {
        p.mode = compressed ? RenderMode::GmemCompressed : RenderMode::Gmem;
    }
    if (exactLinearColor && p.mode != RenderMode::Sysmem) {
        const Rect effArea = p.area.width ? p.area : Rect{0, 0, p.size.width, p.size.height};
        const uint64_t loadLastY = (effArea.y + effArea.height - 1u) | 3u;
        const uint64_t loadEndX = (effArea.x + effArea.width + 15u) & ~15u;
        for (unsigned i = 0; i < scope->colors.count(); ++i) {
            const auto &a = p.attachments[i];
            if (!a.image.exactLinearHeight || a.load != LoadOp::Load) continue;
            const auto tex = colors[scope->colors.logical(i)].texture;
            ImageLayout l{};
            if (!layoutImage(a.image, l) ||
                a.image.offset + loadLastY * a.image.rowBytes + loadEndX * l.bytesPerPixel > tex.allocatedSize)
                return fail("exact-gmem-load", scope->colors.logical(i), uint32_t(tex.allocatedSize), uint32_t(p.size.height));
        }
    }
    PassPlan selected{};
#if XMETAL_ESTIMATED_FRAGMENTS
    bool automatic = p.mode == RenderMode::Automatic;
    for (const auto &c:colors) if (c.texture && c.texture.usage!=MTLTextureUsageRenderTarget) {
        // Use the encoder's frozen strip coverage for a linear color
        // store sampled in a later pass. Keep the narrower contract for
        // caller-supplied estimates and storage, view or compact layouts.
        const auto &a = p.attachments[0];
        if (src.estimatedFragments || c.texture.usage != (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead) ||
            p.count != 1 || p.area.width || a.load != LoadOp::Load || a.store != StoreOp::Store ||
            a.image.placement != Placement::Linear || a.image.samples != 1 || a.image.exactLinearHeight ||
            c.texture.parentTexture || a.image.wholeBuffer || a.image.baseLevel || a.image.offset ||
            compactHalfRows(a.image))
            automatic = false;
    }
    const bool clearCoverage = requestedAutomatic && scope->sysmemEligibleClear && p.mode == RenderMode::Gmem;
    const bool trackCoverage = automatic || clearCoverage;
    scope->autoCoverage = trackCoverage && !src.estimatedFragments;
    if (trackCoverage && src.estimatedFragments) {
        p.estimatedFragments = src.estimatedFragments;
        if (planPass(p,selected) &&
            (selected.mode == RenderMode::Sysmem ? (!selected.clearMask || sysmemClearCapacity(p,selected))
                                                 : gmemCapacity(p,selected))) {
            if (cachedPlan) {
                cachedPlan->plan = selected;
                cachedPlan->hasCachedPlan = true;
            }
            return scope;
        }
        p.estimatedFragments = 0;
    }
#endif
    if (!planPass(p,selected)) return fail("plan-pass", UINT32_MAX, p.count, p.attachments[0].image.samples);
    if (selected.mode != RenderMode::Sysmem && !gmemCapacity(p,selected))
        return fail("gmem-capacity", UINT32_MAX, p.count, uint32_t(selected.mode));
    if (selected.mode == RenderMode::Sysmem && selected.clearMask && !sysmemClearCapacity(p,selected))
        return fail("sysmem-clear-capacity", UINT32_MAX, p.count, selected.clearMask);
    if (cachedPlan) {
        cachedPlan->plan = selected;
        cachedPlan->hasCachedPlan = true;
    }
    return scope;
}
} // namespace xmetal::driver
