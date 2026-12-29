// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once

#include "NativeAdrenoClient.h"
#include "NativeSubmissionTrace.hpp"
#include "NativePassTiming.hpp"
#include "NativeCompositorTiming.hpp"
#include "NativeDescriptorStats.hpp"
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_ICON_TRACE_TEST)
#include "NativeIconTrace.hpp"
#endif
#include "Sm8850MetalBlit.h"
#if XMETAL_VSC
#include "A840Binning.hpp"
#endif
#include <IOKit/IOReturn.h>
#include <array>
#include <deque>
#include <memory>
#include <map>
#include <set>
#include <unordered_set>
#include <atomic>
#include <condition_variable>
#include <cstring>
#include <mutex>
#include <functional>
#include <new>
#include <utility>
#include <vector>
#include <time.h>

namespace xmetal::air { class Shader; }
namespace xmetal::a8xx { enum class DepthOrder : uint8_t; }

namespace xmetal {
inline constexpr size_t maxCommandOperations = 4096;
}

namespace xmetal::driver {

// Returned by xMetalRecordedWork::appendToBatch: when a pending GPU operation
// in the current segment writes a buffer that must be read on CPU before this
// operation can be prepared. executeMixed commits and retires the prefix first.
inline constexpr IOReturn kXMetalBatchSplitRequired = kIOReturnStillOpen;

using xmetal::maxCommandOperations;
enum class SurfaceMap : uint8_t { Coherent, WriteCombined, Uncached, ReadOnly };

struct NativeRenderStream;
struct RenderScope;
class Buffer;
// One contiguous query in a Metal encoder. Only the encoder updates draws,
// and all recorded work is immutable once committed. Resource ownership is
// held by the command's retained/borrowed registry.
struct VisibilityQuery {
    const Buffer *buffer = nullptr;
    uint64_t offset = 0;
    bool boolean = false, accumulate = false;
    uint32_t draws = 0;
};
using QueryToken = std::shared_ptr<const VisibilityQuery>;
struct PassAttachments {
    static constexpr unsigned depth=2, stencil=3;
    static constexpr unsigned resolve(unsigned i) { return i<2 ? i : i+2; }
    static constexpr unsigned extraColor(unsigned i) { return 8+i; }
    std::array<const Buffer *,16> slots{};
    unsigned count=0;
    void set(unsigned index, const Buffer *buffer) {
        slots[index]=buffer;
        if (count<=index) count=index+1;
    }
    auto begin() const { return slots.begin(); }
    auto end() const { return slots.begin()+count; }
    auto operator[](unsigned i) const { return slots[i]; }
};

// One authorized IOKit connection per session. The host tests replace the
// transport, never the client, VA allocator, encoder or completion logic.
class Channel {
public:
    virtual ~Channel() = default;
    // A test channel can have no registry entry. IOKit requires a real one.
    virtual uint64_t registryID() const { return 0; }
    virtual bool tileStats() const { return false; }
    // Opt in only when a sleeping WaitFence can run concurrently with
    // Submit, BO management and status queries on this exact connection.
    virtual bool concurrentWait() const { return false; }
    // Reuse retired CPU+GPU mapped transient BOs (command IBs, inline
    // snapshots, scratch, lookups) across submissions on real transports.
    virtual bool poolTransientBOs() const { return false; }
    // True on real GPU FIFO transports where consecutive submits on the same
    // queue execute in strict hardware order with full cache flush + WFI, and
    // WaitFence supports concurrent waiters on arbitrary in-flight fences.
    virtual bool hardwareFifo() const { return false; }
    // Coalesce cross-pass segments into intra-submit GPU barrier IBs on real FIFO transports.
    virtual bool mergeHardwareSegments() const { return false; }
    // Reuse retired Shared/PrivateBuffer/PrivateImage BOs and 256 KiB slabs across allocations.
    virtual bool poolOwnedBuffers() const { return false; }
    // Map the global RO shared status page for 0-syscall status/fence checks.
    virtual bool useStatusPage() const { return poolTransientBOs(); }
    // Opt in to Method 21 SubmitManifestFlex / Method 19 SubmitManifest wire methods.
    virtual bool submitManifest() const { return false; }
    // Opt in to Method 17 SetPriority wire method.
    virtual bool supportsSetPriority() const { return false; }
    // Maximum concurrent in-flight submissions supported by this transport.
    virtual size_t flightWindow() const { return 3; }
    virtual IOReturn call(uint32_t, const void *, size_t, void *, size_t) = 0;
    virtual IOReturn map(uint32_t token, void **address, uint64_t *bytes) = 0;
    virtual IOReturn unmap(uint32_t token, void *address) = 0;
    virtual IOReturn close() = 0;
};

class Session;
class OwnedSurface;
struct ProgramSet;
struct NativeCompute;
struct NativeDraw;
struct SurfaceImport;
struct TextureAccess;
struct Allocation;
struct Slab {
    static constexpr uint64_t bytes = 262144;
    static constexpr uint64_t align = 4096;
    static constexpr uint64_t programAlign = align;
    static_assert((programAlign & 4095u) == 0, "A840 blit::validMapping requires 4096B-aligned program slices");
    static constexpr uint64_t maxSliceBytes = 65536;
    static constexpr size_t maxIdleSlabs = 4;
    bool program = false;
    Allocation *backing = nullptr;
    std::map<uint32_t, uint32_t> freeByOffset;
    std::set<std::pair<uint32_t, uint32_t>> freeBySize;
    Allocation *slicesHead = nullptr;
    uint32_t liveSlices = 0;
    uint32_t freeBytes = uint32_t(bytes);
};

class Buffer final {
#if defined(XMETAL_BATCH_INDEX_TEST)
    friend struct BatchIndexTest;
#endif
    friend class Session;
    friend struct NativeCompute;
    friend struct NativeDraw;
    friend struct SurfaceImport;
    friend struct TextureAccess;
    std::shared_ptr<Session> owner_;
    Allocation *storage_ = nullptr;
    uint64_t length_ = 0;
    // This belongs to the resource wrapper, never the recycled allocation.
    bool linearCube_ = false;
    Buffer() = default;
public:
    ~Buffer();
    Buffer(const Buffer &) = delete;
    Buffer &operator=(const Buffer &) = delete;
    uint64_t length() const { return length_; }
    bool privateLinearCube() const { return linearCube_; }
    bool privateImageLayout() const;
    uint64_t allocatedSize() const;
    uint64_t gpuAddress() const;
    // CPU use must be serialized with command execution by the caller.
    void *contents() const;
};

struct Copy {
    const Buffer *source;
    uint64_t sourceOffset;
    const Buffer *destination;
    uint64_t destinationOffset;
    uint64_t bytes;
};

struct Completion {
    uint64_t fence = 0;
    uint64_t faults = 0;
    uint64_t suspends = 0;
    bool retired = false;
};

struct SubmissionTimes {
#if defined(XMETAL_DRIVER_BUNDLE)
    CompositorTiming compositor{};
#endif
    std::atomic<uint64_t> startNs{0}, endNs{0};
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_ICON_TRACE_TEST)
    std::atomic<unsigned> iconSequence{0};
#endif
};

