// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <cstddef>

namespace xmetal::driver {
class Session;

// Snapshot caller-owned bytes into private storage with capacity >= length.
// The caller owns the readable input over the call, after completing previous
// GPU writers. Do not hold the session lock. Never accept a registered import
// or the page tail of a mapping known to the session.
[[nodiscard]] bool copyInlineBytes(Session &, void *snapshot, const void *source, size_t length) noexcept;
} // namespace xmetal::driver
