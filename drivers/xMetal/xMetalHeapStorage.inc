// SPDX-License-Identifier: BSD-2-Clause-Patent
// Included in xMetalIOSurface.mm alongside the import registry.
constexpr auto heapMode = MTLResourceStorageModeShared | MTLResourceHazardTrackingModeTracked;
constexpr MTLResourceOptions heapWireMemory = 0x600000;
const size_t heapAlignment = size_t(getpagesize());

// Each slot is a separate BO with a 32-bit import extent. The arena itself
// is only a VM reservation and can span several such imports.
size_t heapResourceLimit(const Session &session)
{
    return std::min<uint64_t>(session.maxBufferLength(), UINT32_MAX) & ~(heapAlignment - 1);
}

MTLSizeAndAlign heapSize(uint64_t bytes, uint64_t maximum)
{
    const auto alignment = heapAlignment;
    if (!alignment || (alignment & (alignment - 1)) || alignment % page ||
        !bytes || bytes > UINT64_MAX - (alignment - 1)) return {};
    const auto extent = (bytes + alignment - 1) & ~(alignment - 1);
    if (extent > maximum) return {};
    return {NSUInteger(extent), NSUInteger(alignment)};
}

bool heapOptions(MTLResourceOptions options, MTLStorageMode &storage)
{
    constexpr MTLResourceOptions allowed =
        MTLResourceStorageModeMask | MTLResourceCPUCacheModeMask | MTLResourceHazardTrackingModeMask;
    if (options & ~allowed) return false;
    const auto sm = options & MTLResourceStorageModeMask;
    const auto cm = options & MTLResourceCPUCacheModeMask;
    const auto hm = options & MTLResourceHazardTrackingModeMask;
    if (cm != MTLResourceCPUCacheModeDefaultCache) return false;
    if (hm != MTLResourceHazardTrackingModeDefault &&
        hm != MTLResourceHazardTrackingModeTracked &&
        hm != MTLResourceHazardTrackingModeUntracked) return false;
    if (sm == MTLResourceStorageModeShared) {
        storage = MTLStorageModeShared;
        return true;
    }
    if (sm == MTLResourceStorageModePrivate) {
        storage = MTLStorageModePrivate;
        return true;
    }
    return false;
}

bool heapResourceOptions(MTLResourceOptions options, MTLStorageMode heapStorage,
                         MTLHazardTrackingMode heapHazard)
{
    MTLStorageMode requested = MTLStorageModeShared;
    if (!heapOptions(options, requested) || requested != heapStorage) return false;
    const auto hm = options & MTLResourceHazardTrackingModeMask;
    if (hm == MTLResourceHazardTrackingModeDefault) return true;
    const auto expected = heapHazard == MTLHazardTrackingModeTracked
        ? MTLResourceHazardTrackingModeTracked
        : MTLResourceHazardTrackingModeUntracked;
    return hm == expected;
}

MTLResourceOptions makeHeapOptions(MTLStorageMode storage, MTLHazardTrackingMode hazard)
{
    return (MTLResourceOptions(storage) << MTLResourceStorageModeShift) |
           (MTLResourceOptions(hazard) << MTLResourceHazardTrackingModeShift);
}

class HeapArena final {
    const std::shared_ptr<HeapLedger> ledger_;
    mutable std::mutex lock_;
    std::map<size_t, size_t> occupied_;
    size_t used_ = 0;
    bool charged_ = false;
    MTLPurgeableState state_ = MTLPurgeableStateNonVolatile;

    void discardIdle()
    {
        if (used_ || state_ == MTLPurgeableStateNonVolatile) return;
        if (storageMode == MTLStorageModePrivate) {
            state_ = MTLPurgeableStateEmpty;
            return;
        }
        auto base = reinterpret_cast<void *>(boundary.begin);
        if (!madvise(base,size,MADV_ZERO) || !madvise(base,size,MADV_FREE))
            state_ = MTLPurgeableStateEmpty;
    }
public:
    const size_t size;
    const MTLHeapType type;
    const MTLStorageMode storageMode;
    const MTLHazardTrackingMode hazardTrackingMode;
    const MTLResourceOptions resourceOptions;
    const MTLResourceOptions unfilteredResourceOptions;
    // Trackers can keep this token after the last retiring BO is gone.
    // A new arena at the same VM address gets a different identity.
    const HeapIdentityRef group = std::make_shared<HeapIdentity>();
    // Protect the entire mapping, including idle pages, from external
    // NoCopy/IOSurface imports and unrelated CPU transfers.
    CallerRange boundary;

