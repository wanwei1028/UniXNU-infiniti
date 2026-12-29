// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "Sm8850GmuProtocol.h"

// Gen8.2.1 GMUCX diagnostics. The resident command queue is read only at
// adoption, after Stage1 has completed its synchronous, non-wrapping boot
// transactions. A selector alone does not establish an IFPC negotiation.
namespace infiniti_gpu_ifpc {
using namespace sm8850gpu;

// OnePlus KGSL adreno_hfi.h, adreno_gen8_gmu.c and kgsl_gmu_core.h.
constexpr uint32_t featureCtrl = 11, featureIfpc = 9, featureMinbw = 20;
constexpr uint32_t ifpcHysteresis = 0x1680, minbwData = 0x11e00;
enum class Level : uint32_t { Active = 0, Ifpc = 3, Minbw = 6, Unknown = UINT32_MAX };

// Restrict a match to this board's exact boot grammar and stock hysteresis.
// A changed protocol, missing command history or stale tail is inconclusive.
// Never advance queue positions, issue a vote or use this as a power lease.
template<class Io>
Level bootTarget(const Io &io, unsigned sequence)
{
    constexpr unsigned fixed = sizeof(hfiSequence) / sizeof(*hfiSequence);
    if (sequence < fixed || sequence > fixed + 2) return Level::Unknown;
    const unsigned end = io.load(17);
    if (!end || end >= 1024 || end % 4 || io.load(16) != end) return Level::Unknown;
    unsigned at = 0, seq = 0;
    const auto packet = [&](unsigned id, unsigned words) {
        const unsigned padded = (words + 3) & ~3U;
        if (padded > end - at || io.load(1024 + at) != messageHeader(id, words, ++seq)) return false;
        at += padded;
        return true;
    };
    if (!packet(hfiPerf, perfWords) || !packet(hfiBw, sizeof(Bandwidth) / 4)) return Level::Unknown;
    const auto feature = [&](unsigned id, unsigned data) {
        const unsigned start = 1024 + at;
        return packet(featureCtrl, 4) && io.load(start + 1) == id &&
            io.load(start + 2) == 1 && io.load(start + 3) == data;
    };
    // HWSCHED negotiates IFPC before MINBW. A MINBW vote without its
    // prerequisite must never be reported as a successful handoff.
    if (sequence > fixed && !feature(featureIfpc, ifpcHysteresis)) return Level::Unknown;
    if (sequence > fixed + 1 && !feature(featureMinbw, minbwData)) return Level::Unknown;
    if (!packet(hfiCore, 2) || !packet(hfiStart, 1) || !packet(hfiDcvs, 4) ||
        seq != sequence || at != end || io.load(16) != end || io.load(17) != end) return Level::Unknown;
    return sequence == fixed ? Level::Active : sequence == fixed + 1 ? Level::Ifpc : Level::Minbw;
}

struct Power {
    uint32_t rpmh = UINT32_MAX, gfx = UINT32_MAX;
    // KGSL gen8_gmu_wait_for_lowest_idle requires both the target RPMh
    // state and GDSC or GX clock off. Reject transitions and failed MMIO.
    constexpr bool atIdle(Level target, Power prior) const {
        return (target == Level::Ifpc || target == Level::Minbw) &&
            rpmh == uint32_t(target) && rpmh == prior.rpmh &&
            gfx != UINT32_MAX && prior.gfx != UINT32_MAX &&
            (gfx & 3U) && !((gfx ^ prior.gfx) & 3U);
    }
};
}
