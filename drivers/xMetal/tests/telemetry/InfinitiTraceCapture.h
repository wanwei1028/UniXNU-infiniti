// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "NativeGpuTrace.h"

class NativeAdrenoRing;
class NativeAdrenoSubmit;

namespace infiniti::telemetry {
// Offline kernel candidate. Invocation requires exclusive ownership of an
// isolated benchmark window. Never add this object to the published driver.
class TraceCapture {
public:
    enum class Result : uint8_t {
        Disabled, Unavailable, Busy, Active, Empty, Incomplete, Frozen, Ready
    };
    static constexpr uint32_t bytesNeeded = sizeof(NativeGpuTraceHeader) +
        (NativeGpuTraceCapacity + NativeGpuTraceMetadata) * sizeof(NativeGpuTraceRecord);
    TraceCapture() = default;
    TraceCapture(const TraceCapture &) = delete;
    TraceCapture &operator=(const TraceCapture &) = delete;

    // Call at quiescence under the caller's KMD serialization. Arming
    // toggles the existing CP-to-memory timestamps only. No performance
    // counter selector or physical register is programmed by this code.
    [[nodiscard]] Result begin(NativeAdrenoRing &, const NativeAdrenoSubmit &,
                               uint32_t device, bool requested, bool healthy);
    [[nodiscard]] Result freeze(NativeAdrenoRing &, const NativeAdrenoSubmit &, bool healthy);

    // Caller-provided kernel memory. Copy after freeze and outside the GPU
    // lock, with the diagnostic writers quiesced. There is no user selector.
    [[nodiscard]] Result copy(void *memory, uint32_t capacity, uint32_t &bytes) const;
    // Preserve the store's wire format including warm-up. Consumers exclude
    // earlier records by sequence, never by a guessed timestamp.
    uint64_t firstSequence() const { return jobs_ ? first_ : 0; }
private:
    NativeAdrenoRing *ring_ = nullptr;
    const NativeAdrenoSubmit *submit_ = nullptr;
    uint32_t issued_ = 0, completed_ = 0, poison_ = 0, hangs_ = 0, restarts_ = 0, timeouts_ = 0;
    uint32_t jobs_ = 0;
    uint64_t first_ = 0, last_ = 0;
};
} // namespace infiniti::telemetry