    HeapArena(void *address, size_t bytes, MTLHeapType mode, MTLStorageMode storage,
              MTLHazardTrackingMode hazard, MTLResourceOptions options, std::shared_ptr<HeapLedger> ledger)
        : ledger_(std::move(ledger)), size(bytes), type(mode), storageMode(storage),
          hazardTrackingMode(hazard), resourceOptions(makeHeapOptions(storage, hazard)),
          unfilteredResourceOptions(options), boundary(uintptr_t(address), address ? bytes : 0, true) {}
    static std::shared_ptr<HeapArena> create(std::shared_ptr<HeapLedger> ledger, size_t size,
                                              MTLHeapType type, MTLStorageMode storage,
                                              MTLHazardTrackingMode hazard, MTLResourceOptions options,
                                              uint64_t limit)
    {
        if (!ledger || !size || size > limit) return {};
        const bool isShared = storage == MTLStorageModeShared;
        void *base = nullptr;
        if (isShared) {
            base = mmap(nullptr, size, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
            if (base == MAP_FAILED) return {};
        }
        std::shared_ptr<HeapArena> arena;
        try { arena = std::make_shared<HeapArena>(base, size, type, storage, hazard, options, ledger); }
        catch (const std::bad_alloc &) { if (isShared) munmap(base,size); return {}; }
        if (isShared && (!base || size > UINTPTR_MAX - uintptr_t(base) || !arena->boundary.reserve()))
            return {};
        if (!ledger->add(size, limit)) return {};
        arena->charged_ = true;
        // munmap releases the wire when the last slot (including in-flight imports) retires.
        if ((options & heapWireMemory) && (!base || mlock(base, size) != 0)) return {};
        return arena;
    }
    ~HeapArena()
    {
        if (charged_) ledger_->remove(size);
        if (storageMode == MTLStorageModeShared && boundary.begin)
            munmap(reinterpret_cast<void *>(boundary.begin), size);
    }
    size_t used() const
    {
        std::lock_guard<std::mutex> guard(lock_);
        return used_;
    }
    MTLPurgeableState purge(MTLPurgeableState requested)
    {
        std::lock_guard<std::mutex> guard(lock_);
        const auto previous = state_;
        if (requested == MTLPurgeableStateNonVolatile) state_ = requested;
        if (requested == MTLPurgeableStateVolatile && previous != MTLPurgeableStateEmpty) state_ = requested;
        if (requested == MTLPurgeableStateEmpty) {
            state_ = requested;
            discardIdle();
        }
        return previous;
    }
    size_t available(size_t alignment) const
    {
        if (alignment && (alignment & (alignment - 1))) return 0;
        if (!alignment) alignment = 1;
        std::lock_guard<std::mutex> guard(lock_);
        size_t best = 0, cursor = 0;
        auto gap = [&](size_t end) {
            const auto padding = (-cursor) & (alignment - 1);
            if (padding < end - cursor) best = std::max(best, end - cursor - padding);
        };
        for (const auto &[offset, bytes] : occupied_) {
            gap(offset);
            cursor = offset + bytes;
        }
        gap(size);
        return best;
    }

    // No registry or session calls while holding the allocator lock. The
    // release path runs under the session lock, without allocating nodes.
    bool reserve(size_t bytes, size_t &offset)
    {
        std::lock_guard<std::mutex> guard(lock_);
        if (!bytes || bytes > size - used_) return false;
        size_t cursor = offset;
        if (type == MTLHeapTypePlacement) {
            if (cursor > size - bytes || cursor % heapAlignment) return false;
            auto next = occupied_.lower_bound(cursor);
            if (next != occupied_.end() && next->first < cursor+bytes) return false;
            if (next != occupied_.begin()) {
                auto prior = std::prev(next);
                if (cursor - prior->first < prior->second) return false;
            }
        } else {
            cursor = 0;
            for (const auto &[start, length] : occupied_) {
                if (bytes <= start - cursor) break;
                cursor = start + length;
            }
        }
        if (bytes > size - cursor) return false;
        try {
            if (!occupied_.emplace(cursor,bytes).second) return false;
        } catch (const std::bad_alloc &) { return false; }
        used_ += bytes;
        offset = cursor;
        return true;
    }
    void mapped(size_t bytes) { ledger_->unmapped.fetch_sub(bytes, std::memory_order_relaxed); }
    void release(size_t offset, size_t bytes, bool mapped)
    {
        std::lock_guard<std::mutex> guard(lock_);
        if (mapped) ledger_->unmapped.fetch_add(bytes, std::memory_order_relaxed);
        occupied_.erase(offset);
        used_ -= bytes;
        discardIdle();
    }
};

// Held by the import claim. Dropping an ObjC wrapper must never recycle
// pages still referenced by a command, a native ticket, or a failed BoFree.
struct HeapSlot {
    const std::shared_ptr<HeapArena> arena;
    size_t offset = 0, bytes = 0;
    bool mapped = false;
    explicit HeapSlot(std::shared_ptr<HeapArena> memory) : arena(std::move(memory)) {}
    HeapSlot(const HeapSlot &) = delete;
    HeapSlot &operator=(const HeapSlot &) = delete;
    ~HeapSlot() { if (bytes) arena->release(offset,bytes,mapped); }
    void *address() const
    {
        return arena->storageMode == MTLStorageModeShared
            ? reinterpret_cast<void *>(arena->boundary.begin + offset) : nullptr;
    }
    bool take(size_t extent, size_t at)
    {
        if (bytes || !arena || !arena->reserve(extent, at)) return false;
        offset = at;
        bytes = extent;
        return true;
    }
    void markMapped()
    {
        arena->mapped(bytes);
        mapped = true;
    }
};
