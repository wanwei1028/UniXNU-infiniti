// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "NativeAllocation.hpp"
#include "NativeDraw.hpp"
#include "NativeAdrenoFlexABI.hpp"
#include "NativeResourceTracker.hpp"
#include "A840Context.hpp"
#include "A840Pass.hpp"
#include "A840RenderPass.hpp"
#if XMETAL_VSC
#include "xMetalAir.hpp"
#endif
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdlib>
#include <cstring>
#include <new>
#include <unordered_map>
#include <time.h>
#include <mach/mach_time.h>
#include <dispatch/dispatch.h>
#if defined(XMETAL_DRIVER_BUNDLE)
#include <os/log.h>
#include <cstdio>
#endif

namespace xmetal::driver {
using namespace sm8850gpu;

#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
namespace {
class VideoFrameSourceUses {
    const NativeResourceTracker *resources_ = nullptr;
public:
    VideoFrameSourceUses() = default;
    VideoFrameSourceUses(const VideoFrameSourceUses &) = delete;
    VideoFrameSourceUses &operator=(const VideoFrameSourceUses &) = delete;
    ~VideoFrameSourceUses() { release(); }
    explicit operator bool() const noexcept { return resources_ != nullptr; }

    void acquire(const NativeResourceTracker &resources) noexcept
    {
        if (!resources.hasStagedSurface()) return;
        bool acquired = false;
        resources.forEach([&](Allocation *bo) {
            if (bo->surface) acquired |= bo->surface->adjustFrameSourceUse(true);
        });
        if (acquired) resources_ = &resources;
    }
    void release() noexcept
    {
        if (const auto *resources = std::exchange(resources_,nullptr)) {
            resources->forEach([](Allocation *bo) {
                if (bo->surface) bo->surface->adjustFrameSourceUse(false);
            });
        }
    }
};
}
#endif

namespace {
// One count per sealed backing per logical command. Prefix receipts and
// retry submissions borrow it until final retirement. Serial submissions
// without a tracker already validate every registered surface under lock.
class DrawableUses {
    const NativeResourceTracker *tracked_ = nullptr;
    const std::vector<Allocation *> *all_ = nullptr;

    bool adjust(SurfaceHold::DrawableUse op) const noexcept
    {
        bool active = false;
        auto visit = [&](Allocation *bo) {
            if (bo->surface) active |= bo->surface->adjustDrawableUse(op);
        };
        if (tracked_) tracked_->forEach(visit);
        if (all_) for (auto *bo : *all_) visit(bo);
        return active;
    }
public:
    DrawableUses() = default;
    DrawableUses(const DrawableUses &) = delete;
    DrawableUses &operator=(const DrawableUses &) = delete;
    ~DrawableUses() { release(); }
    void acquire(const NativeResourceTracker &resources) noexcept
    {
        if (!resources.hasSurface()) return;
        tracked_ = &resources;
        if (!adjust(SurfaceHold::DrawableUse::Acquire)) tracked_ = nullptr;
    }
    void acquire(const std::vector<Allocation *> &surfaces) noexcept
    {
        all_ = &surfaces;
        if (!adjust(SurfaceHold::DrawableUse::Acquire)) all_ = nullptr;
    }
    void release() noexcept
    {
        adjust(SurfaceHold::DrawableUse::Release);
        tracked_ = nullptr;
        all_ = nullptr;
    }
};
}

struct Session::InFlight {
    using Clock = std::chrono::steady_clock;
    const std::weak_ptr<Session> session;
    Staging stage;
    NativeResourceTracker resources;
    DrawableUses drawables;
    std::unique_ptr<NativeResourceTracker> finalSyncResources;
    // Earlier physical receipts report their first error to the command's
    // final receipt. All updates take the session lock and follow FIFO order.
    Ticket finalSegment;
    IOReturn prefixError = kIOReturnSuccess;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_ICON_TRACE_TEST)
    icontrace::Batch icon{};
#endif
    DrawReceipt draw{};
    Clock::time_point deadline{};
    Completion done{};
    IOReturn error = kIOReturnSuccess;
    bool pending = false;
    bool aborted = false;
    bool finalSubmission = false;
    bool fenceWaited = false;
    bool waiting = false;
    bool directPublished = false;
    bool directPublishFailed = false;
    uint64_t waitNs = 0, returnedNs = 0, reacquiredNs = 0;
    SubmissionNotice deferredNotice{};

    InFlight(Session &s, Programs p) : session(s.weak_from_this()), stage(s, p) {}
};

IOReturn Session::dispatch(void *cookie, uint32_t method, const void *input,
                           size_t inSize, void *output, size_t outSize)
{
    auto *self = static_cast<Session *>(cookie);
    const auto status = self->channel_->call(method, input, inSize, output, outSize);
    if (!status && method == NativeAdrenoMethodQuery && output && outSize == sizeof(NativeAdrenoAbiParams)) {
        auto *p = static_cast<NativeAdrenoAbiParams *>(output);
        self->rawParamsFlags_ = p->flags;
        // NativeAdrenoClient::open() rejects unknown flag bits; hide Flex bit from older client libs.
        p->flags &= ~abi::ParamsSubmitManifestFlex;
    }
    if (method == NativeAdrenoMethodSubmit && status == kIOReturnUnsupported &&
        (!output || outSize != sizeof(NativeAdrenoAbiSubmitReply) ||
         static_cast<NativeAdrenoAbiSubmitReply *>(output)->fence))
        return kIOReturnBadMessageID;
    return status;
}

IOReturn Session::open(std::unique_ptr<Channel> channel, std::shared_ptr<Session> &out)
{
    if (!channel || out) return kIOReturnBadArgument;
    try {
        auto session = std::shared_ptr<Session>(new Session);
        session->channel_ = std::move(channel);
        if (auto error = session->initialize()) return error;
        const auto flags = session->client_.info().flags;
        session->canSizeSharedHeap_.store((flags & sharedHeapFlags) == sharedHeapFlags,
                                          std::memory_order_release);
        session->canSizePrivateHeap_.store(true, std::memory_order_release);
        session->acceptingSnapshots_ = true;
        session->scanoutOpen_ = true;
        session->startMemoryPressureMonitor();
        out = std::move(session);
        return kIOReturnSuccess;
    } catch (const std::bad_alloc &) {
        return kIOReturnNoMemory;
    }
}

IOReturn Session::initialize()
{
    registryID_ = channel_->registryID();
    const auto *tiles = std::getenv("XMETAL_TILE_STATS");
    logTiles_ = NativePassTiming::logEnabled(tiles, channel_->tileStats());
    const auto *measure = std::getenv("XMETAL_GPU_AUTOTUNE");
    measurePasses_ = measure ? !std::strcmp(measure, "1") : (registryID_ && channel_->hardwareFifo());
#if defined(XMETAL_DRIVER_BUNDLE)
    if (logTiles_)
        os_log(OS_LOG_DEFAULT, "XMTUNE1 measure=%{public}u registry=%{public}u",
               unsigned(measurePasses_), unsigned(channel_->tileStats()));
#endif
    concurrentWait_ = channel_->concurrentWait();
    hardwareFifo_ = concurrentWait_ && channel_->hardwareFifo();
    mergeSegments_ = hardwareFifo_ && channel_->mergeHardwareSegments();
    transientPool_.active = channel_->poolTransientBOs();
    bufferPool_.active = channel_->poolOwnedBuffers();
    flightLimit_ = std::clamp<size_t>(channel_->flightWindow(), 1, maxFlightLimit);
    NativeAdrenoTransport transport{this, Session::dispatch};
    if (auto error = client_.open(&transport)) return error;
    const auto &params = client_.info();
    if (params.input_bits != 39 || params.output_bits != 36 ||
        !(params.flags & NativeAdrenoParamsOwnedCoherent))
        return kIOReturnUnsupported;
    const bool allowManifest = channel_->submitManifest();
    useManifestSeed_ = allowManifest && (rawParamsFlags_ & NativeAdrenoParamsSubmitManifestSeed);
    useManifest19_ = allowManifest && (rawParamsFlags_ & NativeAdrenoParamsSubmitManifest);
    useManifestFlex_ = allowManifest && ((rawParamsFlags_ & abi::ParamsSubmitManifestFlex) || useManifest19_);
    if (auto error = client_.deviceInfo(&device_)) return error;
    const auto &d = device_;
    maxBytes_ = std::min(params.max_bo_bytes, d.va_size) & ~(blit::pageBytes - 1);
    // DeviceInfo can narrow the VM to this client's window. Never substitute
    // the global board aperture or derive CPU coherence from DeviceInfo.
    if (d.chip_id != 0x44050a31 || d.reserved ||
        !(d.flags & NativeAdrenoDeviceClientIova) ||
        (d.flags & ~(NativeAdrenoDeviceClientIova | NativeAdrenoDeviceCachedCoherent)) ||
        d.va_start < blit::firstVA || d.va_start >= blit::endVA ||
        !d.va_size || d.va_size > blit::endVA - d.va_start ||
        ((d.va_start | d.va_size) & (blit::pageBytes - 1)) || !maxBufferLength())
        return kIOReturnUnsupported;
    freeVaByAddr_.clear();
    freeVaBySize_.clear();
    freeVaByAddr_.emplace(d.va_start, d.va_size);
    freeVaBySize_.emplace(d.va_size, d.va_start);
    NativeAdrenoSharedStatus initialStatus{};
    bool haveStatusPage = false;
    if (channel_->useStatusPage() && (params.flags & NativeAdrenoParamsStatusPage)) {
        void *statusAddr = nullptr;
        uint64_t statusBytes = 0;
        if (!channel_->map(NativeAdrenoStatusPageType, &statusAddr, &statusBytes)) {
            if (statusAddr && statusBytes >= sizeof(NativeAdrenoSharedStatus)) {
                statusPage_ = static_cast<const NativeAdrenoSharedStatus *>(statusAddr);
                if (peekSharedStatus(initialStatus)) {
                    haveStatusPage = true;
                } else {
                    statusPage_ = nullptr;
                    (void)channel_->unmap(NativeAdrenoStatusPageType, statusAddr);
                }
            } else if (statusAddr) {
                (void)channel_->unmap(NativeAdrenoStatusPageType, statusAddr);
            }
        }
    }
    if (auto error = client_.status(&faults_, &suspends_)) return error;
    if (haveStatusPage) {
        // GetStatus only verifies epochs sampled before the call.
        statusFaultEpoch_ = initialStatus.fault_epoch;
        statusSuspends_ = static_cast<uint32_t>(suspends_);
        statusRecoveryEpoch_ = initialStatus.recovery_epoch;
    }
    if (auto error = client_.createQueue(&queue_)) return error;
    return queue_ ? kIOReturnSuccess : kIOReturnBadMessageID;
}

bool Session::peekSharedStatus(NativeAdrenoSharedStatus &out) const noexcept
{
    const auto *p = statusPage_;
    if (!p) return false;
    for (unsigned attempt = 0; attempt < 4; ++attempt) {
        const uint32_t s1 = __atomic_load_n(&p->seq, __ATOMIC_ACQUIRE);
        if (s1 & 1u) continue;
        NativeAdrenoSharedStatus snap{};
        snap.magic = __atomic_load_n(&p->magic, __ATOMIC_RELAXED);
        snap.version = __atomic_load_n(&p->version, __ATOMIC_RELAXED);
        snap.seq = s1;
        snap.flags = __atomic_load_n(&p->flags, __ATOMIC_RELAXED);
        snap.submitted = __atomic_load_n(&p->submitted, __ATOMIC_RELAXED);
        snap.global_retired = __atomic_load_n(&p->global_retired, __ATOMIC_RELAXED);
        snap.ring_retired[0] = __atomic_load_n(&p->ring_retired[0], __ATOMIC_RELAXED);
        snap.ring_retired[1] = __atomic_load_n(&p->ring_retired[1], __ATOMIC_RELAXED);
        snap.fault_epoch = __atomic_load_n(&p->fault_epoch, __ATOMIC_RELAXED);
        snap.suspends = __atomic_load_n(&p->suspends, __ATOMIC_RELAXED);
        snap.recovery_epoch = __atomic_load_n(&p->recovery_epoch, __ATOMIC_RELAXED);
        std::atomic_thread_fence(std::memory_order_acquire);
        const uint32_t s2 = __atomic_load_n(&p->seq, __ATOMIC_RELAXED);
        if (s1 == s2 &&
            snap.magic == NativeAdrenoStatusPageMagic &&
            snap.version == NativeAdrenoStatusPageVer) {
            out = snap;
            return true;
        }
    }
    return false;
}

bool Session::sharedStatusClean(const NativeAdrenoSharedStatus &st) const noexcept
{
    return !(st.flags & NativeAdrenoStatusPoisoned) &&
           st.fault_epoch == statusFaultEpoch_ &&
           st.suspends == statusSuspends_ &&
           st.recovery_epoch == statusRecoveryEpoch_;
}

bool Session::sharedFenceRetired(uint64_t fence, NativeAdrenoSharedStatus *out) const noexcept
{
    if (!statusPage_ || !fence || fence > UINT32_MAX) return false;
    NativeAdrenoSharedStatus st{};
    if (!peekSharedStatus(st) || !sharedStatusClean(st)) return false;
    if (!st.submitted || !st.global_retired) return false;
    const uint32_t f = static_cast<uint32_t>(fence);
    // global_retired is published strictly AFTER release(*job) + acquireImportedScoped()
    // across ALL rings. Do not require ring_retired[other_ring] >= f because an idle ring
    // retains its older lastSubmitted() fence under dual-ring preemption.
    if (static_cast<int32_t>(st.submitted - f) < 0) return false;
    if (static_cast<int32_t>(st.global_retired - f) < 0) return false;
    if (out) *out = st;
    return true;
}

Session::~Session()
{
    // A direct C++ caller may discard its receipt without waiting. Never
    // tear down the connection or recycle a VA underneath the last job.
    {
        std::unique_lock<std::mutex> guard(lock_);
        stopMemoryPressureMonitor();
        drain(guard);
    }
    close();
}

void Session::stopSnapshots()
{
    std::lock_guard<std::mutex> guard(viewsLock_);
    acceptingSnapshots_ = false;
}

IOReturn Session::poison(IOReturn reason, [[maybe_unused]] unsigned line)
{
    if (!failure_) {
        canSizeSharedHeap_.store(false, std::memory_order_release);
        canSizePrivateHeap_.store(false, std::memory_order_release);
#if defined(XMETAL_DRIVER_BUNDLE)
        os_log_error(OS_LOG_DEFAULT, "xMetal session stopped line=%{public}u status=%{public}x last=%{public}u pending=%{public}zu",
                     line, unsigned(reason), unsigned(acceptedFence_), size_t(pending_));
        // Fault-only. Each line describes up to eight IBs of one physical
        // fence. KMD br_index is zero based within this fence, not within
        // the original Metal command buffer. Never touch the BO here.
        trace_.pending([](const auto &job) {
            for (unsigned start=0; start<job.count; start+=8) {
                char line[960]{};
                size_t used=0;
                for (unsigned i=start; i<job.count && i<start+8; ++i) {
                    const auto &b=job.ibs[i];
                    const int n=std::snprintf(line+used,sizeof(line)-used,
                        " %u=%u+%u e%u b%u c%u+%u m%u %ux%u t%ux%u a%u s%u r%x f%x x%x",
                        i,unsigned(b.first),unsigned(b.count),unsigned(b.engine),b.bytes,b.childOffset,
                        b.childBytes,unsigned(b.mode),unsigned(b.width),unsigned(b.height),
                        unsigned(b.tileWidth),unsigned(b.tileHeight),unsigned(b.colors),
                        unsigned(b.samples),unsigned(b.read),unsigned(b.fetch),unsigned(b.flags));
                    if (n<0 || size_t(n)>=sizeof(line)-used) break;
                    used+=size_t(n);
                }
                os_log_error(OS_LOG_DEFAULT,
                    "xMetal fault IB fence=%{public}u segment=%{public}u/%{public}u total=%{public}u%{public}s",
                    job.fence,unsigned(job.segment)+1,unsigned(job.segments),unsigned(job.count),line);
            }
            constexpr const char *kinds[] = {"commands","binIB2","vsc","color","resolve","depth","stencil",
                                              "gpuRead","texture","program","descriptor","temp","scratch","index"};
            static_assert(std::size(kinds)==unsigned(NativeFaultRanges::Kind::Index)+1);
            for (size_t start=0; start<job.ranges.count || (!start && job.ranges.truncated); start+=6) {
                char line[768]{};
                size_t used=0;
                for (size_t i=start; i<job.ranges.count && i<start+6; ++i) {
                    const auto &r=job.ranges.entries[i];
                    const int n=std::snprintf(line+used,sizeof(line)-used," %u.%u %s[%u]=%+lld/%llu/%llu",
                        unsigned(r.ib),unsigned(r.draw),kinds[unsigned(r.kind)],r.slot,
                        (long long)r.delta,(unsigned long long)r.mapped,(unsigned long long)r.logical);
                    if (n<0 || size_t(n)>=sizeof(line)-used) break;
                    used+=size_t(n);
                }
                os_log_error(OS_LOG_DEFAULT,
                    "xMetal fault ranges fence=%{public}u start=%{public}zu total=%{public}zu truncated=%{public}u ib.draw kind[slot]=delta/bytes/logical%{public}s",
                    job.fence,start,job.ranges.count,unsigned(job.ranges.truncated),line);
            }
        });
#endif
        stopSnapshots();
        for (auto &kind : bufferPool_.buckets) {
            for (auto &bucket : kind) {
                while (bucket.count) {
                    auto *slot = std::exchange(bucket.slots[--bucket.count], nullptr);
                    slot->external = false;
                }
            }
        }
        while (bufferPool_.exactImageCount) {
            auto *slot = std::exchange(bufferPool_.exactImages[--bufferPool_.exactImageCount], nullptr);
            slot->external = false;
        }
        bufferPool_.bytes = 0;
        bufferPool_.privateImageBytes = 0;
        bufferPool_.privateCount = 0;
        {
            std::lock_guard<std::mutex> guard(scanoutLock_);
            failure_ = reason;
        }
        if (surfaceCount_)
            for (auto *p : surfaces_)
                if (p->surface) p->surface->isolate();
    }
    return failure_;
}

bool Session::reserveVa(uint64_t extent, uint64_t &va)
{
    if (!extent || extent > maxBufferLength() || (extent & (blit::pageBytes - 1))) return false;
    auto pick = [&]() -> bool {
        auto it = freeVaBySize_.lower_bound({extent, 0});
        if (it == freeVaBySize_.end()) return false;
        const uint64_t len = it->first;
        const uint64_t start = it->second;
        freeVaBySize_.erase(it);
        freeVaByAddr_.erase(start);
        if (len > extent) {
            const uint64_t remStart = start + extent;
            const uint64_t remLen = len - extent;
            try {
                freeVaByAddr_.emplace(remStart, remLen);
                freeVaBySize_.emplace(remLen, remStart);
            } catch (const std::bad_alloc &) {
                freeVaByAddr_.erase(remStart);
                // Re-insert original span best-effort; caller sees OOM/NoSpace.
                try {
                    freeVaByAddr_.emplace(start, len);
                    freeVaBySize_.emplace(len, start);
                } catch (const std::bad_alloc &) {}
                return false;
            }
        }
        va = start;
        return true;
    };
    if (pick()) return true;
    // VA pressure also affects IOSurface imports. Retry only after successfully
    // freeing the bounded, retired scanout/transient/buffer/slab caches.
    if (!hasCachedPages() || releaseScanoutPages()) return false;
    return pick();
}

void Session::freeVa(uint64_t va, uint64_t extent) noexcept
{
    if (!va || !extent) return;
    try {
        uint64_t start = va;
        uint64_t len = extent;
        auto next = freeVaByAddr_.lower_bound(start);
        if (next != freeVaByAddr_.begin()) {
            auto prev = std::prev(next);
            if (prev->first + prev->second == start) {
                start = prev->first;
                len += prev->second;
                freeVaBySize_.erase({prev->second, prev->first});
                freeVaByAddr_.erase(prev);
            }
        }
        if (next != freeVaByAddr_.end() && start + len == next->first) {
            len += next->second;
            freeVaBySize_.erase({next->second, next->first});
            freeVaByAddr_.erase(next);
        }
        freeVaByAddr_.emplace(start, len);
        freeVaBySize_.emplace(len, start);
    } catch (const std::bad_alloc &) {
        // Cannot crash on teardown; VA span stays retired for session lifetime.
    }
}

void Session::linkAllocation(Allocation *slot)
{
    slot->prev = nullptr;
    slot->next = head_;
    if (head_) head_->prev = slot;
    head_ = slot;
    try {
        if (const uint64_t h = slot->liveHandle()) liveHandles_.insert(h);
        if (slot->surface) surfaces_.push_back(slot);
    } catch (const std::bad_alloc &) {
        // Handle/surface secondary indexes degrade cleanly on OOM; unlink removes safely.
    }
}

void Session::unlinkAllocation(Allocation *slot) noexcept
{
    if (slot->prev) slot->prev->next = slot->next;
    else if (head_ == slot) head_ = slot->next;
    if (slot->next) slot->next->prev = slot->prev;
    slot->prev = slot->next = nullptr;
    if (const uint64_t h = slot->liveHandle()) liveHandles_.erase(h);
    if (slot->surface) {
        for (size_t i = 0; i < surfaces_.size(); ++i) {
            if (surfaces_[i] == slot) {
                surfaces_[i] = surfaces_.back();
                surfaces_.pop_back();
                break;
            }
        }
    }
}

void Session::noteHandleChange(uint64_t oldHandle, uint64_t newHandle)
{
    if (oldHandle) liveHandles_.erase(oldHandle);
    if (newHandle) {
        try { liveHandles_.insert(newHandle); }
        catch (const std::bad_alloc &) {}
    }
}

bool Session::overlapsSlabBacking(uintptr_t start, uint64_t bytes) const noexcept
{
    if (!start || !bytes || bytes > UINTPTR_MAX - start) return true;
    auto checkPool = [&](const SlabPool &pool) noexcept {
        for (const auto &slab : pool.slabs) {
            const Allocation *b = slab->backing;
            if (!b || !b->address) continue;
            const uintptr_t base = reinterpret_cast<uintptr_t>(b->address);
            if (start < base + b->mapping.bytes && base < start + bytes) return true;
        }
        return false;
    };
    return checkPool(slabPool_) || checkPool(programSlabs_);
}

bool Session::slabSliceAllowsCaller(const Allocation *backing, uintptr_t start, uint64_t span, bool upload) const noexcept
{
    if (!backing || !backing->slabBacking) return false;
    for (const auto &slab : slabPool_.slabs) {
        if (slab->backing != backing) continue;
        for (const Allocation *slice = slab->slicesHead; slice; slice = slice->slabNext) {
            const uintptr_t base = reinterpret_cast<uintptr_t>(slice->address);
            if (!base || start < base || start >= base + slice->mapping.bytes) continue;
            return slice->external && span <= slice->clientLength &&
                   start - base <= slice->clientLength - span &&
                   (upload || slice != lastBGRA_.target);
        }
        return false;
    }
    return false;
}

IOReturn Session::allocate(uint64_t bytes, bool commands, Allocation *&out, Placement placement,
                           AllocDetail *detail)
{
    const auto result = allocateFresh(bytes, commands, out, placement, detail);
    if (!resourcePressure(result) || failure_ || !hasCachedPages()) return result;
    if (const auto error = releaseScanoutPages()) return error;
    if (detail) *detail = {};
    return allocateFresh(bytes, commands, out, placement, detail);
}

namespace {
struct MemoryPressureContext {
    std::weak_ptr<Session> session;
};
} // namespace

void Session::memoryPressureEvent(void *rawCtx) noexcept
{
    auto *ctx = static_cast<MemoryPressureContext *>(rawCtx);
    if (!ctx) return;
    auto self = ctx->session.lock();
    if (!self) return;
    try {
        self->handleMemoryPressure();
    } catch (...) {}
}

void Session::memoryPressureCancel(void *rawCtx) noexcept
{
    delete static_cast<MemoryPressureContext *>(rawCtx);
}

void Session::startMemoryPressureMonitor() noexcept
{
    if (memoryPressureSource_) return;
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    if (!queue) return;
    auto *ctx = new (std::nothrow) MemoryPressureContext{weak_from_this()};
    if (!ctx) return;
    dispatch_source_t source = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_MEMORYPRESSURE,
        0,
        DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL,
        queue);
    if (!source) {
        delete ctx;
        return;
    }
    dispatch_set_context(source, ctx);
    dispatch_source_set_event_handler_f(source, &Session::memoryPressureEvent);
    dispatch_source_set_cancel_handler_f(source, &Session::memoryPressureCancel);
    memoryPressureSource_ = source;
    dispatch_resume(source);
}

void Session::stopMemoryPressureMonitor() noexcept
{
    auto *source = static_cast<dispatch_source_t>(std::exchange(memoryPressureSource_, nullptr));
    if (!source) return;
    dispatch_source_cancel(source);
    dispatch_release(source);
}

IOReturn Session::drainTransientPool()
{
    if (failure_) return failure_;
    ++transientPool_.epoch;
    for (auto &kind : transientPool_.buckets) {
        for (auto &bucket : kind) {
            while (bucket.count) {
                auto *slot = std::exchange(bucket.slots[--bucket.count], nullptr);
                transientPool_.bytes -= slot->mapping.bytes;
                if (const auto error = release(slot)) return error;
            }
        }
    }
    return kIOReturnSuccess;
}

