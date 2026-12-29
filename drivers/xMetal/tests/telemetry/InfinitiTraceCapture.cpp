// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "InfinitiTraceCapture.h"
#include "InfinitiGpuTelemetry.h"
#include "NativeAdrenoSubmit.h"

namespace infiniti::telemetry {
static bool traceCursor(uint64_t &cursor)
{
    NativeGpuTraceHeader header{};
    if (native_gpu_trace_snapshot(&header, sizeof(header)) != sizeof(header) ||
        header.magic != 0x31545047 || header.version != NativeGpuTraceVersion ||
        header.record_bytes != sizeof(NativeGpuTraceRecord) || header.dropped ||
        header.issued > NativeGpuTraceCapacity || header.count) return false;
    cursor = header.issued;
    return true;
}

TraceCapture::Result TraceCapture::begin(NativeAdrenoRing &ring, const NativeAdrenoSubmit &submit,
                                         uint32_t device, bool requested, bool healthy)
{
    if (!requested) return Result::Disabled;
    if (ring_ || jobs_) return Result::Busy;
    if (!healthy || device != chip || !native_gpu_trace_enabled() || ring.poisoned() ||
        submit.poisoned() || ring.preemption() || submit.preemption()) return Result::Unavailable;
    if (submit.outstanding() || ring.outstanding()) return Result::Busy;

    // NativeAdrenoRing::timeline reports bit 0 attached, bit 1 enabled
    // and bit 2 sufficient backing space. Requiring exactly 5 also avoids
    // taking over another consumer's existing time slots.
    uint64_t first = 0, second = 0;
    if (ring.timeline(0, &first, &second) != 5 || !traceCursor(first_) ||
        first_ > NativeGpuTraceCapacity - 2) return Result::Unavailable;
    ++first_;
    const auto stats = submit.stats();
    issued_ = stats.submissions;
    completed_ = stats.completed;
    poison_ = stats.poisoned_jobs;
    hangs_ = stats.hangs;
    restarts_ = stats.restarts;
    timeouts_ = stats.timeouts;
    ring_ = &ring;
    submit_ = &submit;
    ring.setTimeline(true);
    return Result::Active;
}

TraceCapture::Result TraceCapture::freeze(NativeAdrenoRing &ring, const NativeAdrenoSubmit &submit,
                                          bool healthy)
{
    if (ring_ != &ring || submit_ != &submit) return Result::Unavailable;
    if (ring.outstanding() || submit.outstanding()) return Result::Busy;
    uint64_t first = 0, second = 0;
    const auto state = ring.timeline(0, &first, &second);
    ring.setTimeline(false);
    ring_ = nullptr;
    submit_ = nullptr;
    const auto stats = submit.stats();
    if (!healthy || state != 31 || !native_gpu_trace_enabled() || ring.poisoned() || submit.poisoned() ||
        ring.preemption() || submit.preemption() ||
        stats.poisoned_jobs != poison_ || stats.hangs != hangs_ || stats.restarts != restarts_ ||
        stats.timeouts != timeouts_) return Result::Incomplete;
    const uint32_t count = stats.submissions - issued_;
    if (!count) return Result::Empty;
    if (count > NativeGpuTraceCapacity / 2 || stats.completed - completed_ != count ||
        !traceCursor(last_) || last_ < first_ + 2 * count - 1)
        return Result::Incomplete;
    jobs_ = count;
    return Result::Frozen;
}

TraceCapture::Result TraceCapture::copy(void *memory, uint32_t capacity, uint32_t &bytes) const
{
    bytes = 0;
    if (!jobs_ || !memory || capacity < bytesNeeded ||
        uintptr_t(memory) % alignof(NativeGpuTraceRecord)) return Result::Unavailable;
    const auto n = native_gpu_trace_snapshot(memory, bytesNeeded);
    if (n < sizeof(NativeGpuTraceHeader) || n > bytesNeeded) return Result::Incomplete;
    const auto &header = *static_cast<const NativeGpuTraceHeader *>(memory);
    if (header.magic != 0x31545047 || header.version != NativeGpuTraceVersion ||
        header.record_bytes != sizeof(NativeGpuTraceRecord) || header.dropped ||
        header.issued != last_ ||
        header.count < header.issued || header.count > NativeGpuTraceCapacity + NativeGpuTraceMetadata ||
        sizeof(header) + header.count * sizeof(NativeGpuTraceRecord) != n)
        return Result::Incomplete;
    const auto *records = reinterpret_cast<const NativeGpuTraceRecord *>(&header + 1);
    // A complete snapshot is prefixed by at most one metadata copy per
    // slot. A missing/overwritten work record invalidates the entire run.
    const auto meta = header.count - last_;
    if (meta > NativeGpuTraceMetadata) return Result::Incomplete;
    uint32_t submitted = 0, retired = 0;
    for (uint64_t seq = first_; seq <= last_; ++seq) {
        const auto &r = records[meta + seq - 1];
        if (r.sequence != seq || r.event == GpuTraceRecovery ||
            r.event == GpuTraceProblem || r.event == GpuTraceSubmitRejected) return Result::Incomplete;
        if (r.event == GpuTraceSubmit) ++submitted;
        if (r.event == GpuTraceRetire) {
            if (++retired > submitted || r.value[6] != 31 || r.value[7] ||
                !r.value[4] || r.value[5] <= r.value[4] || r.value[5] - r.value[4] >= xoHz * 60)
                return Result::Incomplete;
        }
    }
    uint64_t cursor = 0;
    if (submitted != jobs_ || retired != jobs_ || !traceCursor(cursor) || cursor != last_)
        return Result::Incomplete;
    bytes = n;
    return Result::Ready;
}
} // namespace infiniti::telemetry
