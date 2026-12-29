// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "A840Compute.hpp"
#include "A840Draw.hpp"
#include "A840RenderPass.hpp"
#include <algorithm>
#include <cfloat>
#include <cmath>

namespace xmetal::driver {
using RasterWords = std::array<uint32_t,35>;

struct RasterState {
    float x = 0, y = 0, width = 0, height = 0, nearZ = 0, farZ = 1;
    uint8_t cull = 0;
    bool ccw = false, clamp = false, lines = false;
    float bias = 0, slope = 0, limit = 0;

    bool dynamic() const { return width || height || cull || ccw || clamp || lines || bias || slope; }

    bool viewport(double left, double top, double w, double h, double z0, double z1, a8xx::Extent size)
    {
        if (!(std::isfinite(left) && std::isfinite(top) &&
              left >= -16384 && top >= -16384 &&
              w >= 2*FLT_MIN && h >= 2*FLT_MIN && w <= 32768 && h <= 32768 &&
              left+w <= 16384 && top+h <= 16384 &&
              z0 >= 0 && z1 >= 0 && z0 <= 1 && z1 <= 1 && float(left+w) > float(left) && float(top+h) > float(top)))
            return false;
        x = float(left); y = float(top); width = float(w); height = float(h);
        nearZ = float(z0); farZ = float(z1);
        if (!x && !y && width == size.width && height == size.height && nearZ == 0 && farZ == 1)
            width = height = 0;
        return true;
    }

    bool emit(a8xx::Extent size, RasterWords &words) const
    {
        using sm8850gpu::compute::detail::pkt4;
        using sm8850gpu::draw::detail::bits;
        const float w = width ? width : size.width, h = height ? height : size.height;
        if (!(std::isfinite(x) && std::isfinite(y) && x >= -16384 && y >= -16384 &&
              w >= 2*FLT_MIN && h >= 2*FLT_MIN && w <= 32768 && h <= 32768 &&
              x+w <= 16384 && y+h <= 16384 &&
              x+w > x && y+h > y && nearZ >= 0 && farZ >= 0 && nearZ <= 1 && farZ <= 1 && cull <= 2 &&
              std::isfinite(bias) && std::isfinite(slope) && std::isfinite(limit)))
            return false;
        const float sx = w/2, sy = h/2, ox = x+sx, oy = y+sy;
        const auto guard = [](float offset, float scale) {
            const float span = (32767.f - std::fabs(offset)) / scale;
            if (!(span > 0.f)) return 0u;
            const auto f = bits(span);
            const auto exp = int((f >> 23) & 0xffu) - 127;
            if (exp < 0) return 0u;
            return exp >= 8 ? 511u : (uint32_t(exp)<<6) | ((f>>17) & 63);
        };
        const int32_t limitX = int32_t(size.width ? size.width : 1u) - 1;
        const int32_t limitY = int32_t(size.height ? size.height : 1u) - 1;
        const int32_t minX = std::clamp<int32_t>(int32_t(std::floor(x)), 0, limitX);
        const int32_t minY = std::clamp<int32_t>(int32_t(std::floor(y)), 0, limitY);
        const int32_t maxX = std::clamp<int32_t>(int32_t(std::ceil(x + w)) - 1, minX, limitX);
        const int32_t maxY = std::clamp<int32_t>(int32_t(std::ceil(y + h)) - 1, minY, limitY);
        const float lo = clamp ? std::min(nearZ,farZ) : 0, hi = clamp ? std::max(nearZ,farZ) : 1;
        const auto mode = lines ? 2u : 3u;
        words = {pkt4(0x82d0,6),bits(ox),bits(sx),bits(oy),bits(-sy),bits(nearZ),bits(farZ-nearZ),
                 pkt4(0x8270,2),uint32_t(minX) | (uint32_t(minY)<<16),
                 uint32_t(maxX) | (uint32_t(maxY)<<16),
                 pkt4(0x80c0,2),bits(lo),bits(hi),pkt4(0x88b0,1),bits(lo),pkt4(0x88c0,1),bits(hi),
                 pkt4(0x8205,1),guard(ox,sx) | (guard(oy,sy)<<10),
                 pkt4(0x8209,1),0x2010u | (ccw ? 0u : 4u) | cull | (bias || slope ? 0x800u : 0),
                 pkt4(0x8200,1),clamp ? 0xe6u : 0xe0u,
                 pkt4(0x808a,3),bits(slope),bits(bias),bits(limit),
                 pkt4(0x930e,1),mode,pkt4(0x9812,1),mode,pkt4(0x8211,1),mode,pkt4(0x9306,1),mode};
        return true;
    }
};
} // namespace xmetal::driver