// Called after the driver accepts this batch and returns its fence. For a
// delayed IOSurface publication the result can already be known. This hook
// runs under the session lock and never invokes a queue callback inline.
struct SubmissionNotice {
    void (*accepted)(void *, uint64_t, IOReturn) noexcept = nullptr;
    void *context = nullptr;
    SubmissionTimes *times = nullptr;
    void notify(uint64_t fence, IOReturn result = kIOReturnSuccess) const noexcept
    {
        if (accepted && fence) accepted(context, fence, result);
    }
};

// One KMD timeline shared by Metal command queues. Each command buffer is
// validated in full before submission. All BOs belong to this session.
class Session final : public std::enable_shared_from_this<Session> {
    struct InFlight;
public:
    // Opaque retirement receipt. Dropping the caller's reference cannot
    // release device memory: the session owns the complete pending prefix.
    using Ticket = std::shared_ptr<InFlight>;
    static constexpr size_t flightLimit = 3;
    static constexpr size_t maxFlightLimit = 8;
    // One serial GOP worker. Other queues share this session and must not
    // advance this observation. No pointer to application storage is kept.
    struct ScanoutReceipt {
        const char *stage = "encode";
        uint64_t fence = 0;
        bool retired = false;
        IOReturn failure = kIOReturnSuccess;
        // CPU timestamps for the one watched command. Never GPU timestamps.
        uint64_t enteredNs=0, lockedNs=0, submitNs=0, acceptedNs=0;
        uint64_t waitNs=0, returnedNs=0, reacquiredNs=0, retiredNs=0;
        // Concurrent retirement only. Status check, staging and surface
        // publication end here. Release ends at the existing retiredNs mark.
        std::array<uint64_t,3> cleanupNs{};
        bool multiple=false;
        NativeDescriptorStats descriptors{};
    };
    IOReturn beginScanout(const void *command);
    ScanoutReceipt endScanout(const void *command);
    // Observe a single completed frame without waiting behind another queue.
    IOReturn frameFailure();
    // Synchronize with BO teardown before returning a generation to the GOP.
    IOReturn scanoutFailure();
    void startComposition();
    void trimScanoutPages();
    void handleMemoryPressure();
    struct AllocDetail {
        const char *stage = nullptr;
        IOReturn error = kIOReturnSuccess;
        IOReturn cleanup = kIOReturnSuccess;
    };
private:
#if defined(XMETAL_BATCH_INDEX_TEST)
    friend struct BatchIndexTest;
#endif
    friend class Buffer;
    friend struct ProgramSet;
    friend struct NativeCompute;
    friend struct NativeDraw;
    friend struct SurfaceImport;
    friend struct TextureAccess;
    std::unique_ptr<Channel> channel_;
    NativeAdrenoClient client_;
    NativeAdrenoAbiDeviceInfo device_{};
    uint64_t maxBytes_ = 0, registryID_ = 0;
    uint32_t rawParamsFlags_ = 0;
    uint64_t manifestSeq_ = 0;
    bool useManifestFlex_ = false;
    bool useManifest19_ = false;
    bool useManifestSeed_ = false;
    uint32_t priorityForeground_ = 1;
    uint32_t priorityBackground_ = 3;
    std::atomic<uint64_t> allocated_{0};
    // Open publishes an immutable import capability for sizing only. Poison
    // and final close revoke it. Actual heap creation and binding still use
    // the locked session and check the live transport.
    static constexpr uint32_t sharedHeapFlags = NativeAdrenoParamsHostImport |
        NativeAdrenoParamsOwnedCoherent | NativeAdrenoParamsImportRwCoherent;
    std::atomic<bool> canSizeSharedHeap_{false};
    std::atomic<bool> canSizePrivateHeap_{false};
    std::mutex lock_;
    NativePassTiming passTiming_{};
    bool measurePasses_ = false;
    bool logTiles_ = false;
#if defined(XMETAL_DRIVER_BUNDLE)
    uint64_t previousCompositorSubmit_ = 0; // guarded by lock_
    BatchSampleBudget batchBudget_[2]{};
#endif
    bool concurrentWait_ = false;
    bool hardwareFifo_ = false;
    bool mergeSegments_ = false;
    size_t flightLimit_ = flightLimit;
    Ticket flights_[maxFlightLimit];
    NativeSubmissionTrace<maxFlightLimit, NativeAdrenoAbiMaxBuffers> trace_;
    size_t pending_ = 0;
    size_t drainers_ = 0;
    size_t activeWaits_ = 0;
    bool retiring_ = false;
    std::condition_variable progress_;
    const NativeAdrenoSharedStatus *statusPage_ = nullptr;
    uint32_t statusFaultEpoch_ = 0;
    uint32_t statusSuspends_ = 0;
    uint32_t statusRecoveryEpoch_ = 0;
    bool peekSharedStatus(NativeAdrenoSharedStatus &out) const noexcept;
    bool sharedStatusClean(const NativeAdrenoSharedStatus &st) const noexcept;
    bool sharedFenceRetired(uint64_t fence, NativeAdrenoSharedStatus *out = nullptr) const noexcept;
    bool pinned(Allocation *) const;
    bool writesOverlappingHost(const Allocation *) const;
    static bool buffersOverlapHost(const Buffer *, const Buffer *) noexcept;
    void retireOldest(std::unique_lock<std::mutex> &);
    void drain(std::unique_lock<std::mutex> &);
    // A subsequent frame needs only CPU view bounds for immediate data.
    // Writers take lock_ first. Readers never wait for a GPU fence.
    struct CPUView {
        uintptr_t start, end, readableEnd;
        const Allocation *owner;
    };
    std::mutex viewsLock_;
    std::vector<CPUView> views_;
    bool acceptingSnapshots_ = false;
    IOReturn indexView(Allocation *, size_t, uintptr_t *conflictStart = nullptr, uintptr_t *conflictEnd = nullptr);
    void updateViewReadable(Allocation *, size_t) noexcept;
    void eraseViewEntry(const Allocation *) noexcept;
    IOReturn dropView(Allocation *);
    void stopSnapshots();
    Allocation *head_ = nullptr;
    Allocation *commands_ = nullptr;
    std::map<uint64_t, uint64_t> freeVaByAddr_;
    std::set<std::pair<uint64_t, uint64_t>> freeVaBySize_;
    std::unordered_set<uint64_t> liveHandles_;
    std::unordered_set<Allocation *> quarantined_;
    std::vector<Allocation *> surfaces_;
    // Non-owning index of immutable GPU code. The corresponding ProgramSet
    // owns both the shader and the session until the last recorded use.
    std::map<const air::Shader *, Allocation *> programs_;
    struct PipelineCacheEntry {
        const air::Shader *vs = nullptr;
        const air::Shader *fs = nullptr;
        uint32_t attrCount = 0;
        std::array<std::array<uint32_t, 7>, 8> attrs{};
        std::vector<uint8_t> pipeline;
        uint64_t stamp = 0;
    };
    std::vector<PipelineCacheEntry> pipelineCache_;
    uint64_t pipelineCacheClock_ = 0;
    size_t surfaceCount_ = 0;
    size_t stagedCount_ = 0;
    size_t directPublishCount_ = 0;
    // An eligible draw is consumed at most once. Any later submission
    // invalidates it before publishing new GPU work, including a failed call.
    struct DrawReceipt {
        Allocation *target = nullptr;
        uint64_t fence = 0;
        uint32_t width = 0, height = 0, pitch = 0;
    } lastBGRA_;
    bool reserveVa(uint64_t extent, uint64_t &va);
    void freeVa(uint64_t va, uint64_t extent) noexcept;
    void linkAllocation(Allocation *slot);
    void unlinkAllocation(Allocation *slot) noexcept;
    bool hasLiveHandle(uint64_t handle) const noexcept { return handle && liveHandles_.count(handle) != 0; }
    bool isQuarantined(const Allocation *slot) const noexcept {
        return slot && !quarantined_.empty() && quarantined_.count(const_cast<Allocation *>(slot)) != 0;
    }
    void quarantineAllocation(Allocation *slot) noexcept;
    void noteHandleChange(uint64_t oldHandle, uint64_t newHandle);
    bool slabSliceAllowsCaller(const Allocation *backing, uintptr_t start, uint64_t span, bool upload) const noexcept;
    bool overlapsSlabBacking(uintptr_t start, uint64_t bytes) const noexcept;
    struct VaReservation {
        Session &session;
        uint64_t va = 0;
        uint64_t extent = 0;
        bool active = false;
        explicit VaReservation(Session &s) : session(s) {}
        VaReservation(const VaReservation &) = delete;
        VaReservation &operator=(const VaReservation &) = delete;
        bool reserve(uint64_t bytes) {
            if (!session.reserveVa(bytes, va)) return false;
            extent = bytes;
            active = true;
            return true;
        }
        void commit() noexcept { active = false; }
        ~VaReservation() { if (active) session.freeVa(va, extent); }
    };
    uint64_t queue_ = 0;
    uint32_t acceptedFence_ = 0;
    // Lock order is lock_ then scanoutLock_. Never hold scanoutLock_ across
    // a driver call, a callback, a fence wait or acquisition of another lock.
    // The only write to failure_ takes both locks. A read takes either.
    std::mutex scanoutLock_;
    bool scanoutOpen_ = false;
    std::atomic<const void *> scanoutCommand_{nullptr};
    ScanoutReceipt scanout_{};
    bool observeScanout(const SubmissionNotice &notice, const char *stage, uint64_t fence = 0,
                        uint64_t entered = 0, uint64_t locked = 0)
    {
        if (!notice.context || scanoutCommand_.load(std::memory_order_relaxed) != notice.context)
            return false;
        std::lock_guard<std::mutex> guard(scanoutLock_);
        if (scanoutCommand_ != notice.context) return false;
        scanout_.stage = stage;
        if (entered) {
            scanout_.enteredNs = entered;
            scanout_.lockedNs = locked;
        }
        if (fence) {
            if (scanout_.fence) scanout_.multiple = true;
            if (notice.times) {
                scanout_.acceptedNs = notice.times->endNs.load(std::memory_order_acquire);
                scanout_.submitNs = notice.times->startNs.load(std::memory_order_relaxed);
            }
            scanout_.fence = fence;
            scanout_.retired = false;
        }
        return true;
    }
    bool progressScanout(uint64_t fence, const char *stage = nullptr, bool retired = false,
                         uint64_t wait = 0, uint64_t returned = 0, uint64_t reacquired = 0,
                         const std::array<uint64_t,3> &cleanup = {})
    {
        if (!fence || !scanoutCommand_.load(std::memory_order_relaxed)) return false;
        std::lock_guard<std::mutex> guard(scanoutLock_);
        if (!scanoutCommand_ || scanout_.fence != fence) return false;
        if (stage) scanout_.stage = stage;
        if (wait) {
            scanout_.waitNs = wait;
            scanout_.returnedNs = returned;
            scanout_.reacquiredNs = reacquired;
        }
        if (retired) {
            scanout_.retiredNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            scanout_.cleanupNs = cleanup;
            scanout_.retired = true;
            // Both locks are already held here. A reader of the receipt
            // never acquires the session lock to sample these counters.
            scanout_.descriptors = descriptors_.stats;
            scanout_.descriptors.idle = descriptors_.count;
        }
        return true;
    }
#if XMETAL_VSC
    NativeVisibilityTiming visibilityTiming_{};
    a8xx::vsc::Pitch pitch_{};
    uint64_t visibilitySerial_ = 0;
    std::atomic<uint64_t> binnedFence_{0};
#endif
    uint64_t faults_ = 0, suspends_ = 0;
    IOReturn failure_ = kIOReturnSuccess;
    // At most four 4 KiB pages. Only the internal scanout profile can request
    // them, and only confirmed final retirement can return one. The CPU view
    // stays private and GPU permissions stay read-only for its entire life.
    struct ScanoutPages {
        std::array<Allocation *,4> pages{};
        unsigned count = 0;
    } scanoutPages_;
    // Internal descriptor tables only. Once the native display is active,
    // retain at most 64 retired GPU-read-only pages (256 KiB) per session.
    struct DescriptorPages {
        std::array<Allocation *,64> pages{};
        uint64_t epoch = 1;
        unsigned count = 0, leased = 0;
        bool active = false;
        NativeDescriptorStats stats{};
    } descriptors_;
    // Size-bucketed pool of retired CPU+GPU mapped transient BOs (command IBs,
    // inline snapshots, scratch, lookups), separated by GPU write permission
    // (0 = GPU-RO commands, 1 = GPU-RW scratch). Bounded by total bytes and
    // drained on VA/memory pressure, trimScanoutPages(), and session close.
    struct TransientPool {
        static constexpr size_t bucketCount = 5;
        static constexpr std::array<uint64_t, bucketCount> sizes{4096, 16384, 65536, 262144, 524288};
        static constexpr uint64_t maxBytes = 32u << 20;
        struct Bucket {
            std::array<Allocation *, 128> slots{};
            unsigned count = 0;
        };
        std::array<std::array<Bucket, bucketCount>, 2> buckets{};
        uint64_t epoch = 1;
        uint64_t bytes = 0;
        bool active = false;
        static int bucketFor(uint64_t required, uint64_t limit) noexcept {
            if (!required) return -1;
            for (size_t i = 0; i < bucketCount; ++i)
                if (required <= sizes[i]) return sizes[i] <= limit ? int(i) : -1;
            return -1;
        }
        static unsigned capacityFor(bool writable, size_t bucket) noexcept {
            static constexpr unsigned roCaps[bucketCount]{128, 96, 64, 24, 16};
            static constexpr unsigned rwCaps[bucketCount]{16, 16, 16, 8, 8};
            return writable ? rwCaps[bucket] : roCaps[bucket];
        }
    } transientPool_;
    // Size-bucketed pool of retired owned BOs for makeBuffer()/drop():
    // 0 = Shared CPU+GPU mapped RW, 1 = PrivateBuffer GPU-only RW,
    // 2 = PrivateImage GPU-only RW (power-of-4 buckets <= 1 MiB + bounded exact-size LRU > 1 MiB).
    struct BufferPool {
        static constexpr size_t bucketCount = 5;
        static constexpr std::array<uint64_t, bucketCount> sizes{4096, 16384, 65536, 262144, 1048576};
        static constexpr uint64_t maxBytes = 24u << 20;
        static constexpr uint64_t maxPrivateImageBytes = 48u << 20;
        static constexpr uint64_t maxPrivateImageEntryBytes = 32u << 20;
        static constexpr size_t maxExactPrivateImages = 8;
        struct Bucket {
            std::array<Allocation *, 64> slots{};
            unsigned count = 0;
        };
        std::array<std::array<Bucket, bucketCount>, 3> buckets{};
        std::array<Allocation *, maxExactPrivateImages> exactImages{};
        unsigned exactImageCount = 0;
        uint64_t bytes = 0;
        uint64_t privateImageBytes = 0;
        size_t privateCount = 0;
        bool active = false;
        static int bucketFor(uint64_t required, uint64_t limit) noexcept {
            if (!required) return -1;
            for (size_t i = 0; i < bucketCount; ++i)
                if (required <= sizes[i]) return sizes[i] <= limit ? int(i) : -1;
            return -1;
        }
        static int exactBucketFor(uint64_t extent) noexcept {
            for (size_t i = 0; i < bucketCount; ++i)
                if (extent == sizes[i]) return int(i);
            return -1;
        }
        static unsigned capacityFor(size_t kind, size_t bucket) noexcept {
            static constexpr unsigned sharedCaps[bucketCount]{64, 48, 32, 16, 8};
            static constexpr unsigned privateCaps[bucketCount]{32, 32, 24, 16, 8};
            static constexpr unsigned imageCaps[bucketCount]{32, 32, 24, 16, 8};
            return kind == 2 ? imageCaps[bucket] : kind == 1 ? privateCaps[bucket] : sharedCaps[bucket];
        }
    } bufferPool_;
    struct SlabPool {
        std::vector<std::unique_ptr<Slab>> slabs;
        size_t idleSlabs = 0;
        size_t externalSlices = 0;
        uint64_t nextSliceHandle = (UINT64_C(1) << 62) | 1u;
    } slabPool_;
    SlabPool programSlabs_{{}, 0, 0, (UINT64_C(3) << 61) | 1u};
    bool hasCachedPages() const noexcept {
        return scanoutPages_.count || descriptors_.count || transientPool_.bytes ||
               bufferPool_.bytes || bufferPool_.privateImageBytes ||
               slabPool_.idleSlabs || programSlabs_.idleSlabs;
    }
    IOReturn allocateSlabSlice(uint64_t length, Allocation *&out);
    IOReturn allocateProgramSlice(uint64_t length, Allocation *&out);
    IOReturn releaseSlabSlice(Allocation *slice);
    IOReturn drainIdleSlabs();
    bool tryPoolBuffer(Allocation *) noexcept;
    IOReturn recycleOrRelease(Allocation *);
    IOReturn drainBufferPool();
    IOReturn drainTransientPool();
    IOReturn releaseScanoutPages();
    void *memoryPressureSource_ = nullptr;
    void startMemoryPressureMonitor() noexcept;
    void stopMemoryPressureMonitor() noexcept;
    static void memoryPressureEvent(void *context) noexcept;
    static void memoryPressureCancel(void *context) noexcept;
    Session() = default;
    static IOReturn dispatch(void *cookie, uint32_t method, const void *input,
                             size_t inSize, void *output, size_t outSize);
    IOReturn initialize();
    IOReturn poison(IOReturn reason, unsigned line = __builtin_LINE());
    static bool resourcePressure(IOReturn status) {
        return status == kIOReturnNoSpace || status == kIOReturnNoMemory || status == kIOReturnNoResources;
    }
    enum class Placement { Shared, PrivateImage, PrivateBuffer, Scratch, Program, Descriptors, SlabBacking };
    IOReturn allocate(uint64_t bytes, bool commands, Allocation *&out, Placement = Placement::Shared,
                      AllocDetail *detail = nullptr);
    IOReturn allocateFresh(uint64_t, bool, Allocation *&, Placement, AllocDetail *);
    IOReturn makeBuffer(uint64_t length, std::unique_ptr<Buffer> &, Placement,
                        AllocDetail *detail = nullptr, bool zero = true);
    IOReturn release(Allocation *);
    IOReturn mapSurface(Allocation &, SurfaceMap);
    IOReturn rebindSurface(Allocation &);
    IOReturn rebindUbwcCompanion(Allocation &, uint64_t anchorHandle);
    IOReturn install(const air::Shader *, const void *, size_t);
    void uninstall(const air::Shader *);
    void drop(Allocation *);
    IOReturn checkStatus(Completion &);
    IOReturn submitAndWait(const Allocation &, uint64_t bytes, uint64_t timeoutNs,
                           Completion &, SubmissionNotice);
    IOReturn issue(const NativeAdrenoAbiSubmitBuffer *, size_t count, Completion &, SubmissionNotice,
                   const InFlight *flight = nullptr);
    IOReturn waitSerial(uint64_t timeoutNs, Completion &, bool scanout = false);
    IOReturn encode(const Copy *, size_t count, size_t words, Allocation &) const;
public:
    enum class Programs { Resident, OneShot };
private:
    struct Staging {
        Session &owner;
        struct Page {
            Allocation *slot;
            bool descriptor;
            int8_t transientBucket = -1;
            bool transientWritable = false;
            bool descriptorTable = false;
        };
        std::vector<Page> live;
        uint64_t descriptorEpoch = 0;
        uint64_t transientEpoch = 0;
        struct FragmentPage {
            Allocation *slot = nullptr;
            size_t used = 0;
            bool reused = false;
        } fragment;
        unsigned tables = 0, hits = 0, excess = 0, draws = 0, hitDraws = 0, packed = 0;
        bool drew = false, hit = false, submitted = false;
        void beginDraw() { drew = hit = false; }
        void publishDescriptors();
        const Programs policy;
        NativeIBTrace layout{};
        // Only command emitters may offer unused root space. A grouped
        // render pass places its child streams after this exact limit.
        struct RootSpace {
            Allocation *commands = nullptr;
            uint64_t bytes = 0;
            // Only NativeDraw can certify both the A840 render prologue
            // and the matching clean + idle tail, with no CP side effects.
            bool orderedRender = false;
        } rootSpace;
        struct Timing {
            Allocation *page = nullptr;
            NativePassTiming::Sample probes[32]{};
            unsigned count = 0;
        } timing;
#if XMETAL_VSC
        struct Visibility {
            struct Pass {
                a8xx::vsc::Lease lease;
                a8xx::vsc::Ticket ticket{};
                NativeFaultRanges ranges;
                size_t first = 0;
                a8xx::Pass pass{};
                a8xx::RenderTargets targets{};
                a8xx::DrawStream stream{};
                Allocation *rootBo = nullptr;
                uint32_t targetWords = 0;
                bool hasFallback = false;
            };
            std::unique_ptr<Pass[]> passes;
            size_t first = 0, capacity = 0, prepared = 0, issued = 0;
            uint32_t finalFence = 0;
            bool overflowed = false;

