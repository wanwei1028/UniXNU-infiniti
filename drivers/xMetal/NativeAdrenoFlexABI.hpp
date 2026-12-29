// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "NativeAdrenoABI.h"
#include <cstddef>
#include <cstdint>

namespace xmetal::driver::abi {

// Wire-locked Method 21 SubmitManifestFlex contract matching kernel/gpu/NativeAdrenoABI.h.
// Kept in a driver-private namespace so it never collides with global ABI header updates.
inline constexpr uint32_t MethodSubmitManifestFlex = 21u;
inline constexpr uint32_t ParamsSubmitManifestFlex = 64u;
inline constexpr uint32_t MaxManifestFlexBuffers = 32u;
inline constexpr uint32_t MaxManifestFlexAccesses = 160u;
inline constexpr uint32_t MaxManifestFlexEntries = 168u;
inline constexpr size_t MaxManifestFlexWireBytes = 4080u;

// Surface import flags used by the board extension. Older services reject
// these requests and callers keep the exact requested cache mode.
inline constexpr uint32_t MapRequireWritableCoherentImport = 4u;
inline constexpr uint32_t MapRequireWriteCombinedImport = 8u;

struct SubmitManifestFlexHdr {
    uint32_t buffer_count;     // +0x00: 1..MaxManifestFlexBuffers
    uint32_t access_count;     // +0x04: 0..MaxManifestFlexAccesses (buffer_count + access_count <= 168)
    uint32_t manifest_flags;   // +0x08: HAS | COMPLETE | HAS_CPU_TAGS | reasons
    uint32_t reserved;         // +0x0C: 0
    uint64_t queue;            // +0x10: open queue
    uint64_t wait_fence;       // +0x18: zero or earlier fence
    uint64_t wait_timeout_ns;  // +0x20: used when wait_fence != 0
    uint64_t manifest_seq;     // +0x28: monotonic per-client sequence
};

static_assert(sizeof(SubmitManifestFlexHdr) == 48, "SubmitManifestFlexHdr size mismatch");
static_assert(offsetof(SubmitManifestFlexHdr, buffer_count) == 0x00);
static_assert(offsetof(SubmitManifestFlexHdr, access_count) == 0x04);
static_assert(offsetof(SubmitManifestFlexHdr, manifest_flags) == 0x08);
static_assert(offsetof(SubmitManifestFlexHdr, reserved) == 0x0C);
static_assert(offsetof(SubmitManifestFlexHdr, queue) == 0x10);
static_assert(offsetof(SubmitManifestFlexHdr, wait_fence) == 0x18);
static_assert(offsetof(SubmitManifestFlexHdr, wait_timeout_ns) == 0x20);
static_assert(offsetof(SubmitManifestFlexHdr, manifest_seq) == 0x28);
static_assert(sizeof(NativeAdrenoAbiSubmitBuffer) == 24);
static_assert(sizeof(NativeAdrenoAbiSubmitAccess) == 24);
static_assert(sizeof(SubmitManifestFlexHdr) + MaxManifestFlexEntries * sizeof(NativeAdrenoAbiSubmitBuffer) ==
              MaxManifestFlexWireBytes);

} // namespace xmetal::driver::abi
