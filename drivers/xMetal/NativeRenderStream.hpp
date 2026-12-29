// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "NativeAllocation.hpp"
#include "A840CommandStream.hpp"
#include "A840RenderPass.hpp"
#include "A840Depth.hpp"
#include "A840Blend.hpp"
#include "A840Draw.hpp"
#include "System/Raster.hpp"
#if XMETAL_VSC
#include "NativeBinning.hpp"
#endif
#include <cstring>
#include <optional>
#include <vector>

namespace xmetal::driver {
class InlineData;
// This builder is used only under the Session lock. The destination is a
// private, GPU-read-only BO, owned by Staging until the single fence retires.
// One IB1 establishes render state. Its IB2 holds every ordered draw body.
struct NativeRenderStream {
    Allocation &bo;
    const uint32_t rootCapacity;
    const bool replay;
    uint32_t bodyWords = 0, draws = 0;
    uint32_t width = 0, height = 0;
    size_t prefix = 0, tail = 0, targetsBegin = 0;
    bool tiled = false, depth = false, stencil = false, dynamicRaster = false, explicitScissor = false;
    unsigned blendColors = 0;
    a8xx::FramebufferInputs inputs{};
    a8xx::DepthOrder lrz = a8xx::DepthOrder::None;
    std::shared_ptr<const InlineData> inlineVertices{};
    Allocation *vertexSnapshot = nullptr;
    struct HostBytesEntry {
        const Allocation *bo = nullptr;
        const void *bytes = nullptr;
    };
    std::array<HostBytesEntry, 16> hostBytesCache{};
    unsigned hostBytesCount = 0;
    void *mirrorOwner = nullptr;
    uint32_t mirrorGen = 0;
#if XMETAL_VSC
    NativeBinning *binning = nullptr;
#endif
    uint32_t *data() { return static_cast<uint32_t *>(bo.address); }

    struct MirrorSlot {
        uint32_t value, gen;
    };
    struct RegisterMirror {
        static constexpr uint32_t kSize = 0x10000;
        std::vector<MirrorSlot> slot = std::vector<MirrorSlot>(kSize, MirrorSlot{0, 0});
        uint32_t last = 0;
        uint32_t newGen() {
            if (++last == 0) {
                std::fill(slot.begin(), slot.end(), MirrorSlot{0, 0});
                last = 1;
            }
            return last;
        }
    };
    static RegisterMirror &threadMirror() {
        static thread_local RegisterMirror mirror;
        return mirror;
    }
    static bool isVolatileReg(uint32_t reg) noexcept {
        if (reg == 0xab1fu || reg == 0xa9c0u || reg == 0xab08u || reg == 0xab06u || reg == 0xab07u) return true;
        if (reg == 0xa007u || reg == 0xa008u) return true;
        if (reg >= 0xa00eu && reg <= 0xa08fu) return true;
        if (reg == 0x9b09u || reg == 0x931au || reg == 0x90c1u) return true;
        if (reg == 0x8086u || reg == 0x8898u) return true;
        return false;
    }
    void resetMirror() {
        auto &mirror = threadMirror();
        mirrorOwner = &mirror;
        mirrorGen = mirror.newGen();
    }
    void emitDeduped(uint32_t *&dst, const uint32_t *src, size_t count, bool allowSkip) {
        auto &mirror = threadMirror();
        if (mirrorOwner != &mirror || mirrorGen == 0) {
            mirrorOwner = &mirror;
            mirrorGen = mirror.newGen();
        }
        uint32_t gen = mirrorGen;
        for (size_t i = 0; i < count; ) {
            const uint32_t h = src[i];
            const uint32_t type = h >> 28;
            if (type == 4) {
                const uint32_t reg = (h >> 8) & 0x3ffffu;
                const uint32_t len = h & 0x7fu;
                if (!len || len > count - i - 1) {
                    std::memcpy(dst, src + i, (count - i) * 4);
                    dst += count - i;
                    mirrorGen = mirror.newGen();
                    return;
                }
                bool redundant = allowSkip && reg < RegisterMirror::kSize && len <= RegisterMirror::kSize - reg;
                if (redundant) {
                    for (uint32_t k = 0; k < len; ++k) {
                        const uint32_t r = reg + k;
                        if (isVolatileReg(r) || mirror.slot[r].gen != gen || mirror.slot[r].value != src[i + 1 + k]) {
                            redundant = false;
                            break;
                        }
                    }
                }
                if (!redundant) {
                    std::memcpy(dst, src + i, (1 + len) * 4);
                    dst += 1 + len;
                    if (reg < RegisterMirror::kSize) {
                        const uint32_t limit = std::min<uint32_t>(len, RegisterMirror::kSize - reg);
                        for (uint32_t k = 0; k < limit; ++k) {
                            const uint32_t r = reg + k;
                            if (!isVolatileReg(r)) mirror.slot[r] = MirrorSlot{src[i + 1 + k], gen};
                        }
                    }
                }
                i += 1 + len;
            } else if (type == 7) {
                const uint32_t op = (h >> 16) & 0x7fu;
                const uint32_t len = h & 0x3fffu;
                if (len > count - i - 1) {
                    std::memcpy(dst, src + i, (count - i) * 4);
                    dst += count - i;
                    mirrorGen = mirror.newGen();
                    return;
                }
                std::memcpy(dst, src + i, (1 + len) * 4);
                dst += 1 + len;
                if (op != 0x38u && op != 0x30u && op != 0x32u && op != 0x34u &&
                    op != 0x36u && op != 0x73u && op != 0x10u) {
                    gen = mirror.newGen();
                    mirrorGen = gen;
                }
                i += 1 + len;
            } else {
                std::memcpy(dst, src + i, (count - i) * 4);
                dst += count - i;
                mirrorGen = mirror.newGen();
                return;
            }
        }
    }

