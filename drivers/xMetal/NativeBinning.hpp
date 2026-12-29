// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "A840Binning.hpp"
#include "NativeTransformed.hpp"
#include <optional>
#include <vector>

namespace xmetal::driver {
struct NativeBinning {
    a8xx::vsc::Serial serial{};
    xMetalBinningView vs{};
    uint64_t code = 0;
    uint32_t capacity = 0;
    void *mirrorOwner = nullptr;
    uint32_t mirrorGen = 0;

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
    void emitDeduped(uint32_t *&dst, const uint32_t *src, size_t count, bool allowSkip) {
        auto &mirror = threadMirror();
        if (!allowSkip || mirrorOwner != &mirror || mirrorGen == 0) {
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

    // The draw planner has already validated all vertex and uniform bounds.
    bool append(const sm8850gpu::draw::transformed::Pass &d, const air::Shader &shader,
                const std::optional<a8xx::Rect> &clip, uint32_t *root, const RasterState *raster = nullptr)
    {
        return append(d, shader, vs, code, clip, root, raster);
    }

    bool append(const sm8850gpu::draw::transformed::Pass &d, const air::Shader &shader,
                const xMetalBinningView &drawVs, uint64_t drawCode,
                const std::optional<a8xx::Rect> &clip, uint32_t *root, const RasterState *raster = nullptr)
    {
        namespace draw = sm8850gpu::draw;
        geometry::Pipeline p{};
        if (!drawCode || !geometry::vertex(shader,d.layout,p) || drawVs.attribute_count > p.attributeCount ||
            drawVs.input_count > p.attributeCount || drawVs.system_components || !drawVs.active_inputs ||
            !drawVs.merged_registers || drawVs.half_registers || drawVs.position_reg > 248) return false;
        draw::Commands child{};
        draw::detail::Writer w{child};
        if (raster) {
            RasterWords state{};
            if (!raster->emit({d.width,d.height}, state)) return false;
            for (auto x : state) w.word(x);
        }
        a8xx::Scissor words{};
        if (!a8xx::screenScissor({d.width,d.height},clip.value_or(a8xx::Rect{0,0,d.width,d.height}),words))
            return false;
        for (auto x : words) w.word(x);
        w.reg(0xab00,{5});
        w.reg(0xab1f,{0x1f});
        w.reg(0x9305,{1});
        w.reg(0xa007,{1});
        w.reg(0xa009,{3});
        w.reg(0xab04,{0});
        w.reg(0xab03,{0});
        w.reg(0xa980,{0});
        w.reg(0xa823,{0x100u | (shader.binary().texture_count << 9) | (shader.binary().sampler_count << 17)});
        w.reg(0xa827,{0x100u | (drawVs.program_constant_vec4s >> 2)});
        for (auto reg : {0xa83f,0xa867,0xa898,0xa83b,0xa863,0xa894}) w.reg(reg,{0});
        w.reg(0xa800,{0x100000u | (drawVs.full_registers<<7) | (drawVs.branch_stack<<13) |
                      (uint32_t(drawVs.early_preamble)<<21)});
        w.reg(0xa824,{drawVs.instruction_groups});
        w.reg(0xa81b,{0,uint32_t(drawCode),uint32_t(drawCode>>32)});
        w.reg(0xa81e,{0,0,0,0});
        w.reg(0xa825,{0});
        w.reg(0xa82d,{0});
        w.reg(0x9b09,{6});
        w.reg(0xa008,{6});
        w.reg(0x931a,{6});
        w.reg(0x90c1,{0});
        w.reg(0xa000,{drawVs.attribute_count | (drawVs.attribute_count<<8)});
        w.reg(0x9b0c,{drawVs.attribute_count});
        w.reg(0xa001,{0xfcfcfcfc});
        w.reg(0xa006,{0});
        w.reg(0x9b06,{0});
        w.reg(0x8213,{2});
        for (uint32_t i=0; i<drawVs.attribute_count; ++i) {
            const auto &a = p.fetch[i];
            const auto end = d.vertices.begin()+d.bufferCount;
            const auto v = std::find_if(d.vertices.begin(),end,[&](const auto &x){return x.index==a.binding;});
            if (v == end) return false;
            const auto base = v->binding.bo.gpuAddr + v->offset;
            const bool instanced = (a.instruction & 0x00020000u) != 0;
            const uint32_t divisor = a.divisor ? a.divisor : 1u;
            const auto extent = (d.indices && !instanced) ? v->binding.length - v->offset :
                (instanced ? (uint64_t(d.firstInstance) + d.instanceCount - 1) / divisor :
                    uint64_t(d.firstVertex) + d.vertexCount - 1) * a.stride + a.extent;
            if (extent > UINT32_MAX || extent > v->binding.length - v->offset) return false;
            w.reg(0xa010+4*i,{uint32_t(base),uint32_t(base>>32),uint32_t(extent),a.stride});
            w.reg(0xa090+2*i,{a.instruction,a.divisor ? a.divisor : 1u});
            const auto &input = drawVs.inputs[i];
            w.reg(0xa0d0+i,{(drawVs.active_inputs & (1ull<<i)) ?
                uint32_t(input.mask) | (uint32_t(input.reg)<<4) : 0xfc0u});
        }
        w.reg(0xa00e,{d.vertexOffset(),d.firstInstance});
        w.reg(0xa802,{1});
        w.reg(0xa803,{drawVs.position_reg | 0xf00u});
        w.reg(0xa813,{0});
        w.reg(0x9300,{0xff0004});
        w.reg(0x9307,{0xffff00});
        w.reg(0x8201,{0});
        w.reg(0x930a,{0xffffff});
        w.reg(0x820e,{0});
        w.reg(0x9b02,{4});
        w.reg(0x9252,{~0u,~0u,~0u,~0u});
        w.reg(0x9303,{0xff01ff00});
        const auto *vt = d.vertexTable();
        draw::detail::textureTable(w, vt ? vt->bo.gpuAddr : 0, shader.interpolated().descriptorCount(), true);
        uint64_t scratchAddr = d.uniformScratch ? d.uniformScratch->bo.gpuAddr + d.uniformScratchOffset : 0;
        draw::transformed::implementation::constants(w, shader.binary(), d.vs, false, scratchAddr);
        draw::transformed::implementation::emitDraw(w,d);
        auto &ib = serial.bins;
        if (w.failed || child.words > capacity - ib.bodyWords) return false;
        auto *startDst = root + ib.rootCapacity + ib.bodyWords;
        auto *dst = startDst;
        emitDeduped(dst, child.commands.data(), child.words, serial.draws > 0);
        ib.bodyWords += uint32_t(dst - startDst);
        ++serial.draws;
        return true;
    }
};
} // namespace xmetal::driver
