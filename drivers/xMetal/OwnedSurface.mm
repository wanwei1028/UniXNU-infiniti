// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "OwnedSurface.hpp"
#include "NativeSession.hpp"
#include <CommonCrypto/CommonDigest.h>
#include <new>

namespace xmetal::driver {
namespace {
constexpr uint32_t bgra = 0x42475241u; // FourCC BGRA
constexpr uintptr_t page = 4096;
static_assert(OwnedSurface::allocationBytes == 14192640 && OwnedSurface::allocationBytes % page == 0);
static_assert(OwnedSurface::pixelRowBytes == 5088 && OwnedSurface::pitch - OwnedSurface::pixelRowBytes == 32);
static_assert(OwnedSurface::Digest{}.size() == CC_SHA256_DIGEST_LENGTH);

// The descriptor is constructed here from immutable scalars. No global
// lookup opt-in, plane dictionary, attachments or external backing store.
IOSurfaceRef createFrame() noexcept CF_RETURNS_RETAINED
{
    struct Property { CFStringRef key; int64_t value; };
    const Property required[] = {
        {kIOSurfaceWidth, OwnedSurface::width}, {kIOSurfaceHeight, OwnedSurface::height},
        {kIOSurfaceBytesPerRow, OwnedSurface::pitch}, {kIOSurfaceBytesPerElement, 4},
        {kIOSurfaceElementWidth, 1}, {kIOSurfaceElementHeight, 1},
        {kIOSurfacePixelFormat, bgra}, {kIOSurfaceOffset, 0},
        {kIOSurfaceCacheMode, kIOSurfaceMapDefaultCache},
        // Do not let the host round this up to its native VM page size.
        {kIOSurfaceAllocSize, OwnedSurface::allocationBytes},
    };
    CFMutableDictionaryRef properties = CFDictionaryCreateMutable(
        nullptr, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (!properties) return nullptr;
    for (const auto &item : required) {
        const auto n = CFNumberCreate(nullptr, kCFNumberSInt64Type, &item.value);
        if (!n) {
            CFRelease(properties);
            return nullptr;
        }
        CFDictionarySetValue(properties, item.key, n);
        CFRelease(n);
    }
    CFDictionarySetValue(properties, kIOSurfacePixelSizeCastingAllowed, kCFBooleanFalse);
    IOSurfaceRef surface = IOSurfaceCreate(properties);
    CFRelease(properties);
    return surface;
}
} // namespace

std::unique_ptr<OwnedSurface> OwnedSurface::create() noexcept
{
    std::unique_ptr<OwnedSurface> frame(new (std::nothrow) OwnedSurface);
    if (!frame) return {};
    frame->surface_ = createFrame();
    if (!frame->surface_) return {};
    IOSurfaceIncrementUseCount(frame->surface_);
    frame->address_ = IOSurfaceGetBaseAddress(frame->surface_);
    if (!frame->verifyLayout()) return {};
    return frame;
}

OwnedSurface::~OwnedSurface()
{
    if (surface_) {
        IOSurfaceDecrementUseCount(surface_);
        CFRelease(surface_);
    }
}

bool OwnedSurface::verifyLayout() const noexcept
{
    const auto start = reinterpret_cast<uintptr_t>(address_);
    return surface_ && start && !(start % page) && start <= UINTPTR_MAX - allocationBytes &&
           IOSurfaceIsInUse(surface_) && IOSurfaceGetBaseAddress(surface_) == address_ &&
           IOSurfaceGetAllocSize(surface_) == allocationBytes && IOSurfaceGetPlaneCount(surface_) == 0 &&
           IOSurfaceGetWidth(surface_) == width && IOSurfaceGetHeight(surface_) == height &&
           IOSurfaceGetBytesPerRow(surface_) == pitch && IOSurfaceGetBytesPerElement(surface_) == 4 &&
           IOSurfaceGetElementWidth(surface_) == 1 && IOSurfaceGetElementHeight(surface_) == 1 &&
           IOSurfaceGetPixelFormat(surface_) == bgra && !IOSurfaceAllowsPixelSizeCasting(surface_);
}

void *OwnedSurface::base() const noexcept
{
    return phase_.load(std::memory_order_acquire) == Phase::Waiting && verifyLayout() ? address_ : nullptr;
}

bool OwnedSurface::markRetired(const Completion &done) noexcept
{
    // The session owns the association between this frame and the actual
    // submission. It calls here only after a successful wait and unmap.
    if (!done.retired || !done.fence || !verifyLayout()) return false;
    Phase expected = Phase::Waiting;
    return phase_.compare_exchange_strong(expected, Phase::Ready, std::memory_order_release,
                                          std::memory_order_relaxed);
}

bool OwnedSurface::readbackPixelSHA256(Digest &out) const noexcept { return readback(out, false); }
bool OwnedSurface::readbackSHA256(Digest &out) const noexcept { return readback(out, true); }

bool OwnedSurface::readback(Digest &out, bool includePadding) const noexcept
{
    out.fill(0);
    Phase expected = Phase::Ready;
    if (!phase_.compare_exchange_strong(expected, Phase::Reading, std::memory_order_acquire,
                                          std::memory_order_relaxed)) return false;
    // Lock bounds CPU access. It is never used to infer GPU completion.
    uint32_t before = 0, after = 0;
    if (!verifyLayout() || IOSurfaceLock(surface_, kIOSurfaceLockReadOnly, &before) != KERN_SUCCESS) {
        phase_.store(Phase::Failed, std::memory_order_release);
        return false;
    }
    Digest result{};
    CC_SHA256_CTX hash{};
    bool ok = verifyLayout() && CC_SHA256_Init(&hash) == 1;
    const auto *pixels = static_cast<const uint8_t *>(address_);
    const CC_LONG row = includePadding ? pitch : pixelRowBytes;
    for (size_t y = 0; ok && y < height; ++y)
        ok = CC_SHA256_Update(&hash, pixels + y * pitch, row) == 1;
    if (ok) ok = CC_SHA256_Final(result.data(), &hash) == 1;
    const auto status = IOSurfaceUnlock(surface_, kIOSurfaceLockReadOnly, &after);
    ok = ok && status == KERN_SUCCESS && before == after;
    if (ok) out = result;
    phase_.store(ok ? Phase::Ready : Phase::Failed, std::memory_order_release);
    return ok;
}
} // namespace xmetal::driver