void Session::handleMemoryPressure()
{
    std::lock_guard<std::mutex> guard(lock_);
    if (!channel_ || !client_.isOpen() || failure_) return;
    (void)drainBufferPool();
    if (!failure_) (void)drainIdleSlabs();
    if (!failure_) (void)drainTransientPool();
}

IOReturn Session::releaseScanoutPages()
{
    if (failure_) return failure_;
    // In-flight leases from before this trim are released on retirement,
    // including when a new display connection has already been established.
    ++descriptors_.epoch;
    while (descriptors_.count) {
        auto *slot = std::exchange(descriptors_.pages[--descriptors_.count], nullptr);
        if (const auto error = release(slot)) return error;
    }
    while (scanoutPages_.count) {
        auto *slot = std::exchange(scanoutPages_.pages[--scanoutPages_.count], nullptr);
        if (const auto error = release(slot)) return error;
    }
    if (const auto error = drainTransientPool()) return error;
    if (const auto error = drainIdleSlabs()) return error;
    return drainBufferPool();
}

IOReturn Session::allocateSlabSlice(uint64_t length, Allocation *&out)
{
    if (!length || length > Slab::maxSliceBytes || Slab::bytes > maxBufferLength())
        return kIOReturnBadArgument;
    const uint32_t sliceBytes = uint32_t((length + Slab::align - 1) & ~(Slab::align - 1));
    Slab *chosen = nullptr;
    std::set<std::pair<uint32_t, uint32_t>>::iterator blockIt;
    for (auto &slab : slabPool_.slabs) {
        if (slab->freeBytes < sliceBytes) continue;
        auto it = slab->freeBySize.lower_bound({sliceBytes, 0});
        if (it != slab->freeBySize.end()) {
            chosen = slab.get();
            blockIt = it;
            break;
        }
    }
    bool createdSlab = false;
    if (!chosen) {
        Allocation *backing = nullptr;
        if (const auto error = allocate(Slab::bytes, false, backing, Placement::SlabBacking))
            return error;
        std::unique_ptr<Slab> fresh;
        try {
            fresh = std::make_unique<Slab>();
            fresh->backing = backing;
            fresh->freeByOffset.emplace(0u, uint32_t(Slab::bytes));
            fresh->freeBySize.emplace(uint32_t(Slab::bytes), 0u);
            slabPool_.slabs.push_back(std::move(fresh));
        } catch (const std::bad_alloc &) {
            (void)release(backing);
            return kIOReturnNoMemory;
        }
        chosen = slabPool_.slabs.back().get();
        blockIt = chosen->freeBySize.begin();
        createdSlab = true;
    }
    const uint32_t blockSize = blockIt->first;
    const uint32_t blockOff = blockIt->second;
    auto *slice = new (std::nothrow) Allocation;
    if (!slice) {
        if (createdSlab) {
            auto *b = chosen->backing;
            slabPool_.slabs.pop_back();
            (void)release(b);
        }
        return kIOReturnNoMemory;
    }
    const uint64_t sliceHandle = slabPool_.nextSliceHandle++;
    slice->mapping = {sliceHandle, chosen->backing->mapping.gpuAddr + blockOff, sliceBytes};
    slice->token = chosen->backing->token;
    slice->address = static_cast<uint8_t *>(chosen->backing->address) + blockOff;
    slice->external = true;
    slice->clientLength = length;
    slice->slab = chosen;
    slice->slabOffset = blockOff;
    if (const auto error = indexView(slice, length)) {
        delete slice;
        if (createdSlab) {
            auto *b = chosen->backing;
            slabPool_.slabs.pop_back();
            (void)release(b);
        }
        return error;
    }
    chosen->freeBySize.erase(blockIt);
    chosen->freeByOffset.erase(blockOff);
    if (blockSize > sliceBytes) {
        const uint32_t remOff = blockOff + sliceBytes;
        const uint32_t remSize = blockSize - sliceBytes;
        try {
            chosen->freeByOffset.emplace(remOff, remSize);
            chosen->freeBySize.emplace(remSize, remOff);
        } catch (const std::bad_alloc &) {
            eraseViewEntry(slice);
            delete slice;
            try {
                chosen->freeByOffset.emplace(blockOff, blockSize);
                chosen->freeBySize.emplace(blockSize, blockOff);
            } catch (const std::bad_alloc &) {}
            if (createdSlab) {
                auto *b = chosen->backing;
                slabPool_.slabs.pop_back();
                (void)release(b);
            }
            return kIOReturnNoMemory;
        }
    }
    if (!createdSlab && chosen->liveSlices == 0 && slabPool_.idleSlabs) --slabPool_.idleSlabs;
    chosen->freeBytes -= sliceBytes;
    ++chosen->liveSlices;
    ++slabPool_.externalSlices;
    slice->slabPrev = nullptr;
    slice->slabNext = chosen->slicesHead;
    if (chosen->slicesHead) chosen->slicesHead->slabPrev = slice;
    chosen->slicesHead = slice;
    out = slice;
    return kIOReturnSuccess;
}

IOReturn Session::allocateProgramSlice(uint64_t length, Allocation *&out)
{
    if (!length || length > Slab::maxSliceBytes || Slab::bytes > maxBufferLength())
        return kIOReturnBadArgument;
    const uint32_t sliceBytes = uint32_t((length + Slab::programAlign - 1) & ~(Slab::programAlign - 1));
    Slab *chosen = nullptr;
    std::set<std::pair<uint32_t, uint32_t>>::iterator blockIt;
    for (auto &slab : programSlabs_.slabs) {
        if (slab->freeBytes < sliceBytes) continue;
        auto it = slab->freeBySize.lower_bound({sliceBytes, 0});
        if (it != slab->freeBySize.end()) {
            chosen = slab.get();
            blockIt = it;
            break;
        }
    }
    bool createdSlab = false;
    if (!chosen) {
        Allocation *backing = nullptr;
        if (const auto error = allocate(Slab::bytes, true, backing, Placement::SlabBacking))
            return error;
        std::unique_ptr<Slab> fresh;
        try {
            fresh = std::make_unique<Slab>();
            fresh->program = true;
            fresh->backing = backing;
            fresh->freeByOffset.emplace(0u, uint32_t(Slab::bytes));
            fresh->freeBySize.emplace(uint32_t(Slab::bytes), 0u);
            programSlabs_.slabs.push_back(std::move(fresh));
        } catch (const std::bad_alloc &) {
            (void)release(backing);
            return kIOReturnNoMemory;
        }
        chosen = programSlabs_.slabs.back().get();
        blockIt = chosen->freeBySize.begin();
        createdSlab = true;
    }
    const uint32_t blockSize = blockIt->first;
    const uint32_t blockOff = blockIt->second;
    auto *slice = new (std::nothrow) Allocation;
    if (!slice) {
        if (createdSlab) {
            auto *b = chosen->backing;
            programSlabs_.slabs.pop_back();
            (void)release(b);
        }
        return kIOReturnNoMemory;
    }
    const uint64_t sliceHandle = programSlabs_.nextSliceHandle++;
    slice->mapping = {sliceHandle, chosen->backing->mapping.gpuAddr + blockOff, sliceBytes};
    slice->address = static_cast<uint8_t *>(chosen->backing->address) + blockOff;
    slice->slab = chosen;
    slice->slabOffset = blockOff;
    chosen->freeBySize.erase(blockIt);
    chosen->freeByOffset.erase(blockOff);
    if (blockSize > sliceBytes) {
        const uint32_t remOff = blockOff + sliceBytes;
        const uint32_t remSize = blockSize - sliceBytes;
        try {
            chosen->freeByOffset.emplace(remOff, remSize);
            chosen->freeBySize.emplace(remSize, remOff);
        } catch (const std::bad_alloc &) {
            delete slice;
            try {
                chosen->freeByOffset.emplace(blockOff, blockSize);
                chosen->freeBySize.emplace(blockSize, blockOff);
            } catch (const std::bad_alloc &) {}
            if (createdSlab) {
                auto *b = chosen->backing;
                programSlabs_.slabs.pop_back();
                (void)release(b);
            }
            return kIOReturnNoMemory;
        }
    }
    if (!createdSlab && chosen->liveSlices == 0 && programSlabs_.idleSlabs) --programSlabs_.idleSlabs;
    chosen->freeBytes -= sliceBytes;
    ++chosen->liveSlices;
    ++programSlabs_.externalSlices;
    slice->slabPrev = nullptr;
    slice->slabNext = chosen->slicesHead;
    if (chosen->slicesHead) chosen->slicesHead->slabPrev = slice;
    chosen->slicesHead = slice;
    out = slice;
    return kIOReturnSuccess;
}

IOReturn Session::releaseSlabSlice(Allocation *slice)
{
    if (!slice || !slice->slab) return poison(kIOReturnNotFound);
    Slab *slab = slice->slab;
    SlabPool &pool = slab->program ? programSlabs_ : slabPool_;
    if (!slab->program) eraseViewEntry(slice);
    if (slice->slabPrev) slice->slabPrev->slabNext = slice->slabNext;
    else if (slab->slicesHead == slice) slab->slicesHead = slice->slabNext;
    if (slice->slabNext) slice->slabNext->slabPrev = slice->slabPrev;
    slice->slabPrev = slice->slabNext = nullptr;
    if (lastBGRA_.target == slice) lastBGRA_ = {};

    uint32_t off = slice->slabOffset;
    uint32_t len = uint32_t(slice->mapping.bytes);
    slab->freeBytes += len;
    if (slab->liveSlices) --slab->liveSlices;
    delete slice;

    try {
        auto next = slab->freeByOffset.lower_bound(off);
        if (next != slab->freeByOffset.begin()) {
            auto prev = std::prev(next);
            if (prev->first + prev->second == off) {
                off = prev->first;
                len += prev->second;
                slab->freeBySize.erase({prev->second, prev->first});
                slab->freeByOffset.erase(prev);
            }
        }
        if (next != slab->freeByOffset.end() && off + len == next->first) {
            len += next->second;
            slab->freeBySize.erase({next->second, next->first});
            slab->freeByOffset.erase(next);
        }
        slab->freeByOffset.emplace(off, len);
        slab->freeBySize.emplace(len, off);
    } catch (const std::bad_alloc &) {}

    if (slab->liveSlices == 0) {
        ++pool.idleSlabs;
        if (pool.idleSlabs > Slab::maxIdleSlabs) {
            for (size_t i = 0; i < pool.slabs.size(); ++i) {
                if (pool.slabs[i].get() == slab) {
                    Allocation *backing = slab->backing;
                    pool.slabs.erase(pool.slabs.begin() + ptrdiff_t(i));
                    --pool.idleSlabs;
                    return release(backing);
                }
            }
        }
    }
    return kIOReturnSuccess;
}

IOReturn Session::drainIdleSlabs()
{
    if (failure_) return failure_;
    auto drainPool = [&](SlabPool &pool) -> IOReturn {
        for (size_t i = 0; i < pool.slabs.size(); ) {
            if (pool.slabs[i]->liveSlices == 0) {
                Allocation *backing = pool.slabs[i]->backing;
                pool.slabs.erase(pool.slabs.begin() + ptrdiff_t(i));
                if (pool.idleSlabs) --pool.idleSlabs;
                if (const auto error = release(backing)) return error;
            } else {
                ++i;
            }
        }
        return kIOReturnSuccess;
    };
    if (const auto error = drainPool(slabPool_)) return error;
    return drainPool(programSlabs_);
}

bool Session::tryPoolBuffer(Allocation *slot) noexcept
{
    if (!bufferPool_.active || failure_ || !slot || slot->surface || slot->heapHold ||
        slot->residentProgram || slot->slab || slot->slabBacking || slot == commands_ ||
        pinned(slot))
        return false;
    if (slot->privateImage) {
        if (slot->address || slot->token) return false;
        const uint64_t bytes = slot->mapping.bytes;
        if (!bytes || bytes > BufferPool::maxPrivateImageEntryBytes ||
            bufferPool_.privateImageBytes + bytes > BufferPool::maxPrivateImageBytes)
            return false;
        const int bucket = BufferPool::exactBucketFor(bytes);
        if (bucket >= 0) {
            auto &b = bufferPool_.buckets[2][bucket];
            if (b.count >= BufferPool::capacityFor(2, size_t(bucket))) return false;
            if (lastBGRA_.target == slot) lastBGRA_ = {};
            slot->clientLength = 0;
            slot->external = true;
            ++bufferPool_.privateCount;
            b.slots[b.count++] = slot;
            bufferPool_.privateImageBytes += bytes;
            return true;
        }
        if (bufferPool_.exactImageCount >= BufferPool::maxExactPrivateImages) return false;
        if (lastBGRA_.target == slot) lastBGRA_ = {};
        slot->clientLength = 0;
        slot->external = true;
        ++bufferPool_.privateCount;
        bufferPool_.exactImages[bufferPool_.exactImageCount++] = slot;
        bufferPool_.privateImageBytes += bytes;
        return true;
    }
    const bool isPrivate = slot->privateBuffer;
    if (isPrivate) {
        if (slot->address || slot->token) return false;
    } else {
        if (!slot->address || !slot->token) return false;
    }
    const int bucket = BufferPool::exactBucketFor(slot->mapping.bytes);
    if (bucket < 0) return false;
    const size_t kind = isPrivate ? 1 : 0;
    auto &b = bufferPool_.buckets[kind][bucket];
    if (b.count >= BufferPool::capacityFor(kind, size_t(bucket)) ||
        bufferPool_.bytes + slot->mapping.bytes > BufferPool::maxBytes)
        return false;
    if (lastBGRA_.target == slot) lastBGRA_ = {};
    slot->clientLength = 0;
    if (isPrivate) {
        slot->external = true;
        ++bufferPool_.privateCount;
    } else {
        slot->external = false;
        updateViewReadable(slot, 0);
    }
    b.slots[b.count++] = slot;
    bufferPool_.bytes += slot->mapping.bytes;
    return true;
}

IOReturn Session::recycleOrRelease(Allocation *slot)
{
    if (slot && slot->slab) return releaseSlabSlice(slot);
    if (tryPoolBuffer(slot)) return kIOReturnSuccess;
    return release(slot);
}

IOReturn Session::drainBufferPool()
{
    if (failure_) return failure_;
    for (size_t kind = 0; kind < bufferPool_.buckets.size(); ++kind) {
        for (auto &bucket : bufferPool_.buckets[kind]) {
            while (bucket.count) {
                auto *slot = std::exchange(bucket.slots[--bucket.count], nullptr);
                if (kind == 2) bufferPool_.privateImageBytes -= slot->mapping.bytes;
                else bufferPool_.bytes -= slot->mapping.bytes;
                if (kind >= 1) {
                    slot->external = false;
                    --bufferPool_.privateCount;
                }
                if (const auto error = release(slot)) return error;
            }
        }
    }
    while (bufferPool_.exactImageCount) {
        auto *slot = std::exchange(bufferPool_.exactImages[--bufferPool_.exactImageCount], nullptr);
        bufferPool_.privateImageBytes -= slot->mapping.bytes;
        slot->external = false;
        --bufferPool_.privateCount;
        if (const auto error = release(slot)) return error;
    }
    return kIOReturnSuccess;
}

void Session::startComposition()
{
    std::lock_guard<std::mutex> guard(lock_);
    descriptors_.active = concurrentWait_ && client_.isOpen() && !failure_;
}

void Session::trimScanoutPages()
{
    std::lock_guard<std::mutex> guard(lock_);
    descriptors_.active = false;
    releaseScanoutPages();
}

IOReturn Session::allocateFresh(uint64_t bytes, bool commands, Allocation *&out, Placement placement,
                                AllocDetail *detail)
{
    const bool gpuOnly = placement == Placement::PrivateImage || placement == Placement::PrivateBuffer;
    constexpr uint64_t mask = blit::pageBytes - 1;
    uint64_t extent = 0, va = 0, mapped = 0, length = 0;
    uintptr_t addr = 0, conflictStart = 0, conflictEnd = 0;
    auto note = [&](const char *stage, IOReturn error, IOReturn cleanup = kIOReturnSuccess) {
        if (detail) *detail = {stage, error, cleanup};
#if defined(XMETAL_DRIVER_BUNDLE)
        if (error == kIOReturnBadMessageID || cleanup == kIOReturnBadMessageID) {
            const unsigned role = placement == Placement::Scratch ? 3 :
                placement == Placement::Program ? 2 : gpuOnly ? 4 : unsigned(commands);
            static std::atomic_uint reports[5]{};
            static constexpr const char *roles[]{"buffer", "commands", "program", "scratch", "private"};
            if (reports[role].fetch_add(1, std::memory_order_relaxed) < 4)
                os_log_error(OS_LOG_DEFAULT, "xMetal allocation mismatch role=%{public}s stage=%{public}s bytes=%{public}llu extent=%{public}llu "
                    "va=%{public}llx mapped=%{public}llx length=%{public}llu addr=%{public}lx conflict=%{public}lx..%{public}lx "
                    "last=%{public}u pending=%{public}zu surfaces=%{public}zu staged=%{public}zu error=%{public}x cleanup=%{public}x",
                    roles[role], stage, bytes, extent, va, mapped, length, (unsigned long)addr,
                    (unsigned long)conflictStart, (unsigned long)conflictEnd,
                    acceptedFence_, pending_, surfaceCount_, stagedCount_, unsigned(error), unsigned(cleanup));
        }
#else
        (void)conflictStart;
        (void)conflictEnd;
#endif
        return cleanup ? cleanup : error;
    };
    if (!bytes || bytes > maxBufferLength() || (commands && gpuOnly))
        return note("alloc-args", kIOReturnBadArgument);
    extent = (bytes + mask) & ~mask;
    VaReservation vaGuard(*this);
    if (!vaGuard.reserve(extent)) return note("find-space", kIOReturnNoSpace);
    va = vaGuard.va;
    auto *slot = new (std::nothrow) Allocation;
    if (!slot) return note("slot-oom", kIOReturnNoMemory);
    slot->mapping = {0, va, extent};
    auto &handle = slot->mapping.handle;
    if (auto error = client_.allocBo(extent, 12, false, &handle)) {
        delete slot;
        return note("alloc-bo", error);
    }
    if (!handle) {
        delete slot;
        return note("alloc-handle-zero", poison(kIOReturnBadMessageID));
    }
    if (hasLiveHandle(handle)) {
        delete slot;
        return note("alloc-handle-dup", poison(kIOReturnBadMessageID));
    }
    vaGuard.commit();
    linkAllocation(slot);
    // Account for the actual page extent, including private staging and
    // any mappings retained after an uncertain submission.
    allocated_.fetch_add(extent, std::memory_order_relaxed);
    // A failed teardown also closes the submission path. An unconfirmed VA
    // cannot go back on the free list.
    auto abort = [&](const char *stage, IOReturn error) {
        const auto cleanup = release(slot);
        return note(stage, error, cleanup);
    };
    // GPU-only private buffers/images are never CPU-mapped: use MAIR[2]=0xF4 (INC_OWBRWA, Outer Shareable)
    // to hit 5.5 MiB LLCC_GPU without ACE-Lite CPU cache snoops. CPU-shared/command buffers stay WB-IS (1, 3).
    if (auto error = client_.mapBo(handle, va, commands ? 1 : 3, gpuOnly ? 2 : 1, gpuOnly ? 2 : 3, &mapped))
        return abort("map-bo", error);
    if (mapped != va) return abort("map-va-mismatch", kIOReturnBadMessageID);
    if (gpuOnly) {
        slot->privateImage = placement == Placement::PrivateImage;
        slot->privateBuffer = placement == Placement::PrivateBuffer;
        out = slot;
        return kIOReturnSuccess;
    }
    if (auto error = client_.cpuMap(handle, &slot->token, &length)) return abort("cpu-map", error);
    if (!slot->token) return note("cpu-token-zero", poison(kIOReturnBadMessageID));
    if (length != extent) return abort("cpu-len-mismatch", kIOReturnBadMessageID);
    void *address = nullptr;
    if (auto error = channel_->map(slot->token, &address, &length)) return abort("channel-map", error);
    slot->address = address;
    addr = reinterpret_cast<uintptr_t>(address);
    if (length != extent) return abort("channel-len-mismatch", kIOReturnBadMessageID);
    if (!addr || (addr & mask))
        return abort("channel-addr-bad", kIOReturnBadMessageID);
    if (overlapsSlabBacking(addr, length))
        return abort("slab-overlap", kIOReturnBadMessageID);
    if (!surfaces_.empty())
        for (auto *p : surfaces_)
            if (p->surface && !p->disjoint(addr, length)) {
                if (p->surface->detachIfStale() && p->disjoint(addr, length)) continue;
                const uintptr_t sBase = p->surface->base;
                const uint64_t sSize = p->surface->stagedBytes ? p->surface->stagedBytes : p->mapping.bytes;
                const uintptr_t sCpu = reinterpret_cast<uintptr_t>(p->address);
                if (p->surface->stagedBytes && sCpu && addr < sCpu + p->mapping.bytes && sCpu < addr + length) {
                    conflictStart = sCpu;
                    conflictEnd = sCpu + p->mapping.bytes;
                } else {
                    conflictStart = sBase;
                    conflictEnd = sSize <= UINTPTR_MAX - sBase ? sBase + sSize : UINTPTR_MAX;
                }
                return abort(p->surface->stagedBytes ? "staged-overlap" : "surface-overlap", kIOReturnBadMessageID);
            }
    if (placement == Placement::SlabBacking) {
        if (commands) {
            if (auto error = indexView(slot, 0, &conflictStart, &conflictEnd))
                return abort("index-view", error);
        } else {
            std::lock_guard<std::mutex> guard(viewsLock_);
            auto next = std::lower_bound(views_.begin(), views_.end(), addr,
                [](const CPUView &view, uintptr_t address) { return view.start < address; });
            if ((next != views_.end() && addr + length > next->start) ||
                (next != views_.begin() && (next - 1)->end > addr)) {
                return abort("slab-view-overlap", kIOReturnBadMessageID);
            }
        }
        slot->slabBacking = true;
    } else if (auto error = indexView(slot, commands || placement == Placement::Scratch ? 0 : bytes,
                                      &conflictStart, &conflictEnd)) {
        return abort("index-view", error);
    }
    out = slot;
    return kIOReturnSuccess;
}

// Keep an ordered, nonoverlapping index of *CPU* addresses. A private
// command, descriptor, or upload page has no caller-readable prefix.
// The vector retains its capacity across recurring staging allocations.
IOReturn Session::indexView(Allocation *slot, size_t logical, uintptr_t *conflictStart, uintptr_t *conflictEnd)
{
    const uintptr_t start = reinterpret_cast<uintptr_t>(slot->address);
    const size_t size = slot->mapping.bytes;
    if (!start || !size || size > UINTPTR_MAX - start || logical > size)
        return kIOReturnBadMessageID;
    std::lock_guard<std::mutex> guard(viewsLock_);
    auto next = std::lower_bound(views_.begin(), views_.end(), start,
        [](const CPUView &view, uintptr_t address) { return view.start < address; });
    if (next != views_.end() && start + size > next->start) {
        if (conflictStart) *conflictStart = next->start;
        if (conflictEnd) *conflictEnd = next->end;
        return kIOReturnBadMessageID;
    }
    if (next != views_.begin() && (next - 1)->end > start) {
        if (conflictStart) *conflictStart = (next - 1)->start;
        if (conflictEnd) *conflictEnd = (next - 1)->end;
        return kIOReturnBadMessageID;
    }
    try {
        views_.insert(next, CPUView{start, start + size, start + logical, slot});
    } catch (const std::bad_alloc &) {
        return kIOReturnNoMemory;
    }
    return kIOReturnSuccess;
}

void Session::updateViewReadable(Allocation *slot, size_t logical) noexcept
{
    if (!slot || !slot->address) return;
    std::lock_guard<std::mutex> guard(viewsLock_);
    const uintptr_t start = reinterpret_cast<uintptr_t>(slot->address);
    auto it = std::lower_bound(views_.begin(), views_.end(), start,
        [](const CPUView &view, uintptr_t address) { return view.start < address; });
    if (it != views_.end() && it->owner == slot)
        it->readableEnd = start + logical;
}

void Session::eraseViewEntry(const Allocation *slot) noexcept
{
    if (!slot || !slot->address) return;
    std::lock_guard<std::mutex> guard(viewsLock_);
    const uintptr_t start = reinterpret_cast<uintptr_t>(slot->address);
    auto it = std::lower_bound(views_.begin(), views_.end(), start,
        [](const CPUView &view, uintptr_t address) { return view.start < address; });
    if (it != views_.end() && it->owner == slot) views_.erase(it);
}

IOReturn Session::dropView(Allocation *slot)
{
    if (slot->address) {
        std::lock_guard<std::mutex> guard(viewsLock_);
        const uintptr_t start = reinterpret_cast<uintptr_t>(slot->address);
        auto it = std::lower_bound(views_.begin(), views_.end(), start,
            [](const CPUView &view, uintptr_t address) { return view.start < address; });
        if (auto error = channel_->unmap(slot->token, slot->address)) return error;
        // Map validation can fail before the index is updated. Never remove
        // an existing interval for a different BO during that rollback.
        if (it != views_.end() && it->owner == slot) views_.erase(it);
        slot->address = nullptr;
    }
    if (slot->token) {
        if (auto error = client_.cpuUnmap(slot->mapping.handle, slot->token)) return error;
        slot->token = 0;
    }
    return kIOReturnSuccess;
}

