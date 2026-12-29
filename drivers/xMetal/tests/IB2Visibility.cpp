// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "IB2Oracle.hpp"
#include <xMetal/tests/A840VisibilityAudit.hpp>

namespace xmetal::driver::ib2_test {
bool audit(const a8xx::Pass &pass, a8xx::Allocation color, const Trace &t, uint32_t draws,
           a8xx::vsc::Aperture range, const uint32_t *words)
{
    namespace v = a8xx::vsc;
    v::Plan plan{};
    const auto decision = v::plan(pass, {draws}, {}, range.maxBo, plan);
    if (pass.mode == a8xx::RenderMode::Sysmem) return decision == v::Decision::Sysmem;
    if (pass.size.width == 1272) return decision == v::Decision::TooFewTiles;
    if (decision != v::Decision::SerialAudit ||
        v::plan(pass, {draws, true}, {}, range.maxBo, plan) != v::Decision::ConcurrentUnavailable)
        return false;
    // A hypothetical, disjoint scratch range in the test aperture. No GPU
    // buffer is allocated. Only the real rendering BO and its jump are read.
    const auto bytes = plan.memory.allocation;
    const a8xx::Allocation hypothetical{range.start + range.size - bytes, bytes};
    a8xx::RenderTargets colors{};
    colors.color[0] = color;
    v::audit::Tape tape;
    if (!v::audit::inspect(pass, {draws}, {}, range, hypothetical, t.stream, colors, tape)) return false;
    uint32_t unresolved = 0, jumps = 0;
    using Kind = v::audit::Kind;
    for (const auto &record : tape) {
        if (record.kind == Kind::BinningDraw) {
            // The real body binds VS+FS and writes RENDERING_PASS on each
            // draw. The binning dependency must remain unresolved.
            if (!record.words.empty() || t.renderModes != draws) return false;
            ++unresolved;
        } else if (record.kind == Kind::TileDraw) {
            if (record.words.size() != 4 ||
                !std::equal(record.words.begin(), record.words.end(), words + t.start)) return false;
            ++jumps;
        }
    }
    return unresolved == 1 && jumps == t.replays;
}
} // namespace xmetal::driver::ib2_test
