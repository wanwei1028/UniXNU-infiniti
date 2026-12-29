// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <array>
#include <cstddef>
#include <cstdint>

namespace xmetal::driver {
// All access is serialized by the session lock. These are facts recorded
// by the encoder, never parsed from a GPU-writable command buffer. Do not
// retain BOs, addresses, user data or pointers into the command buffer.
struct NativeIBTrace {
    enum : uint8_t { Depth=1, Stencil=2, Indexed=4, Vsc=8, Lrz=16, ClearOnly=32, Storage=64 };
    uint32_t bytes=0, childOffset=0, childBytes=0;
    uint16_t first=0, count=1, width=0, height=0;
    uint16_t tileWidth=0, tileHeight=0;
    uint8_t engine=0, mode=0, colors=0, samples=0;
    uint8_t read=0, fetch=0, flags=0;
};

// Signed byte offsets from the physical IB1 reported by the kernel. A BO
// can precede IB1, and its mapped page tail can exceed the logical length.
struct NativeFaultRanges {
    enum class Kind : uint8_t { Commands, Binning, Vsc, Color, Resolve, Depth, Stencil,
                                GpuRead, Texture, Program, Descriptor, Temporary, Scratch, Index };
    struct Range {
        int64_t delta;
        uint64_t mapped, logical;
        uint32_t slot;
        uint16_t draw;
        Kind kind;
        uint8_t ib;
    };
    std::array<Range,64> entries;
    size_t count = 0;
    bool truncated = false;

    void add(uint64_t root, Kind kind, uint32_t slot, uint16_t draw,
             uint64_t base, uint64_t mapped, uint64_t logical, uint8_t ib=0) noexcept
    {
        constexpr uint64_t limit = 1ull << 39;
        if (!root || root >= limit || !base || base >= limit || !mapped || mapped > limit-base ||
            count == entries.size()) {
            truncated = true;
            return;
        }
        entries[count++] = {int64_t(base)-int64_t(root),mapped,logical,slot,draw,kind,ib};
    }
    void append(uint8_t ib, uint32_t rootBytes, const NativeFaultRanges &pass) noexcept
    {
        truncated |= pass.truncated;
        for (size_t i=0; i<pass.count; ++i) {
            if (count == entries.size()) { truncated=true; break; }
            auto &range = entries[count++];
            range = pass.entries[i];
            range.ib = ib;
            // Segment packing may append a barrier to the prepared root.
            if (range.kind == Kind::Commands) range.logical = rootBytes;
        }
    }
};

template<size_t Slots, size_t MaxIBs>
class NativeSubmissionTrace {
public:
    struct Job {
        uint32_t fence=0;
        uint16_t segment=0, segments=0, count=0;
        std::array<NativeIBTrace, MaxIBs> ibs;
        NativeFaultRanges ranges;

        // Use the physical IB order after packing. Share the remaining budget
        // across direct indexed passes so a long first pass cannot hide the tail.
        template<class Visit> void indexed(Visit visit) noexcept
        {
            constexpr auto mask = NativeIBTrace::Indexed | NativeIBTrace::Vsc;
            auto direct = [](const NativeIBTrace &b) { return b.count && (b.flags & mask)==NativeIBTrace::Indexed; };
            size_t left=0;
            for (size_t i=0; i<count; ++i) left+=direct(ibs[i]);
            for (size_t i=0; left && i<count; ++i) {
                if (!direct(ibs[i])) continue;
                const size_t budget=(ranges.entries.size()-ranges.count)/left--;
                if (!budget) { ranges.truncated=true; continue; }
                visit(uint8_t(i),ibs[i],ranges.count+budget);
            }
        }
        void attach(size_t first, const NativeFaultRanges &pass) noexcept
        {
            static_assert(MaxIBs <= UINT8_MAX + 1u);
            for (size_t i=0; i<count; ++i) {
                if (!ibs[i].count || ibs[i].first != first || !(ibs[i].flags & NativeIBTrace::Vsc)) continue;
                ranges.append(uint8_t(i),ibs[i].bytes,pass);
                return;
            }
            ranges.truncated = true;
        }
    };
    // Session::issue already checked the fence and the KMD buffer limit.
    // Tracing can never fail the submission, allocate or evict live work.
    template<class Fill>
    Job *accept(uint32_t fence, size_t segment, size_t segments, size_t count, Fill fill) noexcept
    {
        if (!fence || !count || count>MaxIBs || segment>=segments || segments>UINT16_MAX) return nullptr;
        for (auto &job: jobs_) if (!job.fence) {
            job.segment=uint16_t(segment);
            job.segments=uint16_t(segments);
            job.count=uint16_t(count);
            for (size_t i=0; i<count; ++i) job.ibs[i]=fill(i);
            job.ranges.count=0;
            job.ranges.truncated=false;
            job.fence=fence;
            return &job;
        }
        return nullptr;
    }
    void retire(uint32_t fence) noexcept
    {
        for (auto &job: jobs_) if (job.fence==fence) job.fence=0;
    }
    template<class Visitor> void pending(Visitor visit) const
    {
        for (const auto &job: jobs_) if (job.fence) visit(job);
    }
private:
    std::array<Job, Slots> jobs_{};
};
} // namespace xmetal::driver