// ProgramSet holds lock_ across installation of all of its variants.
// No allocation is published until its CPU view and lease are both gone.
IOReturn Session::install(const air::Shader *key, const void *data, size_t bytes)
{
    if (!key || !data || !bytes) return kIOReturnBadArgument;
    if (failure_) return failure_;
    if (!client_.isOpen()) return kIOReturnNotOpen;
    decltype(programs_)::iterator slot;
    try {
        auto inserted = programs_.emplace(key, nullptr);
        if (!inserted.second) return kIOReturnExclusiveAccess;
        slot = inserted.first;
    } catch (const std::bad_alloc &) {
        return kIOReturnNoMemory;
    }
    Allocation *storage = nullptr;
    auto required = bytes;
#if XMETAL_VSC
    xMetalBinningView bin{};
    size_t offset = 0;
    const auto &vs = key->binary();
    if (vs.stage == XMETAL_STAGE_VERTEX && vs.attribute_count && vs.vertex_id_reg == XMETAL_IR3_NO_REG &&
        vs.instance_id_reg == XMETAL_IR3_NO_REG && xmetal_binary_binning(&vs,&bin,nullptr,0) &&
        bin.code && bin.code_bytes && bin.code_alignment && bin.code_alignment <= blit::pageBytes &&
        !(blit::pageBytes % bin.code_alignment) && bytes <= UINT32_MAX) {
        offset = (bytes + bin.code_alignment - 1) / bin.code_alignment * bin.code_alignment;
        if (offset <= UINT32_MAX && offset + bin.code_bytes <= maxBufferLength()) required = offset + bin.code_bytes;
        else offset = 0;
    }
#endif
    IOReturn error = kIOReturnUnsupported;
    const bool useProgramSlab = bufferPool_.active && Slab::bytes <= maxBufferLength();
    if (useProgramSlab && required <= Slab::maxSliceBytes) {
        error = allocateProgramSlice(required, storage);
        if (resourcePressure(error) && !failure_ && required > bytes && bytes <= Slab::maxSliceBytes)
            error = allocateProgramSlice(bytes, storage);
    }
    if (error && !failure_) {
        error = allocate(required, true, storage, Placement::Program);
        if (resourcePressure(error) && !failure_ && required > bytes)
            error = allocate(bytes, true, storage, Placement::Program);
    }
    if (error) {
        programs_.erase(slot);
        return error;
    }
    std::memcpy(storage->address, data, bytes);
#if XMETAL_VSC
    if (offset && required <= storage->mapping.bytes) {
        std::memcpy(static_cast<uint8_t *>(storage->address) + offset, bin.code, bin.code_bytes);
        storage->binningOffset = uint32_t(offset);
    }
#endif
    std::atomic_thread_fence(std::memory_order_release);
    if (storage->slab) {
        storage->address = nullptr;
        storage->token = 0;
    } else if (auto dropErr = dropView(storage)) {
        programs_.erase(slot);
        return poison(dropErr);
    }
    storage->external = true;
    storage->residentProgram = true;
    slot->second = storage;
    return kIOReturnSuccess;
}

void Session::uninstall(const air::Shader *key)
{
    auto it = programs_.find(key);
    if (it == programs_.end()) {
        poison(kIOReturnNotFound);
        return;
    }
    auto *storage = it->second;
    programs_.erase(it);
    pipelineCache_.erase(
        std::remove_if(pipelineCache_.begin(), pipelineCache_.end(),
            [key](const PipelineCacheEntry &e) { return e.vs == key || e.fs == key; }),
        pipelineCache_.end());
    storage->external = false;
    if (storage->slab && storage->slab->program && programSlabs_.externalSlices)
        --programSlabs_.externalSlices;
    if (!failure_ && !pinned(storage)) release(storage);
}

IOReturn Session::beginScanout(const void *command)
{
    std::lock_guard<std::mutex> guard(scanoutLock_);
    if (failure_) return failure_;
    if (!scanoutOpen_) return kIOReturnNotOpen;
    if (!command) return kIOReturnBadArgument;
    if (scanoutCommand_) return kIOReturnBusy;
    scanoutCommand_ = command;
    scanout_ = {};
    return kIOReturnSuccess;
}

Session::ScanoutReceipt Session::endScanout(const void *command)
{
    std::lock_guard<std::mutex> guard(scanoutLock_);
    if (!command || scanoutCommand_ != command) return {"receipt", 0, false, kIOReturnBadMessageID};
    scanoutCommand_ = nullptr;
    scanout_.failure = failure_;
    return scanout_;
}

IOReturn Session::frameFailure()
{
    std::lock_guard<std::mutex> guard(scanoutLock_);
    return failure_;
}

IOReturn Session::scanoutFailure()
{
    std::lock_guard<std::mutex> guard(lock_);
    return failure_;
}

IOReturn Session::mapSurface(Allocation &slot, SurfaceMap mode)
{
    const uint64_t va = slot.mapping.gpuAddr, handle = slot.liveHandle();
    const NativeAdrenoAbiBoMap map = [&] {
        switch (mode) {
        case SurfaceMap::ReadOnly:
            // Only the read bit. Session initialization requires IO coherence
            // (OwnedCoherent), which the KMD applies to imported RO pages.
            return NativeAdrenoAbiBoMap{handle, va, 1, 1, 3, 0};
        case SurfaceMap::WriteCombined:
            return NativeAdrenoAbiBoMap{handle, va, 3, 0, 2, xmetal::driver::abi::MapRequireWriteCombinedImport};
        case SurfaceMap::Uncached:
            return NativeAdrenoAbiBoMap{handle, va, 3, 0, 2, NativeAdrenoMapFlagRequireUncached};
        case SurfaceMap::Coherent:
        default:
            return NativeAdrenoAbiBoMap{handle, va, 3, 1, 3, xmetal::driver::abi::MapRequireWritableCoherentImport};
        }
    }();
    NativeAdrenoAbiBoMapReply mapped{};
    if (auto error = channel_->call(NativeAdrenoMethodBoMap, &map, sizeof(map), &mapped, sizeof(mapped)))
        return error;
    const bool iovaOk = mapped.iova == va;
    const bool surfaceOk = slot.surface->valid();
    if (iovaOk && surfaceOk) return kIOReturnSuccess;
#if defined(XMETAL_DRIVER_BUNDLE)
    static std::atomic_uint reports{0};
    if (reports.fetch_add(1, std::memory_order_relaxed) < 4)
        os_log_error(OS_LOG_DEFAULT, "xMetal surface map mismatch mode=%{public}u iovaOk=%{public}u valid=%{public}u "
            "va=%{public}llx mapped=%{public}llx bytes=%{public}llu last=%{public}u pending=%{public}zu",
            unsigned(mode), unsigned(iovaOk), unsigned(surfaceOk), va, mapped.iova, slot.mapping.bytes,
            acceptedFence_, pending_);
#endif
    return kIOReturnBadMessageID;
}

IOReturn Session::rebindSurface(Allocation &slot)
{
    auto &hold = *slot.surface;
    const NativeAdrenoAbiBoImport request{hold.base,slot.mapping.bytes};
    NativeAdrenoAbiBoAllocReply reply{};
    auto status = channel_->call(NativeAdrenoMethodBoImport,&request,sizeof(request),&reply,sizeof(reply));
    if (!reply.handle && SurfaceHold::refused(status)) return status;
    if (status || !reply.handle) return poison(status ? status : kIOReturnBadMessageID);
    if (hasLiveHandle(reply.handle)) return poison(kIOReturnBadMessageID);
    const uint64_t prevHandle = slot.liveHandle();
    hold.wcHandle = reply.handle;
    noteHandleChange(prevHandle, reply.handle);
    const auto mode = hold.mapMode == SurfaceMap::Coherent ? SurfaceMap::WriteCombined : hold.mapMode;
    if (auto error = mapSurface(slot, mode)) {
        if (auto cleanup = client_.freeBo(reply.handle)) return poison(cleanup);
        noteHandleChange(reply.handle, 0);
        hold.wcHandle = 0;
        return error;
    }
    return kIOReturnSuccess;
}

IOReturn Session::release(Allocation *slot)
{
    if (!slot) return poison(kIOReturnNotFound);
    if (slot->slab) return releaseSlabSlice(slot);
    if (slot != head_ && !slot->prev) return poison(kIOReturnNotFound);
    if (slot->surface) slot->surface->adjustDrawableUse(SurfaceHold::DrawableUse::Hold);
    if (auto error = dropView(slot)) return poison(error);
    if (auto handle = slot->liveHandle())
        if (auto error = client_.freeBo(handle)) return poison(error);
    const uint64_t freedVa = slot->mapping.gpuAddr;
    const uint64_t freedBytes = slot->mapping.bytes;
    unlinkAllocation(slot);
    if (slot->surface) {
        if (slot->surface->stagedBytes) --stagedCount_;
        if (slot->surface->publishDirect) --directPublishCount_;
        slot->surface->released = true;
        --surfaceCount_;
    }
    if (slot->heapHold) slot->heapHold->released = true;
    if (lastBGRA_.target == slot) lastBGRA_ = {};
    allocated_.fetch_sub(freedBytes, std::memory_order_relaxed);
    delete slot;
    freeVa(freedVa, freedBytes);
    return kIOReturnSuccess;
}

IOReturn Session::newBuffer(uint64_t length, std::unique_ptr<Buffer> &out, AllocDetail *detail)
{
    return makeBuffer(length, out, Placement::Shared, detail, true);
}

IOReturn Session::newBufferWithBytes(const void *bytes, uint64_t length, std::unique_ptr<Buffer> &out,
                                     AllocDetail *detail)
{
    if (!bytes) return kIOReturnBadArgument;
    if (auto error = makeBuffer(length, out, Placement::Shared, detail, false)) return error;
    if (length) std::memcpy(out->contents(), bytes, size_t(length));
    return kIOReturnSuccess;
}

IOReturn Session::newPrivateImage(uint64_t length, std::unique_ptr<Buffer> &out, AllocDetail *detail, bool linearCube)
{
    if (linearCube && (!length || length % (6 * blit::pageBytes))) return kIOReturnBadArgument;
    if (auto error = makeBuffer(length, out, Placement::PrivateImage, detail)) return error;
    out->linearCube_ = linearCube;
    return kIOReturnSuccess;
}

IOReturn Session::newPrivateBuffer(uint64_t length, std::unique_ptr<Buffer> &out)
{
    return makeBuffer(length, out, Placement::PrivateBuffer);
}

IOReturn Session::newMemorylessImage(std::unique_ptr<Buffer> &out, AllocDetail *detail)
{
    auto note = [&](const char *stage, IOReturn error) {
        if (detail) *detail = {stage, error, kIOReturnSuccess};
        return error;
    };
    if (out) return note("memoryless-args", kIOReturnBadArgument);
    std::lock_guard<std::mutex> guard(lock_);
    if (!client_.isOpen()) return note("session-closed", kIOReturnNotOpen);
    if (failure_) return note("session-poisoned", failure_);
    out.reset(new (std::nothrow) Buffer);
    if (!out) return note("buffer-wrapper-oom", kIOReturnNoMemory);
    out->owner_ = shared_from_this();
    return kIOReturnSuccess;
}

IOReturn Session::makeBuffer(uint64_t length, std::unique_ptr<Buffer> &out, Placement placement,
                             AllocDetail *detail, bool zero)
{
    auto note = [&](const char *stage, IOReturn error) {
        if (detail) *detail = {stage, error, kIOReturnSuccess};
        return error;
    };
    if (out) return note("make-args", kIOReturnBadArgument);
    auto buffer = std::unique_ptr<Buffer>(new (std::nothrow) Buffer);
    if (!buffer) return note("buffer-wrapper-oom", kIOReturnNoMemory);
    bool needsZero = false;
    void *zeroAddress = nullptr;
    {
        std::lock_guard<std::mutex> guard(lock_);
        if (!client_.isOpen()) return note("session-closed", kIOReturnNotOpen);
        if (failure_) return note("session-poisoned", failure_);
        // 256 KiB Slab sub-allocator for <=64 KiB shared linear textures/buffers.
        if (bufferPool_.active && placement == Placement::Shared &&
            length > 0 && length <= Slab::maxSliceBytes && Slab::bytes <= maxBufferLength()) {
            Allocation *slice = nullptr;
            const auto slabErr = allocateSlabSlice(length, slice);
            if (!slabErr) {
                buffer->storage_ = slice;
                buffer->length_ = length;
                buffer->owner_ = shared_from_this();
                needsZero = zero;
                zeroAddress = slice->address;
                goto ready;
            }
            if (!resourcePressure(slabErr) || failure_) return note("slab-alloc", slabErr);
        }
        const bool poolable = bufferPool_.active &&
            (placement == Placement::Shared || placement == Placement::PrivateBuffer ||
             placement == Placement::PrivateImage);
        const size_t kind = placement == Placement::PrivateImage ? 2 :
                            placement == Placement::PrivateBuffer ? 1 : 0;
        const int bucket = poolable ? BufferPool::bucketFor(length, maxBufferLength()) : -1;
        constexpr uint64_t pageMask = blit::pageBytes - 1;
        const uint64_t exactExtent = (length <= UINT64_MAX - pageMask) ? ((length + pageMask) & ~pageMask) : 0;
        if (bucket >= 0 && bufferPool_.buckets[kind][bucket].count) {
            auto &b = bufferPool_.buckets[kind][bucket];
            auto *slot = std::exchange(b.slots[--b.count], nullptr);
            if (kind == 2) bufferPool_.privateImageBytes -= slot->mapping.bytes;
            else bufferPool_.bytes -= slot->mapping.bytes;
            if (kind >= 1) {
                --bufferPool_.privateCount;
            } else {
                slot->clientLength = length;
                updateViewReadable(slot, length);
                needsZero = zero;
                zeroAddress = slot->address;
            }
            slot->external = true;
            buffer->storage_ = slot;
        } else if (poolable && kind == 2 && bucket < 0 && exactExtent && bufferPool_.exactImageCount) {
            Allocation *reused = nullptr;
            for (unsigned i = bufferPool_.exactImageCount; i-- > 0; ) {
                if (bufferPool_.exactImages[i]->mapping.bytes == exactExtent) {
                    reused = bufferPool_.exactImages[i];
                    for (unsigned j = i + 1; j < bufferPool_.exactImageCount; ++j)
                        bufferPool_.exactImages[j - 1] = bufferPool_.exactImages[j];
                    bufferPool_.exactImages[--bufferPool_.exactImageCount] = nullptr;
                    bufferPool_.privateImageBytes -= reused->mapping.bytes;
                    --bufferPool_.privateCount;
                    reused->external = true;
                    break;
                }
            }
            if (reused) {
                buffer->storage_ = reused;
            } else {
                auto error = allocate(length, false, buffer->storage_, placement, detail);
                if (error) return error;
                buffer->storage_->external = true;
            }
        } else {
            const uint64_t request = bucket >= 0 ? BufferPool::sizes[bucket] : length;
            auto error = allocate(request, false, buffer->storage_, placement, detail);
            if (bucket >= 0 && resourcePressure(error) && !failure_) {
                if (exactExtent && exactExtent < request) {
                    if (detail) *detail = {};
                    error = allocate(length, false, buffer->storage_, placement, detail);
                }
            }
            if (error) return error;
            buffer->storage_->external = true;
            if (placement == Placement::Shared) {
                buffer->storage_->clientLength = length;
                if (request > length) updateViewReadable(buffer->storage_, length);
            }
        }
        buffer->length_ = length;
        buffer->owner_ = shared_from_this();
    }
ready:
    if (needsZero) std::memset(zeroAddress, 0, length);
    out = std::move(buffer);
    return kIOReturnSuccess;
}

void Session::quarantineAllocation(Allocation *slot) noexcept
{
    if (!slot) return;
    try {
        if (slot->surface) slot->surface->adjustDrawableUse(SurfaceHold::DrawableUse::Hold);
        quarantined_.insert(slot);
    } catch (const std::bad_alloc &) {
        (void)poison(kIOReturnNoMemory);
    }
}

void Session::drop(Allocation *slot)
{
    std::lock_guard<std::mutex> guard(lock_);
    slot->external = false;
    if (slot->slab) {
        if (slabPool_.externalSlices) --slabPool_.externalSlices;
        if (!failure_ && !pinned(slot) && !isQuarantined(slot)) (void)releaseSlabSlice(slot);
        return;
    }
    if (!failure_ && !pinned(slot) && !isQuarantined(slot)) recycleOrRelease(slot);
}

IOReturn Session::rebindUbwcCompanion(Allocation &slot, uint64_t anchorHandle)
{
    const uint64_t compHandle = slot.liveHandle();
    if (!anchorHandle || !compHandle || anchorHandle == compHandle || !slot.ubwcMeta[3])
        return kIOReturnBadArgument;
    uint8_t payload[28]{};
    std::memcpy(payload, "UBW5", 4);
    std::memcpy(payload + 4, &compHandle, sizeof(compHandle));
    std::memcpy(payload + 12, slot.ubwcMeta, sizeof(slot.ubwcMeta));
    const IOReturn status = client_.setMetadata(anchorHandle, payload, sizeof(payload));
    if (!status) slot.ubwcAnchorHandle = anchorHandle;
    return status;
}

bool Session::queryDpuScanout(uint64_t iosHandle)
{
    if (!iosHandle) return false;
    std::lock_guard<std::mutex> guard(lock_);
    if (failure_ || !client_.isOpen()) return false;
    return client_.setMetadata(iosHandle, "DPUQ", 4u) == kIOReturnSuccess;
}

bool Session::pairUbwcCompanion(uint64_t iosHandle, uint64_t compHandle,
                                uint32_t pixelOffset, uint32_t pixelPitch,
                                uint32_t flagPitch, uint32_t totalBytes)
{
    if (!iosHandle || !compHandle || iosHandle == compHandle || !totalBytes) return false;
    std::lock_guard<std::mutex> guard(lock_);
    if (failure_ || !client_.isOpen()) return false;
    uint8_t payload[28]{};
    std::memcpy(payload, "UBW5", 4);
    std::memcpy(payload + 4, &compHandle, sizeof(compHandle));
    const uint32_t meta[4]{pixelOffset, pixelPitch, flagPitch, totalBytes};
    std::memcpy(payload + 12, meta, sizeof(meta));
    if (client_.setMetadata(iosHandle, payload, sizeof(payload)) != kIOReturnSuccess)
        return false;
    for (auto *slot : surfaces_) {
        if (slot && slot->liveHandle() == compHandle) {
            slot->ubwcCompanion = true;
            slot->ubwcAnchorHandle = iosHandle;
            std::memcpy(slot->ubwcMeta, meta, sizeof(meta));
            break;
        }
    }
    return true;
}

IOReturn Session::setPriority(uint32_t foreground, uint32_t background)
{
    if (foreground > 5u || foreground == 3u || background > 5u) return kIOReturnBadArgument;
    std::lock_guard<std::mutex> guard(lock_);
    if (!client_.isOpen()) return kIOReturnNotOpen;
    if (failure_) return failure_;
    priorityForeground_ = foreground;
    priorityBackground_ = background;
    if (!channel_->supportsSetPriority()) return kIOReturnSuccess;
    const NativeAdrenoAbiPriority req{foreground, background};
    const auto status = channel_->call(NativeAdrenoMethodSetPriority, &req, sizeof(req), nullptr, 0);
    return status == kIOReturnUnsupported ? kIOReturnSuccess : status;
}

Buffer::~Buffer() { if (owner_ && storage_) owner_->drop(storage_); }
bool Buffer::privateImageLayout() const { return storage_ && storage_->privateImage && !linearCube_; }
uint64_t Buffer::allocatedSize() const { return storage_ ? storage_->mapping.bytes : 0; }
uint64_t Buffer::gpuAddress() const { return storage_ ? storage_->mapping.gpuAddr : 0; }
void *Buffer::contents() const { return storage_ ? storage_->address : nullptr; }

IOReturn Session::validate(const Copy &c, size_t &words) const
{
    const auto valid = [&](const Buffer *b, uint64_t offset) {
        return b && b->owner_.get() == this && b->storage_ && !b->privateImageLayout() &&
               offset < b->length_ && c.bytes <= b->length_ - offset;
    };
    if (!valid(c.source, c.sourceOffset) || !valid(c.destination, c.destinationOffset))
        return kIOReturnBadArgument;
    const auto plan = planMetalBufferCopy(device_.chip_id, c.source->storage_->mapping,
        c.sourceOffset, c.destination->storage_->mapping, c.destinationOffset, c.bytes);
    if (plan.status == MetalBlitStatus::Unaligned) return kIOReturnUnsupported;
    if (plan.status == MetalBlitStatus::TooLarge || plan.words > blit::maxIBWords - words)
        return kIOReturnNoSpace;
    if (plan.status != MetalBlitStatus::Ok) return kIOReturnBadArgument;
    words += plan.words;
    return kIOReturnSuccess;
}

IOReturn Session::checkStatus(Completion &result)
{
    NativeAdrenoSharedStatus st{};
    const bool haveSnapshot = peekSharedStatus(st);
    if (haveSnapshot && sharedStatusClean(st)) {
        result.faults = faults_;
        result.suspends = suspends_;
        return kIOReturnSuccess;
    }
    if (auto error = client_.status(&result.faults, &result.suspends)) return poison(error);
    if (faults_ != result.faults || suspends_ != result.suspends) return poison(kIOReturnAborted);
    // An epoch published after GetStatus may already contain a newer fault.
    if (haveSnapshot && !(st.flags & NativeAdrenoStatusPoisoned) &&
        st.suspends == static_cast<uint32_t>(suspends_)) {
        statusFaultEpoch_ = st.fault_epoch;
        statusRecoveryEpoch_ = st.recovery_epoch;
    }
    return kIOReturnSuccess;
}

IOReturn Session::execute(const Copy *copies, size_t count, uint64_t timeoutNs,
                          Completion &result, SubmissionNotice notice)
{
    result = {};
    if (!copies || !count || count > blit::maxIBWords / blit::wordsPerCopy ||
        timeoutNs < 1000 || timeoutNs > UINT64_C(0xffffffff) * 1000)
        return kIOReturnBadArgument;
    std::unique_lock<std::mutex> guard(lock_,std::defer_lock);
    if (!concurrentWait_) guard.lock();
    if (concurrentWait_ || stagedCount_ || directPublishCount_) {
        if (guard.owns_lock()) guard.unlock();
        Batch batch(*this);
        if (auto error = batch.blit(copies, count)) return error;
        return batch.execute(timeoutNs, result, notice);
    }
    if (!client_.isOpen()) return kIOReturnNotOpen;
    if (failure_) return failure_;
    size_t words = 0;
    for (size_t i = 0; i < count; ++i)
        if (auto error = validate(copies[i], words)) return error;
    const auto bytes = words * sizeof(uint32_t);
    if (commands_ && commands_->mapping.bytes < bytes) {
        if (auto error = release(commands_)) return error;
        commands_ = nullptr;
    }
    if (!commands_) {
        if (auto error = allocate(bytes, true, commands_)) return error;
    }
    if (auto error = encode(copies, count, words, *commands_)) return error;
    return submitAndWait(*commands_, bytes, timeoutNs, result, notice);
}

IOReturn Session::encode(const Copy *copies, size_t count, size_t words, Allocation &commands) const
{
    size_t offset = 0;
    auto *dst = static_cast<uint32_t *>(commands.address);
    for (size_t i = 0; i < count; ++i) {
        const auto &c = copies[i];
        const auto encoded = encodeMetalBufferCopy(device_.chip_id, c.source->storage_->mapping,
            c.sourceOffset, c.destination->storage_->mapping, c.destinationOffset,
            c.bytes, dst + offset, words - offset);
        if (encoded.status != MetalBlitStatus::Ok) return kIOReturnInternalError;
        offset += encoded.words;
    }
    if (offset != words) return kIOReturnInternalError;
    return kIOReturnSuccess;
}

