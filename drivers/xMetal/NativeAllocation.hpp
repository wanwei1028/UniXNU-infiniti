// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "NativeSession.hpp"
#include <optional>

namespace xmetal::driver {
// Direct imports have no CPU BO mapping. A staged surface owns a separate,
// page-rounded BO and keeps only the exact external span in stagedBytes.
struct HeapIdentity final {};
using HeapIdentityRef = std::shared_ptr<const HeapIdentity>;
struct HeapHold {
    const HeapIdentityRef hazardGroup;
    const bool trackHazards = true;
    bool released = false;
    explicit HeapHold(HeapIdentityRef group = {}, bool tracked = true)
        : hazardGroup(std::move(group)), trackHazards(tracked) {}
    virtual ~HeapHold() = default;
};
struct SurfaceHold {
    const uintptr_t base;
    // Heap storage holds this group alive until BoFree or quarantine.
    // Never substitute a group for the actual BO used for retirement.
    const HeapIdentityRef hazardGroup;
    const bool trackHeapHazards = true;
    bool released = false;
    // Only set on tracked offscreen coherent IOSurfaces with writable GPU access.
    bool publishDirect = false;
    // The VA and resource identity survive a rejected display import.
    std::optional<uint64_t> wcHandle;
    SurfaceMap mapMode = SurfaceMap::Coherent;
    static bool refused(IOReturn status) {
        return status == kIOReturnBadArgument || status == kIOReturnNotPermitted ||
               status == kIOReturnUnsupported || status == kIOReturnNoResources ||
               status == kIOReturnNoMemory || status == kIOReturnNotReady || status == kIOReturnBusy;
    }
    size_t stagedBytes = 0;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_ICON_TRACE_TEST)
    icontrace::Resource iconResource{};
#endif
    explicit SurfaceHold(uintptr_t address, HeapIdentityRef group = {}, bool tracked = true)
        : base(address), hazardGroup(std::move(group)), trackHeapHazards(tracked) {}
    virtual ~SurfaceHold() = default;
    virtual bool valid() const noexcept = 0;
    virtual bool validForSubmit() noexcept { return valid(); }
    virtual void isolate() noexcept = 0;
    virtual bool prepareWriteOnly() noexcept { return false; }
    virtual bool transfer(void *, bool) noexcept { return false; }
    virtual bool stageUpload(void *address, VideoUploadTiming *) noexcept { return transfer(address,false); }
    virtual bool transferRange(void *address, bool writeback, size_t offset, size_t length) noexcept {
        (void)offset;
        (void)length;
        return transfer(address, writeback);
    }
    virtual bool publish(bool) noexcept { return false; }
    // Shared no-copy buffers may have a GPU staging BO, a direct import
    // without an address, or a read-only caller mapping. IOSurface planes
    // must never be reinterpreted as a linear buffer by a CPU reader.
    virtual bool hostBuffer(bool) const noexcept { return false; }
    virtual const void *readableHostBytes(void *address) noexcept {
        if (detachIfStale()) return stagedBytes && address ? address : nullptr;
        return hostBuffer(false) ? reinterpret_cast<const void *>(base) : nullptr;
    }
    virtual bool detached() const noexcept { return false; }
    virtual bool detachIfStale() noexcept { return false; }
    virtual bool detachedWritable() const noexcept { return false; }
    virtual bool iosurface() const noexcept { return false; }
    virtual bool adjustFrameSourceUse(bool) noexcept { return false; }
    bool liveHostRange(uintptr_t &start, uintptr_t &end, uint64_t mappingBytes) const noexcept {
        if (detached()) return false;
        const uint64_t size = stagedBytes ? stagedBytes : mappingBytes;
        if (!base || !size || size > UINTPTR_MAX - base) return false;
        start = base;
        end = base + size;
        return true;
    }
    // Encoded M4.8 P0-B1 cpu_tag for direct imported IOSurfaces; 0 means untracked/no-skip.
    virtual uint64_t manifestCpuTag() const noexcept { return 0; }
    // Pool ownership for directly mapped CA drawables is independent of
    // texture lifetime. Hold keeps one count through teardown or quarantine.
    enum class DrawableUse { Acquire, Release, Hold };
    virtual bool adjustDrawableUse(DrawableUse) noexcept { return false; }
};

struct Slab;

