// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_VIDEO_TRACE_TEST)
#include <atomic>
#include <cstdint>
#if defined(XMETAL_DRIVER_BUNDLE)
#include <os/log.h>
#else
#include <cstdio>
#endif
#endif

namespace xmetal::videotrace {
// One marker per process and stage following a successful planar y420 import.
// Only y420-* describes that format. Other markers may be unrelated UI work.
enum Stage : unsigned {
    Imported, Drawable, CommandRequested, CommandReady, PassRejected, EncoderReady,
    PresentRequested, Commit, Uploaded, PresentForwarded, Count
};

inline void note(Stage stage) noexcept
{
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_VIDEO_TRACE_TEST)
    static constexpr const char *names[] = {
        "y420-import", "drawable-request", "command-request", "command-ready", "pass-rejected",
        "encoder-ready", "present-request", "commit", "y420-upload", "present-forwarded"
    };
    static_assert(sizeof(names) / sizeof(*names) == Count && Count <= 32);
    static std::atomic<uint32_t> seen{0};
    const uint32_t bit = 1u << stage;
    const uint32_t old = seen.load(std::memory_order_relaxed);
    if ((old & bit) || (!old && stage != Imported)) return;
    if (seen.fetch_or(bit, std::memory_order_relaxed) & bit) return;
#if defined(XMETAL_DRIVER_BUNDLE)
    os_log(OS_LOG_DEFAULT, "xMetal video process-stage=%{public}s", names[stage]);
#else
    std::fprintf(stderr, "xMetal video process-stage=%s\n", names[stage]);
#endif
#else
    (void)stage;
#endif
}
} // namespace xmetal::videotrace
