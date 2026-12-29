// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "NativeAllocation.hpp"
#include "xMetalAir.hpp"
#include <cstring>

namespace xmetal::driver {
// The owner lock spans lookup, encoding, submission and fence retirement.
// Device pipelines must have published their program before recording.
// Direct one-shot C++ probes have no pipeline and own their code for a
// single execute. They never populate the device's resident program index.
inline IOReturn Session::Staging::program(const air::Shader &shader, Allocation *&out)
{
    const auto &binary = shader.binary();
    if (!binary.code || !binary.code_bytes) return kIOReturnBadArgument;
    auto it = owner.programs_.find(&shader);
    if (it != owner.programs_.end()) {
        auto *bo = it->second;
        if (!bo || !bo->external || bo->address || bo->token || bo->surface ||
            bo->mapping.bytes < binary.code_bytes) return kIOReturnNotReady;
        out = bo;
        return kIOReturnSuccess;
    }
    if (policy != Programs::OneShot) return kIOReturnNotReady;
    if (auto error = allocate(binary.code_bytes, out)) return error;
    std::memcpy(out->address, binary.code, binary.code_bytes);
    return kIOReturnSuccess;
}
} // namespace xmetal::driver