struct Allocation {
    sm8850gpu::MetalBuffer mapping{};
    uint32_t token = 0;
    void *address = nullptr;
    Allocation *prev = nullptr;
    Allocation *next = nullptr;
    Slab *slab = nullptr;
    uint32_t slabOffset = 0;
    Allocation *slabPrev = nullptr;
    Allocation *slabNext = nullptr;
    bool slabBacking = false;
    bool external = false;
    // Set only by Session::install after the immutable GPU program has
    // relinquished both the CPU mapping and its lease under the session lock.
    bool residentProgram = false;
#if XMETAL_VSC
    uint32_t binningOffset = 0;
#endif
    bool privateImage = false;
    bool privateBuffer = false;
    bool ubwcCompanion = false;
    uint64_t ubwcAnchorHandle = 0;
    uint32_t ubwcMeta[4]{};
    // Bound a caller's CPU span inside a known owned mapping by its
    // logical size, even when the IOKit map includes a page tail.
    uint64_t clientLength = 0;
    std::unique_ptr<SurfaceHold> surface;
    std::unique_ptr<HeapHold> heapHold;

    uint64_t liveHandle() const {
        return surface && surface->wcHandle ? *surface->wcHandle : mapping.handle;
    }

    // Caller holds the session lock and has retired conflicting writes.
    bool readShared(size_t offset, void *out, size_t bytes) noexcept
    {
        const uint64_t limit = surface && surface->stagedBytes ? surface->stagedBytes : mapping.bytes;
        if (!external || !out || !bytes || privateImage || privateBuffer || residentProgram ||
            offset > limit || bytes > limit - offset) return false;
        auto *p = static_cast<const uint8_t *>(address);
        if (surface) {
            if (surface->detachIfStale()) {
                if (!surface->stagedBytes || !p || !token ||
                    offset > clientLength || bytes > clientLength - offset) return false;
            } else {
                if (!surface->hostBuffer(false)) return false;
                p = reinterpret_cast<const uint8_t *>(surface->base);
            }
        } else if (!p || !token || offset > clientLength || bytes > clientLength - offset) return false;
        std::memcpy(out, p + offset, bytes);
        return true;
    }

    bool disjoint(uintptr_t start, uint64_t bytes) const noexcept
    {
        // A verified, GPU-only resource has no CPU address to overlap. Fail
        // closed for any unexpected state, including a partial teardown.
        if (residentProgram || privateImage || privateBuffer)
            return unsigned(residentProgram) + privateImage + privateBuffer == 1 &&
                   external && !clientLength && !surface && !address && !token &&
                   mapping.handle && mapping.bytes && mapping.gpuAddr &&
                   mapping.bytes <= UINT64_MAX - mapping.gpuAddr &&
                   start && bytes && bytes <= UINTPTR_MAX - start;
        if (surface && surface->detached()) {
            if (!start || !bytes || !mapping.bytes || bytes > UINTPTR_MAX - start) return false;
            if (!surface->stagedBytes) return !address && !token && mapping.handle != 0;
            const uintptr_t cpu = reinterpret_cast<uintptr_t>(address);
            return cpu && mapping.bytes <= UINTPTR_MAX - cpu &&
                   (cpu + mapping.bytes <= start || start + bytes <= cpu);
        }
        if (surface && surface->stagedBytes) {
            const uintptr_t cpu = reinterpret_cast<uintptr_t>(address);
            if (!cpu || bytes > UINTPTR_MAX - start || mapping.bytes > UINTPTR_MAX - cpu ||
                (start < cpu + mapping.bytes && cpu < start + bytes)) return false;
        }
        const uintptr_t other = surface ? surface->base : reinterpret_cast<uintptr_t>(address);
        const uint64_t size = surface && surface->stagedBytes ? surface->stagedBytes : mapping.bytes;
        return other && start && bytes && mapping.bytes && bytes <= UINTPTR_MAX - start &&
               size <= UINTPTR_MAX - other &&
               (other + size <= start || start + bytes <= other);
    }

    bool disjointStagingMapping(uintptr_t start, uint64_t bytes) const noexcept
    {
        if (!start || !bytes || bytes > UINTPTR_MAX - start) return false;
        if (!surface || !surface->stagedBytes) return true;
        const uintptr_t cpu = reinterpret_cast<uintptr_t>(address);
        return cpu && mapping.bytes && mapping.bytes <= UINTPTR_MAX - cpu &&
               (cpu + mapping.bytes <= start || start + bytes <= cpu);
    }
};
} // namespace xmetal::driver
