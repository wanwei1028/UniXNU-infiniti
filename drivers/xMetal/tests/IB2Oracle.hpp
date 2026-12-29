// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "A840Visibility.hpp"
#include <xMetal/tests/A8xxRenderOracle.hpp>
#include <array>
#include <algorithm>


// The untextured passVertex/passFragment test path only. No code dispatch
// and no emulated shader results. Decode the actual retired BO independently
// from A840Draw and NativeRenderStream packet builders.
namespace xmetal::driver::ib2_test {
struct Expected {
    a8xx::Pass pass{};
    uint64_t vertex = 0, vs = 0, fs = 0;
    uint32_t draws = 0, leadingDefault = 0;
};
struct Trace {
    a8xx::DrawStream stream{};
    uint32_t replays = 0, renderModes = 0, overrides = 0, clips = 0;
    size_t start = SIZE_MAX, command = SIZE_MAX, scissor = SIZE_MAX, mode = SIZE_MAX;
};

// A8xx type-4/type-7 lengths, parity and reserved bits from adreno_pm4.xml.
template<typename F>
bool walk(const uint32_t *p, size_t n, F visit)
{
    auto parity = [](uint32_t v) { return uint32_t(!__builtin_parity(v)); };
    if (!p || !n) return false;
    for (size_t offset = 0; offset < n;) {
        const auto h = p[offset];
        const bool reg = h >> 28 == 4;
        const auto count = reg ? h & 127u : h & 16383u;
        const auto key = reg ? (h >> 8) & 0x3ffffu : (h >> 16) & 127u;
        const auto canonical = reg ?
            (0x40000000u | (parity(key) << 27) | (key << 8) | (parity(count) << 7) | count) :
            (0x70000000u | (parity(key) << 23) | (key << 16) | (parity(count) << 15) | count);
        if ((reg && !count) || h != canonical || count >= n - offset ||
            !visit(offset, reg, key, p + offset + 1, count)) return false;
        offset += 1 + count;
    }
    return true;
}

inline uint64_t address(const uint32_t *p) { return p[0] | (uint64_t(p[1]) << 32); }
inline a8xx::Rect clip(uint32_t i)
{
    return {16u * (i % 64), 8u * i, 64, 32};
}

inline bool body(const uint32_t *p, size_t n, const Expected &e, Trace &t)
{
    uint32_t draw = 0, seen = 0;
    const bool good = walk(p, n, [&](size_t pos, bool reg, uint32_t key, const uint32_t *v, uint32_t len) {
        if (draw >= e.draws) return false;
        if (!reg) {
            // CP_DRAW_INDX_OFFSET only. No waits, nested IBs, markers or
            // cache operations in a replayed, untextured body.
            if (key != 0x38 || len != 3 || v[0] != 0x184 || v[1] != 1 || v[2] != 3 ||
                seen != 63) return false;
            t.command = pos;
            ++draw;
            seen = 0;
            return true;
        }
        // The first default-scissored draw must restore the full target on
        // every jump. A single-use child may inherit its root's full screen.
        if (!seen) {
            const bool needsClip = draw >= e.leadingDefault || (!draw && t.replays > 1);
            if (needsClip != (key == 0x8240)) return false;
            if (!needsClip) seen = 1;
        }
        auto once = [&](uint32_t bit) {
            const bool unique = !(seen & bit);
            seen |= bit;
            return unique;
        };
        switch (key) {
        case 0x8240: { // GRAS_SC_SCREEN_SCISSOR, never the tile window.
            const auto r = draw >= e.leadingDefault ? clip(draw) :
                a8xx::Rect{0, 0, e.pass.size.width, e.pass.size.height};
            ++t.clips;
            t.scissor = pos;
            return once(1) && len == 2 && v[0] == (r.x | (r.y << 16)) &&
                   v[1] == (r.x + r.width - 1u | ((r.y + r.height - 1u) << 16));
        }
        case 0xa007: // VFD_RENDER_MODE, RENDERING_PASS. Not a binning VS.
            ++t.renderModes;
            t.mode = pos;
            return once(2) && len == 1 && v[0] == 0;
        case 0xa81b: return once(4) && len == 3 && address(v+1) == e.vs;
        case 0xa982: return once(8) && len == 3 && address(v+1) == e.fs;
        case 0xa010: return once(16) && len == 3 && address(v) == e.vertex &&
                            v[2] == (draw + 3) * 32;
        case 0xa00e: return once(32) && len == 2 && v[0] == draw && !v[1];
        case 0x8235: case 0x8236: case 0x88e5: case 0x8890: return false;
        default: return true;
        }
    });
    return good && draw == e.draws && !seen && t.renderModes == draw;
}

inline bool decode(const uint32_t *words, uint64_t base, size_t bytes, size_t count,
                   const Expected &e, Trace &out)
{
    if (!words || !base || !bytes || bytes % 4 || !count || count > bytes / 4 ||
        !e.draws || !e.vertex || !e.vs || !e.fs || e.vs == e.fs) return false;
    Trace t{};
    const bool tiled = e.pass.mode != a8xx::RenderMode::Sysmem;
    uint32_t calls = 0;
    uint64_t child = 0;
    if (!walk(words, count, [&](size_t at, bool reg, uint32_t key, const uint32_t *v, uint32_t n) {
        if (reg) return true;
        if (key == 0x38) return false;
        if (key == 0x64) {
            if (n != 1 || *v != 1) return false;
            ++t.overrides;
        }
        if (key != 0x3f) return true;
        if (n != 3 || !v[2] || v[2] > 0xfffff) return false;
        if (calls && (child != address(v) || t.stream.bodyWords != v[2])) return false;
        ++calls;
        t.start = at;
        child = address(v);
        t.stream.bodyWords = v[2];
        return true;
    })) return false;
    if (!calls || child < base || (child - base) % 4 || child - base > bytes ||
        (child - base) / 4 < count || (child - base) / 4 > 0xfffff ||
        t.stream.bodyWords > (bytes - (child - base)) / 4) return false;
    t.stream.base = base;
    t.stream.bytes = bytes;
    t.stream.rootCapacity = uint32_t((child - base) / 4);
    if (!a8xx::validStream(t.stream)) return false;
    if (tiled) {
        a8xx::PassPlan plan{};
        if (!a8xx::planPass(e.pass, plan)) return false;
        const auto &a = plan.area;
        const auto &size = plan.tiles.tile;
        if (!size.width || !size.height) return false;
        t.replays = ((a.x + a.width - 1) / size.width - a.x / size.width + 1) *
                    ((a.y + a.height - 1) / size.height - a.y / size.height + 1);
    } else t.replays = 1;
    if (calls != t.replays || t.overrides != t.replays ||
        !body(words + t.stream.rootCapacity, t.stream.bodyWords, e, t)) return false;
    out = t;
    return true;
}

// Mesa declarations stay in a separate host-only TU.
bool audit(const a8xx::Pass &, a8xx::Allocation, const Trace &, uint32_t,
           a8xx::vsc::Aperture, const uint32_t *);
} // namespace xmetal::driver::ib2_test
