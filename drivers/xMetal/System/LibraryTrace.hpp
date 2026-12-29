// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <cstdint>
#include <cstddef>
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_LIBRARY_TRACE_TEST)
#include <atomic>
#include <cstring>
#if defined(XMETAL_DRIVER_BUNDLE)
#include <os/log.h>
#else
#include <cstdio>
#endif
#endif

namespace xmetal::libtrace {
// Process-wide markers, not an attribution to any particular player.
// The first y420 import emits the stages already seen. After that, emit
// only the first occurrence of each stage. Never log input strings or bytes.
enum class Stage : unsigned {
    Data, URL, Source, SourceReady, SourceFailed, Package, MissingFile, UnsupportedURL, FileIO,
    DataInvalid, MappingFailed, ContainerRejected, Thin22, Thin27, Thin29, Other,
    AdoptFailed, CatalogInvalid, Fresh, Hit, LegacyReady, NameInvalid, MissingFunction,
    FunctionFailed, Vertex, Fragment, OtherStage, LegacyVertex, LegacyFragment,
    SpecializeFailed, SpecializeReady, Count
};

#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_LIBRARY_TRACE_TEST)
static_assert(unsigned(Stage::Count) < 32);
inline std::atomic<uint32_t> stages{0};
inline std::atomic<uint32_t> afterImport{0};
inline constexpr uint32_t imported = 1u << 31;

inline void note(Stage s) noexcept
{
    const uint32_t bit = 1u << unsigned(s);
    auto state = stages.load(std::memory_order_relaxed);
    if (!(state & imported)) {
        if (state & bit) return;
        state = stages.fetch_or(bit, std::memory_order_relaxed);
        if (!(state & imported)) return;
    }
    if ((afterImport.load(std::memory_order_relaxed) & bit) ||
        (afterImport.fetch_or(bit, std::memory_order_relaxed) & bit)) return;
    static constexpr const char *names[]{
        "data","url","source","source-ready","source-failed","package","missing-file","unsupported-url","file-io",
        "data-invalid","mapping-failed","container-rejected","mtlb-2.2","mtlb-2.7","mtlb-2.9","other",
        "adopt-failed","catalog-invalid","fresh","hit","legacy-ready","name-invalid","missing-function",
        "function-failed","vertex","fragment","other-stage","legacy-vertex","legacy-fragment",
        "specialize-failed","specialize-ready"
    };
    static_assert(sizeof(names) / sizeof(*names) == unsigned(Stage::Count));
#if defined(XMETAL_DRIVER_BUNDLE)
    os_log(OS_LOG_DEFAULT, "xMetal video library-stage=%{public}s", names[unsigned(s)]);
#else
    std::fprintf(stderr, "xMetal video library-stage=%s\n", names[unsigned(s)]);
#endif
}

inline void atImport() noexcept
{
    if (stages.load(std::memory_order_relaxed) & imported) return;
    const auto seen = stages.fetch_or(imported, std::memory_order_relaxed);
    if (seen & imported) return;
#if defined(XMETAL_DRIVER_BUNDLE)
    os_log(OS_LOG_DEFAULT, "xMetal video library-before=%{public}x", seen);
#else
    std::fprintf(stderr, "xMetal video library-before=%x\n", seen);
#endif
}

inline void container(const uint8_t *bytes, size_t length) noexcept
{
    if (length >= 16 && bytes && !std::memcmp(bytes, "MTLB", 4) &&
        bytes[6] == 2 && !bytes[7] && !bytes[9]) {
        if (bytes[8] == 2) return note(Stage::Thin22);
        if (bytes[8] == 7) return note(Stage::Thin27);
        if (bytes[8] == 9) return note(Stage::Thin29);
    }
    note(Stage::Other);
}
#else
inline void note(Stage) noexcept {}
inline void atImport() noexcept {}
inline void container(const uint8_t *, size_t) noexcept {}
#endif
} // namespace xmetal::libtrace
