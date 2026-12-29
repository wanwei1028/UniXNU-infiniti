// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "A840TransformedDraw.hpp"
#include <algorithm>
#include <tuple>

namespace xmetal::driver {
// Upper bound on the *child* only. The direct pass header, attachments,
// raster state and both cache waits remain outside the replayed interval.
// No code bytes, uniforms or untrusted Metal buffers are read here.
inline uint32_t ib2Capacity(const xMetalBinary &v, const xMetalBinary &f,
                            bool transformed) noexcept
{
    namespace d = sm8850gpu::draw;
    namespace g = sm8850gpu::graphics;
    constexpr auto full = d::maxWords - sm8850gpu::context::prefixWords;
    // One screen scissor, CP_DRAW_INDX_OFFSET, optionally the descriptor
    // base registers and the two CP_LOAD_STATE6_FRAG packets.
    const uint32_t tail = 3 + 4 + (f.texture_count ? 16 : 2);
    if (!transformed) {
        // beginShaders, one word per linkage pair plus their headers,
        // two 64-bit program bases, vertex binding, first vertex and empty VS table.
        constexpr auto regs = std::tuple_size_v<decltype(g::Linkage::words)>;
        return 20 + 2 * regs + 4 + 4 + 3 + 2 + tail;
    }

    // A840TransformedDraw::shaders emits 192 fixed words, 10 per active
    // attribute, and one two-word register per pair and per quad of VPC
    // entries. Reserve every representable VPC entry, without relinking.
    constexpr uint32_t count = XMETAL_IR3_LINK_LIMIT;
    if (v.attribute_count > g::transformed::maxAttributes || f.uav_count > 2) return full;
    uint64_t words = 192 + 10 * v.attribute_count + (v.texture_count ? 16 : 2) +
                     2 * ((count + 1) / 2 + (count + 3) / 4) + tail;
    if (v.graphics_bindless || f.graphics_bindless)
        words += 4 + 3 * (unsigned(v.graphics_bindless) + unsigned(f.graphics_bindless));
    if (f.uav_count) words += 19; // Two Z modes and USIZE set/reset, UAV base and CP_LOAD_STATE6.
    for (const auto *stage : {&v, &f}) {
        if (stage->uniform_range_count > XMETAL_IR3_UNIFORM_RANGES) return full;
        for (uint32_t i = 0; i < stage->uniform_range_count; ++i) {
            const auto n = stage->uniform_ranges[i].constant_bytes;
            if (n & 3) return full;
            words += 4 + n / 4; // Header and three parameters, then payload.
        }
    }
    // The full packet planner and append retain their own bounds checks.
    return uint32_t(std::min<uint64_t>(words, full));
}
} // namespace xmetal::driver