IOReturn Session::Staging::allocate(size_t bytes, Allocation *&out, bool commands, Placement placement)
{
    auto &pool = owner.descriptors_;
    const bool table = placement == Placement::Descriptors && commands &&
        bytes && bytes <= blit::pageBytes && descriptorEpoch && descriptorEpoch == pool.epoch;
    const bool pooled = table && pool.leased < pool.pages.size();
    const bool reuse = pooled && pool.count;
    auto &transient = owner.transientPool_;
    const bool transientEligible = !pooled && transient.active && transientEpoch &&
        transientEpoch == transient.epoch &&
        ((commands && (placement == Placement::Shared || placement == Placement::Descriptors)) ||
         (!commands && (placement == Placement::Scratch || placement == Placement::PrivateImage)));
    const bool transientWritable = !commands;
    const int transientBucket = transientEligible ?
        TransientPool::bucketFor(bytes, owner.maxBufferLength()) : -1;
    // Allocate tracking storage before taking a page. A vector growing
    // geometrically also avoids copying the entire list for every draw.
    try {
        live.push_back({nullptr, pooled, int8_t(transientBucket), transientWritable, placement == Placement::Descriptors});
    } catch (const std::bad_alloc &) {
        return kIOReturnNoMemory;
    }
    if (reuse) {
        out = std::exchange(pool.pages[--pool.count], nullptr);
        std::memset(out->address, 0, blit::pageBytes);
    } else if (transientBucket >= 0 && transient.buckets[transientWritable][transientBucket].count) {
        auto &bucket = transient.buckets[transientWritable][transientBucket];
        out = std::exchange(bucket.slots[--bucket.count], nullptr);
        transient.bytes -= out->mapping.bytes;
        if (!(commands && placement == Placement::Shared))
            std::memset(out->address, 0, bytes);
    } else {
        const uint64_t request = transientBucket >= 0 ? TransientPool::sizes[transientBucket] : bytes;
        const Placement allocPlacement = (transientBucket >= 0 && placement == Placement::PrivateImage)
            ? Placement::Scratch : placement;
        auto error = owner.allocate(request, commands, out, allocPlacement);
        if (transientBucket >= 0 && resourcePressure(error) && !owner.failure_) {
            constexpr uint64_t mask = blit::pageBytes - 1;
            const uint64_t exact = (uint64_t(bytes) + mask) & ~mask;
            if (exact < request) {
                live.back().transientBucket = -1;
                error = owner.allocate(bytes, commands, out, placement);
            }
        }
        if (error) {
            live.pop_back();
            return error;
        }
    }
    live.back().slot = out;
    if (table) {
        ++tables;
        if (pooled) ++pool.leased;
        else ++excess; // Always temporary, even if an earlier fence retires.
        if (!std::exchange(drew,true)) ++draws;
        if (reuse) {
            ++hits;
            if (!std::exchange(hit,true)) ++hitDraws;
        }
    }
    return kIOReturnSuccess;
}

IOReturn Session::Staging::fragmentDescriptors(size_t bytes, Allocation *&out, uint32_t &offset)
{
    offset = 0;
    // Only the first PS table of each compositor draw can share a page.
    // All slices belong to this one stage, fully encoded before submission.
    // Keep the actual BO in live until the last physical fence retires.
    if (!descriptorEpoch || descriptorEpoch != owner.descriptors_.epoch || drew ||
        !bytes || bytes > blit::pageBytes || bytes % 80) return descriptors(bytes, out);
    const auto stride = (bytes + 63) & ~size_t(63);
    if (!fragment.slot || stride > blit::pageBytes - fragment.used) {
        const auto before = hits;
        if (auto error = descriptors(bytes, out)) return error;
        fragment = {out, stride, hits != before};
        return kIOReturnSuccess;
    }
    out = fragment.slot;
    offset = static_cast<uint32_t>(fragment.used);
    fragment.used += stride;
    ++packed;
    ++draws;
    drew = true;
    if (fragment.reused) {
        ++hitDraws;
        hit = true;
    }
    return kIOReturnSuccess;
}

void Session::Staging::publishDescriptors()
{
    // Once at the first accepted segment. All descriptor pages remain
    // owned by this stage through the final physical fence.
    auto &stats = owner.descriptors_.stats;
    stats.draws += draws;
    stats.hitDraws += hitDraws;
    stats.pages += tables;
    stats.packed += packed;
    stats.hits += hits;
    stats.excess += excess;
    stats.pending += tables;
    stats.peak = std::max(stats.peak, stats.pending);
    submitted = true;
}

IOReturn Session::Staging::allocateScanout(size_t bytes, Allocation *&out)
{
    if (!bytes || bytes > blit::pageBytes || !scanout ||
        scanoutPages.count == scanoutPages.pages.size()) return allocate(bytes, out);
    auto &spare = owner.scanoutPages_;
    if (spare.count) {
        out = std::exchange(spare.pages[--spare.count], nullptr);
        std::memset(out->address, 0, blit::pageBytes);
    } else if (const auto error = owner.allocate(bytes, true, out)) {
        return error;
    }
    scanoutPages.pages[scanoutPages.count++] = out;
    return kIOReturnSuccess;
}

IOReturn Session::Staging::finish(IOReturn result, bool confirmedScanout, bool retired,
                                 [[maybe_unused]] const InFlight *flight,
                                 [[maybe_unused]] uint64_t retryTimeoutNs)
{
#if XMETAL_VSC
    if (visibility.issued) {
        namespace v = a8xx::vsc;
        // One failed pass must not hide another pass's guard corruption
        // or primitive overflow. Read only the successfully retired prefix.
        const bool healthy = retired && !owner.failure_;
        bool hadExhausted = false;
        for (size_t i = 0; i < visibility.issued; ++i) {
            auto &pass = visibility.passes[i];
            const auto status = pass.lease.finish(pass.ticket, healthy ? v::Completion::Healthy :
                                                  v::Completion::Failed, owner.pitch_);
            if (!healthy) continue;
            if (status == v::Result::Overflow) {
                visibility.overflowed = true;
            } else if (status == v::Result::Exhausted) {
                hadExhausted = true;
                if (!result) result = kIOReturnOverrun;
            } else if (status != v::Result::Completed) return owner.poison(kIOReturnIOError);
        }
        bool retriedOk = false;
        if (healthy && !result && visibility.overflowed) {
            // Replaying a producer after its consumer (including a later
            // pass on this very fence) cannot repair the consumer. Never
            // publish a partial image or retry after a direct handoff.
            const auto retry = [&]() -> bool {
                if (owner.pending_ || visibility.prepared != 1 || visibility.issued != 1 ||
                    !visibility.finalFence || (flight && flight->directPublished)) return false;
                const uint64_t budget = retryTimeoutNs ? retryTimeoutNs : UINT64_C(1000000000);
                auto &entry = visibility.passes[0];
                a8xx::PassPlan plan{};
                if (!entry.hasFallback || !a8xx::planPass(entry.pass, plan)) {
                    return false;
                }
                const uint32_t extra = a8xx::gmemCapacity(entry.pass, plan);
                constexpr uint32_t common = sm8850gpu::context::commonWords;
                if (!extra || !entry.rootBo || !entry.rootBo->address ||
                    entry.targetWords > sm8850gpu::blit::maxIBWords - common ||
                    extra > sm8850gpu::blit::maxIBWords - common - entry.targetWords) {
                    return false;
                }
                const uint32_t fallbackCap = common + entry.targetWords + extra;
                Allocation *fallbackBo = nullptr;
                if (owner.allocate(uint64_t(fallbackCap) * 4, true, fallbackBo)) {
                    return false;
                }
                try {
                    live.push_back({fallbackBo, false, -1, false});
                } catch (const std::bad_alloc &) {
                    (void)owner.release(fallbackBo);
                    return false;
                }
                auto *words = static_cast<uint32_t *>(fallbackBo->address);
                auto *origWords = static_cast<const uint32_t *>(entry.rootBo->address);
                std::memcpy(words, sm8850gpu::context::prefix.data(), common * 4);
                if (entry.targetWords)
                    std::memcpy(words + common, origWords + common, entry.targetWords * 4);
                uint32_t used = common + entry.targetWords;
                if (!a8xx::emitGmem(entry.pass, entry.targets, entry.stream, words, used)) {
                    return false;
                }
                const NativeAdrenoAbiSubmitBuffer retryIb{
                    fallbackBo->mapping.handle, fallbackBo->mapping.gpuAddr, size_t(used) * 4};
                Completion retryDone{};
                if (owner.issue(&retryIb, 1, retryDone, {}, flight)) return false;
                owner.trace_.accept(uint32_t(retryDone.fence), 0, 1, 1, [&](size_t) {
                    NativeIBTrace info{};
                    info.bytes = uint32_t(retryIb.bytes);
                    return info;
                });
                if (owner.waitSerial(budget, retryDone)) return false;
                return retryDone.retired;
            };
            retriedOk = retry();
            if (owner.failure_) return owner.failure_;
            if (!retriedOk && !result) result = kIOReturnOverrun;
        }
        if (healthy && !result && !hadExhausted && !retriedOk && visibility.finalFence)
            owner.binnedFence_.store(visibility.finalFence,std::memory_order_relaxed);
    }
#endif
    // A transport failure can leave the whole array in flight. The existing
    // poisoned-session close path retains GPU mappings until clientClose.
    if (owner.failure_) return owner.failure_;
    auto &pool = owner.descriptors_;
    auto &transient = owner.transientPool_;
    if (!result && retired && timing.count) {
        const auto *ticks = static_cast<const volatile uint64_t *>(timing.page->address);
        for (unsigned i = 0; i < timing.count; ++i) {
            const auto &probe=timing.probes[i];
            auto *cost=&owner.passTiming_;
#if XMETAL_VSC
            if (probe.visibility) cost=&owner.visibilityTiming_.timings;
#endif
            NativePassTiming::Crossing crossing{};
            const uint64_t start=ticks[2*i], end=ticks[2*i+1];
#if defined(XMETAL_DRIVER_BUNDLE)
            const auto previous=cost->accepted;
#endif
            cost->complete(probe,start,end,owner.logTiles_ ? &crossing : nullptr);
#if defined(XMETAL_DRIVER_BUNDLE)
            if (owner.logTiles_ && previous!=cost->accepted && NativePassTiming::logSample(cost->accepted)) {
                const auto &h=cost->history[probe.slot];
                const auto &k=h.key;
                // Keep the independent measurement and both smoothed costs
                // together. This is one completed pass, never a crossover.
                os_log(OS_LOG_DEFAULT,
                       "XMRET1 vsc=%{public}u size=%{public}ux%{public}u format=%{public}u grid=%{public}ux%{public}u draws=%{public}u q256=%{public}u mode=%{public}u ticks=%{public}u means=%{public}u/%{public}u valid=%{public}u/%{public}u",
                       unsigned(probe.visibility),k.width,k.height,k.format,k.gridX,k.gridY,
                       probe.visibility?k.coverage:k.draws,probe.visibility?k.draws:k.coverage,
                       unsigned(probe.gmem),uint32_t(end-start),uint32_t(h.mean[0]),uint32_t(h.mean[1]),
                       h.valid[0],h.valid[1]);
            }
            if (crossing.interval.cutoff) {
                const auto &k=cost->history[probe.slot].key;
                const auto &c=crossing;
                os_log(OS_LOG_DEFAULT,
                       "XMCUT1 vsc=%{public}u size=%{public}ux%{public}u stride=%{public}u format=%{public}u group=%{public}u reads=%{public}u load=%{public}u grid=%{public}ux%{public}u pixels=%{public}u gmemBytes=%{public}u pitch=%{public}u/%{public}u low=%{public}u high=%{public}u cut=%{public}u ticks=%{public}u/%{public}u/%{public}u/%{public}u age=%{public}u",
                       unsigned(probe.visibility),k.width,k.height,k.stride,k.format,k.draws,k.reads,k.load,
                       k.gridX,k.gridY,k.tilePixels,k.gmemBytes,k.drawPitch,k.primitivePitch,
                       c.interval.low,c.interval.high,c.interval.cutoff,c.lowTicks[0],c.lowTicks[1],
                       c.highTicks[0],c.highTicks[1],c.oldest);
            }
#endif
        }
        timing.count = 0;
    }
    if (submitted) pool.stats.pending -= tables;
    while (!live.empty()) {
        const auto page = live.back();
        live.pop_back();
        if (page.descriptor) --pool.leased;
        if (!result && retired && page.descriptor && pool.active &&
            descriptorEpoch == pool.epoch && pool.count < pool.pages.size()) {
            pool.pages[pool.count++] = page.slot;
        } else if (!result && retired && page.transientBucket >= 0 && transient.active &&
                   transientEpoch == transient.epoch &&
                   page.slot->mapping.bytes == TransientPool::sizes[page.transientBucket] &&
                   transient.buckets[page.transientWritable][page.transientBucket].count <
                       TransientPool::capacityFor(page.transientWritable, size_t(page.transientBucket)) &&
                   transient.bytes + page.slot->mapping.bytes <= TransientPool::maxBytes) {
            auto &bucket = transient.buckets[page.transientWritable][page.transientBucket];
            bucket.slots[bucket.count++] = page.slot;
            transient.bytes += page.slot->mapping.bytes;
        } else if (result == kIOReturnAborted && !retired) {
            owner.quarantineAllocation(page.slot);
        } else if (auto error = owner.release(page.slot)) {
            return error;
        }
    }
    auto &spare = owner.scanoutPages_;
    while (scanoutPages.count) {
        auto *slot = std::exchange(scanoutPages.pages[--scanoutPages.count], nullptr);
        if (!result && confirmedScanout && spare.count < spare.pages.size()) {
            spare.pages[spare.count++] = slot;
        } else if (result == kIOReturnAborted && !retired) {
            owner.quarantineAllocation(slot);
        } else if (auto error = owner.release(slot)) {
            return error;
        }
    }
    return result;
}

bool Session::buffersOverlapHost(const Buffer *a, const Buffer *b) noexcept
{
    if (!a || !b || a == b) return false;
    return a->storage_ != b->storage_ &&
           NativeResourceTracker::hostRangesOverlap(a->storage_, b->storage_);
}

// Keep the resource enumeration shared with conflicts(). The third argument
// identifies reads performed during CPU preparation, before *any* segment runs.
template<class Visit>
void Session::Batch::Item::visitBuffers(Visit &&visit) const
{
    auto check = [&](const Buffer *b, bool write, bool prepared = false) {
        if (b) visit(b, write, prepared);
    };
    const auto &a = access;
    check(a.read, false);
    check(a.other, false);
    check(a.constant, false, true);
    if (a.additional) {
        for (auto *t : a.additional->textures) check(t, false);
        for (unsigned i = 0; i < a.additional->count; ++i) check(a.additional->reads[i], false, true);
        for (unsigned i = 0; i < a.additional->gpuCount; ++i) check(a.additional->gpuReads[i], false);
    }
    if (a.compute) {
        for (unsigned i = 0; i < a.compute->bufferCount; ++i) check(a.compute->buffers[i], false);
        for (unsigned i = 0; i < a.compute->textureCount; ++i) check(a.compute->textures[i], false);
        for (unsigned i = 0; i < a.compute->outputCount; ++i) check(a.compute->outputs[i], true);
    }
    if (a.query) check(a.query->buffer, true);
    check(a.write, true);
    check(a.secondary(), true);
    check(a.storage(), true);
    check(a.packedStorage(), true);
    if (a.attachments) for (auto *t : *a.attachments) check(t, true);
    for (const auto &copy : copies) {
        check(copy.source, false);
        check(copy.destination, true);
    }
}

struct Session::Batch::Dependencies {
    // Very short lists cost less to check directly. Larger batches keep
    // newest-first read/write chains per allocation in one flat arena.
    static constexpr size_t directLimit = 6;
    struct Use {
        size_t item, previous, distinct;
    };
    struct History {
        size_t reader = 0, writer = 0;
        History *alias = this;
    };
    struct Region {
        uintptr_t end;
        History *member;
    };
    std::vector<Use> uses;
    std::unordered_map<const void *, History> resources;
    std::map<uintptr_t, Region> regions;

    static const void *key(const Buffer *buffer)
    {
        // Memoryless attachments have identities but no backing allocation.
        return buffer->storage_ ? static_cast<const void *>(buffer->storage_) : buffer;
    }

    bool mayHaveWriter(const Buffer *buffer) const
    {
        // A new import might alias an earlier host span. The reverse copy
        // walker must resolve the exact range and all intermediate sources.
        if (buffer->storage_->surface) return true;
        auto it = resources.find(key(buffer));
        return it != resources.end() && it->second.writer;
    }

    explicit Dependencies(size_t count)
    {
        uses.reserve(4 * count + 1);
        uses.push_back({}); // End of chain.
        resources.reserve(count);
    }

    // Sparse bit set: enumerate a pair once, in original command order, even
    // for duplicate bindings and an item that both reads and writes a BO.
    struct Candidates {
        static_assert(maxCommandOperations <= 64 * 64);
        uint64_t words[(maxCommandOperations + 63) / 64];
        uint64_t active = 0;
        void add(size_t i) {
            const size_t word = i / 64;
            const uint64_t mask = UINT64_C(1) << word;
            if (!(active & mask)) {
                active |= mask;
                words[word] = 0;
            }
            words[word] |= UINT64_C(1) << (i % 64);
        }
        size_t next() {
            if (!active) return maxCommandOperations;
            const unsigned word = __builtin_ctzll(active);
            auto &bits = words[word];
            const unsigned bit = __builtin_ctzll(bits);
            bits &= bits - 1;
            if (!bits) active &= active - 1;
            return word * 64 + bit;
        }
    };

    // Different imports may share host pages. Merge overlapping host spans
    // into disjoint components, splicing their membership rings in O(1).
    // References into unordered_map survive rehash. A detached import can
    // leave extra candidates, never replace the live overlap test below.
    History &history(const Buffer *buffer)
    {
        const auto *bo = buffer->storage_;
        auto [it, inserted] = resources.try_emplace(key(buffer));
        auto &h = it->second;
        if (!inserted || !bo || !bo->surface) return h;
        uintptr_t start = 0, end = 0;
        if (!bo->surface->liveHostRange(start, end, bo->mapping.bytes)) return h;
        auto pos = regions.lower_bound(start);
        if (pos != regions.begin() && std::prev(pos)->second.end > start) --pos;
        while (pos != regions.end() && pos->first < end) {
            start = std::min(start, pos->first);
            end = std::max(end, pos->second.end);
            std::swap(h.alias, pos->second.member->alias);
            pos = regions.erase(pos);
        }
        regions.emplace_hint(pos, start, Region{end, &h});
        return h;
    }

    // Consecutive writes to precisely the same attachments in one render
    // pass are compatible. Only collapse the WAW edge: look up prior reads,
    // sampled inputs and host aliases independently, even for these draws.
    static bool sameTargets(const Item &x, const Item &y)
    {
        const auto &a = x.access;
        const auto &b = y.access;
        return x.scope && x.scope == y.scope && a.engine == Engine::Draw && b.engine == Engine::Draw &&
               a.write == b.write && a.secondary() == b.secondary() && a.attachments == b.attachments &&
               !a.storage() && !a.packedStorage() && !b.storage() && !b.packedStorage() &&
               !a.query && !b.query && !a.compute && !b.compute &&
               x.group == y.group && bool(a.additional) == bool(b.additional) &&
               ((a.program == b.program && a.fragment == b.fragment) ||
                (x.group && a.additional && a.program && a.fragment && b.program && b.fragment));
    }

    void record(const Item &item, const std::vector<Item> &items, size_t index)
    {
        item.visitBuffers([&](const Buffer *buffer, bool write, bool) {
            auto &h = history(buffer);
            auto &head = write ? h.writer : h.reader;
            if (head && uses[head].item == index) return;
            const bool repeat = write && head && sameTargets(items[uses[head].item], item);
            uses.push_back({index, head, repeat ? uses[head].distinct : head});
            head = uses.size() - 1;
        });
    }

    void collect(const Item &item, const std::vector<Item> &items, size_t segment, Candidates &out)
    {
        item.visitBuffers([&](const Buffer *buffer, bool write, bool prepared) {
            auto &own = history(buffer);
            auto *h = &own;
            do {
                // GPU consumers only depend on this segment. CPU-prepared
                // reads must still check *all* earlier ranges, even when a
                // later writer to this BO only covered a disjoint interval.
                const size_t start = prepared ? 0 : segment;
                for (size_t p = h->writer; p && uses[p].item >= start;) {
                    const auto &use = uses[p];
                    if (write && h == &own && sameTargets(items[use.item], item)) {
                        p = use.distinct;
                    } else {
                        out.add(use.item);
                        p = use.previous;
                    }
                }
                if (write)
                    for (size_t p = h->reader; p && uses[p].item >= segment; p = uses[p].previous)
                        out.add(uses[p].item);
                h = h->alias;
            } while (h != &own);
        });
    }
};

Session::Batch::Batch(Session &owner, Programs policy) : owner_(owner), programs_(policy) {}
Session::Batch::~Batch() = default;

IOReturn Session::Batch::reserve(size_t count)
{
    if (error_) return error_;
    if (consumed_) return reject(kIOReturnNotPermitted);
    if (count > maxCommandOperations) return reject(kIOReturnNoSpace);
    try {
        items_.reserve(count);
        return kIOReturnSuccess;
    } catch (const std::bad_alloc &) {
        return reject(kIOReturnNoMemory);
    }
}

bool Session::Batch::Item::conflicts(const Item &b) const
{
    // Each typed IB includes its own serial engine state and termination.
    // This is not a universal inter-engine barrier. In particular a CP write
    // wait alone is insufficient for a subsequent shader fetch. Access is
    // tracked by whole owned BO, even for non-overlapping byte ranges.
    const auto &a = access;
    const auto &other = b.access;
    {
        const bool bothBlit = a.engine == Engine::Blit && other.engine == Engine::Blit;
        bool hostConflict = false;
        visitBuffers([&](const Buffer *ba, bool wa, bool) {
            if (hostConflict || !ba->storage_ || !ba->storage_->surface) return;
            b.visitBuffers([&](const Buffer *bb, bool wb, bool) {
                if (hostConflict || (!wa && !wb) || !bb->storage_ || !bb->storage_->surface) return;
                if (!buffersOverlapHost(ba, bb)) return;
                if (bothBlit && !ba->storage_->surface->stagedBytes && !bb->storage_->surface->stagedBytes)
                    return;
                hostConflict = true;
            });
        });
        if (hostConflict) return true;
    }
    if (a.engine==Engine::Timestamp && (other.engine==Engine::Timestamp || other.engine==Engine::Blit))
        return false;
    // The CP publishes results once at the end of the render IB. Do not
    // treat other draws of this same pass as intermediate consumers.
    if ((a.query && other.reads(a.query->buffer)) ||
        (other.query && a.reads(other.query->buffer))) return true;
    for (auto output:{a.storage(),a.packedStorage()})
        if (other.reads(output) || other.writes(output)) return true;
    for (auto output:{other.storage(),other.packedStorage()})
        if (a.reads(output) || a.writes(output)) return true;
    if (a.compute)
        for (unsigned i = 0; i < a.compute->outputCount; ++i)
            if (other.reads(a.compute->outputs[i]) || other.writes(a.compute->outputs[i])) return true;
    if (other.compute)
        for (unsigned i = 0; i < other.compute->outputCount; ++i)
            if (a.reads(other.compute->outputs[i]) || a.writes(other.compute->outputs[i])) return true;
    // A2D cleans CCU/UCHE and waits for idle before the next IB invalidates its inputs.
    if (a.engine == Engine::A2D && other.engine == Engine::A2D) return false;
    // GMEM STORE cleans the blit cache and waits for idle before the A2D IB invalidates.
    if (a.engine == Engine::Draw && a.privateColorStore && other.engine == Engine::A2D &&
        (other.read == a.write || other.write == a.write) && !a.reads(other.write)) return false;
    if (a.engine == Engine::Blit && other.engine == Engine::Blit) return false;
    if (a.engine == Engine::Blit || other.engine == Engine::Blit) {
        const auto &shader = a.engine == Engine::Blit ? other : a;
        const auto &transfers = a.engine == Engine::Blit ? copies : b.copies;
        for (const auto &copy : transfers)
            if (shader.writes(copy.source) || shader.writes(copy.destination) ||
                shader.reads(copy.destination)) return true;
        return false;
    }
    // A complete private STORE or mip chain ends with CACHE_CLEAN and WFI.
    // A distinct draw IB invalidates CCHE and UCHE before its texture fetch.
    if (other.reads(a.write)) {
        const bool sampled = other.additional ? other.additional->samples(a.write) : other.other == a.write;
        const bool stored = a.engine == Engine::A2D || (a.privateColorStore && scope && scope != b.scope);
        const bool feedback = other.additional && other.additional->framebufferFetch;
        if (!stored || !b.scope || feedback || (other.destinationReads && !a.privateColorStore) ||
            other.engine != Engine::Draw || !other.fragment ||
            !sampled || other.writes(a.write) || b.readsPreparedDataFrom(*this)) return true;
    }
    if (other.reads(a.secondary()) ||
        a.reads(other.write) || a.reads(other.secondary())) return true;
    bool overlap = other.writes(a.write) || other.writes(a.secondary());
    if (a.attachments) for (auto t:*a.attachments) {
        if (other.reads(t)) return true;
        overlap |= other.writes(t);
    }
    if (other.attachments) for (auto t:*other.attachments) if (a.reads(t)) return true;
    if (!overlap) return false;
    if (a.write != other.write || a.secondary() != other.secondary() ||
        (a.attachments != other.attachments &&
         (!a.attachments || !other.attachments || a.attachments->slots!=other.attachments->slots)) ||
        a.engine != other.engine) return true;
    if (a.program == other.program && a.fragment == other.fragment) return false;
    // Each transformed IB2 body binds its own VS, FS, constants and descriptors.
    return a.engine != Engine::Draw || !scope || scope != b.scope || !group || group != b.group ||
           !a.program || !other.program || !a.fragment || !other.fragment || !a.additional || !other.additional ||
           bool(a.storage()) != bool(other.storage()) || bool(a.packedStorage()) != bool(other.packedStorage());
}

