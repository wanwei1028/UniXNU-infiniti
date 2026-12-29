// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <stdint.h>

namespace xmetal::driver {
// Cumulative since session open. Count a draw once if it prepared at
// least one eligible table. A hit draw reused one or more such pages.
struct NativeDescriptorStats {
    uint64_t draws = 0, hitDraws = 0;
    uint64_t pages = 0, hits = 0, excess = 0;
    uint64_t packed = 0; // Additional PS tables sharing a page within one submission.
    uint32_t pending = 0, peak = 0, idle = 0;
    // Successful CPU snapshots sharing GPU reads, or first wait reason
    // per snapshot request. These count neither callbacks nor GPU jobs.
    uint64_t readShared = 0, readProducer = 0, readOutput = 0, readImport = 0;
};
} // namespace xmetal::driver
