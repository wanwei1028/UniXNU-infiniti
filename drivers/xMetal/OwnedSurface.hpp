// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <IOSurface/IOSurfaceRef.h>
#include <array>
#include <atomic>
#include <cstdint>
#include <memory>

namespace xmetal::driver {
class Session;
struct Completion;

// One privately created frame. No imported IOSurface, process handle, pool
// or display endpoint. Its owner must keep it alive until GPU access ends
// and the writable mapping is released, including any error cleanup.
class __attribute__((visibility("hidden"))) OwnedSurface final {
public:
    using Digest = std::array<uint8_t, 32>;
    static constexpr uint32_t width = 1272, height = 2772;
    static constexpr uint32_t pixelRowBytes = width * 4, pitch = 5120;
    static constexpr uint64_t allocationBytes = uint64_t(pitch) * height;

    [[nodiscard]] static std::unique_ptr<OwnedSurface> create() noexcept;
    ~OwnedSurface();
    OwnedSurface(const OwnedSurface &) = delete;
    OwnedSurface &operator=(const OwnedSurface &) = delete;

    // For the session's exact-length destination mapping only. Never
    // dereference this address on the CPU. Retired frames cannot be remapped.
    [[nodiscard]] void *base() const noexcept;
    [[nodiscard]] uint64_t bytes() const noexcept { return allocationBytes; }
    [[nodiscard]] bool verifyLayout() const noexcept;

    // Only accessible after Session confirms this frame's retirement.
    // Both calls clear the digest on failure, including concurrent reads.
    [[nodiscard]] bool readbackPixelSHA256(Digest &out) const noexcept;
    [[nodiscard]] bool readbackSHA256(Digest &out) const noexcept; // includes row padding

private:
    friend class Session;
#if defined(XMETAL_OWNED_SURFACE_HOST_TEST) && TARGET_OS_OSX
    friend struct OwnedSurfaceHostTest;
#endif
    OwnedSurface() = default;
    [[nodiscard]] bool markRetired(const Completion &done) noexcept;
    [[nodiscard]] bool readback(Digest &out, bool includePadding) const noexcept;

    enum class Phase : uint8_t { Waiting, Ready, Reading, Failed };
    mutable std::atomic<Phase> phase_{Phase::Waiting};
    IOSurfaceRef surface_ = nullptr;
    void *address_ = nullptr;
};
} // namespace xmetal::driver