bool Session::Batch::Item::readsPreparedDataFrom(const Item &earlier) const
{
    // Every IB is validated and staged before accepting any prefix. Reject
    // inputs sampled on the CPU during preparation if an earlier segment
    // will change them. GPU-only reads observe the completed producer.
    if (!access.constant && !access.additional) return false;
    auto overlaps = [](Access::Range read, Access::Range write) {
        if (!read.bytes || !write.bytes) return true;
        return read.offset <= write.offset ? write.offset - read.offset < read.bytes :
                                             read.offset - write.offset < write.bytes;
    };
    auto prepared = [&](const Buffer *target, Access::Range write = {}) {
        if (!target) return false;
        if (target == access.constant && overlaps(access.constantRange, write)) return true;
        if (buffersOverlapHost(target, access.constant)) return true;
        if (access.additional)
            for (unsigned i = 0; i < access.additional->count; ++i) {
                if (access.additional->reads[i] == target &&
                    overlaps(access.additional->readRanges[i], write)) return true;
                if (buffersOverlapHost(target, access.additional->reads[i])) return true;
            }
        return false;
    };
    if (prepared(earlier.access.write,earlier.access.writeRange) || prepared(earlier.access.secondary()) ||
        prepared(earlier.access.storage()) || prepared(earlier.access.packedStorage())) return true;
    if (earlier.access.compute)
        for (unsigned i = 0; i < earlier.access.compute->outputCount; ++i)
            if (prepared(earlier.access.compute->outputs[i])) return true;
    if (earlier.access.attachments)
        for (auto t:*earlier.access.attachments) if (prepared(t)) return true;
    for (const auto &copy : earlier.copies)
        if (prepared(copy.destination, {copy.destinationOffset, copy.bytes})) return true;
    return false;
}

IOReturn Session::Batch::reject(IOReturn error)
{
    if (!error_) error_ = error;
    dependencies_.reset();
    return error_;
}

IOReturn Session::Batch::add(Item &&item)
{
    if (error_) return error_;
    if (consumed_) return reject(kIOReturnNotPermitted);
    if (items_.size() >= maxCommandOperations) return reject(kIOReturnNoSpace);
    // A planar store resolves its 2x2 blocks at retirement. The next
    // encoder must see those planes, including for a subsequent Load.
    if (!items_.empty() && items_.back().scope && items_.back().scope!=item.scope &&
        items_.back().scope->planarStore) return kXMetalBatchSplitRequired;
    const bool textureToBuffer = item.access.engine == Engine::TextureToBuffer;
    const bool partials = item.access.engine == Engine::VectorPartials;
    const bool indirectCompute = item.access.engine == Engine::IndirectCompute ||
                                 item.access.engine == Engine::GeneralCompute;
    if (item.access.engine == Engine::Buffers || item.access.engine == Engine::Textures ||
        textureToBuffer || partials || indirectCompute)
        item.computeEncoder = encoderIndex_;
    size_t passStart = items_.size();
    auto unsupported = [&]([[maybe_unused]] size_t index, [[maybe_unused]] bool prepared) {
#if defined(XMETAL_DRIVER_BUNDLE)
        if (item.access.engine == Engine::Draw && item.access.additional) {
            static std::atomic<unsigned> reports{0};
            auto n = reports.load(std::memory_order_relaxed);
            while (n < 8 && !reports.compare_exchange_weak(n, n+1, std::memory_order_relaxed)) {}
            if (n < 8) {
                const auto &prior = items_[index];
                const auto &a = prior.access;
                const auto &b = item.access;
                unsigned samples = 0, stored = 0, cpu = 0;
                for (auto *t : b.additional->textures) {
                    samples |= unsigned(a.writes(t));
                    stored |= unsigned(a.storesColor(t));
                }
                for (unsigned j=0; j<b.additional->count; ++j)
                    cpu |= unsigned(a.writes(b.additional->reads[j]));
                // Booleans and operation indices only. No handles or payloads.
                os_log_error(OS_LOG_DEFAULT,
                    "xMetal transform rejected gate=dependency op=%{public}zu start=%{public}zu pass=%{public}zu "
                    "prior=%{public}zu engine=%{public}u prepared=%{public}u sameScope=%{public}u "
                    "producerStorage=%{public}u consumerStorage=%{public}u sampled=%{public}u stored=%{public}u "
                    "cpu=%{public}u dstRead=%{public}u dstWritten=%{public}u fetch=%{public}u "
                    "copies=%{public}zu n=%{public}u",
                    items_.size(), segmentStart_, passStart, index, unsigned(a.engine), unsigned(prepared),
                    unsigned(item.scope && prior.scope == item.scope), unsigned(a.storage() || a.packedStorage()),
                    unsigned(b.storage() || b.packedStorage()), samples, stored, cpu, unsigned(a.reads(b.write)),
                    unsigned(a.writes(b.write)), unsigned(b.additional->framebufferFetch), prior.copies.size(), n+1);
            }
        }
        if (textureToBuffer || partials) {
            static std::atomic<unsigned> reports{0};
            if (reports.fetch_add(1, std::memory_order_relaxed) < 12) {
                const auto &a = items_[index].access;
                const auto &b = item.access;
                // Resource roles only. Never log an address, handle, constant or pixel.
                os_log_error(OS_LOG_DEFAULT,
                    "xMetal vector rejected prepared=%{public}u op=%{public}zu start=%{public}zu prior=%{public}zu "
                    "engine=%{public}u->%{public}u sameEncoder=%{public}u stores=%{public}x "
                    "srcWritten=%{public}u srcStored=%{public}u boundsWritten=%{public}u "
                    "dstRead=%{public}u dstWritten=%{public}u storage=%{public}u copies=%{public}zu",
                    unsigned(prepared), items_.size(), segmentStart_, index, unsigned(a.engine), unsigned(b.engine),
                    unsigned(item.computeEncoder && items_[index].computeEncoder == item.computeEncoder),
                    unsigned(a.storedColorMask), unsigned(a.writes(b.read)), unsigned(a.storesColor(b.read)),
                    unsigned(a.writes(b.constant)), unsigned(a.reads(b.write)), unsigned(a.writes(b.write)),
                    unsigned(a.storage() || a.packedStorage()), items_[index].copies.size());
            }
        }
#endif
        return reject(kIOReturnUnsupported);
    };
    if (item.scope && !items_.empty() && items_.back().scope == item.scope)
        passStart = std::max(segmentStart_, scopeStart_);

    const size_t index = items_.size();
    Dependencies::Candidates candidates;
    if (index < Dependencies::directLimit) {
        for (size_t i = 0; i < index; ++i) candidates.add(i);
    } else {
        if (!dependencies_) {
            dependencies_ = std::make_unique<Dependencies>(items_.capacity());
            for (size_t i = 0; i < index; ++i) dependencies_->record(items_[i], items_, i);
        }
        dependencies_->collect(item, items_, segmentStart_, candidates);
    }
    bool dependency = false;
    bool renderDependency = false;
    for (size_t i = candidates.next(); i < index; i = candidates.next()) {
        const auto &prior = items_[i];
        if (i < segmentStart_) {
            if (item.readsPreparedDataFrom(prior)) return unsupported(i, true);
        } else if (prior.conflicts(item)) {
            if (item.readsPreparedDataFrom(prior)) return unsupported(i, true);
            if (textureToBuffer && prior.access.engine == Engine::Draw &&
                prior.access.writes(item.access.read) && !prior.access.storesColor(item.access.read))
                return unsupported(i, false);
            if (indirectCompute && prior.access.engine == Engine::Draw && item.access.compute) {
                for (unsigned t = 0; t < item.access.compute->textureCount; ++t) {
                    const auto *tex = item.access.compute->textures[t];
                    if (prior.access.writes(tex) && prior.access.storage() != tex &&
                        prior.access.packedStorage() != tex && !prior.access.storesColor(tex))
                        return unsupported(i, false);
                }
            }
            // A render pass may read the pool reused for luma partials.
            // Only a pure read of the destination qualifies here. In particular
            // a discarded source, stale bounds or a second writer must still fail.
            const bool drawReadBeforeWrite = textureToBuffer && item.computeEncoder && prior.scope &&
                prior.access.engine == Engine::Draw && prior.access.program && prior.access.fragment &&
                prior.access.reads(item.access.write) && !prior.access.writes(item.access.write) &&
                !prior.access.writes(item.access.read) && !prior.access.writes(item.access.constant);
            if (item.computeEncoder && prior.computeEncoder == item.computeEncoder) {
                dependency = true;
            } else if (partials && item.computeEncoder && prior.computeEncoder &&
                       prior.access.engine == Engine::TextureToBuffer && prior.access.write == item.access.read) {
                // QuartzCore can split the two reductions across serial encoders.
                // The GPU reads the partials only after the prefix fence retires.
                // The bounds snapshot is still checked above before staging.
                dependency = true;
            } else if (textureToBuffer && !prior.access.storage() && !prior.access.packedStorage() &&
                       (drawReadBeforeWrite || prior.access.storesColor(item.access.read) ||
                        (prior.access.engine==Engine::A2D && prior.access.write==item.access.read))) {
                // Retire all prior readers before overwriting their buffer.
                // A source produced by a draw still requires a store or resolve.
#if defined(XMETAL_DRIVER_BUNDLE)
                // One planning sample per producer role, even for multi-draw passes.
                const auto &a = prior.access;
                unsigned role = drawReadBeforeWrite ? 5u : a.engine == Engine::A2D ? 0u :
                    a.write == item.access.read ? 1u :
                    a.secondary() == item.access.read ? 2u : 4u;
                if (role == 4u && a.attachments)
                    for (unsigned j = 0; j < 8; ++j)
                        if ((a.storedColorMask & (0x100u << j)) &&
                            (*a.attachments)[PassAttachments::resolve(j)] == item.access.read) {
                            role = 3u;
                            break;
                        }
                static std::atomic<unsigned> seen{0};
                const unsigned bit = 1u << role;
                if (!(seen.load(std::memory_order_relaxed) & bit) &&
                    !(seen.fetch_or(bit, std::memory_order_relaxed) & bit))
                    os_log(OS_LOG_DEFAULT, "xMetal vector barrier op=%{public}zu prior=%{public}zu "
                           "role=%{public}u stores=%{public}x",
                           items_.size(), i, role, unsigned(a.storedColorMask));
#endif
                dependency = true;
            } else if (i < passStart) {
                renderDependency = true;
            } else {
                return unsupported(i, false);
            }
        }
    }
    // Publish a boundary only after all possibly allocating operations.
    // If recording fails, reject() discards the uncommitted side index.
    const size_t start = dependency ? index : renderDependency ? passStart : segmentStart_;
    item.beginsSegment = start && index == start;
    if (dependencies_) dependencies_->record(item, items_, index);
    items_.push_back(std::move(item));
    if (start != segmentStart_ && start < index) items_[start].beginsSegment = true;
    segmentStart_ = start;
    scopeStart_ = std::max(start, passStart);
    return kIOReturnSuccess;
}

IOReturn Session::sampleTime(uint64_t &cpu,uint64_t &gpu)
{
    std::lock_guard<std::mutex> guard(lock_);
    cpu=gpu=0;
    if (failure_) return failure_;
    const auto start=mach_absolute_time();
    if (auto e=client_.timestamp(&gpu)) return e;
    cpu=start+(mach_absolute_time()-start)/2;
    return kIOReturnSuccess;
}

IOReturn Session::Batch::timestamp(const Buffer *b,size_t offset,bool barrier)
{
    if (!b || b->owner_.get()!=&owner_ || !b->storage_ || !b->contents() ||
        (offset&7) || offset>b->length_ || 8>b->length_-offset) return reject(kIOReturnBadArgument);
    return record({Engine::Timestamp,nullptr,nullptr,b,nullptr,nullptr},{},
        [b,offset,barrier](auto &storage,auto &ib,NativeRenderStream *)->IOReturn {
            const auto addr=b->storage_->mapping.gpuAddr+offset;
            if (!addr || (addr&7)) return kIOReturnBadArgument;
            uint32_t words[NativePassTiming::words];
            NativePassTiming::stamp(words, addr);
            const size_t skip=barrier?0:3,bytes=sizeof(words)-skip*sizeof(uint32_t);
            Allocation *commands=nullptr;
            if (auto e=storage.allocate(bytes,commands)) return e;
            std::memcpy(commands->address,words+skip,bytes);
            ib={commands->mapping.handle,commands->mapping.gpuAddr,bytes};
            return kIOReturnSuccess;
        });
}

bool Session::Batch::readShared(const Buffer *b,size_t offset,void *out,size_t length)
{
    const auto destination = reinterpret_cast<uintptr_t>(out);
    if (!out || !length || length > UINTPTR_MAX-destination ||
        !b || b->owner_.get()!=&owner_ || !b->storage_ || offset>b->length_ || length>b->length_-offset)
        return false;
    // At command expansion time syncSurfaces(false) has not run yet. After
    // retirement the caller's original pages are the authoritative copy.
    std::unique_lock<std::mutex> guard(owner_.lock_);
    auto *slot = b->storage_;
    // A GPU read pins ordinary coherent shared pages without producing new
    // CPU data. Keep the original retirement barrier on every import (also
    // no-copy, heaps and staged pages), private allocation and program.
    const bool ordinary = slot->external && !slot->surface && !slot->privateImage &&
        !slot->privateBuffer && !slot->residentProgram && slot->address && slot->token &&
        slot->clientLength == b->length_ && b->length_ <= slot->mapping.bytes;
    bool shared = false, waited = false;
    auto &stats = owner_.descriptors_.stats;
    while (!owner_.failure_ && owner_.pending_) {
        if (ordinary) {
            // Another queue can issue while retireOldest drops the lock.
            // Recheck every flight, even if only the output remains pinned.
            NativeResourceTracker::HostRead access{};
            for (size_t i = 0; i < owner_.pending_; ++i)
                owner_.flights_[i]->resources.hostRead(access,slot,destination,length);
            if (!access.producer && !access.output && !(access.shared && access.importedWriter)) {
                shared = access.shared;
                break;
            }
            if (!waited) {
                if (access.producer) ++stats.readProducer;
                else if (access.output) ++stats.readOutput;
                else ++stats.readImport;
                waited = true;
            }
        } else if (!owner_.pinned(slot) && !owner_.writesOverlappingHost(slot)) break;
        owner_.retireOldest(guard);
    }
    const bool ok = !owner_.failure_ && owner_.client_.isOpen() && slot->readShared(offset,out,length);
    if (ok && shared && !waited) ++stats.readShared;
    return ok;
}

bool Session::Batch::hasPendingWrite(const Buffer *b,size_t offset,size_t length) const
{
    if (consumed_ || error_ || !length || !b || b->owner_.get()!=&owner_ ||
        !b->storage_ || offset>b->length_ || length>b->length_-offset) return false;
    if (dependencies_ && !dependencies_->mayHaveWriter(b)) return false;
    for (auto i=items_.rbegin();i!=items_.rend();++i) {
        if (i->access.writes(b)) return true;
        if (b->storage_->surface) {
            if (buffersOverlapHost(b, i->access.write) || buffersOverlapHost(b, i->access.secondary()) ||
                buffersOverlapHost(b, i->access.storage()) || buffersOverlapHost(b, i->access.packedStorage()))
                return true;
            if (i->access.compute)
                for (unsigned k = 0; k < i->access.compute->outputCount; ++k)
                    if (buffersOverlapHost(b, i->access.compute->outputs[k])) return true;
            if (i->access.attachments)
                for (auto *t : *i->access.attachments)
                    if (buffersOverlapHost(b, t)) return true;
        }
        for (auto c=i->copies.rbegin();c!=i->copies.rend();++c) {
            if (buffersOverlapHost(b, c->destination)) return true;
            if (c->destination!=b || offset>=c->destinationOffset+c->bytes ||
                offset+length<=c->destinationOffset) continue;
            if (offset<c->destinationOffset || length>c->bytes-(offset-c->destinationOffset)) return true;
            offset=c->sourceOffset+(offset-c->destinationOffset);
            b=c->source;
        }
    }
    return false;
}

bool Session::Batch::hasPendingComputeWrite(const Buffer *b,uint64_t offset,uint64_t length) const
{
    if (consumed_ || error_ || !length || !b || b->owner_.get()!=&owner_ ||
        !b->storage_ || offset>b->length_ || length>b->length_-offset) return false;
    auto overlaps = [&](Access::Range write) {
        if (!write.bytes) return true;
        return offset <= write.offset ? write.offset - offset < length :
                                        offset - write.offset < write.bytes;
    };
    auto writes = [&](const Item &item) {
        const auto &a = item.access;
        if (a.engine == Engine::TextureToBuffer || a.engine == Engine::VectorPartials ||
            a.engine == Engine::Buffers)
            return a.write == b && overlaps(a.writeRange);
        return (a.engine == Engine::IndirectCompute || a.engine == Engine::GeneralCompute) &&
               a.compute && a.compute->writes(b);
    };
    if (!dependencies_) return std::any_of(items_.begin(), items_.end(), writes);
    const auto &d = *dependencies_;
    const auto it = d.resources.find(b->storage_);
    if (it != d.resources.end())
        for (size_t p = it->second.writer; p; p = d.uses[p].distinct)
            if (writes(items_[d.uses[p].item])) return true;
    return false;
}

bool Session::Batch::readBuildInput(const Buffer *b,size_t offset,void *out,size_t length)
{
    if (consumed_ || error_ || !out || !length || !b || b->owner_.get()!=&owner_ ||
        !b->storage_ || offset>b->length_ || length>b->length_-offset) return false;
    // Resolve complete earlier uploads in reverse command order. GPU producers
    // that have not yet run cannot be inspected by the host BVH builder.
    if (dependencies_ && !dependencies_->mayHaveWriter(b) && b->contents())
        return readShared(b,offset,out,length);
    for (auto i=items_.rbegin();i!=items_.rend();++i) {
        if (i->access.writes(b)) return false;
        if (b->storage_->surface) {
            if (buffersOverlapHost(b, i->access.write) || buffersOverlapHost(b, i->access.secondary()) ||
                buffersOverlapHost(b, i->access.storage()) || buffersOverlapHost(b, i->access.packedStorage()))
                return false;
            if (i->access.compute)
                for (unsigned k = 0; k < i->access.compute->outputCount; ++k)
                    if (buffersOverlapHost(b, i->access.compute->outputs[k])) return false;
            if (i->access.attachments)
                for (auto *t : *i->access.attachments)
                    if (buffersOverlapHost(b, t)) return false;
        }
        for (auto c=i->copies.rbegin();c!=i->copies.rend();++c) {
            if (buffersOverlapHost(b, c->destination)) return false;
            if (c->destination!=b || offset>=c->destinationOffset+c->bytes ||
                offset+length<=c->destinationOffset) continue;
            if (offset<c->destinationOffset || length>c->bytes-(offset-c->destinationOffset)) return false;
            offset=c->sourceOffset+(offset-c->destinationOffset);
            b=c->source;
        }
    }
    if (b->contents() || b->storage_->surface) return readShared(b,offset,out,length);
    const size_t skip=offset%4, bytes=(length+skip+3)&~size_t(3);
    if (bytes>b->length_-(offset-skip)) return false;
    std::unique_ptr<Buffer> stage;
    if (owner_.newBuffer(bytes,stage)) return false;
    const Copy copy{b,offset-skip,stage.get(),0,bytes};
    Completion done{};
    if (owner_.execute(&copy,1,1000000000ULL,done)) return false;
    std::memcpy(out,static_cast<const uint8_t *>(stage->contents())+skip,length);
    return true;
}

IOReturn Session::Batch::blit(const Copy *copies, size_t count)
{
    if (error_) return error_;
    if (!copies || !count) return reject(kIOReturnBadArgument);
    if (count > blit::maxIBWords / blit::wordsPerCopy - copyCount_)
        return reject(kIOReturnNoSpace);
    // An owned BO cannot overlap a staged host span. Keep ordinary copy
    // lists linear and allocation-free apart from the recorded copies.
    const auto storage = [](const Buffer *b) { return b ? b->storage_ : nullptr; };
    const auto staged = [](const Allocation *a) {
        return a && a->surface && a->surface->stagedBytes;
    };
    const bool track = count > 1 && std::any_of(copies, copies + count, [&](const Copy &c) {
        return staged(storage(c.source)) || staged(storage(c.destination));
    });
    // For each prefix of sorted host starts, remember the two farthest
    // ends belonging to different allocations. A query must exclude its
    // own allocation, even if that allocation has the longest interval.
    struct Ends {
        const Allocation *first = nullptr;
        uintptr_t end = 0, other = 0;
        void record(const Allocation *a, uintptr_t hi) {
            if (first == a) return;
            if (hi > end) {
                other = end;
                end = hi;
                first = a;
            } else other = std::max(other, hi);
        }
        bool overlaps(const Allocation *a, uintptr_t lo) const {
            return (a == first ? other : end) > lo;
        }
    };
    struct Node {
        size_t epoch = 0;
        Ends accesses[2], writes[2]; // [0] direct, [1] staged
    };
    const auto range = [](const Allocation *a, uintptr_t &lo, uintptr_t &hi) {
        return a && a->surface && a->surface->liveHostRange(lo, hi, a->mapping.bytes);
    };
    try {
        std::vector<uintptr_t> starts;
        std::vector<Node> tree;
        if (track) {
            for (size_t i = 0; i < count; ++i) {
                uintptr_t lo, hi;
                for (auto *b : {copies[i].source, copies[i].destination})
                    if (range(storage(b), lo, hi)) starts.push_back(lo);
            }
            std::sort(starts.begin(), starts.end());
            starts.erase(std::unique(starts.begin(), starts.end()), starts.end());
            if (!starts.empty()) tree.resize(starts.size() + 1);
        }
        // One-based Fenwick tree. At a split the epoch changes, so a long
        // chain of aliases does not clear a full table for every copy.
        size_t start = 0;
        auto conflicts = [&](const Allocation *a, bool write) {
            uintptr_t lo, hi;
            if (!range(a, lo, hi)) return false;
            size_t pos = std::lower_bound(starts.begin(), starts.end(), hi) - starts.begin();
            for (; pos; pos &= pos - 1) {
                const auto &node = tree[pos];
                if (node.epoch != start + 1) continue;
                const auto &prior = write ? node.accesses : node.writes;
                if (prior[1].overlaps(a, lo) || (staged(a) && prior[0].overlaps(a, lo)))
                    return true;
            }
            return false;
        };
        auto recordRange = [&](const Allocation *a, bool write) {
            uintptr_t lo, hi;
            if (!range(a, lo, hi)) return;
            const unsigned type = staged(a);
            size_t pos = std::lower_bound(starts.begin(), starts.end(), lo) - starts.begin() + 1;
            for (; pos < tree.size(); pos += pos & -pos) {
                auto &node = tree[pos];
                if (node.epoch != start + 1) {
                    node = {};
                    node.epoch = start + 1;
                }
                node.accesses[type].record(a, hi);
                if (write) node.writes[type].record(a, hi);
            }
        };
        while (start < count) {
            size_t end = count;
            if (!tree.empty()) {
                for (end = start; end < count; ++end) {
                    const auto *src = storage(copies[end].source);
                    const auto *dst = storage(copies[end].destination);
                    if (end != start && (conflicts(src, false) || conflicts(dst, true))) break;
                    recordRange(src, false);
                    recordRange(dst, true);
                }
            }
            Item item;
            item.copies.assign(copies + start, copies + end);
            for (const auto &copy : item.copies)
                if (auto error = owner_.validate(copy, item.words)) return reject(error);
            if (auto error = add(std::move(item))) return error;
            copyCount_ += (end - start);
            start = end;
        }
        return kIOReturnSuccess;
    } catch (const std::bad_alloc &) {
        return reject(kIOReturnNoMemory);
    }
}

IOReturn Session::Batch::execute(uint64_t timeoutNs, Completion &done, SubmissionNotice notice)
{
    Ticket ticket;
    if (auto error = run(timeoutNs, done, notice, owner_.concurrentWait_ ? &ticket : nullptr))
        return error;
    return ticket ? owner_.retire(ticket, done) : kIOReturnSuccess;
}

IOReturn Session::Batch::submit(uint64_t timeoutNs, Ticket &out, SubmissionNotice notice)
{
    if (out) return kIOReturnBadArgument;
    if (!owner_.concurrentWait_) return kIOReturnUnsupported;
    Completion accepted{};
    return run(timeoutNs, accepted, notice, &out);
}