    // Screen scissor belongs to an individual draw. Window scissor
    // belongs to the tile loop. Never patch the shared IB2 between tiles.
    static bool clip(sm8850gpu::draw::Commands &image, a8xx::Extent size, a8xx::Rect rect)
    {
        a8xx::Scissor words{};
        if (!a8xx::screenScissor(size,rect,words) || image.words > image.commands.size() - words.size() ||
            image.drawBegin >= image.drawEnd || image.drawEnd >= image.words) return false;
        auto *p = image.commands.data() + image.drawBegin;
        std::memmove(p + words.size(), p, (image.words - image.drawBegin) * 4);
        std::memcpy(p, words.data(), sizeof(words));
        image.drawEnd += words.size();
        image.words += words.size();
        return true;
    }

    IOReturn append(const sm8850gpu::draw::Commands &image, a8xx::Extent size,
                    const std::optional<a8xx::Rect> &rect, const a8xx::DepthStencil &tests = {},
                    const RasterState &raster = {}, const a8xx::BlendState &blend = {},
                    bool framebufferFetch = false, bool emitPrologue = true)
    {
        if (!bo.address || image.words > image.commands.size() ||
            (emitPrologue ? image.targetsBegin <= sm8850gpu::context::prefixWords
                          : (!draws || image.targetsBegin != 0 || size.width != width || size.height != height)) ||
            image.targetsBegin >= image.rasterBegin || image.rasterBegin >= image.drawBegin ||
            image.drawBegin >= image.drawEnd || image.drawEnd >= image.words)
            return kIOReturnBadArgument;
        const auto header = image.drawBegin, suffix = image.words - image.drawEnd;
        // An IB2 jump preserves the previous tile's last screen scissor.
        // The first draw of a replayed child must establish its own value.
        // Write it directly into the child, never into each tile's root.
        const bool setClip = rect.has_value() || explicitScissor || (!draws && replay);
        a8xx::Scissor scissor{};
        if (setClip && !a8xx::screenScissor(size, rect.value_or(a8xx::Rect{0,0,size.width,size.height}), scissor))
            return kIOReturnBadArgument;
        a8xx::DepthCommands state{};
        a8xx::DepthStencil effective = tests;
        if (raster.bias != 0.0f || raster.slope != 0.0f || raster.clamp)
            effective.depthBiasOrClamp = true;
        const bool lrzWrite = (lrz != a8xx::DepthOrder::None) && !blend.active() &&
                              effective.order() == lrz;
        if ((depth || stencil || effective.write || effective.stencil || effective.bounded() ||
             effective.writesDepth || effective.compare != a8xx::Compare::Always) &&
            !a8xx::depthCommands(effective,depth,stencil,lrz,state,lrzWrite)) return kIOReturnBadArgument;
        const auto body = image.drawEnd - header;
        RasterWords viewport{};
        if (dynamicRaster ? !raster.emit(size,viewport) : raster.dynamic()) return kIOReturnBadArgument;
        a8xx::BlendCommands color{};
        if (blendColors ? !a8xx::blendCommands(blend,blendColors,color) : blend.active()) return kIOReturnBadArgument;
        const bool ordered = !draws && inputs.mask;
        const uint32_t fetchBarrier = draws && framebufferFetch ?
            sm8850gpu::context::framebufferFetchBarrierWords(tiled) : 0;
        const auto words = body + fetchBarrier + (ordered ? inputs.order.size() : 0) + (setClip ? scissor.size() : 0) +
                           state.words + color.words + (dynamicRaster ? viewport.size() : 0);
        if ((emitPrologue ? header + 4 + suffix : prefix + 4 + suffix) > rootCapacity || words > 0xfffff - bodyWords ||
            (uint64_t(rootCapacity) + bodyWords + words) * 4 > bo.mapping.bytes)
            return kIOReturnNoSpace;
        const auto *p = image.commands.data();
        if (!draws) {
            prefix = header;
            tail = suffix;
            targetsBegin = image.targetsBegin;
            width = size.width;
            height = size.height;
            std::memcpy(data(), p, header * 4);
            std::memcpy(data() + prefix + 4, p + image.drawEnd, tail * 4);
        } else if (emitPrologue) {
            if (header != prefix || suffix != tail || targetsBegin != image.targetsBegin ||
                std::memcmp(data(), p, header * 4) ||
                std::memcmp(data() + prefix + 4, p + image.drawEnd, tail * 4))
                // No descriptor, pass state or attachment change across the IB2.
                return kIOReturnUnsupported;
        } else if (header != prefix - targetsBegin || suffix != tail ||
                   std::memcmp(data() + targetsBegin, p, header * 4) ||
                   std::memcmp(data() + prefix + 4, p + image.drawEnd, tail * 4)) {
            return kIOReturnUnsupported;
        }
        auto *startDst = data() + rootCapacity + bodyWords;
        auto *dst = startDst;
        const bool allowSkip = draws > 0;
        if (!allowSkip) resetMirror();
        if (fetchBarrier) {
            uint32_t emitted = 0;
            if (!sm8850gpu::context::emitFramebufferFetchBarrier(dst, fetchBarrier, emitted, tiled) ||
                emitted != fetchBarrier)
                return kIOReturnInternalError;
            dst += emitted;
            resetMirror();
        }
        if (ordered) emitDeduped(dst, inputs.order.data(), inputs.order.size(), allowSkip);
        if (dynamicRaster) emitDeduped(dst, viewport.data(), viewport.size(), allowSkip);
        if (color.words) emitDeduped(dst, color.data.data(), color.words, allowSkip);
        if (state.words) emitDeduped(dst, state.data.data(), state.words, allowSkip);
        if (setClip) emitDeduped(dst, scissor.data(), scissor.size(), allowSkip);
        emitDeduped(dst, p + header, body, allowSkip);
        explicitScissor = rect.has_value();
        bodyWords += uint32_t(dst - startDst);
        ++draws;
        return kIOReturnSuccess;
    }

