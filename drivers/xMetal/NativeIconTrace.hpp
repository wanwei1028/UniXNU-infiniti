// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
// Bounded, metadata-only tracing of an icon renderer's first submission.
// No retained resources, pixel reads, IPC, addresses, labels or platform IDs.
#include <atomic>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#if defined(XMETAL_ICON_TRACE_TEST)
#include <cstdio>
#else
#include <os/log.h>
#endif

namespace xmetal::driver::icontrace {
// Command metadata only. Accumulate facts for the first sampled target.
// No shader names, pass labels, uniform values or contents of any resource.
enum Output : uint32_t {
    Draw = 1, Clear = 2, Other = 4, Mask = 8,
    AlphaWrite = 16, AlphaBlocked = 32, Blend = 64, ScissorOutside = 128,
    ViewportOutside = 256, Depth = 512, Stencil = 1024, Discard = 2048,
    Sample = 4096, NullSample = 8192, HalfColor = 16384, Destination = 32768,
    Load = 65536, ClearLoad = 131072, Store = 262144
};
struct Shape {
    unsigned width, height, row, format;
};
constexpr Shape shapes[] = {
    {42,42,384,0x52476841}, {68,68,576,0x52476841},
    {130,64,1088,0x52476841}, {130,130,1088,0x52476841},
    {31,32,256,0x52476841}, {204,204,1664,0x52476841},
    {80,81,192,0x4c413038},
    // Settings uses both tight tiles and subregions of a pooled BGRA surface.
    // Record the logical view, retaining the backing pitch to distinguish them.
    {128,128,512,0x42475241}, {84,84,512,0x42475241},
    {84,84,384,0x42475241}, {84,84,704,0x52476841},
    {37,63,512,0x42475241}, {31,53,512,0x42475241},
    {84,42,512,0x42475241}, {34,49,512,0x42475241}
};
inline constexpr unsigned count = sizeof(shapes)/sizeof(shapes[0]);
struct Resource {
    uint32_t serial = 0;
    uint16_t pitch = 0;
    uint8_t slot = 0;
    bool staged = false;
};
inline bool enabled() noexcept
{
    static const bool enabled = [] {
        const auto *name = getprogname();
        return name && !std::strcmp(name, "iconservicesagent");
    }();
    return enabled;
}
inline Resource resource(size_t w, size_t h, size_t row, size_t pitch,
                         uint32_t format, bool staged) noexcept
{
    if (!enabled() || pitch > UINT16_MAX) return {};
    for (unsigned i = 0; i < count; ++i) {
        const auto &s = shapes[i];
        if (s.width != w || s.height != h || s.row != row || s.format != format) continue;
        static std::atomic<unsigned> serial{0};
        return {serial.fetch_add(1, std::memory_order_relaxed)+1, uint16_t(pitch), uint8_t(i), staged};
    }
    return {};
}
inline unsigned order() noexcept
{
    static std::atomic<unsigned> events{0};
    return events.fetch_add(1, std::memory_order_relaxed)+1;
}
inline void stage(unsigned seq, const char *phase, bool ok) noexcept
{
    if (!seq) return;
#if defined(XMETAL_ICON_TRACE_TEST)
    std::fprintf(stderr, "xMetal icon n=%u seq=%u phase=%s ok=%u\n", order(), seq, phase, unsigned(ok));
#else
    os_log(OS_LOG_DEFAULT, "xMetal icon n=%{public}u seq=%{public}u phase=%{public}s ok=%{public}u",
           order(), seq, phase, unsigned(ok));
#endif
}
inline void view(unsigned seq, const Resource &r, const char *kind, unsigned uses, unsigned state = 0) noexcept
{
    if (!r.serial) return;
    const auto &s = shapes[r.slot];
#if defined(XMETAL_ICON_TRACE_TEST)
    std::fprintf(stderr, "xMetal icon n=%u seq=%u phase=%s ref=%u uses=%u size=%ux%u fmt=%x row=%u gpu=%u staged=%u state=%x\n",
                 order(), seq, kind, r.serial, uses, s.width, s.height, s.format, s.row, unsigned(r.pitch), unsigned(r.staged), state);
#else
    os_log(OS_LOG_DEFAULT, "xMetal icon n=%{public}u seq=%{public}u phase=%{public}s ref=%{public}u uses=%{public}u "
           "size=%{public}ux%{public}u fmt=%{public}x row=%{public}u gpu=%{public}u staged=%{public}u state=%{public}x",
           order(), seq, kind, r.serial, uses, s.width, s.height, s.format, s.row, unsigned(r.pitch), unsigned(r.staged), state);
#endif
}
struct Batch {
    // Keep the first matching input and output. Counts include repeated uses.
    Resource read{}, write{};
    unsigned reads = 0, writes = 0, sequence = 0;
    uint32_t outputState = 0;
    // ORed flags cannot distinguish a final alpha write from a later clear or
    // masked draw. Keep order for this target only, bounded independently of
    // command length; the final state remains available after truncation.
    unsigned targetWrites = 0;
    uint32_t outputHead[8]{}, outputLast = 0;
    bool writeback = false;
    void consider(Resource r, bool output, uint32_t state = 0) noexcept
    {
        if (!r.serial) return;
        auto &uses = output ? writes : reads;
        if (!uses++) (output ? write : read) = r;
        if (output && r.serial == write.serial) {
            const auto bits = state ? state : Other;
            outputState |= bits;
            if (targetWrites < 8) outputHead[targetWrites] = bits;
            ++targetWrites;
            outputLast = bits;
        }
    }
    void begin(std::atomic<unsigned> &command, bool synced, bool stagedWrite) noexcept
    {
        const auto &key = writes ? write : read;
        if (!key.serial || command.load(std::memory_order_relaxed)) return;
        // Sample 1st, 8th, 32nd and 128th per shape, transfer and direction.
        // Cap at 32 commands per process, at most 7 events per command.
        static std::atomic<unsigned> seen[count][2][2]{}, samples{0};
        const auto n = seen[key.slot][key.staged][bool(writes)].fetch_add(1, std::memory_order_relaxed);
        if (n && n!=7 && n!=31 && n!=127) return;
        const auto serial = samples.fetch_add(1, std::memory_order_relaxed);
        if (serial>=32) return;
        sequence = serial+1;
        writeback = stagedWrite;
        view(sequence, read, "read", reads);
        view(sequence, write, "write", writes, outputState);
        if (targetWrites) {
#if defined(XMETAL_ICON_TRACE_TEST)
            std::fprintf(stderr, "xMetal icon order seq=%u ref=%u count=%u head=%x,%x,%x,%x,%x,%x,%x,%x last=%x\n",
                sequence, write.serial, targetWrites, outputHead[0], outputHead[1], outputHead[2], outputHead[3],
                outputHead[4], outputHead[5], outputHead[6], outputHead[7], outputLast);
#else
            os_log(OS_LOG_DEFAULT, "xMetal icon order seq=%{public}u ref=%{public}u count=%{public}u "
                "head=%{public}x,%{public}x,%{public}x,%{public}x,%{public}x,%{public}x,%{public}x,%{public}x last=%{public}x",
                sequence, write.serial, targetWrites, outputHead[0], outputHead[1], outputHead[2], outputHead[3],
                outputHead[4], outputHead[5], outputHead[6], outputHead[7], outputLast);
#endif
        }
        stage(sequence, "prepare", synced);
        command.store(sequence, std::memory_order_release);
    }
    void retired(bool synced) const noexcept
    {
        if (sequence) stage(sequence, writeback ? "writeback" : "retire", synced);
    }
};
} // namespace xmetal::driver::icontrace