IOReturn Session::Batch::run(uint64_t timeoutNs, Completion &done, SubmissionNotice notice, Ticket *out)
{
    done = {};
    if (consumed_) return kIOReturnNotPermitted;
    consumed_ = true;
    if (error_) return error_;
    if (items_.empty() || timeoutNs < 1000 || timeoutNs > UINT64_C(0xffffffff) * 1000)
        return kIOReturnBadArgument;

    // The caller has already frozen all bindings. Do not invoke Objective-C
    // encoders or acquire the nonrecursive Session lock again from here.
    auto &s = owner_;
    // Only a candidate scanout or the opt-in compositor trace reads clocks. Recheck its
    // command identity under the existing receipt lock before recording.
    const bool watched = notice.context && s.scanoutCommand_.load(std::memory_order_relaxed) == notice.context;
    bool timed = watched;
#if defined(XMETAL_DRIVER_BUNDLE)
    auto *trace = notice.times && notice.times->compositor.collecting() ?
        &notice.times->compositor : nullptr;
    timed |= trace != nullptr;
#endif
    const auto entered = timed ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
    std::unique_lock<std::mutex> guard(s.lock_);
    const auto locked = timed ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
#if defined(XMETAL_DRIVER_BUNDLE)
    if (trace && !trace->entered) {
        trace->entered = entered;
        trace->locked = locked;
    }
#endif
    if (!s.client_.isOpen()) return kIOReturnNotOpen;
    if (s.failure_) return s.failure_;
    const bool isScanout = s.observeScanout(notice, "prepare", 0, entered, locked);
    const char *fastDirectEnv = std::getenv("XMETAL_FAST_DIRECT_PUBLISH");
    const bool fastDirectPublish = s.hardwareFifo_ &&
        (s.client_.info().flags & NativeAdrenoParamsOwnedCoherent) &&
        (fastDirectEnv && fastDirectEnv[0] == '1' && fastDirectEnv[1] == '\0');
    Ticket flight;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    // Retain pooled video inputs until all physical submits are issued. Each
    // accepted job reads staging BOs whose lifetime is managed by its fence.
    VideoFrameSourceUses videoSources;
#endif
    bool needsSurfaceSync = false;
    bool cpuPreparedSurface = false;
    auto awaitSlot = [&]() -> IOReturn {
        const auto &resources = flight->resources;
        // Apply backpressure across ALL Metal queues on this device.
        // On mock replay channels, every resource conflict drains synchronously.
        // On real Adreno hardware FIFO, GPU RAW/WAR/WAW on non-staged buffers is
        // strictly ordered by the ring epilogue; only a full window, CPU-staged/
        // deferred-published surface sync, or a CPU-read prepared input written by an
        // in-flight job must wait.
        auto blocked = [&] {
            if (s.pending_ >= s.flightLimit_) return true;
            if (!s.hardwareFifo_) {
                for (size_t i = 0; i < s.pending_; ++i)
                    if (resources.conflicts(s.flights_[i]->resources)) return true;
                return false;
            }
            for (size_t i = 0; i < s.pending_; ++i) {
                const auto &earlierFlight = *s.flights_[i];
                const auto &earlier = earlierFlight.resources;
                const bool includeDirectPublish = !fastDirectPublish || earlierFlight.finalSegment ||
                    (earlierFlight.finalSubmission && !earlierFlight.directPublished);
                if (cpuPreparedSurface && resources.conflicts(earlier)) return true;
                if (resources.conflictsCpuPreparedRead(earlier)) return true;
                if (needsSurfaceSync) {
                    bool surfaceConflict = false;
                    resources.forEach([&](Allocation *bo) {
                        if (!surfaceConflict && bo->surface &&
                            (bo->surface->stagedBytes || (!fastDirectPublish && bo->surface->publishDirect)) &&
                            earlier.owns(bo))
                            surfaceConflict = true;
                    });
                    if (surfaceConflict) return true;
                }
                if ((needsSurfaceSync || earlier.hasStagedSurface() ||
                     (includeDirectPublish && earlier.writesDirectIOSurface())) &&
                    resources.conflictsSyncHostSurface(earlier, includeDirectPublish))
                    return true;
            }
            return false;
        };
        while (s.drainers_ || blocked()) {
#if defined(XMETAL_DRIVER_BUNDLE)
            const uint64_t start = trace && trace->collecting() ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
#endif
            if (s.drainers_) s.progress_.wait(guard);
            else s.retireOldest(guard);
#if defined(XMETAL_DRIVER_BUNDLE)
            if (start) trace->blocked += clock_gettime_nsec_np(CLOCK_UPTIME_RAW)-start;
#endif
            if (!s.client_.isOpen()) return kIOReturnNotOpen;
            if (s.failure_) return s.failure_;
        }
        return kIOReturnSuccess;
    };
    auto recordItem = [&](NativeResourceTracker &target, const Item &item, bool trackGlobal) -> IOReturn {
        auto bind = [&](const Buffer *buffer, bool write, bool cpuRead = false,
                        [[maybe_unused]] const Access *primary = nullptr) {
            if (buffer && buffer->storage_) {
                const bool prepared = trackGlobal && cpuRead;
                auto *storage = buffer->storage_;
                if (prepared && storage->surface) cpuPreparedSurface = true;
                target.record(storage, write, prepared && !storage->surface);
                if (trackGlobal && buffer->storage_->surface &&
                    (buffer->storage_->surface->stagedBytes ||
                     (!fastDirectPublish && buffer->storage_->surface->publishDirect)))
                    needsSurfaceSync = true;
            }
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_ICON_TRACE_TEST)
            if (trackGlobal && buffer && buffer->storage_ && buffer->storage_->surface)
                flight->icon.consider(buffer->storage_->surface->iconResource, write,
                                      primary ? primary->iconState : 0);
#endif
        };
        const auto &a = item.access;
        bind(a.read, false);
        bind(a.other, false);
        bind(a.constant, false, true);
        if (a.additional) {
            for (auto *texture:a.additional->textures) bind(texture, false);
            for (unsigned i = 0; i < a.additional->count; ++i)
                bind(a.additional->reads[i], false, true);
            for (unsigned i = 0; i < a.additional->gpuCount; ++i)
                bind(a.additional->gpuReads[i], false);
        }
        if (a.compute) {
            for (unsigned i = 0; i < a.compute->bufferCount; ++i)
                bind(a.compute->buffers[i], false);
            for (unsigned i = 0; i < a.compute->textureCount; ++i)
                bind(a.compute->textures[i], false);
            for (unsigned i = 0; i < a.compute->outputCount; ++i)
                bind(a.compute->outputs[i], true);
        }
        if (a.query) bind(a.query->buffer, true);
        bind(a.write, true, false, &a);
        bind(a.secondary(), true);
        bind(a.storage(), true);
        bind(a.packedStorage(), true);
        if (a.attachments) for (auto t:*a.attachments) bind(t,true);
        for (auto *key : {a.program, a.fragment}) {
            if (!key) continue;
            auto it = s.programs_.find(key);
            if (it != s.programs_.end()) target.record(it->second, false);
            else if (programs_ == Programs::Resident) return kIOReturnNotReady;
        }
        for (const auto &copy : item.copies) {
            if (copy.source && copy.source->storage_) {
                target.recordRange(copy.source->storage_, false, copy.sourceOffset, copy.bytes);
                if (trackGlobal && copy.source->storage_->surface &&
                    (copy.source->storage_->surface->stagedBytes ||
                     (!fastDirectPublish && copy.source->storage_->surface->publishDirect)))
                    needsSurfaceSync = true;
            }
            if (copy.destination && copy.destination->storage_) {
                target.recordRange(copy.destination->storage_, true, copy.destinationOffset, copy.bytes);
                if (trackGlobal && copy.destination->storage_->surface &&
                    (copy.destination->storage_->surface->stagedBytes ||
                     (!fastDirectPublish && copy.destination->storage_->surface->publishDirect)))
                    needsSurfaceSync = true;
            }
        }
        return kIOReturnSuccess;
    };
    DrawableUses serialDrawables;
    bool stagedHostAlias = false;
    if (out || s.stagedCount_ || s.directPublishCount_) {
        // Retain the BO identities before preparation reads a single byte of
        // dynamic uniforms. The caller owns the bindings until run returns.
        try {
            flight = std::make_shared<InFlight>(s, programs_);
            auto &resources = flight->resources;
            for (const auto &item : items_) {
                if (auto error = recordItem(resources, item, true)) return error;
            }
            resources.seal();
            if (resources.hasStagedSurface()) {
                std::vector<Allocation *> touched;
                auto hasSeen = [&](Allocation *bo) {
                    return std::find(touched.begin(), touched.end(), bo) != touched.end();
                };
                auto noteSeen = [&](const Buffer *buf) {
                    if (!buf || !buf->storage_ || !buf->storage_->surface || !buf->storage_->surface->stagedBytes)
                        return;
                    if (!hasSeen(buf->storage_)) touched.push_back(buf->storage_);
                };
                for (const auto &item : items_) {
                    const auto &a = item.access;
                    noteSeen(a.read);
                    noteSeen(a.other);
                    noteSeen(a.constant);
                    if (a.additional) {
                        for (auto *t : a.additional->textures) noteSeen(t);
                        for (unsigned i = 0; i < a.additional->count; ++i) noteSeen(a.additional->reads[i]);
                        for (unsigned i = 0; i < a.additional->gpuCount; ++i) noteSeen(a.additional->gpuReads[i]);
                    }
                    if (a.compute) {
                        for (unsigned i = 0; i < a.compute->bufferCount; ++i) noteSeen(a.compute->buffers[i]);
                        for (unsigned i = 0; i < a.compute->textureCount; ++i) noteSeen(a.compute->textures[i]);
                        for (unsigned i = 0; i < a.compute->outputCount; ++i) noteSeen(a.compute->outputs[i]);
                    }
                    for (const auto &copy : item.copies) {
                        noteSeen(copy.source);
                        noteSeen(copy.destination);
                    }
                    auto checkTarget = [&](const Buffer *buf, unsigned colorSlot) {
                        if (!buf || !buf->storage_ || !buf->storage_->surface ||
                            !buf->storage_->surface->stagedBytes || !buf->storage_->surface->iosurface())
                            return;
                        Allocation *bo = buf->storage_;
                        if (!hasSeen(bo)) {
                            touched.push_back(bo);
                            if (a.engine == Engine::Draw && (a.fullOverwriteMask & (1u << colorSlot)))
                                resources.markWriteOnly(bo);
                        }
                    };
                    if (a.engine == Engine::Draw && a.fullOverwriteMask) {
                        checkTarget(a.write, 0);
                        checkTarget(a.secondary(), 1);
                        if (a.attachments) {
                            for (unsigned slot = 2; PassAttachments::extraColor(slot) < a.attachments->count; ++slot)
                                checkTarget((*a.attachments)[PassAttachments::extraColor(slot)], slot);
                        }
                    }
                    noteSeen(a.write);
                    noteSeen(a.secondary());
                    noteSeen(a.storage());
                    noteSeen(a.packedStorage());
                    if (a.attachments) for (auto *t : *a.attachments) noteSeen(t);
                }
            }
            flight->drawables.acquire(resources);
            if (auto error = awaitSlot()) return error;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
            videoSources.acquire(resources);
#endif
            stagedHostAlias = resources.hasAliasedStagedHostWrite();
            if (!stagedHostAlias) {
#if defined(XMETAL_DRIVER_BUNDLE)
                const uint64_t begin = trace && trace->collecting() ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
                auto *video = begin ? &trace->video : nullptr;
#else
                VideoUploadTiming *video = nullptr;
#endif
                const bool uploaded = resources.syncSurfaces(false, false, video);
#if defined(XMETAL_DRIVER_BUNDLE)
                if (begin) trace->surfaces += clock_gettime_nsec_np(CLOCK_UPTIME_RAW)-begin;
#endif
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_ICON_TRACE_TEST)
                if (notice.times && !notice.times->startNs.load(std::memory_order_relaxed))
                    flight->icon.begin(notice.times->iconSequence, uploaded, resources.writesStagedIOSurface());
#endif
                if (!uploaded) return kIOReturnNotReady;
            }
        } catch (const std::bad_alloc &) {
            return kIOReturnNoMemory;
        }
    }
    if (!flight) serialDrawables.acquire(s.surfaces_);
    Staging local{s, programs_};
    auto &stage = flight ? flight->stage : local;
    stage.scanout = isScanout;
    if (out && !isScanout && programs_ == Programs::Resident && s.descriptors_.active)
        stage.descriptorEpoch = s.descriptors_.epoch;
    if (s.transientPool_.active) stage.transientEpoch = s.transientPool_.epoch;
    const bool mergeSegs = s.mergeSegments_ && !stagedHostAlias;
    NativeAdrenoAbiSubmitBuffer barrierIb{};
    static constexpr uint32_t kBarrierWords[] = {
        pkt7(0x17, 1), 0x08000001u,
        pkt7(0x46, 1), 0x21u,
        pkt7(0x46, 1), 0x20u,
        pkt7(0x46, 1), 0x19u,
        pkt7(0x46, 1), 0x18u,
        pkt7(0x46, 1), 0x1au,
        pkt7(0x46, 1), 0x32u,
        pkt7(0x46, 1), 0x33u,
        pkt7(0x12, 0),
        pkt7(0x26, 0),
        pkt7(0x13, 0),
        pkt7(0x17, 1), 3u,
    };
    auto ensureBarrier = [&]() -> IOReturn {
        if (barrierIb.handle) return kIOReturnSuccess;
        Allocation *commands = nullptr;
        if (auto error = stage.allocate(sizeof(kBarrierWords), commands)) return error;
        std::memcpy(commands->address, kBarrierWords, sizeof(kBarrierWords));
        barrierIb = {commands->mapping.handle, commands->mapping.gpuAddr, sizeof(kBarrierWords)};
        return kIOReturnSuccess;
    };
    std::vector<NativeAdrenoAbiSubmitBuffer> ibs;
    std::vector<int32_t> ibItemIndex;
    std::vector<size_t> cuts;
    std::vector<size_t> segItemEnds;
    // Preserve every remaining hardware barrier. For a two-submit FIFO batch the
    // original chunk boundary may itself stand in for one, so record the
    // writable root ends while the typed emitters still own the allocations.
    constexpr size_t limit = NativeAdrenoAbiMaxBuffers;
    std::unique_ptr<uint8_t *[]> tails;
    bool tryPack = mergeSegs && items_.size() > limit / 2;
    bool cutNeedsBarrier = false;
    // Cross-IB SYSMEM continuation state within the current physical submit.
    // The KMD end-of-submit epilogue invalidates CCU without cleaning it, so
    // an IB's trailing 0x21 + 0x31 + WFI is stripped ONLY when its immediate
    // successor in the same physical submit is another eligible pure SYSMEM IB.
    constexpr size_t kSysmemPrologueWords = sm8850gpu::context::prefixWords + 54u;
    constexpr uint32_t kSysmemEpilogue[5] = {
        pkt7(0x46, 1), 0x21u, // CCU_CLEAN_COLOR
        pkt7(0x46, 1), 0x31u, // CACHE_CLEAN
        pkt7(0x26, 0),        // CP_WAIT_FOR_IDLE
    };
    constexpr uint32_t kSysmemClearEpilogue[11] = {
        pkt7(0x46, 1), 0x21u, // FD_CCU_CLEAN_COLOR
        pkt7(0x46, 1), 0x19u, // FD_CCU_INVALIDATE_COLOR
        pkt7(0x46, 1), 0x31u, // FD_CACHE_CLEAN
        pkt7(0x26, 0),        // CP_WAIT_FOR_IDLE
        pkt7(0x3a, 0),        // CP_CCHE_INVALIDATE
        pkt7(0x46, 1), 0x33u, // FD_CACHE_INVALIDATE
        pkt7(0x26, 0),        // CP_WAIT_FOR_IDLE
    };
    const auto &sysmemBlitPrefix = sm8850gpu::context::blitPrefix;
    constexpr size_t kMaxTrackedBOs = 32;
    auto reg4Hdr = [](uint32_t r, uint32_t n) constexpr noexcept -> uint32_t {
        return 0x40000000u | (pm4Parity(r) << 27) | (r << 8) | (pm4Parity(n) << 7) | n;
    };
    auto isSysmemClearPrologue = [&](const uint32_t *words, size_t n, bool clearOnly) noexcept -> bool {
        const uint32_t *ep = clearOnly ? kSysmemClearEpilogue : kSysmemEpilogue;
        const size_t epWords = clearOnly ? std::size(kSysmemClearEpilogue) : std::size(kSysmemEpilogue);
        if (!words || n <= sysmemBlitPrefix.size() + epWords) return false;
        if (std::memcmp(words, sysmemBlitPrefix.data(), sysmemBlitPrefix.size() * sizeof(uint32_t)) != 0)
            return false;
        return std::memcmp(words + n - epWords, ep, epWords * sizeof(uint32_t)) == 0;
    };
    auto isSysmemPrologue = [&](const uint32_t *words, size_t n, uint32_t w, uint32_t h) noexcept -> bool {
        if (!words || !w || !h || n < kSysmemPrologueWords + std::size(kSysmemEpilogue)) return false;
        if (std::memcmp(words, sm8850gpu::context::prefix.data(),
                        sm8850gpu::context::prefixWords * sizeof(uint32_t)) != 0)
            return false;
        const uint32_t last = (w - 1u) | ((h - 1u) << 16);
        const uint32_t expected[54] = {
            reg4Hdr(0x8235, 2), 0, last,
            reg4Hdr(0x8507, 2), 0, last,
            reg4Hdr(0x8890, 1), 0,
            reg4Hdr(0x88d4, 1), 0,
            reg4Hdr(0xab07, 1), 0,
            reg4Hdr(0xb307, 1), 0,
            reg4Hdr(0xb2d1, 1), 0,
            reg4Hdr(0x8231, 1), 3u << 28,
            reg4Hdr(0x8800, 1), 3u << 28,
            reg4Hdr(0xb304, 1), 0,
            reg4Hdr(0xb2d6, 1), 0,
            reg4Hdr(0xab06, 1), 0,
            reg4Hdr(0x8930, 8), 0, 0, 0, 0, 0, 0, 0, 0,
            reg4Hdr(0x8813, 2), 0, 0,
            reg4Hdr(0x88d3, 1), 0,
            reg4Hdr(0x8812, 1), 0x3ffu,
            reg4Hdr(0x88e4, 1), 0,
            pkt7(0x65, 1), 1u,
            pkt7(0x64, 1), 1u,
            pkt7(0x63, 1), 0u,
            reg4Hdr(0x8206, 1), 0,
            reg4Hdr(0x88f5, 1), 0,
        };
        if (std::memcmp(words + sm8850gpu::context::prefixWords, expected, sizeof(expected)) != 0)
            return false;
        return std::memcmp(words + n - std::size(kSysmemEpilogue), kSysmemEpilogue,
                           sizeof(kSysmemEpilogue)) == 0;
    };
    auto boAliases = [](const Allocation *a, const Allocation *b) noexcept -> bool {
        if (!a || !b) return false;
        if (a == b || (a->mapping.handle && a->mapping.handle == b->mapping.handle)) return true;
        if (!a->surface || !b->surface) return false;
        uintptr_t sa = 0, ea = 0, sb = 0, eb = 0;
        return a->surface->liveHostRange(sa, ea, a->mapping.bytes) &&
               b->surface->liveHostRange(sb, eb, b->mapping.bytes) &&
               sa < eb && sb < ea;
    };
    struct TrackedSet {
        std::array<const Allocation *, kMaxTrackedBOs> bos{};
        size_t count = 0;
        bool overflow = false;
        void clear() noexcept { count = 0; overflow = false; }
        bool contains(const Allocation *bo, decltype(boAliases) aliasFn) const noexcept {
            for (size_t i = 0; i < count; ++i)
                if (aliasFn(bos[i], bo)) return true;
            return false;
        }
        bool add(const Allocation *bo) noexcept {
            if (!bo) return true;
            for (size_t i = 0; i < count; ++i)
                if (bos[i] == bo || (bo->mapping.handle && bos[i]->mapping.handle == bo->mapping.handle))
                    return true;
            if (count >= kMaxTrackedBOs) {
                overflow = true;
                return false;
            }
            bos[count++] = bo;
            return true;
        }
    };
    bool sysmemHot = false;
    bool lastHadFetchMask = false;
    bool lastWasBlit2D = false;
    bool lastWasClearOnly = false;
    uint32_t lastSysmemWidth = 0, lastSysmemHeight = 0;
    size_t sysmemLastIdx = 0;
    Allocation *sysmemLastBo = nullptr;
    TrackedSet dirtyColorBOs{};
    TrackedSet readTexBOs{};
    auto resetSysmem = [&]() noexcept {
        sysmemHot = false;
        lastHadFetchMask = false;
        lastWasBlit2D = false;
        lastWasClearOnly = false;
        lastSysmemWidth = lastSysmemHeight = 0;
        sysmemLastIdx = 0;
        sysmemLastBo = nullptr;
        dirtyColorBOs.clear();
        readTexBOs.clear();
    };
    auto visitPassAccess = [&](size_t from, size_t to, auto &&onWrite, auto &&onRead) {
        for (size_t k = from; k <= to; ++k) {
            const auto &a = items_[k].access;
            if (a.write && a.write->storage_) onWrite(a.write->storage_);
            if (const auto *sec = a.secondary(); sec && sec->storage_) onWrite(sec->storage_);
            if (a.attachments)
                for (const auto *att : *a.attachments)
                    if (att && att->storage_) onWrite(att->storage_);
            if (a.read && a.read->storage_) onRead(a.read->storage_);
            if (a.other && a.other->storage_) onRead(a.other->storage_);
            if (a.additional) {
                for (const auto *tex : a.additional->textures)
                    if (tex && tex->storage_) onRead(tex->storage_);
                for (unsigned j = 0; j < a.additional->gpuCount; ++j)
                    if (a.additional->gpuReads[j] && a.additional->gpuReads[j]->storage_)
                        onRead(a.additional->gpuReads[j]->storage_);
            }
        }
    };
    auto writableRoot = [](const Allocation *bo, const Staging::RootSpace &root,
                           const NativeAdrenoAbiSubmitBuffer &buf) noexcept -> bool {
        return bo && bo->address && !bo->external && !bo->surface && !bo->slab && !bo->heapHold &&
               !bo->privateBuffer && !bo->privateImage && !bo->residentProgram &&
               buf.handle == bo->mapping.handle && buf.iova == bo->mapping.gpuAddr &&
               buf.bytes && !(buf.bytes & 3) && buf.bytes <= root.bytes &&
               root.bytes <= bo->mapping.bytes;
    };
#if defined(XMETAL_DRIVER_BUNDLE)
    unsigned renderGroups = 0, skippedBarriers = 0, emittedBarriers = 0, vscGroups = 0;
