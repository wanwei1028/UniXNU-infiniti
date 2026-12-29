// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "InfinitiCpuLoad.h"

namespace infiniti_cpu {
// Observation only. Bits 0 and 1 describe PLK110's E and P domains.
// Low demand over two slow samples is evidence for investigating idle
// behavior. It grants no permission to select a performance level.
struct Demand {
    unsigned known, low, sustained, zero;
    int peak[2];
    bool report;
};

class DemandWindows {
    unsigned previousLow_ = 0, previousKnown_ = 0, previousSustained_ = 0;
    unsigned silent_ = 0;
    bool started_ = false;
public:
    bool heartbeatDue() const { return silent_ == 15; }
    Demand sample(const Load &load, uint64_t dtUs, bool verbose)
    {
        Demand out{0, 0, 0, 0, {-1, -1}, false};
        // PROCESSOR_CPU_LOAD_INFO is in 10 ms ticks. Keep this observer
        // on its one-second cadence. A delayed or missing sample is a gap.
        if (dtUs >= 900000 && dtUs <= 1500000 && load.valid <= 255) {
            for (unsigned d = 0; d < 2; ++d) {
                const unsigned first = d ? 6 : 0, end = d ? 8 : 6;
                int peak = 0, least = 1000;
                for (unsigned cpu = first; cpu < end; ++cpu) {
                    const int value = load.busy[cpu];
                    if (!(load.valid & (1u << cpu)) || value < 0 || value > 1000) {
                        peak = -1;
                        break;
                    }
                    if (value > peak) peak = value;
                    if (value < least) least = value;
                }
                if (peak < 0 || peak != load.peak[d] ||
                    load.mean[d] < least || load.mean[d] > peak) continue;
                const unsigned mask = 1u << d;
                out.known |= mask;
                out.peak[d] = peak;
                if (peak < 100) out.low |= mask;
                if (!peak) out.zero |= mask;
            }
        }
        out.sustained = previousLow_ & out.low;
        // The display may suppress its logs after three quiet callbacks.
        // Reuse its scheduled work. Never schedule another timer.
        out.report = !started_ || out.known != previousKnown_ ||
            out.sustained != previousSustained_ || (!verbose && ++silent_ >= 16);
        if (verbose || out.report) silent_ = 0;
        started_ = true;
        previousLow_ = out.low;
        previousKnown_ = out.known;
        previousSustained_ = out.sustained;
        return out;
    }
};
} // namespace infiniti_cpu
