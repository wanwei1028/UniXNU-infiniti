// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "NativeAllocation.hpp"
#include <algorithm>
#include <map>
#include <functional>
#include <vector>

namespace xmetal::driver {

// Track actual backing stores, including aliased buffer/texture views and
// CPU reads made by command preparation. Read/read sharing needs no fence.
// All mutations precede Submit. Retirement must not allocate.
class NativeResourceTracker {
    struct Use {
        Allocation *bo;
        bool reads;
        bool writes;
        bool wholeBo;
        uint64_t rangeStart;
        uint64_t rangeEnd;
        bool wholeWrite;
        uint64_t writeStart;
        uint64_t writeEnd;
        bool skipStagedUpload = false;
        bool cpuPreparedRead = false;
    };
    std::vector<Use> uses_;
    bool hasSurface_ = false;
    bool staged_ = false;
    bool stagedIOSurfaceWrite_ = false;
    bool directIOSurfaceWrite_ = false;
    bool hasCpuPreparedRead_ = false;
    // Keep exact backing ownership in uses_. A tracked heap also orders
    // writes against all reads and writes on its other live suballocations.
    std::map<HeapIdentityRef, bool, std::owner_less<HeapIdentityRef>> heaps_;
    static bool before(const Use &a, const Use &b)
    {
        return std::less<Allocation *>{}(a.bo, b.bo);
    }
    void recordCommon(Allocation *bo, bool writes)
    {
        if (bo->surface) hasSurface_ = true;
        if (bo->surface && bo->surface->stagedBytes) {
            staged_ = true;
            if (writes && bo->surface->iosurface()) stagedIOSurfaceWrite_ = true;
        }
        if (writes && bo->surface && bo->surface->publishDirect) directIOSurfaceWrite_ = true;
        if (bo->surface && bo->surface->hazardGroup && bo->surface->trackHeapHazards)
            heaps_[bo->surface->hazardGroup] |= writes;
        else if (bo->heapHold && bo->heapHold->hazardGroup && bo->heapHold->trackHazards)
            heaps_[bo->heapHold->hazardGroup] |= writes;
    }
public:
    void record(Allocation *bo, bool writes, bool cpuPreparedRead = false)
    {
        if (!bo) return;
        uses_.push_back({bo, !writes, writes, true, 0, bo->mapping.bytes,
                         writes, 0, writes ? bo->mapping.bytes : 0, false, cpuPreparedRead});
        hasCpuPreparedRead_ |= cpuPreparedRead;
        recordCommon(bo, writes);
    }
    void recordRange(Allocation *bo, bool writes, uint64_t offset, uint64_t bytes)
    {
        if (!bo) return;
        const uint64_t limit = bo->mapping.bytes;
        const bool validRange = bytes && offset <= limit && bytes <= limit - offset;
        uses_.push_back({bo, !writes, writes, !validRange,
                         validRange ? offset : 0, validRange ? offset + bytes : limit,
                         writes && !validRange,
                         (writes && validRange) ? offset : 0,
                         (writes && validRange) ? offset + bytes : (writes ? limit : 0)});
        recordCommon(bo, writes);
    }
    bool hasSurface() const noexcept { return hasSurface_; }
    bool hasStagedSurface() const noexcept { return staged_; }
    bool writesStagedIOSurface() const noexcept { return stagedIOSurfaceWrite_; }
    bool writesDirectIOSurface() const noexcept { return directIOSurfaceWrite_; }
    bool requiresPublication() const noexcept { return stagedIOSurfaceWrite_ || directIOSurfaceWrite_; }
    static bool hostRangesOverlap(const Allocation *a, const Allocation *b) noexcept
    {
        if (!a || !b || !a->surface || !b->surface) return false;
        uintptr_t aStart = 0, aEnd = 0, bStart = 0, bEnd = 0;
        if (!a->surface->liveHostRange(aStart, aEnd, a->mapping.bytes) ||
            !b->surface->liveHostRange(bStart, bEnd, b->mapping.bytes))
            return false;
        return aStart < bEnd && bStart < aEnd;
    }
    void seal()
    {
        std::sort(uses_.begin(), uses_.end(), before);
        size_t n = 0;
        for (auto use : uses_) {
            if (n && uses_[n-1].bo == use.bo) {
                auto &dst = uses_[n-1];
                dst.reads |= use.reads;
                dst.cpuPreparedRead |= use.cpuPreparedRead;
                if (use.writes) {
                    if (!dst.writes) {
                        dst.wholeWrite = use.wholeWrite;
                        dst.writeStart = use.writeStart;
                        dst.writeEnd = use.writeEnd;
                    } else if (dst.wholeWrite || use.wholeWrite) {
                        dst.wholeWrite = true;
                        dst.writeStart = 0;
                        dst.writeEnd = dst.bo->mapping.bytes;
                    } else {
                        if (use.writeStart < dst.writeStart) dst.writeStart = use.writeStart;
                        if (use.writeEnd > dst.writeEnd) dst.writeEnd = use.writeEnd;
                    }
                    dst.writes = true;
                }
                if (dst.wholeBo || use.wholeBo) {
                    dst.wholeBo = true;
                    dst.rangeStart = 0;
                    dst.rangeEnd = dst.bo->mapping.bytes;
                } else {
                    if (use.rangeStart < dst.rangeStart) dst.rangeStart = use.rangeStart;
                    if (use.rangeEnd > dst.rangeEnd) dst.rangeEnd = use.rangeEnd;
                }
            } else {
                uses_[n++] = use;
            }
        }
        uses_.resize(n);
    }
    bool owns(Allocation *bo) const
    {
        return std::binary_search(uses_.begin(), uses_.end(), Use{bo, false, false, true, 0, 0, false, 0, 0}, before);
    }
    void markWriteOnly(Allocation *bo) noexcept
    {
        auto it = std::lower_bound(uses_.begin(), uses_.end(), Use{bo, false, false, true, 0, 0, false, 0, 0}, before);
        if (it != uses_.end() && it->bo == bo && it->writes) it->skipStagedUpload = true;
    }
    bool conflictsSyncHostSurface(const NativeResourceTracker &other,
                                  bool includeDirectPublish = false) const noexcept
    {
        if (!hasSurface_ || !other.hasSurface_) return false;
        auto needsSync = [includeDirectPublish](const Use &u) noexcept {
            const auto &s = u.bo->surface;
            return s && (s->stagedBytes || (includeDirectPublish && u.writes && s->publishDirect));
        };
        for (const auto &a : uses_) {
            if (!a.bo->surface || a.bo->surface->detached()) continue;
            const bool aSync = needsSync(a);
            for (const auto &b : other.uses_) {
                if (!b.bo->surface || b.bo->surface->detached()) continue;
                if (!aSync && !needsSync(b)) continue;
                if (a.bo == b.bo) {
                    if (a.writes || b.writes || a.bo->surface->stagedBytes ||
                        (includeDirectPublish && a.bo->surface->publishDirect))
                        return true;
                } else if ((a.writes || b.writes) && hostRangesOverlap(a.bo, b.bo)) {
                    return true;
                }
            }
        }
        return false;
    }
    bool conflictsHostSurface(const NativeResourceTracker &other) const noexcept
    {
        if (!hasSurface_ || !other.hasSurface_) return false;
        for (const auto &a : uses_) {
            if (!a.bo->surface || a.bo->surface->detached()) continue;
            for (const auto &b : other.uses_) {
                if (!b.bo->surface || b.bo->surface->detached()) continue;
                if (a.bo == b.bo) {
                    if (a.writes || b.writes || a.bo->surface->stagedBytes || a.bo->surface->publishDirect)
                        return true;
                } else if ((a.writes || b.writes) && hostRangesOverlap(a.bo, b.bo)) {
                    return true;
                }
            }
        }
        return false;
    }
    bool writesOverlappingHostSurface(const Allocation *slot) const noexcept
    {
        if (!hasSurface_ || !slot || !slot->surface || slot->surface->detached()) return false;
        for (const auto &u : uses_) {
            if (u.writes && u.bo != slot && hostRangesOverlap(u.bo, slot)) return true;
        }
        return false;
    }
    bool hasAliasedStagedHostWrite() const noexcept
    {
        if (!staged_) return false;
        for (size_t i = 0; i < uses_.size(); ++i) {
            const auto &a = uses_[i];
            if (!a.bo->surface || a.bo->surface->detached()) continue;
            for (size_t j = i + 1; j < uses_.size(); ++j) {
                const auto &b = uses_[j];
                if (!b.bo->surface || b.bo->surface->detached()) continue;
                if ((a.writes || b.writes) &&
                    (a.bo->surface->stagedBytes || b.bo->surface->stagedBytes) &&
                    hostRangesOverlap(a.bo, b.bo))
                    return true;
            }
        }
        return false;
    }
    // Collect direct imported BO accesses for Method 21 / Method 19 submit manifests.
    // Owned BOs are always IO-coherent and must NOT be listed (avoids overflowing KMD JobWriteMax).
    void buildManifestAccesses(NativeAdrenoAbiSubmitAccess *out, size_t maxAccesses,
                               size_t &outCount, bool &complete, bool withCpuTag) const noexcept
    {
        outCount = 0;
        complete = true;
        constexpr uint64_t kPage = 4096u;
        for (const auto &use : uses_) {
            const Allocation *bo = use.bo;
            if (!bo->surface || bo->surface->stagedBytes) continue;
            const uint64_t handle = bo->liveHandle();
            const uint64_t totalBytes = bo->mapping.bytes;
            if (!handle || !totalBytes || (totalBytes & (kPage - 1))) {
                complete = false;
                outCount = 0;
                return;
            }
            if (outCount >= maxAccesses) {
                complete = false;
                outCount = 0;
                return;
            }
            const uint64_t totalPages = totalBytes / kPage;
            uint64_t startPage = 0;
            uint64_t endPage = totalPages;
            if (!use.wholeBo && use.rangeEnd > use.rangeStart) {
                startPage = use.rangeStart / kPage;
                endPage = (use.rangeEnd + kPage - 1) / kPage;
                if (startPage >= totalPages) startPage = 0;
                if (endPage > totalPages) endPage = totalPages;
                if (endPage <= startPage) { startPage = 0; endPage = totalPages; }
            }
            const uint64_t pageCount = endPage - startPage;
            if (startPage > UINT32_MAX || !pageCount || pageCount > NativeAdrenoAccessPageCountMask) {
                complete = false;
                outCount = 0;
                return;
            }
            uint32_t flags = static_cast<uint32_t>(pageCount);
            if (use.reads || !use.writes) flags |= NativeAdrenoAccessFlagRead;
            if (use.writes) flags |= NativeAdrenoAccessFlagWrite;
            out[outCount++] = NativeAdrenoAbiSubmitAccess{
                handle,
                static_cast<uint32_t>(startPage),
                flags,
                withCpuTag ? bo->surface->manifestCpuTag() : 0u
            };
        }
    }
    // This list is sealed before Submit. Aliases of one allocation share a
    // single writes bit. The output of a CPU snapshot is itself a CPU write.
    struct HostRead {
        bool shared = false, producer = false, output = false, importedWriter = false;
    };
    void hostRead(HostRead &access, const Allocation *source, uintptr_t out, size_t bytes) const
    {
        for (const auto &use : uses_) {
            if (use.bo == source) {
                if (use.writes) access.producer = true;
                else access.shared = true;
            }
            // Disjoint virtual ranges alone cannot exclude a writable
            // imported alias of the source pages, including staged writeback.
            if (use.writes && use.bo->surface) access.importedWriter = true;
            if (!use.bo->disjoint(out,bytes)) access.output = true;
        }
    }
    // A dynamic uniform prepared on the CPU must observe any earlier GPU
    // writes to its owned allocation. Both trackers are sealed, so repeated
    // draws that use the same uniform only participate once.
    bool conflictsCpuPreparedRead(const NativeResourceTracker &earlier) const noexcept
    {
        if (!hasCpuPreparedRead_) return false;
        auto write = earlier.uses_.begin();
        const auto end = earlier.uses_.end();
        for (const auto &read : uses_) {
            if (!read.cpuPreparedRead) continue;
            while (write != end && before(*write, read)) ++write;
            if (write == end) break;
            if (read.bo == write->bo && write->writes) return true;
        }
        return false;
    }
    bool conflicts(const NativeResourceTracker &other) const
    {
        if (!heaps_.empty() && !other.heaps_.empty())
            for (const auto &[heap, writes] : heaps_) {
                auto it = other.heaps_.find(heap);
                if (it != other.heaps_.end() && (writes || it->second)) return true;
            }
        auto a = uses_.begin(), b = other.uses_.begin();
        while (a != uses_.end() && b != other.uses_.end()) {
            if (before(*a, *b)) ++a;
            else if (before(*b, *a)) ++b;
            else if (a->writes || b->writes || (a->bo->surface && a->bo->surface->stagedBytes)) return true;
            else { ++a; ++b; }
        }
        return conflictsHostSurface(other);
    }
    bool publishDirectSurfaces() const noexcept
    {
        if (!directIOSurfaceWrite_) return true;
        for (const auto &use : uses_) {
            const auto &hold = use.bo->surface;
            if (use.writes && hold && hold->publishDirect && !hold->publish(true))
                return false;
        }
        return true;
    }
    bool syncSurfaces(bool writeback, bool skipDirectPublish = false, VideoUploadTiming *video = nullptr) const
    {
        if (!staged_ && !directIOSurfaceWrite_) return true;
        for (const auto &use : uses_) {
            const auto &hold = use.bo->surface;
            if (!hold || !hold->stagedBytes) continue;
            if (use.writes && hold->mapMode == SurfaceMap::ReadOnly) return false;
            if (!writeback && use.writes && !hold->iosurface() &&
                !(hold->detachIfStale() ? hold->detachedWritable() : hold->hostBuffer(true)))
                return false;
            if (!writeback) {
                if (use.skipStagedUpload && hold->iosurface() && hold->prepareWriteOnly()) continue;
                if (!hold->stageUpload(use.bo->address, video)) return false;
            } else if (use.writes) {
                const bool ranged = !use.wholeWrite && !hold->iosurface() && use.writeEnd > use.writeStart;
                const bool ok = ranged
                    ? hold->transferRange(use.bo->address, true, size_t(use.writeStart), size_t(use.writeEnd - use.writeStart))
                    : hold->transfer(use.bo->address, true);
                if (!ok) return false;
            }
        }
        // Capture the initial seed before Submit and publish after final retirement.
        // The sealed list coalesces aliases. Never publish reads or prefix receipts.
        if (directIOSurfaceWrite_ && !(writeback && skipDirectPublish)) for (const auto &use : uses_) {
            const auto &hold = use.bo->surface;
            if (use.writes && hold && hold->publishDirect && !hold->publish(writeback))
                return false;
        }
        return true;
    }
    template<class F> void forEach(F visit) const
    {
        for (auto use : uses_) visit(use.bo);
    }
};
} // namespace xmetal::driver