#endif
    try {
        ibs.reserve(items_.size());
        ibItemIndex.reserve(items_.size());
        size_t chunkStart = 0;
        bool renderSegment = true;
        Staging::RootSpace previous{};
        for (size_t index = 0; index < items_.size(); ++index) {
            const size_t first = index;
            auto &item = items_[index];
            stage.layout = {};
            NativeAdrenoAbiSubmitBuffer ib{};
            if (item.access.engine == Engine::Blit) {
                // commands_ is the single-blit cache. A later run in this
                // submission must never overwrite an earlier IB.
                const size_t bytes = item.words * sizeof(uint32_t);
                Allocation *commands = nullptr;
                if (auto error = stage.allocate(bytes, commands)) return stage.finish(error);
                if (auto error = s.encode(item.copies.data(), item.copies.size(), item.words, *commands))
                    return stage.finish(error);
                ib = {commands->mapping.handle, commands->mapping.gpuAddr, bytes};
                stage.rootSpace = {commands, commands->mapping.bytes};
            } else if (item.scope && item.group) {
                // Only the native draw recorder constructs a group. One
                // immutable scope per Metal render encoder, never shared
                // across a command boundary, blit or compute operation.
                size_t end = index + 1;
                while (end < items_.size() && !items_[end].beginsSegment && items_[end].group == item.group &&
                       items_[end].scope == item.scope) ++end;
#if XMETAL_VSC
                stage.visibility.first = first;
#endif
                if (auto error = item.group(stage, &item, end - index, ib))
                    return stage.finish(error);
#if XMETAL_VSC
                // A packed root count does not prove a single render pass.
                if (stage.visibility.prepared && (first || end != items_.size()))
                    stage.visibility.passes[stage.visibility.prepared - 1].hasFallback = false;
#endif
                index = end - 1;
            } else if (auto error = item.prepare(stage, ib, nullptr)) {
                return stage.finish(error);
            }
            static_assert(maxCommandOperations <= UINT16_MAX);
            item.trace = stage.layout;
            item.trace.engine = uint8_t(item.access.engine);
            item.trace.first = uint16_t(first);
            item.trace.count = uint16_t(index + 1 - first);
            item.trace.bytes = uint32_t(ib.bytes);
            const auto root = std::exchange(stage.rootSpace, {});
            // On serial BR each certified producer ends with color clean
            // (SYSMEM) or resolve clean (GMEM), CACHE_CLEAN and WFI. The
            // consumer's context::prefix cleans and invalidates both CCUs,
            // invalidates UCHE and waits before changing the partition.
            // There are no CP writes or GPU-generated command parameters
            // here. The whole preceding segment must satisfy that contract,
            // since an earlier root can own the actual dependency.
            // A later CP copy in the new segment may also consume an
            // earlier draw's output. Keep WAIT_FOR_ME for such a segment,
            // even when its first root is another draw.
            bool barrier = mergeSegs && item.beginsSegment;
            if (barrier && renderSegment && root.orderedRender) {
                size_t next = index + 1;
                while (next < items_.size() && !items_[next].beginsSegment) {
                    const auto &a = items_[next].access;
                    if (a.engine != Engine::Draw || !items_[next].group || a.query || a.storage() ||
                        (a.additional && a.additional->gpuUniforms)) break;
                    ++next;
                }
                barrier = next < items_.size() && !items_[next].beginsSegment;
            }
            const size_t chunk = ibs.size() - chunkStart;
            if (barrier && chunk && tryPack && ibs.size() <= 2 * limit) {
                if (!tails) tails.reset(new(std::nothrow) uint8_t *[2 * limit]{});
                if (!tails) tryPack = false;
                const Allocation *bo = previous.commands;
                const auto &prior = ibs.back();
                if (tails && bo && bo->address && !bo->external && !bo->surface && !bo->slab && !bo->heapHold &&
                    !bo->privateBuffer && !bo->privateImage && !bo->residentProgram &&
                    prior.handle == bo->mapping.handle && prior.iova == bo->mapping.gpuAddr &&
                    prior.bytes && !(prior.bytes & 3) &&
                    prior.bytes <= blit::maxIBWords * sizeof(uint32_t) - sizeof(kBarrierWords) &&
                    previous.bytes <= bo->mapping.bytes && prior.bytes <= previous.bytes &&
                    sizeof(kBarrierWords) <= previous.bytes - prior.bytes)
                    tails[ibs.size()-1] = static_cast<uint8_t *>(bo->address) + prior.bytes;
            }
            const bool willCut = chunk && (chunk + size_t(barrier) >= limit || (!mergeSegs && item.beginsSegment));
            const bool curIsClearOnly = bool(item.trace.flags & NativeIBTrace::ClearOnly);
            bool pureSysmemBase = item.access.engine == Engine::Draw && item.scope && item.group &&
                                  root.orderedRender && item.trace.mode == uint8_t(a8xx::RenderMode::Sysmem) &&
                                  !(item.trace.flags & (NativeIBTrace::Depth | NativeIBTrace::Stencil |
                                                        NativeIBTrace::Storage | NativeIBTrace::Vsc)) &&
                                  writableRoot(root.commands, root, ib);
            bool curHasFetch = item.trace.fetch != 0;
            if (pureSysmemBase && !curIsClearOnly) {
                for (size_t k = first; k <= index; ++k) {
                    const auto &a = items_[k].access;
                    if (a.engine != Engine::Draw || a.query || a.storage() || a.packedStorage() ||
                        (a.additional && a.additional->gpuUniforms)) {
                        pureSysmemBase = false;
                        break;
                    }
                    if (a.additional && a.additional->framebufferFetch) curHasFetch = true;
                }
            }
            bool pureSysmemDraw = false;
            bool pureSysmemClearOnly = false;
            bool pureSysmemClearDraw = false;
            if (pureSysmemBase) {
                const auto *words = static_cast<const uint32_t *>(root.commands->address);
                const size_t nWords = ib.bytes / sizeof(uint32_t);
                if (curIsClearOnly) {
                    pureSysmemClearOnly = isSysmemClearPrologue(words, nWords, true);
                } else if (isSysmemPrologue(words, nWords, item.trace.width, item.trace.height)) {
                    pureSysmemDraw = true;
                } else if (isSysmemClearPrologue(words, nWords, false)) {
                    pureSysmemClearDraw = true;
                }
            }
            const bool pureSysmemAny = pureSysmemDraw || pureSysmemClearOnly || pureSysmemClearDraw;
            const bool curIsBlit2D = pureSysmemClearOnly || pureSysmemClearDraw;
            bool continuedSysmem = false;
            if (sysmemHot && !willCut && !barrier && pureSysmemAny && sysmemLastBo &&
                sysmemLastIdx < ibs.size()) {
                auto *prevData = static_cast<uint8_t *>(sysmemLastBo->address);
                const size_t prevBytes = ibs[sysmemLastIdx].bytes;
                const bool prevMatches = lastWasClearOnly
                    ? (prevBytes > sizeof(kSysmemClearEpilogue) &&
                       std::memcmp(prevData + prevBytes - sizeof(kSysmemClearEpilogue),
                                   kSysmemClearEpilogue, sizeof(kSysmemClearEpilogue)) == 0)
                    : (prevBytes > sizeof(kSysmemEpilogue) &&
                       std::memcmp(prevData + prevBytes - sizeof(kSysmemEpilogue),
                                   kSysmemEpilogue, sizeof(kSysmemEpilogue)) == 0);
                if (prevMatches) {
                    bool needRaw = dirtyColorBOs.overflow || (curHasFetch && dirtyColorBOs.count != 0);
                    bool needWar = readTexBOs.overflow;
                    bool needWaw = curIsBlit2D && dirtyColorBOs.overflow;
                    visitPassAccess(first, index,
                        [&](const Allocation *wbo) {
                            if (!needWar && readTexBOs.contains(wbo, boAliases)) needWar = true;
                            if (curIsBlit2D && !needWaw && dirtyColorBOs.contains(wbo, boAliases)) needWaw = true;
                        },
                        [&](const Allocation *rbo) {
                            if (!needRaw && dirtyColorBOs.contains(rbo, boAliases)) needRaw = true;
                        });
                    uint32_t slim[20];
                    size_t slimCount = 0;
                    auto pushEvent = [&](uint32_t ev) {
                        slim[slimCount++] = pkt7(0x46, 1);
                        slim[slimCount++] = ev;
                    };
                    if (needWar && (needRaw || needWaw || dirtyColorBOs.count || dirtyColorBOs.overflow)) {
                        slim[slimCount++] = pkt7(0x26, 0);
                        pushEvent(0x21u);
                        pushEvent(0x19u);
                        pushEvent(0x33u);
                        slim[slimCount++] = pkt7(0x26, 0);
                        dirtyColorBOs.clear();
                        readTexBOs.clear();
                    } else if (needRaw || needWaw) {
                        pushEvent(0x21u);
                        pushEvent(0x33u);
                        slim[slimCount++] = pkt7(0x26, 0);
                        dirtyColorBOs.clear();
                    } else if (needWar) {
                        slim[slimCount++] = pkt7(0x26, 0);
                        pushEvent(0x19u);
                        readTexBOs.clear();
                    }
                    if (lastHadFetchMask && !curHasFetch) {
                        slim[slimCount++] = reg4Hdr(0x8230, 1);
                        slim[slimCount++] = 0u;
                    }
                    if (lastSysmemWidth != item.trace.width || lastSysmemHeight != item.trace.height) {
                        const uint32_t last = (uint32_t(item.trace.width) - 1u) |
                                              ((uint32_t(item.trace.height) - 1u) << 16);
                        slim[slimCount++] = reg4Hdr(0x8235, 2);
                        slim[slimCount++] = 0u;
                        slim[slimCount++] = last;
                        slim[slimCount++] = reg4Hdr(0x8507, 2);
                        slim[slimCount++] = 0u;
                        slim[slimCount++] = last;
                    }
                    if (curIsBlit2D && !lastWasBlit2D) {
                        slim[slimCount++] = pkt7(0x65, 1);
                        slim[slimCount++] = 12u; // RM6_BLIT2DSCALE
                    } else if (!curIsBlit2D && lastWasBlit2D) {
                        slim[slimCount++] = pkt7(0x65, 1);
                        slim[slimCount++] = 1u;  // DIRECT_RENDER
                    }
                    // Strip prior SYSMEM IB's trailing flush when continuing directly into
                    // the next SYSMEM IB. Keep ClearOnly's built-in A2D flush so subsequent
                    // texture/fragment reads stay coherent without re-emitting a flush.
                    if (!lastWasClearOnly) {
                        ibs[sysmemLastIdx].bytes = prevBytes - sizeof(kSysmemEpilogue);
                        if (ibItemIndex[sysmemLastIdx] >= 0)
                            items_[size_t(ibItemIndex[sysmemLastIdx])].trace.bytes =
                                uint32_t(ibs[sysmemLastIdx].bytes);
                    }
                    auto *curWords = static_cast<uint32_t *>(root.commands->address);
                    const size_t curCount = ib.bytes / sizeof(uint32_t);
                    const size_t stripWords = curIsBlit2D ? sysmemBlitPrefix.size() : kSysmemPrologueWords;
                    const size_t restCount = curCount - stripWords;
                    std::memmove(curWords + slimCount, curWords + stripWords,
                                 restCount * sizeof(uint32_t));
                    if (slimCount) std::memcpy(curWords, slim, slimCount * sizeof(uint32_t));
                    ib.bytes = (slimCount + restCount) * sizeof(uint32_t);
                    item.trace.bytes = uint32_t(ib.bytes);
                    continuedSysmem = true;
                }
            }
            if (!continuedSysmem) resetSysmem();
            if (willCut) {
                cuts.push_back(ibs.size());
                segItemEnds.push_back(first);
                cutNeedsBarrier = barrier;
                chunkStart = ibs.size();
            } else if (chunk && barrier) {
                if (auto error = ensureBarrier()) return stage.finish(error);
                ibs.push_back(barrierIb);
                ibItemIndex.push_back(-1);
            }
            if (pureSysmemAny) {
                if (pureSysmemClearOnly) {
                    dirtyColorBOs.clear();
                    readTexBOs.clear();
                    sysmemHot = true;
                    lastHadFetchMask = false;
                    lastWasBlit2D = true;
                    lastWasClearOnly = true;
                    lastSysmemWidth = item.trace.width;
                    lastSysmemHeight = item.trace.height;
                    sysmemLastIdx = ibs.size();
                    sysmemLastBo = root.commands;
                } else {
                    if (pureSysmemClearDraw) {
                        dirtyColorBOs.clear();
                        readTexBOs.clear();
                    }
                    bool writeFit = true;
                    visitPassAccess(first, index,
                        [&](const Allocation *wbo) { if (!dirtyColorBOs.add(wbo)) writeFit = false; },
                        [&](const Allocation *rbo) { readTexBOs.add(rbo); });
                    if (writeFit) {
                        sysmemHot = true;
                        lastHadFetchMask = curHasFetch;
                        lastWasBlit2D = pureSysmemClearDraw;
                        lastWasClearOnly = false;
                        lastSysmemWidth = item.trace.width;
                        lastSysmemHeight = item.trace.height;
                        sysmemLastIdx = ibs.size();
                        sysmemLastBo = root.commands;
                    } else {
                        // Keep this IB's trailing epilogue intact and reset cleanly.
                        resetSysmem();
                    }
                }
            }
#if defined(XMETAL_DRIVER_BUNDLE)
            renderGroups += item.access.engine == Engine::Draw;
            vscGroups += bool(item.trace.flags & NativeIBTrace::Vsc);
            if (mergeSegs && item.beginsSegment && ibs.size() > chunkStart) {
                if (barrier) ++emittedBarriers;
                else ++skippedBarriers;
            }
#endif
            if (item.beginsSegment || ibs.size() == chunkStart) renderSegment = true;
            renderSegment &= root.orderedRender;
            previous = root;
            ibs.push_back(ib);
            ibItemIndex.push_back(int32_t(first));
        }
    } catch (const std::bad_alloc &) {
        return stage.finish(kIOReturnNoMemory);
    }
#if defined(XMETAL_DRIVER_BUNDLE)
    const size_t originalCount = ibs.size();
    const size_t originalCut = cuts.empty() ? 0 : cuts.front();
#endif
    // No staged host alias or CPU synchronization may cross this boundary.
    // Do not touch the original plan unless the entire batch fits. Preserve
    // the cut's implicit flush and inline only the extra explicit barriers.
    // A cut inside one segment is left alone. If the cut root has no
    // space, fold one extra barrier elsewhere and place the existing
    // immutable barrier IB at that cut. No extra allocation or new packet.
    if (tails && cuts.size() == 1 && cutNeedsBarrier && ibs.size() >= limit && ibs.size() <= 2 * limit) {
        const bool standalone = !tails[cuts.front()-1];
        size_t needed = ibs.size() - limit + size_t(standalone);
        size_t available = 0;
        for (size_t i = 1; i < ibs.size(); ++i)
            if (ibItemIndex[i] < 0 && tails[i-1]) ++available;
        if (available >= needed && (!standalone || barrierIb.handle)) {
            auto append = [&](size_t at) {
                std::memcpy(tails[at], kBarrierWords, sizeof(kBarrierWords));
                ibs[at].bytes += sizeof(kBarrierWords);
                items_[ibItemIndex[at]].trace.bytes = uint32_t(ibs[at].bytes);
            };
            if (!standalone) append(cuts.front()-1);
            for (size_t i = 1; needed && i < ibs.size(); ++i) {
                if (ibItemIndex[i] >= 0 || !tails[i-1]) continue;
                append(i-1);
                ibItemIndex[i] = -2;
                --needed;
            }
            size_t outIB = 0, cut = 0;
            for (size_t i = 0; i < ibs.size(); ++i) {
                if (i == cuts.front()) cut = outIB;
                if (ibItemIndex[i] == -2) continue;
                ibs[outIB] = ibs[i];
                ibItemIndex[outIB++] = ibItemIndex[i];
            }
            if (standalone) {
                // At least one entry was folded, so the old vectors have
                // room to shift the suffix in place even at full capacity.
                std::move_backward(ibs.begin()+cut, ibs.begin()+outIB, ibs.begin()+outIB+1);
                std::move_backward(ibItemIndex.begin()+cut, ibItemIndex.begin()+outIB, ibItemIndex.begin()+outIB+1);
                ibs[cut] = barrierIb;
                ibItemIndex[cut] = -1;
                ++outIB;
            }
            ibs.resize(outIB);
            ibItemIndex.resize(outIB);
#if defined(XMETAL_DRIVER_BUNDLE)
            ++emittedBarriers; // The former physical cut now has an explicit barrier.
#endif
            cuts.clear();
            segItemEnds.clear();
        }
    }
    const size_t count = ibs.size();
    const size_t segments = cuts.size();
    std::vector<NativeResourceTracker> segTrackers;
    const bool perSegmentSync = stagedHostAlias && segments > 0;
    const bool asyncSegments = out && s.hardwareFifo_ && !perSegmentSync && segments;
#if defined(XMETAL_DRIVER_BUNDLE)
    // The normal single-submit path takes no extra timestamp, lock or scan.
    if (trace && originalCut) {
        auto &sample = trace->split;
        sample.selected = s.batchBudget_[segments == 0].select(locked);
        if (sample.selected) {
            static_assert(maxCommandOperations * 2 <= UINT16_MAX);
            sample.entries = uint16_t(originalCount);
            sample.cut = uint16_t(originalCut);
            sample.second = segments ? uint16_t((segments > 1 ? cuts[1] : count) - originalCut) : 0;
            sample.parts = uint16_t(segments+1);
            sample.roots = uint16_t(std::count_if(ibItemIndex.begin(),ibItemIndex.end(),
                                                 [](int32_t n) { return n>=0; }));
            sample.reason = !segments ? BatchSample::Packed :
                perSegmentSync ? BatchSample::SurfaceSync :
                !mergeSegs ? BatchSample::MergeDisabled :
                segments>1 ? BatchSample::MultipleCuts :
                !items_[segItemEnds.front()].beginsSegment ? BatchSample::WithinSegment :
                sample.roots>limit ? BatchSample::TooManyRoots :
                !tails || !tails[originalCut-1] ? BatchSample::CutTail : BatchSample::OtherTails;
        }
    }
#endif
    if (stagedHostAlias) {
        if (perSegmentSync) {
            try {
                segTrackers.resize(segments + 1);
                size_t itemStart = 0;
                for (size_t seg = 0; seg <= segments; ++seg) {
                    const size_t itemEnd = seg < segments ? segItemEnds[seg] : items_.size();
                    for (size_t k = itemStart; k < itemEnd; ++k) {
                        if (auto error = recordItem(segTrackers[seg], items_[k], false))
                            return stage.finish(error);
                    }
                    segTrackers[seg].seal();
                    itemStart = itemEnd;
                }
            } catch (const std::bad_alloc &) {
                return stage.finish(kIOReturnNoMemory);
            }
        } else if (flight) {
            const bool uploaded = flight->resources.syncSurfaces(false);
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_ICON_TRACE_TEST)
            if (notice.times && !notice.times->startNs.load(std::memory_order_relaxed))
                flight->icon.begin(notice.times->iconSequence, uploaded, flight->resources.writesStagedIOSurface());
#endif
            if (!uploaded) return stage.finish(kIOReturnNotReady);
        }
    }
    auto remember = [&](const Completion &result, size_t segment, size_t ibStart, size_t buffers) noexcept {
        if (!segment && stage.tables) stage.publishDescriptors();
#if defined(XMETAL_DRIVER_BUNDLE)
        if (trace && segment == segments) {
            trace->renderGroups = renderGroups;
            trace->vscGroups = vscGroups;
            trace->skippedBarriers = skippedBarriers;
            trace->emittedBarriers = emittedBarriers;
        }
#endif
#if XMETAL_VSC
        // Packing changes IB positions but never the original item order.
        // Bind each scratch lease to its own accepted physical submission.
        auto &pending = stage.visibility;
        const size_t firstPass = pending.issued;
        const auto end = segment < segments ? segItemEnds[segment] : items_.size();
        while (pending.issued < pending.prepared && pending.passes[pending.issued].first < end) {
            auto &pass = pending.passes[pending.issued++];
            pass.ticket.fence = uint32_t(result.fence);
            if (pass.lease.submitted(pass.ticket) != a8xx::vsc::Result::InFlight)
                s.poison(kIOReturnIOError);
        }
        if (segment == segments && pending.issued) pending.finalFence = uint32_t(result.fence);
#endif
        [[maybe_unused]] auto *job = s.trace_.accept(uint32_t(result.fence), segment, segments+1, buffers, [&](size_t i) {
            const int32_t idx = ibItemIndex[ibStart + i];
            if (idx >= 0) return items_[size_t(idx)].trace;
            NativeIBTrace barrier{};
            barrier.count = 0;
            barrier.bytes = uint32_t(ibs[ibStart + i].bytes);
            return barrier;
        });
#if XMETAL_VSC
        if (job) for (size_t i=firstPass; i<pending.issued; ++i)
            job->attach(pending.passes[i].first,pending.passes[i].ranges);
#endif
        if (job) job->indexed([&](uint8_t ib, const NativeIBTrace &b, size_t end) {
            using Kind = NativeFaultRanges::Kind;
            auto &ranges = job->ranges;
            const auto root = ibs[ibStart+ib].iova;
            const auto &first = items_[b.first].access;
            auto record = [&](Kind kind, unsigned slot, uint16_t draw, const Buffer *buffer) {
                if (!buffer || !buffer->storage_) return true;
                if (ranges.count==end) { ranges.truncated=true; return false; }
                const auto &m=buffer->storage_->mapping;
                ranges.add(root,kind,slot,draw,m.gpuAddr,m.bytes,buffer->length_,ib);
                return true;
            };
            for (unsigned j=0; j<b.colors; ++j) {
                auto *color = j==0 ? first.write : j==1 ? first.secondary() :
                    first.attachments ? (*first.attachments)[PassAttachments::extraColor(j)] : nullptr;
                if (!record(Kind::Color,j,0,color)) return;
            }
            for (uint16_t n=0; n<b.count; ++n) {
                const auto draw=uint16_t(b.count-1-n);
                const auto &reads=items_[b.first+draw].access.additional;
                if (!reads) continue;
                const auto idx=reads->indexSlot;
                if (idx<reads->gpuCount && !record(Kind::Index,idx,draw,reads->gpuReads[idx])) return;
                for (unsigned j=0; j<reads->gpuCount; ++j)
                    if (j!=idx && !record(Kind::GpuRead,j,draw,reads->gpuReads[j])) return;
                for (unsigned j=0; j<reads->textures.size(); ++j)
                    if (!record(Kind::Texture,j,draw,reads->textures[j])) return;
            }
        });
    };
    const auto &receipt = items_.back().draw;
    size_t start = 0;
    std::vector<Ticket> prefix;
    size_t prefixSubmitted = 0;
    auto failPrefix = [&](IOReturn error) -> IOReturn {
        bool retired = out ? prefixSubmitted != 0 : start != 0;
        for (size_t k = 0; k < prefixSubmitted; ++k) {
            while (prefix[k]->pending) s.retireOldest(guard);
            retired &= prefix[k]->done.retired;
        }
        if (flight && flight->prefixError) error = flight->prefixError;
        return stage.finish(error, false, retired);
    };
    if (segments) {
        // Preallocate every prefix ticket before the first submission.
        // The final stage retains all IBs. Each separate physical receipt
        // covers the whole resource set while the session lock is released.
        if (out) {
            try {
                prefix.reserve(segments);
                for (size_t i = 0; i < segments; ++i) {
                    auto part = std::make_shared<InFlight>(s, programs_);
                    part->resources = flight->resources;
                    if (asyncSegments) part->finalSegment = flight;
                    prefix.push_back(std::move(part));
                }
            } catch (const std::bad_alloc &) { return stage.finish(kIOReturnNoMemory); }
        }
        for (size_t i = 0; i < segments; ++i) {
            if (perSegmentSync) {
                const bool uploaded = segTrackers[i].syncSurfaces(false);
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_ICON_TRACE_TEST)
                if (!i && flight && notice.times && !notice.times->startNs.load(std::memory_order_relaxed))
                    flight->icon.begin(notice.times->iconSequence, uploaded, flight->resources.writesStagedIOSurface());
#endif
                if (!uploaded) return failPrefix(kIOReturnNotReady);
            }
            Completion part{};
            if (auto error = s.issue(ibs.data() + start, cuts[i] - start, part, {nullptr,notice.context,notice.times},flight.get()))
                return failPrefix(error);
            remember(part,i,start,cuts[i]-start);
            if (out) {
                auto &ticket = prefix[i];
                ticket->deadline = InFlight::Clock::now() + std::chrono::nanoseconds(timeoutNs);
                ticket->done = part;
                ticket->pending = true;
                s.flights_[s.pending_++] = ticket;
                ++prefixSubmitted;
                if (asyncSegments) {
                    while (s.drainers_ || s.pending_ >= s.flightLimit_) {
                        if (s.drainers_) s.progress_.wait(guard);
                        else s.retireOldest(guard);
                        if (!s.client_.isOpen()) return failPrefix(kIOReturnNotOpen);
                        if (s.failure_) return failPrefix(s.failure_);
                        if (flight->prefixError) return failPrefix(flight->prefixError);
                    }
                } else {
                    while (ticket->pending) s.retireOldest(guard);
                    if (ticket->error) return failPrefix(ticket->error);
                    if (!ticket->done.retired) return failPrefix(kIOReturnNotReady);
                    if (perSegmentSync && !segTrackers[i].syncSurfaces(true))
                        return failPrefix(kIOReturnIOError);
                    if (auto error = awaitSlot()) return failPrefix(error);
                }
            } else {
                if (auto error = s.waitSerial(timeoutNs, part))
                    return stage.finish(error);
                if (perSegmentSync && !segTrackers[i].syncSurfaces(true))
                    return stage.finish(kIOReturnIOError, false, part.retired);
            }
            start = cuts[i];
        }
    }
    if (perSegmentSync && flight) {
        if (!segTrackers[segments].syncSurfaces(false))
            return failPrefix(kIOReturnNotReady);
        try {
            flight->finalSyncResources = std::make_unique<NativeResourceTracker>(std::move(segTrackers[segments]));
        } catch (const std::bad_alloc &) {
            return failPrefix(kIOReturnNoMemory);
        }
    }
    // The public command buffer receives one scheduled callback and the
    // final fence. Prefix receipts never signal the application's handlers.
    const auto *finalSync = flight
        ? (flight->finalSyncResources ? flight->finalSyncResources.get() : &flight->resources)
        : nullptr;
    const bool immediateDirectPublish = fastDirectPublish && !asyncSegments && finalSync &&
        finalSync->writesDirectIOSurface();
    const bool deferSchedule = flight &&
        (flight->resources.writesStagedIOSurface() ||
         ((!fastDirectPublish || asyncSegments) && flight->resources.writesDirectIOSurface()));
    const bool holdNotice = deferSchedule || immediateDirectPublish;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    const bool videoNotice = bool(videoSources) && !holdNotice;
#else
    constexpr bool videoNotice = false;
#endif
    if (auto error = s.issue(ibs.data() + start, count - start, done,
                             (holdNotice || videoNotice) ? SubmissionNotice{nullptr, notice.context, notice.times} : notice,
                             flight.get()))
        return failPrefix(error);
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    videoSources.release();
    if (videoNotice) notice.notify(done.fence);
#endif
    if (immediateDirectPublish && done.fence) {
        if (!finalSync->publishDirectSurfaces()) flight->directPublishFailed = true;
        flight->directPublished = true;
        if (!flight->directPublishFailed && !deferSchedule) notice.notify(done.fence);
    }
    remember(done,segments,start,count-start);
    if (out) {
        // No allocation, user callback or fallible operation between fence
        // acceptance and publishing the lifetime record to the session.
        flight->deadline = InFlight::Clock::now() + std::chrono::nanoseconds(timeoutNs);
        flight->done = done;
        flight->finalSubmission = true;
        flight->draw = receipt;
        flight->pending = true;
        if (deferSchedule) flight->deferredNotice = notice;
        s.flights_[s.pending_++] = flight;
        *out = std::move(flight);
        return kIOReturnSuccess;
    }
    const auto waitErr = s.waitSerial(timeoutNs, done, isScanout);
    const auto result = stage.finish(waitErr, false, !waitErr && done.retired, flight.get(), timeoutNs);
    const bool synced = !result && (!flight ||
        (!flight->directPublishFailed &&
         (flight->finalSyncResources ? *flight->finalSyncResources : flight->resources)
             .syncSurfaces(true, flight->directPublished)));
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_ICON_TRACE_TEST)
    if (flight) flight->icon.retired(synced);
