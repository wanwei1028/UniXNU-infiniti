// SPDX-License-Identifier: BSD-2-Clause-Patent
// Synthetic test input only. This table does not describe PLK110 limits.
#pragma once
#include <stdint.h>

namespace infiniti_odm {
struct CpuRow { uint32_t maxKHz[2], boostKHz[2]; bool parkC1; };
struct GearRow { int8_t cpu, gpu; };
constexpr CpuRow kCpu[] = {{{UINT32_MAX, UINT32_MAX}, {UINT32_MAX, UINT32_MAX}, false}};
constexpr uint32_t kGpuHz[] = {
    UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX
};
constexpr GearRow kGlobal[] = {{-1, -1}, {-1, -1}};
}