    IOReturn finishTiles(const a8xx::Pass &pass, const a8xx::RenderTargets &targets,
                         NativeAdrenoAbiSubmitBuffer &ib)
    {
        const auto &m = bo.mapping;
        if (!bo.address || (draws && prefix <= targetsBegin)) return kIOReturnBadArgument;
        // Keep the context, attachment state and viewport. Drop the sysmem
        // partition, DIRECT_RENDER marker, sysmem dimensions and draw tail.
        constexpr auto common = sm8850gpu::context::commonWords;
        if (draws) std::memmove(data() + common, data() + targetsBegin, (prefix - targetsBegin) * 4);
        else std::memcpy(data(), sm8850gpu::context::prefix.data(), 4 * common);
        auto used = uint32_t(common + prefix - targetsBegin);
        const a8xx::DrawStream stream{m.gpuAddr, m.bytes, rootCapacity, bodyWords, inputs.mask};
#if XMETAL_VSC
        if (binning) {
            if (draws != binning->serial.draws ||
                !a8xx::vsc::emit(pass, targets, stream, data(), used, binning->serial))
                return kIOReturnBadArgument;
        } else
#endif
        if (!a8xx::emitGmem(pass, targets, stream, data(), used))
            return kIOReturnBadArgument;
        ib = {m.handle, m.gpuAddr, size_t(used) * 4};
        return kIOReturnSuccess;
    }

    IOReturn finish(NativeAdrenoAbiSubmitBuffer &ib)
    {
        const auto &m = bo.mapping;
        a8xx::Indirect packet{};
        if (!draws || !bo.address || !a8xx::indirect({m.gpuAddr, m.bytes, rootCapacity, bodyWords}, packet))
            return kIOReturnBadArgument;
        std::memcpy(data() + prefix, packet.data(), sizeof(packet));
        ib = {m.handle, m.gpuAddr, (prefix + packet.size() + tail) * 4};
        return kIOReturnSuccess;
    }
};
} // namespace xmetal::driver
