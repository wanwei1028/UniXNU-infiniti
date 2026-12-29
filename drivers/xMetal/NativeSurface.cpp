// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "NativeAllocation.hpp"
#include "NativeAdrenoFlexABI.hpp"
#include "OwnedSurface.hpp"
#include <atomic>
#include <new>

namespace xmetal::driver {
namespace {
using Frame = OwnedSurface;
using namespace sm8850gpu;

// Only one private diagnostic frame may be in flight per process. A failed
// wait or an uncertain release must not publish or re-use the surface. Keep
// a single, bounded reference for process lifetime. Driver teardown still
// owns the wired task range on process exit. No display or external consumer
// ever receives this object.
std::atomic_flag active = ATOMIC_FLAG_INIT;
OwnedSurface *volatile isolated = nullptr;
struct Guard {
    std::unique_ptr<OwnedSurface> surface;
    bool uncertain = false;
    ~Guard()
    {
        if (uncertain) {
            isolated = surface.release();
            return;
        }
        surface.reset();
        active.clear(std::memory_order_release);
    }
};

constexpr size_t rowWords = (1 + (Frame::pixelRowBytes - 1) / blit::pageBytes) * blit::wordsPerCopy;
constexpr size_t ibWords = Frame::height * rowWords;
static_assert(ibWords == 38808 && ibWords <= blit::maxIBWords);
static_assert(Frame::allocationBytes == 14192640 && Frame::allocationBytes % blit::pageBytes == 0);
}

IOReturn Session::copyRetiredDraw(const Buffer &source, uint64_t fence,
                                  std::unique_ptr<OwnedSurface> &out, Completion &done)
{
    done = {};
    if (out || !fence || !source.owner_ || !source.storage_) return kIOReturnBadArgument;
    auto &s = *source.owner_;
    std::lock_guard<std::mutex> guard(s.lock_);
    if (!s.client_.isOpen()) return kIOReturnNotOpen;
    if (s.failure_) return s.failure_;
    const auto receipt = s.lastBGRA_;
    if (receipt.target != source.storage_ || receipt.fence != fence || receipt.width != Frame::width ||
        receipt.height != Frame::height || receipt.pitch != Frame::pitch ||
        source.length_ != Frame::allocationBytes || !source.storage_->external ||
        source.storage_->mapping.bytes != Frame::allocationBytes) return kIOReturnBadArgument;
    constexpr uint32_t required = NativeAdrenoParamsHostImport | NativeAdrenoParamsOwnedCoherent |
                                  NativeAdrenoParamsImportRwCoherent;
    if ((s.client_.info().flags & required) != required) return kIOReturnUnsupported;
    if (active.test_and_set(std::memory_order_acquire)) return kIOReturnBusy;
    Guard frame;
    s.lastBGRA_ = {};
    frame.surface = Frame::create();
    if (!frame.surface || !frame.surface->verifyLayout()) return kIOReturnUnsupported;
    const uint64_t address = reinterpret_cast<uintptr_t>(frame.surface->base());
    constexpr uint64_t extent = Frame::allocationBytes;
    if (!address || (address & (blit::pageBytes - 1)) || address > UINTPTR_MAX - extent)
        return kIOReturnBadArgument;
    if (auto error = s.checkStatus(done)) return error;

    Allocation *cmd = nullptr;
    constexpr size_t bytes = ibWords * sizeof(uint32_t);
    if (auto error = s.allocate(bytes, true, cmd)) return error;
    Allocation *target = nullptr;
    auto finish = [&](IOReturn status) -> IOReturn {
        if (s.failure_) return s.failure_;
        if (target) {
            if (auto error = s.release(target)) return error;
            frame.uncertain = false;
        }
        if (auto error = s.release(cmd)) return error;
        return status;
    };

    // A fresh, private IOSurface and independent, owned staging allocations
    // establish provenance. CPU range checks are only a secondary invariant.
    for (auto *p = s.head_; p; p = p->next) {
        const uint64_t a = reinterpret_cast<uintptr_t>(p->address);
        if (!a || p->mapping.bytes > UINTPTR_MAX - a ||
            (a < address + extent && address < a + p->mapping.bytes)) return finish(kIOReturnBadArgument);
    }
    Session::VaReservation vaGuard(s);
    if (!vaGuard.reserve(extent)) return finish(kIOReturnNoSpace);
    const uint64_t va = vaGuard.va;
    auto slot = std::unique_ptr<Allocation>(new (std::nothrow) Allocation);
    if (!slot) return finish(kIOReturnNoMemory);
    const NativeAdrenoAbiBoImport request{address, extent};
    NativeAdrenoAbiBoAllocReply reply{};
    if (auto error = s.channel_->call(NativeAdrenoMethodBoImport, &request, sizeof(request),
                                      &reply, sizeof(reply))) {
        if (reply.handle || error == kIOReturnUnderrun) {
            frame.uncertain = true;
            return s.poison(error);
        }
        return finish(error);
    }
    frame.uncertain = true;
    if (!reply.handle) return s.poison(kIOReturnBadMessageID);
    if (s.hasLiveHandle(reply.handle)) return s.poison(kIOReturnBadMessageID);
    slot->mapping = {reply.handle, va, extent};
    vaGuard.commit();
    target = slot.release();
    s.linkAllocation(target);
    s.allocated_.fetch_add(extent, std::memory_order_relaxed);

    // This is an imported destination. It never gets an owned BO CPU map.
    // Explicitly reject an ordinary read-only downgrade or an older driver.
    const NativeAdrenoAbiBoMap mapping{reply.handle, va, 3, 1, 3,
        xmetal::driver::abi::MapRequireWritableCoherentImport};
    NativeAdrenoAbiBoMapReply mapped{};
    if (auto error = s.channel_->call(NativeAdrenoMethodBoMap, &mapping, sizeof(mapping),
                                      &mapped, sizeof(mapped))) return finish(error);
    if (mapped.iova != va) return finish(kIOReturnBadMessageID);
    auto *words = static_cast<uint32_t *>(cmd->address);
    for (size_t row = 0; row < Frame::height; ++row) {
        const auto offset = row * Frame::pitch;
        const auto result = encodeMetalBufferCopy(s.device_.chip_id, source.storage_->mapping, offset,
            target->mapping, offset, Frame::pixelRowBytes, words + row * rowWords, rowWords);
        if (result.status != MetalBlitStatus::Ok || result.words != rowWords)
            return finish(kIOReturnBadArgument);
    }
    if (!frame.surface->verifyLayout()) return finish(kIOReturnBadMessageID);
    const auto status = s.submitAndWait(*cmd, bytes, 1000000000ULL, done, {});
    if (!status && (!done.retired || !done.fence || done.fence == fence)) {
        done.retired = false;
        return s.poison(kIOReturnBadMessageID);
    }
    if (auto error = finish(status)) return error;
    if (!frame.surface->markRetired(done)) return kIOReturnBadMessageID;
    out = std::move(frame.surface);
    return kIOReturnSuccess;
}
} // namespace xmetal::driver