#endif
    if (deferSchedule) notice.notify(done.fence, !result && !synced ? kIOReturnIOError : result);
    if (!result && !synced) return kIOReturnIOError;
    if (!result && done.retired && done.fence && receipt.target) {
        s.lastBGRA_ = receipt;
        s.lastBGRA_.fence = done.fence;
    }
    return result;
}

// The caller holds lock_ and keeps every referenced allocation live until
// retirement, or relinquishes them together to the kernel on client close.
IOReturn Session::submitAndWait(const Allocation &commands, uint64_t bytes, uint64_t timeoutNs,
                                Completion &result, SubmissionNotice notice)
{
    if (pending_) return kIOReturnBusy;
    DrawableUses serialDrawables;
    serialDrawables.acquire(surfaces_);
    const NativeAdrenoAbiSubmitBuffer ib{commands.mapping.handle, commands.mapping.gpuAddr, bytes};
    if (auto error = issue(&ib, 1, result, notice)) return error;
    trace_.accept(uint32_t(result.fence),0,1,1,[&](size_t) {
        NativeIBTrace info{};
        info.bytes = uint32_t(bytes);
        return info;
    });
    return waitSerial(timeoutNs, result);
}

IOReturn Session::issue(const NativeAdrenoAbiSubmitBuffer *ibs, size_t count,
                        Completion &result, SubmissionNotice notice, const InFlight *flight)
{
    observeScanout(notice, "validate");
    if (!ibs || !count || count > NativeAdrenoAbiMaxBuffers) return kIOReturnBadArgument;
    for (size_t i = 0; i < count; ++i) {
        const auto &ib = ibs[i];
        if (!ib.handle || !ib.iova || !ib.bytes || (ib.bytes & 3) ||
            ib.bytes > blit::maxIBWords * sizeof(uint32_t)) return kIOReturnBadArgument;
    }
    observeScanout(notice, "submit-status");
    if (auto error = checkStatus(result)) return error;
    auto bindResources = [&]() -> IOReturn {
        if (!surfaceCount_) return kIOReturnSuccess;
        IOReturn status = kIOReturnSuccess;
        auto bind = [&](Allocation *p) {
            if (status || !p->surface) return;
            if (!p->surface->validForSubmit()) status = kIOReturnNotReady;
            else if (!p->liveHandle()) status = rebindSurface(*p);
        };
        if (flight) flight->resources.forEach(bind);
        else for (auto *p : surfaces_) bind(p);
        return status;
    };
    observeScanout(notice, "bind-resources");
    if (auto error = bindResources()) return error;
    lastBGRA_ = {};
    auto submitBatch = [&](uint64_t *fenceOut) -> IOReturn {
        *fenceOut = 0;
        if (!flight || (!useManifestFlex_ && !useManifest19_))
            return client_.submit(ibs, count, 0, 0, fenceOut, queue_);

        bool triedFlex = false;
        bool tried19 = false;
        if (useManifestFlex_ && count <= abi::MaxManifestFlexBuffers) {
            const size_t maxAccesses = std::min<size_t>(
                abi::MaxManifestFlexAccesses, abi::MaxManifestFlexEntries - count);
            NativeAdrenoAbiSubmitAccess accesses[abi::MaxManifestFlexAccesses]{};
            size_t accessCount = 0;
            bool complete = false;
            flight->resources.buildManifestAccesses(accesses, maxAccesses, accessCount, complete, useManifestSeed_);
            if (complete) {
                alignas(8) uint8_t wire[abi::MaxManifestFlexWireBytes]{};
                abi::SubmitManifestFlexHdr hdr{};
                hdr.buffer_count = static_cast<uint32_t>(count);
                hdr.access_count = static_cast<uint32_t>(accessCount);
                hdr.manifest_flags = NativeAdrenoManifestFlagHasManifest |
                                     NativeAdrenoManifestFlagComplete |
                                     (useManifestSeed_ ? NativeAdrenoManifestFlagHasCpuTags : 0u);
                hdr.queue = queue_;
                hdr.manifest_seq = ++manifestSeq_;
                std::memcpy(wire, &hdr, sizeof(hdr));
                std::memcpy(wire + sizeof(hdr), ibs, count * sizeof(NativeAdrenoAbiSubmitBuffer));
                if (accessCount) {
                    std::memcpy(wire + sizeof(hdr) + count * sizeof(NativeAdrenoAbiSubmitBuffer),
                                accesses, accessCount * sizeof(NativeAdrenoAbiSubmitAccess));
                }
                const size_t wireBytes = sizeof(hdr) +
                    (count + accessCount) * sizeof(NativeAdrenoAbiSubmitBuffer);
                NativeAdrenoAbiSubmitReply reply{};
                const auto err = channel_->call(abi::MethodSubmitManifestFlex, wire, wireBytes,
                                                &reply, sizeof(reply));
                if (!err) {
                    *fenceOut = reply.fence;
                    return kIOReturnSuccess;
                }
                if (reply.fence) return kIOReturnBadMessageID;
                if (err != kIOReturnUnsupported && err != kIOReturnBadArgument) return err;
                triedFlex = true;
            }
        }
        if (useManifest19_) {
            const size_t maxAccesses = useManifestSeed_
                ? size_t(NativeAdrenoAbiMaxManifestAccesses)
                : size_t(NativeAdrenoAbiMaxManifestLegacyAccesses);
            NativeAdrenoAbiSubmitAccess accesses[NativeAdrenoAbiMaxManifestLegacyAccesses]{};
            size_t accessCount = 0;
            bool complete = false;
            flight->resources.buildManifestAccesses(accesses, maxAccesses, accessCount, complete, useManifestSeed_);
            if (complete) {
                NativeAdrenoAbiSubmitManifest req{};
                req.base.buffer_count = static_cast<uint32_t>(count);
                req.base.queue = queue_;
                std::memcpy(req.base.buffers, ibs, count * sizeof(NativeAdrenoAbiSubmitBuffer));
                req.manifest_flags = NativeAdrenoManifestFlagHasManifest |
                                     NativeAdrenoManifestFlagComplete |
                                     (useManifestSeed_ ? NativeAdrenoManifestFlagHasCpuTags : 0u);
                req.access_count = static_cast<uint32_t>(accessCount);
                req.manifest_seq = ++manifestSeq_;
                if (useManifestSeed_) {
                    if (accessCount)
                        std::memcpy(req.accesses, accesses, accessCount * sizeof(NativeAdrenoAbiSubmitAccess));
                } else {
                    auto *legacy = reinterpret_cast<NativeAdrenoAbiSubmitAccessLegacy *>(req.accesses);
                    for (size_t i = 0; i < accessCount; ++i)
                        legacy[i] = {accesses[i].handle, accesses[i].offset_pages, accesses[i].pages_and_flags};
                }
                NativeAdrenoAbiSubmitReply reply{};
                const auto err = channel_->call(NativeAdrenoMethodSubmitManifest, &req, sizeof(req),
                                                &reply, sizeof(reply));
                if (!err) {
                    if (triedFlex) useManifestFlex_ = false;
                    *fenceOut = reply.fence;
                    return kIOReturnSuccess;
                }
                if (reply.fence) return kIOReturnBadMessageID;
                if (err != kIOReturnUnsupported && err != kIOReturnBadArgument) return err;
                tried19 = true;
            }
        }
        const auto err = client_.submit(ibs, count, 0, 0, fenceOut, queue_);
        if (!err) {
            if (triedFlex) useManifestFlex_ = false;
            if (tried19) useManifest19_ = false;
        }
        return err;
    };
    for (unsigned attempt = 0; ; ++attempt) {
        std::atomic_thread_fence(std::memory_order_release);
        if (notice.times && !notice.times->startNs.load(std::memory_order_relaxed))
            notice.times->startNs.store(clock_gettime_nsec_np(CLOCK_UPTIME_RAW),std::memory_order_relaxed);
        observeScanout(notice, "submit");
#if defined(XMETAL_DRIVER_BUNDLE)
        if (notice.times && notice.times->compositor.batches==1 &&
            notice.times->compositor.split.wantsSecond()) {
            auto &sample = notice.times->compositor.split;
            if (attempt) sample.selected=0;
            else sample.submitted=clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        }
#endif
        const auto submitError = submitBatch(&result.fence);
        if (notice.times) notice.times->endNs.store(clock_gettime_nsec_np(CLOCK_UPTIME_RAW),std::memory_order_release);
        if (!submitError) break;
#if defined(XMETAL_DRIVER_BUNDLE)
        if (notice.times && notice.times->compositor.collecting()) ++notice.times->compositor.retries;
#endif
        if (submitError != kIOReturnUnsupported) {
            if (submitError == kIOReturnAborted && !result.fence) {
                if (auto error = checkStatus(result)) return error;
                return kIOReturnAborted;
            }
            return poison(submitError);
        }
        if (result.fence) return poison(kIOReturnBadMessageID);
        if (auto error = checkStatus(result)) return error;
        // NativeAdreno checks every WC mapping before publishing the ring.
        // Only a pre-ring refusal with no pending work can renew the same IB.
        struct UbwcPair {
            Allocation *comp = nullptr;
            Allocation *anchor = nullptr;
            uint64_t compOld = 0;
            uint64_t anchorOld = 0;
        };
        std::vector<UbwcPair> ubwcPairs;
        if (!pending_ && !surfaces_.empty()) {
            for (auto *p : surfaces_) {
                if (!p || !p->ubwcCompanion || !p->ubwcAnchorHandle) continue;
                Allocation *anchor = nullptr;
                for (auto *cand : surfaces_) {
                    if (cand && cand->liveHandle() == p->ubwcAnchorHandle) {
                        anchor = cand;
                        break;
                    }
                }
                ubwcPairs.push_back({p, anchor, p->liveHandle(), p->ubwcAnchorHandle});
            }
        }
        unsigned released = 0;
        if (!pending_ && !surfaces_.empty()) for (auto *p : surfaces_) {
            if (!p->surface || !p->surface->wcHandle || !p->liveHandle()) continue;
            const uint64_t oldHandle = p->liveHandle();
            if (auto error = client_.freeBo(oldHandle)) return poison(error);
            noteHandleChange(oldHandle, 0);
            p->surface->wcHandle = 0;
            ++released;
        }
#if defined(XMETAL_DRIVER_BUNDLE)
        static std::atomic_flag logged[2] = {ATOMIC_FLAG_INIT, ATOMIC_FLAG_INIT};
        if (!logged[attempt].test_and_set(std::memory_order_relaxed))
            os_log_error(OS_LOG_DEFAULT, "xMetal submit refused ibs=%{public}zu last=%{public}u pending=%{public}zu wc=%{public}u attempt=%{public}u",
                         count, unsigned(acceptedFence_), size_t(pending_), released, attempt);
#endif
        if (attempt || !released || !flight) return submitError;
        if (auto error = bindResources()) return error;
        for (const auto &pair : ubwcPairs) {
            if (!pair.comp || !pair.comp->liveHandle()) continue;
            const uint64_t newAnchor = (pair.anchor && pair.anchor->liveHandle())
                ? pair.anchor->liveHandle() : pair.comp->ubwcAnchorHandle;
            if (pair.comp->liveHandle() != pair.compOld || newAnchor != pair.anchorOld) {
                if (rebindUbwcCompanion(*pair.comp, newAnchor) != kIOReturnSuccess) {
                    pair.comp->ubwcCompanion = false;
                    pair.comp->ubwcAnchorHandle = 0;
                    std::memset(pair.comp->ubwcMeta, 0, sizeof(pair.comp->ubwcMeta));
                }
            }
        }
        if (auto error = checkStatus(result)) return error;
    }
    // The ABI field is wide, but this KMD issues a uint32_t CP sequence
    // and WaitFence consumes exactly those 32 bits. Match its modular
    // ordering so an old or truncated timestamp cannot certify a new draw.
    observeScanout(notice, "submit-receipt");
    const auto fence = static_cast<uint32_t>(result.fence);
    auto follows = [fence](uint32_t older) {
        const uint32_t delta = fence - older;
        return delta && delta <= INT32_MAX;
    };
    bool valid = fence && fence == result.fence && (!acceptedFence_ || follows(acceptedFence_));
    for (size_t i = 0; valid && i < pending_; ++i)
        valid = follows(static_cast<uint32_t>(flights_[i]->done.fence));
    if (!valid) {
        result.fence = 0;
        return poison(kIOReturnBadMessageID);
    }
#if defined(XMETAL_DRIVER_BUNDLE)
    if (notice.times && notice.times->compositor.created) {
        auto &c = notice.times->compositor;
        ++c.batches;
        if (!c.fence) {
            c.previous = previousCompositorSubmit_;
            c.submitted = notice.times->startNs.load(std::memory_order_relaxed);
            c.accepted = notice.times->endNs.load(std::memory_order_acquire);
            c.fence = fence;
            NativeAdrenoSharedStatus snap{};
            c.epochValid = peekSharedStatus(snap) && sharedStatusClean(snap);
            if (c.epochValid) c.epoch = snap.recovery_epoch;
        } else if (c.batches==2 && c.split.wantsSecond()) {
            NativeAdrenoSharedStatus snap{};
            if (c.epochValid && peekSharedStatus(snap) && sharedStatusClean(snap) &&
                c.epoch==snap.recovery_epoch) {
                c.split.fence=fence;
                c.split.accepted=notice.times->endNs.load(std::memory_order_acquire);
            } else c.split.selected=0;
        }
        previousCompositorSubmit_ = notice.times->endNs.load(std::memory_order_relaxed);
    }
#endif
    acceptedFence_ = fence;
    observeScanout(notice, "wait", fence);
    notice.notify(result.fence);
    return kIOReturnSuccess;
}

// Restricted to serial transports and the synchronous private surface probe.
IOReturn Session::waitSerial(uint64_t timeoutNs, Completion &result, bool scanout)
{
    const auto wait = scanout ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
    if (!sharedFenceRetired(result.fence)) {
        if (auto error = client_.waitFence(result.fence, timeoutNs)) {
            if (error == kIOReturnAborted) {
                if (auto statusErr = checkStatus(result)) return statusErr;
                // No per-command receipt on this path. Keep the conservative
                // lifetime hold for unconfirmed serial submissions.
                for (auto *bo : surfaces_)
                    if (bo->surface) bo->surface->adjustDrawableUse(SurfaceHold::DrawableUse::Hold);
                return kIOReturnAborted;
            }
            return poison(error);
        }
        std::atomic_thread_fence(std::memory_order_acquire);
    }
    const auto returned = scanout ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
    // The serial transport holds the session lock across the wait.
    progressScanout(result.fence, "wait-status", false, wait, returned, returned);
    if (auto error = checkStatus(result)) return error;
    result.retired = true;
    trace_.retire(uint32_t(result.fence));
    progressScanout(result.fence, "retire", true);
    return kIOReturnSuccess;
}

bool Session::pinned(Allocation *slot) const
{
    for (size_t i = 0; i < pending_; ++i)
        if (flights_[i]->resources.owns(slot)) return true;
    return false;
}

bool Session::writesOverlappingHost(const Allocation *slot) const
{
    for (size_t i = 0; i < pending_; ++i)
        if (flights_[i]->resources.writesOverlappingHostSurface(slot)) return true;
    return false;
}

void Session::retireOldest(std::unique_lock<std::mutex> &guard)
{
    // A later ticket can reach the head while its unlocked wait is still
    // returning. Let that waiter record its result before retiring the head.
    if (retiring_ || (!failure_ && flights_[0]->waiting)) {
        progress_.wait(guard);
        return;
    }
    auto flight = flights_[0];
    auto &done = flight->done;
    const bool scanout = flight->finalSubmission && flight->stage.scanout;
    std::array<uint64_t,3> cleanup{};
    IOReturn cbError = kIOReturnSuccess;
    if (!failure_) {
        if (flight->aborted) {
            cbError = kIOReturnAborted;
            (void)checkStatus(done);
        } else if (flight->fenceWaited || sharedFenceRetired(done.fence)) {
            const auto now = scanout && !flight->waitNs ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
            const auto wait = flight->waitNs ? flight->waitNs : now;
            const auto returned = flight->waitNs ? flight->returnedNs : now;
            const auto reacquired = flight->waitNs ? flight->reacquiredNs : now;
            progressScanout(done.fence, "wait-status", false, wait, returned, reacquired);
            if (!checkStatus(done)) {
                done.retired = true;
                trace_.retire(uint32_t(done.fence));
                if (scanout) cleanup[0] = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            }
        } else {
            retiring_ = true;
            // Time in the FIFO counts against the original budget. Even after
            // its deadline a job can already be complete; query the actual
            // fence with the driver's minimum nonzero timeout in that case.
            const auto left = flight->deadline - InFlight::Clock::now();
            const auto ns = std::chrono::duration_cast<std::chrono::nanoseconds>(left).count();
            const uint64_t budget = ns > 1000 ? uint64_t(ns) : 1000;
            guard.unlock();
            const auto wait = scanout ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
            const auto waited = client_.waitFence(done.fence, budget);
            std::atomic_thread_fence(std::memory_order_acquire);
            const auto returned = scanout ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
            guard.lock();
            const auto reacquired = scanout ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
            retiring_ = false;
            if (waited == kIOReturnAborted) {
                cbError = kIOReturnAborted;
                (void)checkStatus(done);
            } else if (waited) {
                poison(waited);
            }
            if (!failure_ && !cbError) progressScanout(done.fence, "wait-status", false, wait, returned, reacquired);
            if (!failure_ && !cbError && !checkStatus(done)) {
                done.retired = true;
                trace_.retire(uint32_t(done.fence));
                if (scanout) cleanup[0] = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            }
        }
    }
    for (size_t i = 1; i < pending_; ++i) flights_[i-1] = std::move(flights_[i]);
    flights_[--pending_].reset();

    // A failed transport/status check quarantines ALL mappings, including
    // later accepted jobs. Only clientClose can prove those users are gone.
    // Per-CB kIOReturnAborted isolates and quarantines only this CB's BOs.
    if (flight->prefixError) done.retired = false;
    const auto error = failure_ ? failure_ : flight->prefixError ? flight->prefixError : cbError;
    const bool finalRetired = !error && flight->finalSubmission && done.retired && done.fence;
    const auto retryLeft = flight->deadline - InFlight::Clock::now();
    const auto retryNs = std::chrono::duration_cast<std::chrono::nanoseconds>(retryLeft).count();
    const uint64_t retryBudget = retryNs > 1000 ? uint64_t(retryNs) : 1000;
    flight->error = flight->stage.finish(error,
        finalRetired && flight->stage.scanout && progressScanout(done.fence), finalRetired,
        flight.get(), retryBudget);
    if (scanout && finalRetired) cleanup[1] = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (!flight->error && flight->finalSubmission &&
        (flight->directPublishFailed ||
         !(flight->finalSyncResources ? *flight->finalSyncResources : flight->resources)
              .syncSurfaces(true, flight->directPublished)))
        flight->error = kIOReturnIOError;
    if (scanout && finalRetired) cleanup[2] = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_ICON_TRACE_TEST)
    if (flight->finalSubmission) flight->icon.retired(!flight->error);
#endif
    if (!flight->error && !pending_ && flight->draw.target && flight->draw.target->external) {
        lastBGRA_ = flight->draw;
        lastBGRA_.fence = done.fence;
    }
    if (!failure_ && error == kIOReturnAborted)
        flight->resources.forEach([&](Allocation *slot) { quarantineAllocation(slot); });
    flight->drawables.release();
    if (!failure_ && error != kIOReturnAborted) {
        flight->resources.forEach([&](Allocation *slot) {
            if (!failure_ && !slot->external && !pinned(slot) && !isQuarantined(slot))
                if (auto error = recycleOrRelease(slot)) flight->error = error;
        });
    }
    if (flight->finalSubmission && !flight->prefixError && flight->deferredNotice.accepted) {
        const auto deferred = flight->deferredNotice;
        flight->deferredNotice = {};
        deferred.notify(done.fence, flight->error);
    }
    if (done.retired) progressScanout(done.fence, "retire", true, 0, 0, 0, cleanup);
    if (auto final = std::move(flight->finalSegment); final && flight->error && !final->prefixError)
        final->prefixError = flight->error;
    flight->resources = {};
    flight->finalSyncResources.reset();
    flight->pending = false;
    progress_.notify_all();
}

void Session::drain(std::unique_lock<std::mutex> &guard)
{
    if (!pending_ && !activeWaits_) return;
    // Bound synchronous readers' work to the prefix present at entry. A
    // producer filling every free slot must not starve a CPU readback.
    ++drainers_;
    while (pending_) retireOldest(guard);
    while (activeWaits_) progress_.wait(guard);
    if (!--drainers_) progress_.notify_all();
}

IOReturn Session::retire(const Ticket &ticket, Completion &done)
{
    done = {};
    if (!ticket || ticket->session.lock().get() != this) return kIOReturnBadArgument;
    std::unique_lock<std::mutex> guard(lock_);
    if (hardwareFifo_ && ticket->pending && !failure_ &&
        pending_ > 0 && ticket.get() != flights_[0].get() &&
        !ticket->fenceWaited && !ticket->waiting) {
        const uint64_t fence = ticket->done.fence;
        const bool scanout = ticket->finalSubmission && ticket->stage.scanout;
        if (!sharedFenceRetired(fence)) {
            const auto left = ticket->deadline - InFlight::Clock::now();
            const auto ns = std::chrono::duration_cast<std::chrono::nanoseconds>(left).count();
            const uint64_t budget = ns > 1000 ? uint64_t(ns) : 1000;
            ticket->waiting = true;
            ++activeWaits_;
            guard.unlock();
            const auto wait = scanout ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
            const auto waited = client_.waitFence(fence, budget);
            std::atomic_thread_fence(std::memory_order_acquire);
            const auto returned = scanout ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
            guard.lock();
            const auto reacquired = scanout ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
            ticket->waiting = false;
            --activeWaits_;
            if (waited == kIOReturnAborted) {
                if (ticket->pending) ticket->aborted = true;
            } else if (waited && (ticket->pending || waited != kIOReturnTimeout)) {
                poison(waited);
            } else if (!waited && ticket->pending) {
                ticket->fenceWaited = true;
                if (scanout) {
                    ticket->waitNs = wait;
                    ticket->returnedNs = returned;
                    ticket->reacquiredNs = reacquired;
                }
            }
            progress_.notify_all();
        }
    }
    while (ticket->pending) retireOldest(guard);
    done = ticket->done;
    return ticket->error;
}

IOReturn Session::close()
{
    std::lock_guard<std::mutex> guard(lock_);
    if (!channel_) {
        stopMemoryPressureMonitor();
        return failure_;
    }
    if (pending_ || drainers_ || activeWaits_) return kIOReturnBusy;
    size_t externalCount = 0;
    for (auto *p = head_; p; p = p->next)
        if (p->external) ++externalCount;
    if (externalCount > bufferPool_.privateCount || slabPool_.externalSlices || programSlabs_.externalSlices)
        return kIOReturnBusy;
    stopMemoryPressureMonitor();
    canSizeSharedHeap_.store(false, std::memory_order_release);
    canSizePrivateHeap_.store(false, std::memory_order_release);
    {
        std::lock_guard<std::mutex> receipt(scanoutLock_);
        scanoutOpen_ = false;
    }
    stopSnapshots();
    descriptors_ = {};
    scanoutPages_ = {};
    transientPool_ = {};
    bufferPool_ = {};
    for (auto &slab : slabPool_.slabs) {
        while (slab->slicesHead) {
            auto *s = slab->slicesHead;
            slab->slicesHead = s->slabNext;
            eraseViewEntry(s);
            delete s;
        }
    }
    slabPool_.slabs.clear();
    slabPool_.idleSlabs = 0;
    slabPool_.externalSlices = 0;
    for (auto &slab : programSlabs_.slabs) {
        while (slab->slicesHead) {
            auto *s = slab->slicesHead;
            slab->slicesHead = s->slabNext;
            delete s;
        }
    }
    programSlabs_.slabs.clear();
    programSlabs_.idleSlabs = 0;
    programSlabs_.externalSlices = 0;
    while (head_ && !failure_ && quarantined_.empty()) release(head_);
    commands_ = nullptr;
    lastBGRA_ = {};
    if (!failure_ && quarantined_.empty() && queue_) {
        if (auto error = client_.closeQueue(queue_)) poison(error);
    }
    // A failed Submit, WaitFence or aborted CB can leave live GPU users. Drop only CPU
    // views. The kernel owns final retirement and VM destruction on close.
    while (head_) {
        auto *p = head_;
        if (auto error = dropView(p)) poison(error);
        head_ = p->next;
        delete p;
    }
    freeVaByAddr_.clear();
    freeVaBySize_.clear();
    liveHandles_.clear();
    quarantined_.clear();
    surfaces_.clear();
    if (statusPage_) {
        void *addr = const_cast<NativeAdrenoSharedStatus *>(statusPage_);
        statusPage_ = nullptr;
        (void)channel_->unmap(NativeAdrenoStatusPageType, addr);
    }
    if (client_.isOpen()) client_.close();
    if (auto error = channel_->close()) poison(error);
    channel_.reset();
    allocated_.store(0, std::memory_order_relaxed);
    return failure_;
}
} // namespace xmetal::driver