            bool available(uint32_t bytes) {
                // All passes are prepared under the session lock at the
                // same pitch. Limit additional scratch across an eight-job
                // window, retaining the original single-pass growth path.
                constexpr auto budget = TransientPool::maxBytes / maxFlightLimit;
                if (!bytes) return false;
                if (!passes) {
                    capacity = bytes > budget ? 1 : budget / bytes;
                    passes.reset(new(std::nothrow) Pass[capacity]);
                }
                return passes && prepared < capacity;
            }
        } visibility;
#endif
        Staging(Session &s, Programs p) : owner(s), policy(p) {}
        IOReturn program(const air::Shader &, Allocation *&);
        IOReturn allocate(size_t bytes, Allocation *&, bool commands = true,
                          Placement placement = Placement::Shared);
        IOReturn fragmentDescriptors(size_t, Allocation *&, uint32_t &offset);
        IOReturn descriptors(size_t bytes, Allocation *&out) {
            return allocate(bytes, out, true, Placement::Descriptors);
        }
        bool scanout = false;
        ScanoutPages scanoutPages{};
        IOReturn allocateScanout(size_t, Allocation *&);
        IOReturn finish(IOReturn, bool confirmedScanout = false, bool retired = false,
                        const InFlight *flight = nullptr, uint64_t retryTimeoutNs = 0);
    };
    IOReturn validate(const Copy &, size_t &words) const;
public:
    // One-shot list of immutable, typed operations. Callers keep each shader
    // and Buffer alive through execute(). No client-supplied IB or callback
    // is accepted here. Only the three built-in planners can encode packets.
    class Batch final {
#if defined(XMETAL_BATCH_INDEX_TEST)
        friend struct BatchIndexTest;
#endif
        friend struct NativeCompute;
        friend struct NativeDraw;
        enum class Engine { Blit, Buffers, Textures, TextureToBuffer, Draw, A2D, Timestamp, VectorPartials, IndirectCompute, GeneralCompute };
        struct ComputeAccess {
            // Every validated pointer target participates in the same
            // lifetime and hazard tracking as a directly bound buffer.
            std::vector<const Buffer *> buffers;
            std::vector<const Buffer *> textures;
            std::vector<const Buffer *> outputs;
            uint32_t bufferCount = 0;
            uint32_t textureCount = 0;
            uint32_t outputCount = 0;
            bool reads(const Buffer *b) const {
                if (!b) return false;
                for (unsigned i = 0; i < bufferCount; ++i)
                    if (buffers[i] == b) return true;
                for (unsigned i = 0; i < textureCount; ++i)
                    if (textures[i] == b) return true;
                return false;
            }
            bool writes(const Buffer *b) const {
                if (!b) return false;
                for (unsigned i = 0; i < outputCount; ++i)
                    if (outputs[i] == b) return true;
                return false;
            }
        };
        struct Range { uint64_t offset, bytes; };
        struct DrawAccess {
            const Buffer *reads[2*16]{};
            Range readRanges[2*16]{};
            // Attributes, fixed reads, both stages' dynamic descriptors
            // and their uniforms. NativeTransformed checks the extent.
            const Buffer *gpuReads[8+5+2*15+2*16]{};
            // All direct and indirect samples participate in the same
            // ordering, residency and per-submission lifetime checks.
            std::vector<const Buffer *> textures;
            unsigned count=0;
            unsigned gpuCount=0;
            const Buffer *secondary=nullptr;
            const Buffer *storage=nullptr, *packedStorage=nullptr;
            bool indexed=false, framebufferFetch=false, gpuUniforms=false;
            uint8_t indexSlot=UINT8_MAX;
            uint8_t physicalFetchMask=0;
            bool samples(const Buffer *b) const {
                if (b) for (auto *texture:textures) if (texture==b) return true;
                return false;
            }
        };
        struct Access {
            Engine engine;
            const Buffer *read, *other, *write;
            const air::Shader *program, *fragment;
            const Buffer *constant = nullptr; // Read under the session lock at submission.
            std::shared_ptr<const DrawAccess> additional{};
            std::shared_ptr<const ComputeAccess> compute{};
            const PassAttachments *attachments=nullptr; // Owned by Item::scope.
            a8xx::DepthOrder order{};
            a8xx::DepthOrder testOrder{};
            bool depthBiasOrClamp = false;
            bool writesStencil = false;
            bool dynamicRaster = false;
            bool dynamicBlend = false;
            bool inPassBarrier = false;
            QueryToken query{};
            uint8_t destinationReads = 0;
            // Bits 0..7 denote stored, single-sample color attachments. Bits
            // 8..15 denote their resolved images. The masks use physical slots.
            uint16_t storedColorMask = 0;
            uint8_t fullOverwriteMask = 0;
            bool privateColorStore = false;
            // Nonzero lengths are permitted only for checked, direct buffer
            // accesses. All other preparation dependencies stay BO-wide.
            using Range = Batch::Range;
            Range constantRange{}, writeRange{};
#if XMETAL_ESTIMATED_FRAGMENTS
            uint64_t estimatedFragments = 0;
#endif
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_ICON_TRACE_TEST)
            uint32_t iconState = 0;
#endif
            bool reads(const Buffer *buffer) const {
                if (!buffer) return false;
                if (buffer==read || buffer==other || buffer==constant) return true;
                if (additional && additional->samples(buffer)) return true;
                if (additional) {
                    for (unsigned i=0;i<additional->count;++i)
                        if (additional->reads[i]==buffer) return true;
                    for (unsigned i=0;i<additional->gpuCount;++i)
                        if (additional->gpuReads[i]==buffer) return true;
                }
                if (compute && compute->reads(buffer)) return true;
                return false;
            }
            const Buffer *secondary() const { return additional ? additional->secondary : nullptr; }
            const Buffer *storage() const { return additional ? additional->storage : nullptr; }
            const Buffer *packedStorage() const { return additional ? additional->packedStorage : nullptr; }
            bool storesColor(const Buffer *buffer) const {
                if (!buffer || engine!=Engine::Draw || !storedColorMask) return false;
                if (write==buffer) return storedColorMask&1u;
                if (secondary()==buffer) return storedColorMask&2u;
                if (!attachments) return false;
                for (unsigned i=0;i<8;++i) {
                    if (i>=2 && (storedColorMask&(1u<<i)) &&
                        (*attachments)[PassAttachments::extraColor(i)]==buffer) return true;
                    if ((storedColorMask&(0x100u<<i)) &&
                        (*attachments)[PassAttachments::resolve(i)]==buffer) return true;
                }
                return false;
            }
            bool writes(const Buffer *buffer) const {
                if (!buffer) return false;
                if (write==buffer || secondary()==buffer || storage()==buffer || packedStorage()==buffer) return true;
                if (query && query->buffer == buffer) return true;
                if (compute && compute->writes(buffer)) return true;
                if (attachments) for (auto t:*attachments) if (t==buffer) return true;
                return false;
            }
        };
        struct Item {
            using Group = IOReturn (*)(Staging &, const Item *, size_t, NativeAdrenoAbiSubmitBuffer &);
            Access access{};
            DrawReceipt draw{};
            NativeIBTrace trace{};
            std::function<IOReturn(Staging &, NativeAdrenoAbiSubmitBuffer &, NativeRenderStream *)> prepare;
            std::shared_ptr<const RenderScope> scope;
            Group group = nullptr;
            std::vector<Copy> copies;
            size_t words = 0;
            bool beginsSegment = false;
            uint64_t computeEncoder = 0;
            template<class Visit> void visitBuffers(Visit &&) const;
            bool conflicts(const Item &) const;
            bool readsPreparedDataFrom(const Item &) const;
        };
        Session &owner_;
        const Programs programs_;
        std::deque<DrawAccess> drawAccessPool_;
        std::vector<Item> items_;
        DrawAccess &allocateDrawAccess() { return drawAccessPool_.emplace_back(); }
        struct Dependencies;
        std::unique_ptr<Dependencies> dependencies_;
        size_t copyCount_ = 0, segmentStart_ = 0, scopeStart_ = 0;
        IOReturn error_ = kIOReturnSuccess;
        bool consumed_ = false;
        uint64_t encoderIndex_ = 0;
        IOReturn reject(IOReturn);
        IOReturn add(Item &&);
        bool readShared(const Buffer *,size_t offset,void *,size_t length);
        IOReturn run(uint64_t, Completion &, SubmissionNotice, Ticket *);
        template<class Prepare>
        IOReturn record(Access access, DrawReceipt draw, Prepare prepare,
                        std::shared_ptr<const RenderScope> scope = {}, Item::Group group = nullptr)
        {
            try {
                Item item;
                item.access = std::move(access);
                item.draw = draw;
                item.prepare = std::move(prepare);
                item.scope = std::move(scope);
                item.group = group;
                return add(std::move(item));
            } catch (const std::bad_alloc &) {
                return reject(kIOReturnNoMemory);
            }
        }
    public:
        explicit Batch(Session &owner, Programs policy = Programs::Resident);
        ~Batch();
        [[nodiscard]] IOReturn reserve(size_t count);
        size_t operationCount() const { return items_.size(); }
        Batch(const Batch &) = delete;
        Batch &operator=(const Batch &) = delete;
        // A same-command-buffer encoder wait requires real completion
        // of the prefix. Leading, repeated or trailing marks add no job.
        void encoderBoundary() { segmentStart_ = items_.size(); }
        bool empty() const { return items_.empty(); }
        [[nodiscard]] IOReturn timestamp(const Buffer *,size_t offset,bool barrier);
        template<class Arguments>
        bool readIndirect(const Buffer *buffer,size_t offset,Arguments &out)
        {
            if (consumed_ || error_ || !buffer || buffer->owner_.get()!=&owner_ || !buffer->storage_ ||
                offset%4 || offset>buffer->length_ || sizeof(out)>buffer->length_-offset) return false;
            // Retire older submissions. A producer in this batch has not been issued yet.
            for (const auto &item:items_) {
                if (item.access.writes(buffer)) return false;
                for (const auto &copy:item.copies) if (copy.destination==buffer) return false;
            }
            return readShared(buffer,offset,&out,sizeof(out));
        }
        void setEncoderIndex(uint64_t index) { encoderIndex_ = index; }
        [[nodiscard]] bool hasPendingWrite(const Buffer *,size_t offset,size_t length) const;
        [[nodiscard]] bool hasPendingComputeWrite(const Buffer *,uint64_t offset,uint64_t length) const;
        [[nodiscard]] bool readBuildInput(const Buffer *,size_t offset,void *,size_t length);
        [[nodiscard]] IOReturn blit(const Copy *, size_t count);
        // Keep inputs alive until submit returns. On success the session
        // pins referenced BOs, private IBs and code until FIFO retirement.
        // Only concurrent transports support this asynchronous entry.
        [[nodiscard]] IOReturn submit(uint64_t timeoutNs, Ticket &, SubmissionNotice = {});
        [[nodiscard]] IOReturn execute(uint64_t timeoutNs, Completion &, SubmissionNotice = {});
    };
    ~Session();
    Session(const Session &) = delete;
    Session &operator=(const Session &) = delete;
    static IOReturn open(std::unique_ptr<Channel>, std::shared_ptr<Session> &);
    const NativeAdrenoAbiDeviceInfo &info() const { return device_; }
    // Snapshot of the last pass for which both choices were legal.
    NativePassTiming::Decision lastTileDecision() {
        std::lock_guard<std::mutex> guard(lock_);
        return passTiming_.last;
    }
    uint64_t maxBufferLength() const { return maxBytes_; }
