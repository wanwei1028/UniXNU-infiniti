// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <stdint.h>

namespace infiniti {
constexpr uint64_t gpuZapCarveoutBase = 0x9959a000ULL;
constexpr uint32_t gpuZapCarveoutSize = 0x2000U;
constexpr uint64_t videoFirmwareCarveoutBase = 0x9a600000ULL;
constexpr uint32_t videoFirmwareCarveoutSize = 0x00800000U;
constexpr uint64_t smemCarveoutBase = 0x81d00000ULL;
constexpr uint32_t smemCarveoutSize = 0x00200000U;
}
