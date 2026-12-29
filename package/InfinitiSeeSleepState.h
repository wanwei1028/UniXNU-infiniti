// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "QcomSmp2p.h"
#include <stdint.h>

namespace infiniti_see {

// PLK110 stock smp2p.c reads sensor type and AP state from sleepstate_see.
// The shared line can carry other traffic. A sampled transition is not proof
// of the source of an interrupt or of APSS residency.
enum class Event { Quiet, Unavailable, Baseline, Changed };

struct Observer {
    bool observed = false;
    bool valid = false;
    uint32_t value = 0;
    uint32_t restart = 0;
    int index = -1;

    Event unavailable()
    {
        const bool report = !observed || valid;
        observed = true;
        valid = false;
        return report ? Event::Unavailable : Event::Quiet;
    }

    Event sample(volatile uint32_t *in, uint32_t bytes, uint16_t local, uint16_t remote)
    {
        // The name lookup may inspect any of the sixteen published entries.
        if (!in || (reinterpret_cast<uintptr_t>(in) & 3u) || bytes < QCOM_SMP2P_ITEM_BYTES ||
            qcom_smp2p_check_in(in, local, remote)) return unavailable();

        QcomSmp2p view{};
        view.in = in;
        const uint32_t generation = in[4] & QCOM_SMP2P_FLAG_RESTART_DONE;
        const int i = qcom_smp2p_find_in(&view, "sleepstate_see");
        if (i < 0) return unavailable();
        const uint32_t word = qcom_smp2p_in_value(&view, i);
        if (qcom_smp2p_check_in(in, local, remote) ||
            qcom_smp2p_find_in(&view, "sleepstate_see") != i ||
            qcom_smp2p_in_value(&view, i) != word ||
            (in[4] & QCOM_SMP2P_FLAG_RESTART_DONE) != generation) return unavailable();

        const bool fresh = !valid || index != i || restart != generation;
        const bool changed = value != word;
        observed = valid = true;
        value = word;
        index = i;
        restart = generation;
        return fresh ? Event::Baseline : changed ? Event::Changed : Event::Quiet;
    }

    uint32_t sensor() const { return value >> 16u; }
    uint32_t apState() const { return (value >> 8u) & 0xffu; }
    uint32_t line() const { return value & 1u; }
};

} // namespace infiniti_see