#if XMETAL_VSC
    NativeVisibilityTiming::Decision lastVisibilityDecision() {
        std::lock_guard<std::mutex> guard(lock_);
        return visibilityTiming_.last;
    }
    uint64_t binnedFence() const { return binnedFence_.load(std::memory_order_relaxed); }
#endif
    uint64_t registryID() const { return registryID_; }
    uint32_t rawParamsFlags() const noexcept { return rawParamsFlags_; }
    bool queryDpuScanout(uint64_t iosHandle);
    bool pairUbwcCompanion(uint64_t iosHandle, uint64_t compHandle,
                           uint32_t pixelOffset, uint32_t pixelPitch,
                           uint32_t flagPitch, uint32_t totalBytes);
    IOReturn setPriority(uint32_t foreground, uint32_t background);
    [[nodiscard]] IOReturn sampleTime(uint64_t &cpu,uint64_t &gpu);
    bool observeCompositor() const { return logTiles_; }
    bool concurrentWait() const { return concurrentWait_; }
    [[nodiscard]] IOReturn retire(const Ticket &, Completion &);
    uint64_t allocatedSize() const { return allocated_.load(std::memory_order_relaxed); }
    IOReturn newBuffer(uint64_t length, std::unique_ptr<Buffer> &, AllocDetail *detail = nullptr);
    IOReturn newBufferWithBytes(const void *bytes, uint64_t length, std::unique_ptr<Buffer> &,
                                AllocDetail *detail = nullptr);
    IOReturn newPrivateBuffer(uint64_t length, std::unique_ptr<Buffer> &);
    IOReturn newPrivateImage(uint64_t length, std::unique_ptr<Buffer> &, AllocDetail *detail = nullptr,
                              bool linearCube = false);
    IOReturn newMemorylessImage(std::unique_ptr<Buffer> &, AllocDetail *detail = nullptr);
    IOReturn execute(const Copy *, size_t count, uint64_t timeoutNs, Completion &,
                     SubmissionNotice = {});
    // An optional offscreen diagnostic. The target is allocated here.
    // It cannot accept an external address, handle or IOSurface.
    [[nodiscard]] static IOReturn copyRetiredDraw(const Buffer &source, uint64_t fence,
        std::unique_ptr<OwnedSurface> &out, Completion &done);
    // Requires all public buffers to have been released. A poisoned session
    // gives its outstanding GPU mappings back to the driver via clientClose.
    IOReturn close();
};

IOReturn openDevice(std::shared_ptr<Session> &);
} // namespace xmetal::driver
