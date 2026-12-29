// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "System/VideoTrace.hpp"
#import "xMetal.h"
#import "System/Compilation.h"
#import "System/SharedTexture.h"
#import "RecordedWork.hpp"
#import "PassDescriptors.hpp"
#import <QuartzCore/CAMetalLayer.h>
#include <cmath>
#include "System/DeviceCapabilities.hpp"
#include "System/Private420.h"
#include "System/TextureBlocks.hpp"
#include "System/TextureSlices.hpp"
#include "System/WorkingSet.hpp"
#include "System/HeapLedger.hpp"
#include "System/SharedEvents.hpp"
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
#import "xMetalIndirect.h"
#endif
#import <dispatch/dispatch.h>
#import <objc/runtime.h>
#include <algorithm>
#include <atomic>
#include <climits>
#include <cstring>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <map>
#include <mutex>
#include <os/lock.h>
#include <stdlib.h>
#include <vector>
#include <new>
#if __has_include(<ptrauth.h>)
#include <ptrauth.h>
#endif
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
#include "NativeImage.hpp"
#include "NativeTextureFormat.hpp"
#include "System/Drawable.hpp"
#endif
#if defined(XMETAL_DRIVER_BUNDLE)
#import "xMetalLibrary.h"
#import "xMetalIOSurface.h"
#import <os/log.h>
#import <os/signpost.h>
#include "System/Driver.hpp"
#include "System/DeviceContract.hpp"
#include "System/DeviceProfile.hpp"
#include "xMetalScanout.hpp"
#include <optional>
#endif

namespace {
using namespace xmetal::driver;
struct UnfairLockGuard {
    os_unfair_lock &lock;
    explicit UnfairLockGuard(os_unfair_lock &l) noexcept : lock(l) { os_unfair_lock_lock(&lock); }
    ~UnfairLockGuard() noexcept { os_unfair_lock_unlock(&lock); }
    UnfairLockGuard(const UnfairLockGuard &) = delete;
    UnfairLockGuard &operator=(const UnfairLockGuard &) = delete;
};
bool isCompositorProcess() noexcept
{
    static const bool compositor = [] {
        char path[512]{};
        uint32_t size = sizeof(path);
        if (!_NSGetExecutablePath(path, &size)) {
            const char *base = std::strrchr(path, '/');
            const char *name = base ? base + 1 : path;
            if (!std::strcmp(name, "backboardd") || !std::strcmp(name, "WindowServer")) return true;
        }
        const char *prog = getprogname();
        return prog && (!std::strcmp(prog, "backboardd") || !std::strcmp(prog, "WindowServer"));
    }();
    return compositor;
}
dispatch_queue_attr_t serialQueueAttr() noexcept
{
    return dispatch_queue_attr_make_with_qos_class(
        DISPATCH_QUEUE_SERIAL,
        isCompositorProcess() ? QOS_CLASS_USER_INTERACTIVE : QOS_CLASS_USER_INITIATED,
        0);
}
constexpr size_t maxCopies = sm8850gpu::blit::maxIBWords / sm8850gpu::blit::wordsPerCopy;
constexpr NSUInteger texelSize(MTLPixelFormat format)
{
    if (format == MTLPixelFormatA8Unorm || format == MTLPixelFormatR8Unorm ||
        format == MTLPixelFormatR8Snorm || format == MTLPixelFormatR8Unorm_sRGB) return 1;
    if (format == MTLPixelFormatR16Float || format == MTLPixelFormatR16Uint ||
        format == MTLPixelFormatR16Unorm || format == MTLPixelFormatB5G6R5Unorm ||
        format == MTLPixelFormatRG8Unorm || format == MTLPixelFormatRG8Unorm_sRGB ||
        format == MTLPixelFormatDepth16Unorm) return 2;
    if (format == MTLPixelFormatRGBA16Float || format == MTLPixelFormatRGBA16Unorm ||
        format == MTLPixelFormatRG32Float || format == MTLPixelFormatRG32Uint ||
        format == MTLPixelFormatDepth32Float_Stencil8) return 8;
    return format == MTLPixelFormatRGBA32Float || format == MTLPixelFormatRGBA32Uint ? 16 : 4;
}
constexpr bool narrowSample(MTLPixelFormat format)
{
    return format == MTLPixelFormatR8Unorm || format == MTLPixelFormatR8Snorm ||
           format == MTLPixelFormatA8Unorm || format == MTLPixelFormatRG8Unorm;
}
constexpr bool extendedColor(MTLPixelFormat format)
{
    return format == MTLPixelFormatRGB10A2Unorm || format == MTLPixelFormatBGR10A2Unorm ||
           format == MTLPixelFormatRG11B10Float ||
           format == MTLPixelFormatRG16Uint || format == MTLPixelFormatRG32Uint ||
           format == MTLPixelFormatR8Unorm_sRGB || format == MTLPixelFormatRG8Unorm_sRGB ||
           format == MTLPixelFormatRGBA8Unorm_sRGB || format == MTLPixelFormatBGRA8Unorm_sRGB ||
           format == MTLPixelFormatRGBA16Float || format == MTLPixelFormatR32Float ||
           format == MTLPixelFormatR16Float || format == MTLPixelFormatRG16Float || format == MTLPixelFormatRG32Float ||
           format == MTLPixelFormatR16Unorm || format == MTLPixelFormatRG16Unorm || format == MTLPixelFormatRGBA16Unorm;
}
constexpr MTLPixelFormat pairedColor(MTLPixelFormat format)
{
    switch (format) {
    case MTLPixelFormatA8Unorm: return MTLPixelFormatR8Unorm;
    case MTLPixelFormatR8Unorm: return MTLPixelFormatA8Unorm;
    case MTLPixelFormatR8Snorm: return MTLPixelFormatR8Unorm;
    case MTLPixelFormatR8Unorm_sRGB: return MTLPixelFormatR8Unorm;
    case MTLPixelFormatRG8Unorm: return MTLPixelFormatRG8Unorm_sRGB;
    case MTLPixelFormatRG8Unorm_sRGB: return MTLPixelFormatRG8Unorm;
    case MTLPixelFormatRGBA8Unorm: return MTLPixelFormatRGBA8Unorm_sRGB;
    case MTLPixelFormatBGRA8Unorm: return MTLPixelFormatBGRA8Unorm_sRGB;
    case MTLPixelFormatRGBA8Unorm_sRGB: return MTLPixelFormatRGBA8Unorm;
    case MTLPixelFormatBGRA8Unorm_sRGB: return MTLPixelFormatBGRA8Unorm;
    default: return MTLPixelFormatInvalid;
    }
}
constexpr bool sampledView(MTLTextureUsage usage, MTLPixelFormat format)
{
    return usage == (MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView) &&
           pairedColor(format) != MTLPixelFormatInvalid;
}
constexpr NSUInteger viewAlignment(MTLPixelFormat format)
{
    switch (format) {
        case MTLPixelFormatRGBA8Unorm:
        case MTLPixelFormatBGRA8Unorm:
        case MTLPixelFormatRGBA32Float: return texelSize(format);
        default: return 0;
    }
}

constexpr NSUInteger bufferAlignment(MTLPixelFormat format)
{
    if (!viewAlignment(format) && !extendedColor(format) && !narrowSample(format) &&
        format != MTLPixelFormatR16Uint) return 0;
    return std::max<NSUInteger>(4, texelSize(format));
}

NSUInteger requiredViewAlignment(MTLPixelFormat format)
{
    if (format == MTLPixelFormatR8Unorm_sRGB) return 4;
    const auto n = bufferAlignment(format);
    if (!n) [NSException raise:NSInvalidArgumentException
                         format:@"Unsupported xMetal buffer texture format %lu", (unsigned long)format];
    return n;
}

constexpr NSUInteger linearQueryTexelBytes(MTLPixelFormat format) noexcept
{
    switch (static_cast<NSUInteger>(format)) {
        case MTLPixelFormatA8Unorm:
        case MTLPixelFormatR8Unorm:
        case MTLPixelFormatR8Unorm_sRGB:
        case MTLPixelFormatR8Snorm:
        case MTLPixelFormatR8Uint:
        case MTLPixelFormatR8Sint:
            return 1;
        case MTLPixelFormatR16Unorm:
        case MTLPixelFormatR16Snorm:
        case MTLPixelFormatR16Uint:
        case MTLPixelFormatR16Sint:
        case MTLPixelFormatR16Float:
        case MTLPixelFormatRG8Unorm:
        case MTLPixelFormatRG8Unorm_sRGB:
        case MTLPixelFormatRG8Snorm:
        case MTLPixelFormatRG8Uint:
        case MTLPixelFormatRG8Sint:
        case MTLPixelFormatB5G6R5Unorm:
        case MTLPixelFormatA1BGR5Unorm:
        case MTLPixelFormatABGR4Unorm:
        case MTLPixelFormatBGR5A1Unorm:
            return 2;
        case MTLPixelFormatR32Uint:
        case MTLPixelFormatR32Sint:
        case MTLPixelFormatR32Float:
        case MTLPixelFormatRG16Unorm:
        case MTLPixelFormatRG16Snorm:
        case MTLPixelFormatRG16Uint:
        case MTLPixelFormatRG16Sint:
        case MTLPixelFormatRG16Float:
        case MTLPixelFormatRGBA8Unorm:
        case MTLPixelFormatRGBA8Unorm_sRGB:
        case MTLPixelFormatRGBA8Snorm:
        case MTLPixelFormatRGBA8Uint:
        case MTLPixelFormatRGBA8Sint:
        case MTLPixelFormatBGRA8Unorm:
        case MTLPixelFormatBGRA8Unorm_sRGB:
        case MTLPixelFormatRGB10A2Unorm:
        case MTLPixelFormatRGB10A2Uint:
        case MTLPixelFormatRG11B10Float:
        case MTLPixelFormatRGB9E5Float:
        case MTLPixelFormatBGR10A2Unorm:
        case MTLPixelFormatBGR10_XR:
        case MTLPixelFormatBGR10_XR_sRGB:
        case 500:
        case 501:
        case 502:
        case 505:
        case 508:
        case 540:
        case 543:
        case 550:
            return 4;
        case MTLPixelFormatRG32Uint:
        case MTLPixelFormatRG32Sint:
        case MTLPixelFormatRG32Float:
        case MTLPixelFormatRGBA16Unorm:
        case MTLPixelFormatRGBA16Snorm:
        case MTLPixelFormatRGBA16Uint:
        case MTLPixelFormatRGBA16Sint:
        case MTLPixelFormatRGBA16Float:
        case MTLPixelFormatBGRA10_XR:
        case MTLPixelFormatBGRA10_XR_sRGB:
            return 8;
        case MTLPixelFormatRGBA32Uint:
        case MTLPixelFormatRGBA32Sint:
        case MTLPixelFormatRGBA32Float:
            return 16;
        default:
            return 0;
    }
}

#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
// Coordinate conversion has no residency side effects. Validate the entire
// batch before writing, including the exclusive upper endpoints of a box.
enum class SparseConversion { Inward, Outward, Pixels };
void convertSparseRegions(const MTLRegion *src, MTLRegion *dst, MTLSize tile,
                          SparseConversion mode, NSUInteger count)
{
    if (!count) return;
    if (!src || !dst || !tile.width || !tile.height || !tile.depth ||
        count>(UINTPTR_MAX-uintptr_t(src))/sizeof(*src) ||
        count>(UINTPTR_MAX-uintptr_t(dst))/sizeof(*dst))
        [NSException raise:NSInvalidArgumentException format:@"Invalid sparse region array or tile size"];
    const bool pixels=mode==SparseConversion::Pixels;
    auto fits=[&](NSUInteger start,NSUInteger length,NSUInteger pitch) {
        const auto limit=pixels ? NSUIntegerMax/pitch : NSUIntegerMax;
        return start<=limit && length<=limit-start;
    };
    for (NSUInteger i=0;i<count;++i) {
        const auto &r=src[i];
        if (!fits(r.origin.x,r.size.width,tile.width) ||
            !fits(r.origin.y,r.size.height,tile.height) ||
            !fits(r.origin.z,r.size.depth,tile.depth))
            [NSException raise:NSInvalidArgumentException format:@"Sparse region coordinate overflow"];
    }
    auto axis=[&](NSUInteger &start,NSUInteger &length,NSUInteger pitch) {
        if (pixels) {
            start*=pitch;
            length*=pitch;
            return;
        }
        const auto end=start+length;
        const bool inward=mode==SparseConversion::Inward;
        const auto last=end/pitch+(!inward && end%pitch!=0);
        start=start/pitch+(inward && start%pitch!=0);
        // A region strictly inside a tile has no complete tile on that axis.
        length=last>start ? last-start : 0;
    };
    const bool backwards=uintptr_t(dst)>uintptr_t(src) &&
        uintptr_t(dst)-uintptr_t(src)<count*sizeof(*src);
    for (NSUInteger n=0;n<count;++n) {
        const auto i=backwards ? count-1-n : n;
        auto r=src[i];
        axis(r.origin.x,r.size.width,tile.width);
        axis(r.origin.y,r.size.height,tile.height);
        axis(r.origin.z,r.size.depth,tile.depth);
        dst[i]=r;
    }
}
#endif

#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_ICON_TRACE_TEST)
// Report the first nonidentity or sRGB mask request in each category. Only public
// format, root/view origin and read-only eligibility. At most 12 lines.
void traceLinearMask(MTLPixelFormat format, MTLTextureUsage usage,
                     MTLTextureSwizzleChannels sw, bool view)
{
    if (format != MTLPixelFormatR8Unorm && format != MTLPixelFormatA8Unorm &&
        format != MTLPixelFormatR8Unorm_sRGB) return;
    if (format != MTLPixelFormatR8Unorm_sRGB && sw.red == MTLTextureSwizzleRed &&
        sw.green == MTLTextureSwizzleGreen && sw.blue == MTLTextureSwizzleBlue &&
        sw.alpha == MTLTextureSwizzleAlpha) return;
    if (!icontrace::enabled()) return;
    const bool readOnly = usage == MTLTextureUsageShaderRead ||
                          usage == (MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView);
    const unsigned key = format == MTLPixelFormatA8Unorm ? 0 : format == MTLPixelFormatR8Unorm ? 1 : 2;
    const unsigned bit = 1u << (key * 4 + view * 2 + readOnly);
    static std::atomic<unsigned> seen{0};
    if (seen.load(std::memory_order_relaxed) & bit || seen.fetch_or(bit, std::memory_order_relaxed) & bit) return;
#if defined(XMETAL_ICON_TRACE_TEST)
    std::fprintf(stderr, "xMetal icon mask request fmt=%u view=%u readOnly=%u\n",
                 unsigned(format), unsigned(view), unsigned(readOnly));
#else
    os_log(OS_LOG_DEFAULT, "xMetal icon mask request fmt=%{public}u view=%{public}u readOnly=%{public}u",
           unsigned(format), unsigned(view), unsigned(readOnly));
#endif
}
#endif
constexpr bool isIdentitySwizzle(MTLTextureSwizzleChannels sw) noexcept
{
    return sw.red == MTLTextureSwizzleRed && sw.green == MTLTextureSwizzleGreen &&
           sw.blue == MTLTextureSwizzleBlue && sw.alpha == MTLTextureSwizzleAlpha;
}
constexpr bool validSwizzleChannels(MTLTextureSwizzleChannels sw) noexcept
{
    return unsigned(sw.red) <= MTLTextureSwizzleAlpha && unsigned(sw.green) <= MTLTextureSwizzleAlpha &&
           unsigned(sw.blue) <= MTLTextureSwizzleAlpha && unsigned(sw.alpha) <= MTLTextureSwizzleAlpha;
}
constexpr bool swizzleColorFormat(MTLPixelFormat format) noexcept
{
    return format == MTLPixelFormatRGBA8Unorm || format == MTLPixelFormatBGRA8Unorm ||
           format == MTLPixelFormatR8Unorm_sRGB || format == MTLPixelFormatRGBA32Float ||
           bool(xmetal::astcBlock(format)) || narrowSample(format) || extendedColor(format);
}
constexpr bool privateGeneralFormat(MTLPixelFormat format, bool writable) noexcept
{
    if (writable) {
        return format == MTLPixelFormatRGBA8Unorm || format == MTLPixelFormatBGRA8Unorm ||
               format == MTLPixelFormatRGBA16Float || format == MTLPixelFormatA8Unorm ||
               format == MTLPixelFormatR8Unorm || format == MTLPixelFormatR8Snorm ||
               format == MTLPixelFormatRG8Unorm ||
               format == MTLPixelFormatR16Float || format == MTLPixelFormatRG16Float ||
               format == MTLPixelFormatR16Unorm ||
               format == MTLPixelFormatR32Float || format == MTLPixelFormatBGRA8Unorm_sRGB;
    }
    return format == MTLPixelFormatRGBA8Unorm || format == MTLPixelFormatBGRA8Unorm ||
           format == MTLPixelFormatRGBA8Unorm_sRGB || format == MTLPixelFormatBGRA8Unorm_sRGB ||
           format == MTLPixelFormatR8Unorm_sRGB || format == MTLPixelFormatRG8Unorm_sRGB ||
           format == MTLPixelFormatA8Unorm || format == MTLPixelFormatR8Unorm ||
           format == MTLPixelFormatR8Snorm || format == MTLPixelFormatRG8Unorm ||
           format == MTLPixelFormatRG11B10Float ||
           format == MTLPixelFormatRGBA16Float || format == MTLPixelFormatR32Float ||
           format == MTLPixelFormatR16Float || format == MTLPixelFormatRG16Float ||
           format == MTLPixelFormatRG32Float || format == MTLPixelFormatR16Unorm ||
           format == MTLPixelFormatRG16Unorm || format == MTLPixelFormatRGBA16Unorm;
}
constexpr bool validResourceOptions(MTLResourceOptions options, MTLResourceOptions expectedStorage) noexcept
{
    constexpr MTLResourceOptions allowed =
        MTLResourceStorageModeMask | MTLResourceCPUCacheModeMask | MTLResourceHazardTrackingModeMask;
    const MTLResourceOptions storage = options & MTLResourceStorageModeMask;
    const MTLResourceOptions cache = options & MTLResourceCPUCacheModeMask;
    const MTLResourceOptions hazard = options & MTLResourceHazardTrackingModeMask;
    return !(options & ~allowed) &&
           storage == expectedStorage &&
           (cache == MTLResourceCPUCacheModeDefaultCache || cache == MTLResourceCPUCacheModeWriteCombined) &&
           (hazard == MTLResourceHazardTrackingModeDefault ||
            hazard == MTLResourceHazardTrackingModeTracked ||
            hazard == MTLResourceHazardTrackingModeUntracked);
}
bool callerIsRenderBox(const void *retAddr) noexcept
{
    if (!retAddr) return false;
    const void *addrPtr = retAddr;
#if defined(__PTRAUTH_INTRINSICS__)
    addrPtr = ptrauth_strip(addrPtr, ptrauth_key_return_address);
#endif
    const uint64_t addr = static_cast<uint64_t>(reinterpret_cast<uintptr_t>(addrPtr));
    constexpr uint64_t kValidBit = uint64_t(1) << 63;
    constexpr uint64_t kRenderBoxBit = uint64_t(1) << 62;
    constexpr uint64_t kAddrMask = ~(kValidBit | kRenderBoxBit);
    if ((addr & ~kAddrMask) == 0 && addr != 0) {
        constexpr size_t kSlots = 64;
        static std::atomic<uint64_t> cache[kSlots]{};
        const size_t primary = size_t(((addr >> 2) * UINT64_C(2654435761)) & (kSlots - 1));
        size_t emptySlot = kSlots;
        for (size_t probe = 0; probe < 4; ++probe) {
            const size_t idx = (primary + probe) & (kSlots - 1);
            const uint64_t entry = cache[idx].load(std::memory_order_relaxed);
            if ((entry & (kValidBit | kAddrMask)) == (kValidBit | addr)) {
                return (entry & kRenderBoxBit) != 0;
            }
            if (entry == 0 && emptySlot == kSlots) emptySlot = idx;
        }
        Dl_info info{};
        const bool isRB = dladdr(addrPtr, &info) != 0 && info.dli_fname &&
                          std::strstr(info.dli_fname, "RenderBox") != nullptr;
        const size_t storeIdx = emptySlot != kSlots ? emptySlot : primary;
        cache[storeIdx].store(kValidBit | (isRB ? kRenderBoxBit : 0ULL) | addr,
                              std::memory_order_relaxed);
        return isRB;
    }
    Dl_info info{};
    return dladdr(addrPtr, &info) != 0 && info.dli_fname &&
           std::strstr(info.dli_fname, "RenderBox") != nullptr;
}
bool supportsFamilyForCaller(MTLGPUFamily family, const void *retAddr) noexcept
{
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    switch (family) {
    case MTLGPUFamilyApple1:
    case MTLGPUFamilyApple2:
    case MTLGPUFamilyCommon1:
    case MTLGPUFamilyCommon2:
    case MTLGPUFamilyCommon3:
        return true;
    case MTLGPUFamilyApple3:
        return !callerIsRenderBox(retAddr);
    default:
        return false;
    }
#pragma clang diagnostic pop
}
bool supportsFeatureSetForCaller(NSUInteger set, const void *retAddr) noexcept
{
    // iOS_GPUFamily1_v1 (0) through iOS_GPUFamily5_v1 (16).
    static constexpr uint8_t kIosFamilies[17] = {
        1, 2,
        1, 2, 3,
        1, 2, 3,
        1, 2, 3, 4,
        1, 2, 3, 4, 5
    };
    if (set >= std::size(kIosFamilies)) return false;
    if (kIosFamilies[set] <= 2) return true;
    if (kIosFamilies[set] == 3) return !callerIsRenderBox(retAddr);
    return false;
}
bool validBufferSwizzle(MTLTextureSwizzleChannels sw, MTLPixelFormat format,
                        MTLTextureUsage usage, bool buffer2D)
{
    if (isIdentitySwizzle(sw)) return true;
    if (!buffer2D || !validSwizzleChannels(sw) || !swizzleColorFormat(format) ||
        !(usage & MTLTextureUsageShaderRead) ||
        (usage & MTLTextureUsageShaderWrite)) return false;
    return true;
}

struct LinearView {
    MTLTextureType type;
    MTLPixelFormat format;
    NSUInteger width, height, offset, pitch;
    MTLTextureUsage usage;
    BOOL optimized;
    MTLTextureSwizzleChannels swizzle;
};

struct PendingFill {
    size_t first, count;
    uint8_t value;
};
// A native operation closes the preceding contiguous run of blits. Saving
// indices keeps the recording valid across vector growth and deferred fills.
struct RecordedOperation {
    size_t copiesBefore;
    uint64_t encoder;
    __strong id<xMetalRecordedWork> work;
    __strong xMetalResolveWork resolve;
    __strong NSSet *metal4Residency;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    RecordedTransform *transform = nullptr; // Owned by the command's TransformStore.
#endif
};

void checkState(bool valid, NSString *message)
{
    if (!valid) [NSException raise:NSInternalInconsistencyException format:@"%@", message];
}

// Only the executing handler may use its own reentrant wait shortcut.
// Its block strongly owns the command and the command queue.
enum class Phase { Scheduled, Completed };
enum class PresentMode { Immediate, Absolute, MinimumDuration };
struct Presentation {
    __strong id<MTLDrawable> drawable;
    PresentMode mode;
    CFTimeInterval value;

    void forward() const
    {
        switch (mode) {
            case PresentMode::Immediate: [drawable present]; break;
            case PresentMode::Absolute: [drawable presentAtTime:value]; break;
            case PresentMode::MinimumDuration: [drawable presentAfterMinimumDuration:value]; break;
        }
    }
};
struct Handler {
    const void *queue;
    const void *command;
    Phase phase;
};
thread_local Handler active{};
struct HandlerScope {
    Handler saved;
    HandlerScope(xMetalCommandBuffer *command, Phase phase) : saved(active)
    {
        active = {(__bridge const void *)command.commandQueue, (__bridge const void *)command, phase};
    }
    ~HandlerScope() { active = saved; }
};

#if defined(XMETAL_DRIVER_BUNDLE)
uint64_t mixHash64(uint64_t h, uint64_t v) noexcept
{
    h ^= v + UINT64_C(0x9e3779b97f4a7c15) + (h << 6) + (h >> 2);
    return h;
}
uint64_t mixCStr64(uint64_t h, const char *s) noexcept
{
    if (!s) return mixHash64(h, 0);
    uint64_t acc = UINT64_C(0xcbf29ce484222325);
    for (const unsigned char *p = reinterpret_cast<const unsigned char *>(s); *p; ++p) {
        acc = (acc ^ *p) * UINT64_C(0x100000001b3);
    }
    return mixHash64(h, acc);
}
bool shouldLogNilKey(std::atomic<uint64_t> *slots, size_t count, uint64_t key) noexcept
{
    if (!key) key = 1;
    const size_t start = size_t(key ^ (key >> 32)) % count;
    for (size_t i = 0; i < count; ++i) {
        auto &slot = slots[(start + i) % count];
        uint64_t cur = slot.load(std::memory_order_relaxed);
        if (cur == key) return false;
        if (cur == 0 && slot.compare_exchange_strong(cur, key, std::memory_order_relaxed))
            return true;
        if (cur == key) return false;
    }
    return false;
}
void logBufferNil(const char *stage, NSUInteger length, MTLResourceOptions options, IOReturn status)
{
    static std::atomic<uint64_t> seen[32]{};
    uint64_t key = mixCStr64(0, stage);
    key = mixHash64(key, uint64_t(options));
    key = mixHash64(key, uint64_t(unsigned(status)));
    key = mixHash64(key, length == 0 ? 1u : 2u);
    if (shouldLogNilKey(seen, std::size(seen), key)) {
        os_log_error(OS_LOG_DEFAULT,
                     "xMetal buffer nil stage=%{public}s length=%{public}lu options=%{public}lx status=%{public}x",
                     stage ?: "-", (unsigned long)length, (unsigned long)options, unsigned(status));
    }
}
void logDeviceNil(const char *stage, NSUInteger arg0, NSUInteger arg1, IOReturn status)
{
    static std::atomic<uint64_t> seen[32]{};
    uint64_t key = mixCStr64(0, stage);
    key = mixHash64(key, uint64_t(unsigned(status)));
    key = mixHash64(key, arg0 == 0 ? 0u : 1u);
    if (shouldLogNilKey(seen, std::size(seen), key)) {
        os_log_error(OS_LOG_DEFAULT,
                     "xMetal factory nil stage=%{public}s arg0=%{public}lu arg1=%{public}lu status=%{public}x",
                     stage ?: "-", (unsigned long)arg0, (unsigned long)arg1, unsigned(status));
    }
}
void commandFailure(const char *stage, IOReturn status, size_t operations, size_t copies,
                    size_t index = 0, const char *work = "-")
{
    static std::atomic<uint64_t> seen[32]{};
    uint64_t key = mixCStr64(0, stage);
    key = mixHash64(key, uint64_t(unsigned(status)));
    key = mixCStr64(key, work);
    if (shouldLogNilKey(seen, std::size(seen), key)) {
        os_log_error(OS_LOG_DEFAULT, "xMetal command failed stage=%{public}s status=%{public}x ops=%{public}zu copies=%{public}zu index=%{public}zu work=%{public}s",
                     stage, unsigned(status), operations, copies, index, work);
    }
}
#else
inline void logBufferNil(const char *, NSUInteger, MTLResourceOptions, IOReturn) noexcept {}
inline void logDeviceNil(const char *, NSUInteger, NSUInteger, IOReturn) noexcept {}
#endif

NSError *commandError(IOReturn code)
{
    MTLCommandBufferError kind = MTLCommandBufferErrorInternal;
    if (code == kIOReturnNoMemory || code == kIOReturnNoSpace) kind = MTLCommandBufferErrorOutOfMemory;
    if (code == kIOReturnTimeout) kind = MTLCommandBufferErrorTimeout;
    if (code == kIOReturnNotPermitted) kind = MTLCommandBufferErrorNotPermitted;
    if (code == kIOReturnBadArgument || code == kIOReturnUnsupported) kind = MTLCommandBufferErrorInvalidResource;
    NSError *cause = [NSError errorWithDomain:NSMachErrorDomain code:code userInfo:nil];
    NSString *message = [NSString stringWithFormat:@"A840 command buffer failed (IOKit 0x%08x)", unsigned(code)];
    return [NSError errorWithDomain:MTLCommandBufferErrorDomain code:kind
                           userInfo:@{NSUnderlyingErrorKey: cause, NSLocalizedDescriptionKey: message}];
}

bool resourceAliases(id selfObj, Buffer *selfBacking, id<MTLResource> other)
{
    if (!other || !selfBacking) return false;
    if (other == selfObj) return true;
    Class cls = object_getClass((id)other);
    if (cls == xMetalBuffer.class) return [(xMetalBuffer *)other backing] == selfBacking;
    if (cls == xMetalTexture.class) return [(xMetalTexture *)other backing] == selfBacking;
    return false;
}

bool resourceAliasesAll(id selfObj, Buffer *selfBacking,
                        const id<MTLResource> *resources, NSUInteger count)
{
    if (!count) return true;
    if (!resources) return false;
    for (NSUInteger i = 0; i < count; ++i)
        if (!resourceAliases(selfObj, selfBacking, resources[i])) return false;
    return true;
}

bool resourceAliasesAny(id selfObj, Buffer *selfBacking,
                        const id<MTLResource> *resources, NSUInteger count)
{
    if (!count || !resources) return false;
    for (NSUInteger i = 0; i < count; ++i)
        if (resourceAliases(selfObj, selfBacking, resources[i])) return true;
    return false;
}
}

uint64_t xMetalNextTraceObjectID(void)
{
    static std::atomic<uint64_t> next{1};
    return next.fetch_add(1, std::memory_order_relaxed);
}

// Session::initialize accepts only the board's 0x44050a31. This immutable
// public metadata object makes no claim about a Metal family or profile.
API_AVAILABLE(macos(14.0), ios(17.0))
@interface xMetalArchitecture : MTLArchitecture
@end

@implementation xMetalArchitecture
- (NSString *)name { return @"Adreno 840"; }
- (id)copyWithZone:(NSZone *)zone { (void)zone; return self; }
@end

@interface xMetalDevice ()
#if !defined(XMETAL_DRIVER_BUNDLE)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
#endif
- (Session *)session;
@end

#if defined(XMETAL_DRIVER_BUNDLE) && TARGET_OS_IOS && !TARGET_OS_MACCATALYST
@interface xMetalBuffer () <MTLBuffer> @end
@interface xMetalCommandQueue () <MTLCommandQueue> @end
#endif

@interface xMetalBuffer ()
@property(atomic) int responsibleProcess;
@property(readonly) unsigned long long protectionOptions;
- (instancetype)initWithDevice:(xMetalDevice *)device buffer:(std::unique_ptr<Buffer>)buffer
                       options:(MTLResourceOptions)options;
- (instancetype)initWithDevice:(xMetalDevice *)device buffer:(std::unique_ptr<Buffer>)buffer
                       options:(MTLResourceOptions)options importedBytes:(void *)bytes linear:(BOOL)linear
                    graphOwner:(BOOL)graphOwner;
- (instancetype)initGraphAliasForDevice:(xMetalDevice *)device bytes:(void *)bytes length:(NSUInteger)length;
- (Buffer *)backing;
@end

@interface xMetalTexture ()
- (instancetype)initWithStorage:(xMetalBuffer *)storage linearView:(const LinearView &)view;
- (instancetype)initWithStorage:(xMetalBuffer *)storage descriptor:(MTLTextureDescriptor *)descriptor
                    bytesPerRow:(NSUInteger)bytesPerRow;
@property(nonatomic, readonly) NSUInteger bytesPerRow;
- (Buffer *)backing;
@end

#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
#include "xMetalImageTransfer.inc"

struct DepthStencilBufferTransfer {
    xmetal::a8xx::Rect area;
    uint64_t offset;
    uint32_t pitch;
    bool upload, stencil;
};

static bool depthStencilCopySpec(xMetalTexture *texture, bool stencil, xmetal::a8xx::ImageSpec &out)
{
    using namespace xmetal::a8xx;
    if (!texture || texture.pixelFormat != MTLPixelFormatDepth32Float_Stencil8 ||
        texture.storageMode != MTLStorageModePrivate || texture.sampleCount != 1 ||
        texture.width > 16384 || texture.height > 16384)
        return false;
    DepthStencilLayout ds{};
    if (!layoutDepthStencil(MTLStorageModePrivate, uint32_t(texture.width), uint32_t(texture.height), 1,
                            ds, texture.allowGPUOptimizedContents))
        return false;
    const auto &planeLayout = stencil ? ds.stencilLayout : ds.depthLayout;
    ImageSpec raw = stencil
        ? ImageSpec{Format::R8Unorm, Placement::Tiled, uint32_t(texture.width), uint32_t(texture.height),
                    Color, 1, 0, 0, 1, 0, 1}
        : ImageSpec{Format::Depth32Float, ds.depthSpec.placement, uint32_t(texture.width), uint32_t(texture.height),
                    Depth, 1, 0, 0, 1, 0, 1};
    ImageLayout rawLayout{};
    if (!layoutImage(raw, rawLayout) || rawLayout.tiled != planeLayout.tiled ||
        rawLayout.compressed != planeLayout.compressed ||
        rawLayout.rowBytes != planeLayout.rowBytes || rawLayout.layerBytes != planeLayout.layerBytes ||
        rawLayout.bytes != planeLayout.bytes || rawLayout.pixelOffset != planeLayout.pixelOffset ||
        rawLayout.metadataOffset != planeLayout.metadataOffset ||
        rawLayout.metadataBytes != planeLayout.metadataBytes ||
        rawLayout.metadataPitch != planeLayout.metadataPitch)
        return false;
    raw.offset = stencil ? ds.stencilOffset : 0;
    out = raw;
    return true;
}

@interface xMetalDepthStencilBufferTransfer : NSObject <xMetalRecordedWork>
- (instancetype)initWithTexture:(xMetalTexture *)texture buffer:(xMetalBuffer *)buffer
                         region:(DepthStencilBufferTransfer)region;
@end

@implementation xMetalDepthStencilBufferTransfer {
    xMetalTexture *_texture;
    xMetalBuffer *_buffer;
    DepthStencilBufferTransfer _region;
}
- (instancetype)initWithTexture:(xMetalTexture *)texture buffer:(xMetalBuffer *)buffer
                         region:(DepthStencilBufferTransfer)region
{
    if ((self = [super init])) {
        _texture = texture;
        _buffer = buffer;
        _region = region;
    }
    return self;
}
- (xMetalResolveWork)borrowResources:(BorrowedResources &)bindings
{
    const auto texture = bindings.bind(_texture);
    const auto buffer = bindings.bind(_buffer);
    const auto region = _region;
    return ^id<xMetalRecordedWork>(NSArray *objects) {
        return [[xMetalDepthStencilBufferTransfer alloc] initWithTexture:texture(objects) buffer:buffer(objects) region:region];
    };
}
- (IOReturn)appendToBatch:(Session::Batch &)batch
{
    using namespace xmetal::a8xx;
    ImageSpec texSpec{};
    if (!_texture.backing || !_buffer.backing || !depthStencilCopySpec(_texture, _region.stencil, texSpec))
        return kIOReturnUnsupported;
    const ImageRegion tex{texSpec, _region.area, false};
    const ImageRegion buf{{texSpec.format, Placement::Linear, _region.area.width, _region.area.height,
                           Sampled, 1, _region.pitch, _region.offset, 1, 0, 1},
                          {0, 0, _region.area.width, _region.area.height}, true};
    return _region.upload ? NativeDraw::copyRegion(batch, *_buffer.backing, *_texture.backing, buf, tex) :
                            NativeDraw::copyRegion(batch, *_texture.backing, *_buffer.backing, tex, buf);
}
@end

@interface xMetalDepthStencilTextureTransfer : NSObject <xMetalRecordedWork>
- (instancetype)initWithSource:(xMetalTexture *)src destination:(xMetalTexture *)dst region:(ImageTransfer)region;
@end

@implementation xMetalDepthStencilTextureTransfer {
    xMetalTexture *_src, *_dst;
    ImageTransfer _region;
}
- (instancetype)initWithSource:(xMetalTexture *)src destination:(xMetalTexture *)dst region:(ImageTransfer)region
{
    if ((self = [super init])) {
        _src = src;
        _dst = dst;
        _region = region;
    }
    return self;
}
- (xMetalResolveWork)borrowResources:(BorrowedResources &)bindings
{
    const auto src = bindings.bind(_src), dst = bindings.bind(_dst);
    const auto region = _region;
    return ^id<xMetalRecordedWork>(NSArray *objects) {
        return [[xMetalDepthStencilTextureTransfer alloc] initWithSource:src(objects) destination:dst(objects) region:region];
    };
}
- (IOReturn)appendToBatch:(Session::Batch &)batch
{
    using namespace xmetal::a8xx;
    if (!_src.backing || !_dst.backing) return kIOReturnBadArgument;
    const auto &r = _region;
    for (bool stencil : {false, true}) {
        ImageSpec srcSpec{}, dstSpec{};
        if (!depthStencilCopySpec(_src, stencil, srcSpec) || !depthStencilCopySpec(_dst, stencil, dstSpec))
            return kIOReturnUnsupported;
        if (auto err = NativeDraw::copyRegion(batch, *_src.backing, *_dst.backing,
                                              {srcSpec, r.area}, {dstSpec, {r.x, r.y, r.area.width, r.area.height}}))
            return err;
    }
    return kIOReturnSuccess;
}
@end
#include "System/AccelerationStorage.inc"
#include "System/FunctionTables.inc"
#endif
#include "System/Residency.inc"

// A reserved position does not retain an uncommitted command. A committed
// command behind an earlier reservation stays alive until the worker owns it.
@interface xMetalSlot : NSObject
@property(nonatomic, strong) xMetalCommandBuffer *ready;
@end
@implementation xMetalSlot
@end

#include "System/CommandDiagnostics.inc"

@interface xMetalCommandQueue ()
@property(nonatomic,strong) xMetalLogState *logState;
- (instancetype)initWithDevice:(xMetalDevice *)device capacity:(NSUInteger)count;
- (void)returnCapacity;
- (void)finishCommand;
- (void)reserve:(xMetalSlot *)slot;
- (BOOL)publish:(xMetalSlot *)slot buffer:(xMetalCommandBuffer *)buffer
      submitted:(dispatch_semaphore_t)submitted inlineGate:(dispatch_group_t *)gate;
- (void)abandon:(xMetalSlot *)slot;
- (void)resume:(xMetalCommandBuffer *)command after:(dispatch_group_t)gate;
@property(nonatomic, readonly) dispatch_queue_t schedulingCallbacks;
@property(nonatomic, readonly) dispatch_queue_t completionCallbacks;
- (BOOL)hasPendingScheduled;
- (void)beginScheduledCallback;
- (void)endScheduledCallback;
- (BOOL)hasPendingCompleted;
- (void)beginCompletedCallback;
- (void)endCompletedCallback;
- (void)waitAcrossCallbacks:(dispatch_group_t)target;
@end

@interface xMetalCommandBuffer ()
@property(nonatomic,strong) xMetalLogState *logState;
@property(nonatomic) MTLCommandBufferErrorOption requestedOptions;
- (instancetype)initWithQueue:(xMetalCommandQueue *)queue retaining:(BOOL)retaining
                    requested:(uint64_t)requested admitted:(uint64_t)admitted;
- (void)recordSource:(xMetalBuffer *)src at:(NSUInteger)sourceOffset destination:(xMetalBuffer *)dst
                  at:(NSUInteger)destinationOffset length:(NSUInteger)length;
- (void)recordFill:(xMetalBuffer *)dst range:(NSRange)range value:(uint8_t)value;
- (void)recordTexture:(xMetalTexture *)texture slice:(NSUInteger)slice level:(NSUInteger)level
               origin:(MTLOrigin)origin size:(MTLSize)size buffer:(xMetalBuffer *)buffer
               offset:(NSUInteger)offset stride:(NSUInteger)stride imageBytes:(NSUInteger)imageBytes
               upload:(BOOL)upload options:(MTLBlitOption)options;
- (void)recordImage:(xMetalTexture *)src slice:(NSUInteger)ss level:(NSUInteger)sl
             origin:(MTLOrigin)so size:(MTLSize)size
               into:(xMetalTexture *)dst slice:(NSUInteger)ds level:(NSUInteger)dl
             origin:(MTLOrigin)target whole:(BOOL)whole valid:(BOOL)valid;
- (void)recordMipmaps:(xMetalTexture *)texture;
- (void)endBlit;
- (dispatch_group_t)publishFencesAfter:(dispatch_group_t)prior;
- (void)requireEvent:(const std::shared_ptr<SharedEvents> &)wait;
- (BOOL)hasEvents;
- (BOOL)needsSegmentGate;
- (BOOL)waitsForQueue;
- (void)executeBatch:(dispatch_group_t)issued;
- (void)executeSegment:(IOReturn)result;
- (void)captureResidency:(NSSet *)queue;
- (void)setMetal4ArgumentResidency:(NSSet *)residents;
- (BOOL)commitToQueue:(dispatch_semaphore_t)submitted;
- (void)submitted:(uint64_t)fence result:(IOReturn)result;
@end

@interface xMetalBlitCommandEncoder ()
- (instancetype)initWithBuffer:(xMetalCommandBuffer *)buffer;
@end

#include "System/QueueEvent.inc"

@implementation xMetalSharedEvent (QueueWait)
// The public notification forwards self to the client. An internal wait
// needs only the value, and must not retain an unretained wrapper forever.
- (id<MTLSharedEvent>)eventForQueueWait { return _backing; }
@end

@implementation xMetalSharedEvent (SPIAdoption)
- (id)IOSurfaceSharedEvent { return nil; }
- (BOOL)supportsRollback { return NO; }
@end

@implementation xMetalQueueEvent (SPIAdoption)
- (BOOL)enableBarrier { return NO; }
- (void)setEnableBarrier:(BOOL)v { (void)v; }
- (BOOL)supportsRollback { return NO; }
@end

@protocol xMetalBufferDescriptorAccess
- (NSUInteger)length;
- (MTLResourceOptions)resourceOptions;
- (BOOL)noCopy;
- (void *)contents;
- (id)addressRanges;
@end

@implementation xMetalEventWaiters
- (void)dealloc
{
    for (const auto &weak : pending) {
        if (auto state = weak.lock()) dispatch_async(SharedEvents::queue(), ^{
            state->finish(kIOReturnBadArgument);
        });
    }
}
@end

#include "System/Counters.inc"

@implementation xMetalDevice {
#if defined(XMETAL_DRIVER_BUNDLE)
    // Member destruction is reversed. Close the connection before dropping
    // our final reference to the accelerator.
    std::optional<SystemAccelerator> _accelerator;
    std::atomic<bool> _xAssertions;
    id _archiveTarget;
    MTLTargetDeviceArch _archiveInfo;
#endif
    std::shared_ptr<Session> _session;
    std::shared_ptr<HeapLedger> _heapLedger;
    BOOL _xMetalDpuUbwcDisabled;
}
- (id<MTLEvent>)newEvent
{
    if (!_session) {
        logDeviceNil("event-no-session", 0, 0, kIOReturnNotOpen);
        return nil;
    }
    auto ev = [[xMetalQueueEvent alloc] initWithDevice:(id)self];
    if (!ev) logDeviceNil("event-init", 0, 0, kIOReturnNoMemory);
    return ev;
}
- (id<MTLSharedEvent>)newSharedEvent
{
    Class cls=objc_lookUpClass("_MTLSharedEvent");
    if (!_session || ![cls conformsToProtocol:@protocol(MTLSharedEvent)] ||
        ![cls instancesRespondToSelector:@selector(initWithOptions:)]) {
        logDeviceNil("shared-event-unsupported", _session != nullptr, cls != Nil, kIOReturnUnsupported);
        return nil;
    }
    id<MTLSharedEvent> backing=(id)[(id<xMetalSharedEventInit>)[cls alloc] initWithOptions:0];
    auto ev = [[xMetalSharedEvent alloc] initWithDevice:(id)self backing:backing];
    if (!ev) logDeviceNil("shared-event-init", backing != nil, 0, kIOReturnNoMemory);
    return ev;
}
- (id<MTLSharedEvent>)newSharedEventWithHandle:(MTLSharedEventHandle *)handle
{
    Class cls=objc_lookUpClass("_MTLSharedEvent");
    if (!_session || ![handle isKindOfClass:MTLSharedEventHandle.class] ||
        ![cls conformsToProtocol:@protocol(MTLSharedEvent)] ||
        ![cls instancesRespondToSelector:@selector(initWithSharedEventHandle:)]) {
        logDeviceNil("shared-event-handle-args", handle != nil, cls != Nil, kIOReturnBadArgument);
        return nil;
    }
    id<MTLSharedEvent> backing=(id)[(id<xMetalSharedEventInit>)[cls alloc] initWithSharedEventHandle:handle];
    auto ev = [[xMetalSharedEvent alloc] initWithDevice:(id)self backing:backing];
    if (!ev) logDeviceNil("shared-event-handle-init", backing != nil, 0, kIOReturnNoMemory);
    return ev;
}
- (id<MTLResidencySet>)newResidencySetWithDescriptor:(MTLResidencySetDescriptor *)descriptor error:(NSError **)error
{
    if (error) *error = nil;
    MTLResidencySetDescriptor *d = [descriptor isKindOfClass:MTLResidencySetDescriptor.class] ? [descriptor copy] : nil;
    if (!d || [d initialCapacity] > self.maxBufferLength / sizeof(id)) {
        logDeviceNil("residency-set-args", d ? [d initialCapacity] : 0, self.maxBufferLength, kIOReturnBadArgument);
        if (error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:EINVAL userInfo:nil];
        return nil;
    }
    auto set = [[xMetalResidencySet alloc] initWithDevice:self descriptor:d];
    if (!set) logDeviceNil("residency-set-init", [d initialCapacity], 0, kIOReturnNoMemory);
    return set;
}

#if defined(XMETAL_DRIVER_BUNDLE)
- (instancetype)initWithAcceleratorPort:(mach_port_t)port
{
    // The Metal base tears down its dispatch queues even on initialization
    // failure. Never release an allocated, uninitialized _MTLDevice.
    if (!(self = [super init])) return nil;
    _xAssertions.store(false);
    SystemAccelerator accelerator;
    if (object_getClass(self) != xMetalDevice.class) return nil;
    if (auto e = accelerator.bind(port)) {
        NSLog(@"xMetal accelerator identity failed %#x", e);
        return nil;
    }
    std::shared_ptr<Session> session;
    IOReturn result = openAccelerator(accelerator, session);
    if (!result && session) result = accelerator.verify(session->registryID());
    if (result || !session) {
        NSLog(@"xMetal accelerator open failed %#x", result);
        return nil;
    }
    _xMetalDpuUbwcDisabled = SystemRegistry::dpuUbwcDisabled(accelerator.port());
    _accelerator.emplace(std::move(accelerator));
    _session = std::move(session);
    _archiveTarget = profile::target();
    _archiveInfo = {0, 1, "xMetalAdreno840"};
    if (!_archiveTarget || !profile::limits(self, _MTLDevice.class, self.maxBufferLength,
                                           sm8850gpu::compute::limits(_session->info()))) {
        NSLog(@"xMetal unsupported device profile layout");
        return nil;
    }
    static dispatch_once_t once;
    static bool valid;
    dispatch_once(&once, ^{
        Protocol *spi = objc_getProtocol("MTLDeviceSPI");
        Class cls = xMetalDevice.class;
        if (!spi || !protocol_conformsToProtocol(spi, @protocol(MTLDevice)) ||
            !contract::covers(cls, @protocol(MTLDevice)) || !contract::covers(cls, spi) ||
            !contract::covers(xMetalLibrary.class, @protocol(MTLLibrary)) ||
            !contract::covers(xMetalFunction.class, @protocol(MTLFunction)) ||
            !contract::covers(xMetalTexture.class, @protocol(MTLTexture))) return;
        auto declare = [](Class local, Protocol *p) {
            if (!class_conformsToProtocol(local, p)) class_addProtocol(local, p);
            return contract::complete(local, p);
        };
        valid = declare(xMetalLibrary.class, @protocol(MTLLibrary)) &&
                declare(xMetalFunction.class, @protocol(MTLFunction)) &&
                declare(xMetalTexture.class, @protocol(MTLTexture)) &&
                declare(cls, spi) && contract::complete(cls, @protocol(MTLDevice));
        if (valid) @autoreleasepool {
            auto trySPI = [](const char *className, const char *protoName) {
                Class target = objc_lookUpClass(className);
                Protocol *p = objc_getProtocol(protoName);
                if (!target || !p) return;
                if (contract::covers(target, p)) {
                    if (!class_conformsToProtocol(target, p)) class_addProtocol(target, p);
                } else {
                    NSLog(@"xMetal SPI protocol %s not fully covered by %s (skipping adoption)", protoName, className);
                }
            };
            trySPI("xMetalBuffer", "MTLBufferSPI");
            trySPI("xMetalTexture", "MTLTextureSPI");
            trySPI("xMetalHeap", "MTLHeapSPI");
            trySPI("xMetalIndirectCommandBuffer", "MTLIndirectCommandBufferSPI");
            trySPI("xMetalCommandQueue", "MTLCommandQueueSPI");
            trySPI("xMetalCommandBuffer", "MTLCommandBufferSPI");
            trySPI("xMetalBlitCommandEncoder", "MTLBlitCommandEncoderSPI");
            trySPI("xMetalComputeCommandEncoder", "MTLComputeCommandEncoderSPI");
            trySPI("xMetalRenderCommandEncoder", "MTLRenderCommandEncoderSPI");
            trySPI("xMetalParallelRenderCommandEncoder", "MTLParallelRenderCommandEncoderSPI");
            trySPI("xMetalAccelerationStructureCommandEncoder", "MTLAccelerationStructureCommandEncoderSPI");
            trySPI("xMetalResourceStateCommandEncoder", "MTLResourceStateCommandEncoderSPI");
            trySPI("xMetalComputePipelineState", "MTLComputePipelineStateSPI");
            trySPI("xMetalRenderPipelineState", "MTLRenderPipelineStateSPI");
            trySPI("xMetalSamplerState", "MTLSamplerStateSPI");
            trySPI("xMetalDepthStencilState", "MTLDepthStencilStateSPI");
            trySPI("xMetalIOCommandQueue", "MTLIOCommandQueueSPI");
            trySPI("xMetalIOCommandBuffer", "MTLIOCommandBufferSPI");
            trySPI("xMetalLibrary", "MTLLibrarySPI");
            trySPI("xMetalFunction", "MTLFunctionSPI");
        }
    });
    if (!valid) {
        NSLog(@"xMetal incompatible Metal device contract");
        return nil;
    }
    xMetalSharingDevice(self.registryID,self);
    (void)_session->setPriority(isCompositorProcess() ? 0u : 2u, isCompositorProcess() ? 0u : 3u);
    xmetal::applyProcessWorkarounds();
    NSLog(@"xMetal A840 accelerator %#llx initialized", (unsigned long long)self.registryID);
    xmetal::startNativeScanoutIfEnabled((id<MTLDevice>)self, _accelerator->port());
    return self;
}

- (mach_port_t)acceleratorPort
{
    return _accelerator ? _accelerator->port() : MACH_PORT_NULL;
}
#else
+ (instancetype)openWithError:(NSError **)error
{
    std::shared_ptr<Session> session;
    if (auto result = xmetal::driver::openDevice(session)) {
        if (error) *error = [NSError errorWithDomain:NSMachErrorDomain code:result
            userInfo:@{NSLocalizedDescriptionKey: @"Could not open the xMetal graphics service"}];
        return nil;
    }
    return [[self alloc] initWithSession:std::move(session)];
}

- (instancetype)initWithSession:(std::shared_ptr<Session>)session
{
    if (!session) return nil;
    if ((self = [super init])) {
        _session = std::move(session);
        xMetalSharingDevice(self.registryID,self);
    }
    return self;
}
#endif

#include "System/DeviceQueries.inc"

- (BOOL)xMetalDpuUbwcDisabled { return _xMetalDpuUbwcDisabled; }
- (Session *)session { return _session.get(); }
- (NSUInteger)maxBufferLength { return _session ? _session->maxBufferLength() : 0; }
- (uint32_t)chipID { return _session ? _session->info().chip_id : 0; }
- (NSString *)name { return [NSString stringWithFormat:@"xMetal Adreno 840 (0x%08x)", self.chipID]; }
- (uint64_t)registryID { return _session ? _session->registryID() : 0; }
- (std::shared_ptr<HeapLedger>)heapLedger
{
    auto ledger = std::atomic_load(&_heapLedger);
    if (!ledger) {
        std::shared_ptr<HeapLedger> fresh;
        try { fresh = std::make_shared<HeapLedger>(); }
        catch (const std::bad_alloc &) { return {}; }
        if (std::atomic_compare_exchange_strong(&_heapLedger, &ledger, fresh)) ledger = std::move(fresh);
    }
    return ledger;
}
- (NSUInteger)currentAllocatedSize
{
    if (!_session) return 0;
    auto ledger = std::atomic_load(&_heapLedger);
    const auto reserved = ledger ? ledger->unmapped.load(std::memory_order_relaxed) : 0;
    return _session->allocatedSize() + reserved;
}
- (uint64_t)recommendedMaxWorkingSetSize
{
    if (!_session) return 0;
    const auto sample = workingSet::sample();
    return workingSet::estimate(sample, _session->allocatedSize(), _session->info().va_size,
                                NSProcessInfo.processInfo.physicalMemory, sm8850gpu::blit::pageBytes);
}
- (MTLArchitecture *)architecture { return [xMetalArchitecture new]; }
// Owned BOs use system DRAM and coherent CPU/GPU mappings. Single-sample
// textures can be read or written, but never bound as one read_write image.
- (BOOL)hasUnifiedMemory { return YES; }
// GMEM is tile storage, never a separate addressable VRAM heap.
- (NSUInteger)sharedMemorySize { return NSProcessInfo.processInfo.physicalMemory; }
- (NSUInteger)dedicatedMemorySize { return 0; }
- (BOOL)supportPriorityBand { return YES; }
- (BOOL)supportsSampleCount:(NSUInteger)count { return capabilities::sampleCount(count); }
- (BOOL)supportsTextureSampleCount:(NSUInteger)count { return capabilities::sampleCount(count); }
- (BOOL)supportsVertexAmplificationCount:(NSUInteger)count
{
    return capabilities::vertexAmplificationCount(count);
}
// Do not inherit hardware claims from an unrelated family profile. A public
// query describes what this compiler, allocator and command encoder can do.
- (void)getDefaultSamplePositions:(MTLSamplePosition *)positions count:(NSUInteger)count
{
    if (!positions || !capabilities::sampleCount(count))
        [NSException raise:NSInvalidArgumentException format:@"Unsupported sample count or destination"];
    static constexpr MTLSamplePosition pattern[] = {
        {0.5f,0.5f}, {0.75f,0.75f}, {0.25f,0.25f},
        {0.375f,0.125f}, {0.875f,0.375f}, {0.125f,0.625f}, {0.625f,0.875f}
    };
    std::copy_n(pattern + count - 1, count, positions);
}
- (BOOL)areBarycentricCoordsSupported { return self.supportsShaderBarycentricCoordinates; }
- (BOOL)supportsBCTextureCompression { return NO; }
- (BOOL)supportsRasterizationRateMapWithLayerCount:(NSUInteger)count { (void)count; return NO; }
- (NSUInteger)maxArgumentBufferSamplerCount { return [self respondsToSelector:@selector(newSamplerStateWithDescriptor:)] ? capabilities::argumentBufferSamplerCount : 0; }
- (BOOL)areProgrammableSamplePositionsSupported { return NO; }
- (BOOL)areRasterOrderGroupsSupported { return NO; }
// This SDK capability requires all six 32-bit integer MSAA allocations
// and all three float resolve formats. Ordinary 2x/4x MSAA is independent.
- (BOOL)supports32BitMSAA { return NO; }
- (BOOL)supports32BitFloatFiltering { return YES; }
- (BOOL)supportsQueryTextureLOD { return YES; }
- (BOOL)supportsPullModelInterpolation { return NO; }
- (BOOL)supportsShaderBarycentricCoordinates { return NO; }
- (BOOL)supportsPlacementSparse { return NO; }
- (BOOL)supportsDynamicLibraries { return NO; }
- (BOOL)supportsRenderDynamicLibraries { return NO; }
- (BOOL)supportsFunctionPointers { return NO; }
- (BOOL)supportsFunctionPointersFromRender { return NO; }
- (BOOL)supportsRaytracing { return NO; }
- (BOOL)supportsRaytracingFromRender { return NO; }
- (BOOL)supportsPrimitiveMotionBlur { return NO; }
- (NSArray<id<MTLCounterSet>> *)counterSets
{
    static NSArray *sets;
    static dispatch_once_t once;
    dispatch_once(&once,^{ sets=@[[xMetalCounterSet new]]; });
    return sets;
}
- (BOOL)supportsCounterSampling:(MTLCounterSamplingPoint)point
{
    return point==MTLCounterSamplingPointAtBlitBoundary || point==MTLCounterSamplingPointAtDispatchBoundary ||
           point==MTLCounterSamplingPointAtDrawBoundary || point==MTLCounterSamplingPointAtTileDispatchBoundary;
}
- (NSUInteger)maximumConcurrentCompilationTaskCount
{
    return xMetalCompilationQueue().maxConcurrentOperationCount;
}
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
- (NSUInteger)sparseTileSizeInBytes { return [self sparseTileSizeInBytesForSparsePageSize:MTLSparsePageSize64]; }
- (void)convertSparsePixelRegions:(const MTLRegion *)pixels toTileRegions:(MTLRegion *)tiles
                     withTileSize:(MTLSize)tile alignmentMode:(MTLSparseTextureRegionAlignmentMode)mode
                       numRegions:(NSUInteger)count
{
    if (mode!=MTLSparseTextureRegionAlignmentModeInward && mode!=MTLSparseTextureRegionAlignmentModeOutward)
        [NSException raise:NSInvalidArgumentException format:@"Invalid sparse region alignment"];
    convertSparseRegions(pixels,tiles,tile,mode==MTLSparseTextureRegionAlignmentModeInward ?
                         SparseConversion::Inward : SparseConversion::Outward,count);
}
- (void)convertSparseTileRegions:(const MTLRegion *)tiles toPixelRegions:(MTLRegion *)pixels
                    withTileSize:(MTLSize)tile numRegions:(NSUInteger)count
{
    convertSparseRegions(tiles,pixels,tile,SparseConversion::Pixels,count);
}
- (NSUInteger)sparseTileSizeInBytesForSparsePageSize:(MTLSparsePageSize)page
{
    switch (page) {
        case MTLSparsePageSize16: return 16384;
        case MTLSparsePageSize64: return 65536;
        case MTLSparsePageSize256: return 262144;
        default: return 0;
    }
}
- (MTLSize)sparseTileSizeWithTextureType:(MTLTextureType)type pixelFormat:(MTLPixelFormat)format
                             sampleCount:(NSUInteger)samples
{
    return [self sparseTileSizeWithTextureType:type pixelFormat:format sampleCount:samples
                                sparsePageSize:MTLSparsePageSize64];
}
- (MTLSize)sparseTileSizeWithTextureType:(MTLTextureType)type pixelFormat:(MTLPixelFormat)format
                             sampleCount:(NSUInteger)samples sparsePageSize:(MTLSparsePageSize)page
{
    using namespace xmetal::a8xx;
    const auto bytes = [self sparseTileSizeInBytesForSparsePageSize:page];
    // Software sparse volumes map one z plane of tiles at a time.
    if ((type!=MTLTextureType2D && type!=MTLTextureType2DArray && type!=MTLTextureType3D &&
         !cubeTextureType(type)) || samples!=1 || !bytes) return MTLSizeMake(0,0,0);
    const auto f=format==MTLPixelFormatRGBA32Float ? Format::RGBA32Float : colorImageFormat(format);
    if (cubeTextureType(type) && !cubeSampleFormat(f)) return MTLSizeMake(0,0,0);
    TileShape shape{};
    if (!sparseShape(f,uint32_t(bytes),shape)) return MTLSizeMake(0,0,0);
    return MTLSizeMake(shape.width,shape.height,1);
}
#endif
- (NSUInteger)minimumTextureBufferAlignmentForPixelFormat:(MTLPixelFormat)format
{
    return requiredViewAlignment(format);
}
- (NSUInteger)minimumLinearTextureAlignmentForPixelFormat:(MTLPixelFormat)format
{
    if (format == MTLPixelFormatRGBA16Float) return 64;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    if (xmetal::astcBlock(format)) return 256;
    const NSUInteger bpp = linearQueryTexelBytes(format);
    if (!bpp) (void)requiredViewAlignment(format);
    return std::max<NSUInteger>(64, (bpp ? bpp : texelSize(format)) * 16);
#else
    if (extendedColor(format)) return texelSize(format);
    if (bufferAlignment(format) || format == MTLPixelFormatR8Unorm_sRGB) return requiredViewAlignment(format);
    if (const NSUInteger bpp = linearQueryTexelBytes(format)) return std::max<NSUInteger>(4, bpp);
    return requiredViewAlignment(format);
#endif
}
// The public tiers require both signed and unsigned R32 read_write textures.
- (MTLReadWriteTextureTier)readWriteTextureSupport { return MTLReadWriteTextureTierNone; }
- (BOOL)supportsFamily:(MTLGPUFamily)family
{
    return supportsFamilyForCaller(family, __builtin_return_address(0));
}
- (BOOL)supportsFeatureSet:(NSUInteger)set
{
    return supportsFeatureSetForCaller(set, __builtin_return_address(0));
}

- (xMetalBuffer *)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options
{
    const bool shared = validResourceOptions(options, MTLResourceStorageModeShared);
    const bool gpuPrivate = validResourceOptions(options, MTLResourceStorageModePrivate);
    if (!shared && !gpuPrivate) {
        logBufferNil("options", length, options, kIOReturnBadArgument);
        return nil;
    }
    std::unique_ptr<Buffer> storage;
    const IOReturn status = gpuPrivate ? _session->newPrivateBuffer(length, storage)
                                       : _session->newBuffer(length, storage);
    if (status) {
        logBufferNil(gpuPrivate ? "private-alloc" : "shared-alloc", length, options, status);
        return nil;
    }
    auto *result = [[xMetalBuffer alloc] initWithDevice:self buffer:std::move(storage) options:options
                                         importedBytes:nullptr linear:NO graphOwner:shared];
    if (!result) logBufferNil("objc-init", length, options, kIOReturnNoMemory);
    return result;
}

- (xMetalBuffer *)newBufferWithBytes:(const void *)bytes length:(NSUInteger)length
                         options:(MTLResourceOptions)options
{
    if (!bytes || (options & MTLResourceStorageModeMask)!=MTLResourceStorageModeShared) {
        logBufferNil(!bytes ? "bytes-null" : "bytes-storage", length, options, kIOReturnBadArgument);
        return nil;
    }
    if (!validResourceOptions(options, MTLResourceStorageModeShared)) {
        logBufferNil("options", length, options, kIOReturnBadArgument);
        return nil;
    }
    std::unique_ptr<Buffer> storage;
    const IOReturn status = _session->newBufferWithBytes(bytes, length, storage);
    if (status) {
        logBufferNil("shared-alloc", length, options, status);
        return nil;
    }
    auto *result = [[xMetalBuffer alloc] initWithDevice:self buffer:std::move(storage) options:options
                                         importedBytes:nullptr linear:NO graphOwner:YES];
    if (!result) logBufferNil("objc-init", length, options, kIOReturnNoMemory);
    return result;
}

- (id<MTLBuffer>)newBufferWithDescriptor:(id)desc
{
    if (!desc || ![desc respondsToSelector:@selector(length)] ||
        ![desc respondsToSelector:@selector(resourceOptions)])
        return nil;
    if ([desc respondsToSelector:@selector(noCopy)] && [(id<xMetalBufferDescriptorAccess>)desc noCopy])
        return nil;
    if ([desc respondsToSelector:@selector(contents)] && [(id<xMetalBufferDescriptorAccess>)desc contents])
        return nil;
    if ([desc respondsToSelector:@selector(addressRanges)] && [(id<xMetalBufferDescriptorAccess>)desc addressRanges])
        return nil;
    return (id<MTLBuffer>)[self newBufferWithLength:[(id<xMetalBufferDescriptorAccess>)desc length]
                                            options:[(id<xMetalBufferDescriptorAccess>)desc resourceOptions]];
}

- (id)newResourceGroupFromResources:(const id<MTLResource> *)resources count:(NSUInteger)count
{
    (void)resources;
    (void)count;
    return nil;
}

// The heap size query and both allocation paths consume this same FDL
// layout. The caller owns a private snapshot of the texture descriptor.
static const char *measureImage(xMetalDevice *device, MTLTextureDescriptor *d, NSUInteger *length, NSUInteger *row,
                                bool allowUncompressedTarget = false)
{
    if (!d || !length || !row) return "arguments";
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    DrawableFlags flags;
    if (auto reason=flags.error(d)) return reason;
    if (d.pixelFormat==video420::combinedFormat) {
        // Real Apple Metal rejects non-IOSurface YCBCR8_420_2P (500) textures;
        // CoreRE VideoLightSpillGenerator::WarmUp gracefully skips nil, whereas
        // returning a texture triggers MPSImageUnaryKernel.mm:354 abort.
        return "private-420";
    }
    if (const auto block=xmetal::astcBlock(d.pixelFormat)) {
        if (d.textureType != MTLTextureType2D || d.depth != 1 || d.arrayLength != 1 ||
            d.sampleCount != 1 || d.mipmapLevelCount != 1) return "astc-shape";
        if (!d.width || d.width > 16384 || !d.height || d.height > 16384) return "dimensions";
        const bool privateBlocks = d.storageMode == MTLStorageModePrivate;
        if ((!privateBlocks && d.storageMode != MTLStorageModeShared) ||
            !validResourceOptions(d.resourceOptions, privateBlocks ? MTLResourceStorageModePrivate : MTLResourceStorageModeShared) ||
            d.usage != MTLTextureUsageShaderRead || d.compressionType != MTLTextureCompressionTypeLossless ||
            flags.drawable || flags.framebufferOnly) return "astc-options";
        if (@available(macOS 26.0, iOS 26.0, *)) {
            if (d.placementSparsePageSize) return "placement-sparse";
        }
        using namespace xmetal::a8xx;
        const uint32_t pitch=(block.rowBytes(uint32_t(d.width))+255u)&~255u;
        ImageSpec spec{static_cast<Format>(d.pixelFormat), Placement::Linear,
                       uint32_t(d.width), uint32_t(d.height), Sampled, 1, pitch};
        spec.swizzle=sampledSwizzle(d.swizzle);
        ImageLayout layout{};
        if (!layoutImage(spec,layout) || layout.pixelOffset || layout.rowBytes != pitch ||
            !layout.alignment || sm8850gpu::blit::pageBytes % layout.alignment) return "fdl";
        if (layout.bytes > device.maxBufferLength || layout.bytes > UINT32_MAX) return "allocation-size";
        *length=layout.bytes;
        *row=layout.rowBytes;
        return nullptr;
    }
    const bool privateMipShape = d.textureType == MTLTextureType2D && d.mipmapLevelCount > 1 &&
        d.storageMode == MTLStorageModePrivate && d.sampleCount == 1 &&
        xmetal::a8xx::privateMipFormat(colorImageFormat(d.pixelFormat));
    const bool privateStorageMip = privateMipShape && d.pixelFormat == MTLPixelFormatRGBA16Float &&
        d.usage == (MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView);
    const bool privateMip = privateStorageMip || (privateMipShape && (d.usage == MTLTextureUsageShaderRead ||
        d.usage == (MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget)));
    const bool memorylessMip = d.storageMode == MTLStorageModeMemoryless &&
        d.textureType == MTLTextureType2D && d.sampleCount == 1 &&
        (d.usage & MTLTextureUsageRenderTarget) != 0 &&
        d.mipmapLevelCount > 1 && d.mipmapLevelCount <= 15 &&
        d.width && d.height && (std::max(d.width, d.height) >> (d.mipmapLevelCount - 1)) != 0 &&
        d.allowGPUOptimizedContents &&
        d.pixelFormat != MTLPixelFormatDepth32Float_Stencil8 &&
        privateAttachmentUsage(d.storageMode, d.pixelFormat, d.sampleCount, d.usage);
    const bool uncompressedTarget = allowUncompressedTarget && d.storageMode == MTLStorageModePrivate &&
        d.usage == MTLTextureUsageRenderTarget && d.mipmapLevelCount == 1 &&
        (colorImageFormat(d.pixelFormat) != xmetal::a8xx::Format::Invalid ||
         d.pixelFormat == MTLPixelFormatDepth16Unorm ||
         d.pixelFormat == MTLPixelFormatDepth32Float ||
         d.pixelFormat == MTLPixelFormatDepth32Float_Stencil8);
#else
    (void)allowUncompressedTarget;
    constexpr bool privateStorageMip = false;
    constexpr bool privateMip = false;
    constexpr bool memorylessMip = false;
    constexpr bool uncompressedTarget = false;
#endif
    const auto shaders = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    const bool compute = (d.usage & shaders) != 0;
    const bool render = (d.usage & MTLTextureUsageRenderTarget) != 0;
    const bool memoryless = d.storageMode == MTLStorageModeMemoryless;
    const bool gpuOnly = d.storageMode == MTLStorageModePrivate || memoryless;
    const bool multi = d.sampleCount != 1;
    const bool narrow = narrowSample(d.pixelFormat);
    constexpr auto narrowWritableMask = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite |
                                        MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView;
    const bool narrowWritable = narrow && !multi &&
        d.textureType == MTLTextureType2D && d.mipmapLevelCount == 1 &&
        (d.storageMode == MTLStorageModeShared || d.storageMode == MTLStorageModePrivate ||
         (memoryless && render && !(d.usage & MTLTextureUsageShaderWrite))) &&
        d.usage && !(d.usage & ~narrowWritableMask);
    const bool zs = d.pixelFormat == MTLPixelFormatDepth32Float ||
                    d.pixelFormat == MTLPixelFormatDepth16Unorm ||
                    d.pixelFormat == MTLPixelFormatStencil8 ||
                    d.pixelFormat == MTLPixelFormatDepth32Float_Stencil8;
    const bool dsViewUsage = d.pixelFormat == MTLPixelFormatDepth32Float_Stencil8 &&
        d.storageMode == MTLStorageModePrivate && !multi &&
        d.textureType == MTLTextureType2D && d.mipmapLevelCount == 1 &&
        d.usage && !(d.usage & ~(MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView)) &&
        (d.usage & (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead));
    const auto options = memoryless ? MTLResourceStorageModeMemoryless : MTLResourceStorageModePrivate;
    const bool privateCube = d.storageMode == MTLStorageModePrivate && d.textureType == MTLTextureTypeCube &&
        d.pixelFormat == MTLPixelFormatR16Float && compute && !(d.usage & ~shaders);
    const auto privateBaseUsage = d.usage & ~MTLTextureUsagePixelFormatView;
    const bool privateGeneral = d.storageMode == MTLStorageModePrivate && !multi &&
        d.textureType == MTLTextureType2D && d.mipmapLevelCount == 1 &&
        (d.usage == MTLTextureUsageUnknown ||
         privateBaseUsage == MTLTextureUsageShaderRead ||
         privateBaseUsage == MTLTextureUsageShaderWrite ||
         privateBaseUsage == (MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite)) &&
        privateGeneralFormat(d.pixelFormat, (d.usage & MTLTextureUsageShaderWrite) != 0);
    const bool privateGeneralView = privateGeneral && (d.usage & MTLTextureUsagePixelFormatView) != 0;
    if (narrow && !privateMip && !memorylessMip && !narrowWritable && !privateGeneral && !privateCube &&
        (d.storageMode != MTLStorageModeShared || multi ||
         (d.usage != MTLTextureUsageShaderRead && !sampledView(d.usage,d.pixelFormat)))) return "mask-usage";
    if ((multi || zs) && !gpuOnly) return "attachment-storage";
    if ((d.pixelFormat == MTLPixelFormatBGR10A2Unorm || d.pixelFormat == MTLPixelFormatRGB10A2Unorm) &&
        (memoryless || d.mipmapLevelCount != 1)) return "bgr10-layout";
    if (d.pixelFormat==MTLPixelFormatRG11B10Float &&
        (d.textureType!=MTLTextureType2D || multi || memoryless || d.mipmapLevelCount!=1 ||
         (d.usage&MTLTextureUsageShaderWrite))) return "rg11b10-layout";
    if ((d.pixelFormat==MTLPixelFormatRG16Uint || d.pixelFormat==MTLPixelFormatRG32Uint) &&
        (multi || d.mipmapLevelCount!=1 || (d.usage&MTLTextureUsageShaderWrite))) return "integer-layout";
    if (gpuOnly && !render && !privateMip && !privateGeneral && !privateCube && !dsViewUsage &&
        !(d.storageMode == MTLStorageModePrivate && narrowWritable)) return "private-usage";
    if (gpuOnly && !d.allowGPUOptimizedContents && !privateMip && !privateGeneral && !privateCube && !uncompressedTarget)
        return "optimization-disabled";
    if (gpuOnly && !validResourceOptions(d.resourceOptions, options))
        return "private-options";
    const NSUInteger texelBytes = texelSize(d.pixelFormat);
    const auto type = d.textureType;
    if (cubeTextureType(type)) {
        if (!d.width || d.width != d.height || d.width > 16384 || d.depth != 1 || d.sampleCount != 1 ||
            !d.arrayLength || (type==MTLTextureTypeCube && d.arrayLength != 1) || d.mipmapLevelCount != 1)
            return "cube-shape";
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        using namespace xmetal::a8xx;
        const auto format=d.pixelFormat==MTLPixelFormatRGBA32Float ? Format::RGBA32Float : colorImageFormat(d.pixelFormat);
        if (!linearCubeFormat(format) || (format == Format::R16Float && !privateCube &&
            (type != MTLTextureTypeCube || d.usage != MTLTextureUsageShaderRead))) return "cube-format";
        const bool writable=type==MTLTextureTypeCube && (d.usage==MTLTextureUsageShaderWrite || d.usage==shaders) &&
            format!=Format::RGBA8Unorm_sRGB && format!=Format::BGRA8Unorm_sRGB && isIdentitySwizzle(d.swizzle);
        if (d.arrayLength > maxSampleLayers/cubeFaces) return "cube-shape";
        if ((!privateCube && (d.storageMode != MTLStorageModeShared ||
             !validResourceOptions(d.resourceOptions, MTLResourceStorageModeShared))) ||
            (d.usage != MTLTextureUsageShaderRead && !sampledView(d.usage,d.pixelFormat) && !writable) ||
            d.compressionType != MTLTextureCompressionTypeLossless || flags.drawable || flags.framebufferOnly)
            return "cube-options";
        if (@available(macOS 26.0, iOS 26.0, *)) {
            if (d.placementSparsePageSize) return "placement-sparse";
        }
        const uint32_t mask=std::max<uint32_t>(64u,uint32_t(texelBytes)*16u)-1;
        const uint32_t pitch=(uint32_t(d.width*texelBytes)+mask)&~mask;
        ImageSpec spec{format, Placement::Linear, uint32_t(d.width), uint32_t(d.height), Sampled, 1, pitch};
        spec.swizzle=sampledSwizzle(d.swizzle);
        ImageLayout layout{};
        const auto slice=LinearSliceLayout::measure(pitch,d.height);
        const auto faces=textureSlices(type,d.arrayLength);
        if (!layoutCubeImage(spec,uint32_t(d.arrayLength),layout) || layout.rowBytes!=pitch ||
            layout.pixelOffset || layout.layerBytes!=slice.stride || layout.bytes!=slice.stride*faces ||
            !layout.alignment || sm8850gpu::blit::pageBytes % layout.alignment) return "cube-fdl";
        if (layout.bytes > device.maxBufferLength || layout.bytes > UINT32_MAX) return "allocation-size";
        *length=layout.bytes;
        *row=layout.rowBytes;
        return nullptr;
#else
        return "cube-backend";
#endif
    }
    const bool volume=type==MTLTextureType3D, array=type==MTLTextureType2DArray;
    const NSUInteger layers=volume ? d.depth : d.arrayLength;
    if (!layers || layers>2048 || (!volume && d.depth!=1) || (!array && d.arrayLength!=1) ||
        !d.mipmapLevelCount || d.mipmapLevelCount>15) return "shape";
    if (array || volume || type==MTLTextureType1D) {
        const bool writable=(d.usage==MTLTextureUsageShaderWrite || d.usage==shaders) &&
            (d.pixelFormat==MTLPixelFormatRGBA8Unorm || d.pixelFormat==MTLPixelFormatBGRA8Unorm ||
             d.pixelFormat==MTLPixelFormatRGBA16Float || d.pixelFormat==MTLPixelFormatRGBA32Float ||
             d.pixelFormat==MTLPixelFormatR16Uint);
        if (multi || gpuOnly || d.mipmapLevelCount!=1 || (d.usage!=MTLTextureUsageShaderRead && !writable) ||
            (volume && (d.width>2048 || d.height>2048)) ||
            (type==MTLTextureType1D && d.height!=1)) return "sample-shape";
    } else if (type!=(multi ? MTLTextureType2DMultisample : MTLTextureType2D)) return "shape";
    if (d.mipmapLevelCount > 1 && !privateMip && !memorylessMip && (gpuOnly || render || !(d.usage & MTLTextureUsageShaderRead) ||
            ((d.usage & MTLTextureUsageShaderWrite) && (d.usage != shaders ||
              (d.pixelFormat != MTLPixelFormatRGBA8Unorm && d.pixelFormat != MTLPixelFormatBGRA8Unorm &&
               d.pixelFormat != MTLPixelFormatRGBA16Float))))) return "mip-usage";
    if (!capabilities::sampleCount(d.sampleCount)) return "samples";
    const bool privateView = gpuOnly && !multi &&
        (((d.usage == (MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView) ||
           d.usage == (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView)) &&
          pairedColor(d.pixelFormat) != MTLPixelFormatInvalid) ||
         (d.storageMode == MTLStorageModePrivate &&
          d.usage == (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead |
                      MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView) &&
          (d.pixelFormat == MTLPixelFormatBGRA8Unorm || d.pixelFormat == MTLPixelFormatRGBA8Unorm)));
    const bool srgbNarrowView = (d.pixelFormat == MTLPixelFormatR8Unorm_sRGB ||
                                 d.pixelFormat == MTLPixelFormatRG8Unorm_sRGB) && !multi &&
        d.usage == (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView);
    if ((d.usage & ~(shaders | MTLTextureUsageRenderTarget)) && !sampledView(d.usage,d.pixelFormat) &&
         !narrowWritable && !dsViewUsage && !srgbNarrowView && !privateGeneralView &&
         !capabilities::caSurface(d.storageMode,d.pixelFormat,d.sampleCount,d.usage) &&
         !privateView && !privateStorageMip && (gpuOnly || !capabilities::drawableView(d.usage,d.pixelFormat))) return "usage";
    if (d.pixelFormat==MTLPixelFormatB5G6R5Unorm) {
        if (type!=MTLTextureType2D || d.storageMode!=MTLStorageModeShared || multi ||
            d.mipmapLevelCount!=1 || d.depth!=1 || d.arrayLength!=1 ||
            d.usage!=MTLTextureUsageShaderRead) return "565-layout";
    } else if (d.pixelFormat==MTLPixelFormatR16Uint) {
        const bool read=(type==MTLTextureType1D || type==MTLTextureType2D || volume) &&
            d.usage==MTLTextureUsageShaderRead;
        const bool write=(type==MTLTextureType2D || volume) && (d.usage==MTLTextureUsageShaderWrite || d.usage==shaders);
        if (d.storageMode!=MTLStorageModeShared || multi || d.mipmapLevelCount!=1 || (!read && !write))
            return "integer-storage";
    } else if (extendedColor(d.pixelFormat) ? ((d.usage & MTLTextureUsageShaderWrite) &&
            !((privateGeneral && (d.pixelFormat==MTLPixelFormatR32Float || d.pixelFormat==MTLPixelFormatBGRA8Unorm_sRGB ||
                                  d.pixelFormat==MTLPixelFormatR16Unorm)) ||
              (d.pixelFormat == MTLPixelFormatRGBA16Float && (!gpuOnly || privateGeneral || privateStorageMip ||
               (d.storageMode == MTLStorageModePrivate && render))) ||
              (d.storageMode == MTLStorageModePrivate && (render || privateGeneral) &&
               (d.pixelFormat == MTLPixelFormatR16Float || d.pixelFormat == MTLPixelFormatRG16Float)))) :
         !zs && !narrow && d.pixelFormat != MTLPixelFormatRGBA8Unorm && d.pixelFormat != MTLPixelFormatBGRA8Unorm &&
         !(compute && !render && d.pixelFormat == MTLPixelFormatRGBA32Float)) return "format";
    if (d.compressionType != MTLTextureCompressionTypeLossless) return "compression";
    const auto swizzle = d.swizzle;
    if (!isIdentitySwizzle(swizzle)) {
        const bool swizzleOK = !memoryless && validSwizzleChannels(swizzle) &&
            d.textureType == MTLTextureType2D && d.sampleCount == 1 &&
            (d.usage & MTLTextureUsageShaderRead) &&
            !(d.usage & MTLTextureUsageShaderWrite) &&
            swizzleColorFormat(d.pixelFormat);
        if (!swizzleOK) return "swizzle";
    }
    if (@available(macOS 26.0, iOS 26.0, *)) {
        if (d.placementSparsePageSize) return "placement-sparse";
    }
    // Division before multiplication bounds both the pitch and the full extent.
    if (!d.width || !d.height || (memoryless && (d.width > 16384 || d.height > 16384)) || (!memoryless &&
        (d.width > device.maxBufferLength / texelBytes || d.height > device.maxBufferLength / (d.width * texelBytes))))
        return "extent";
    NSUInteger pitch = d.width * texelBytes, bytes = pitch * d.height;
    // An unspecified usage may still be a 2D MSAA resolve destination.
    // Reserve an aligned pitch and a full FDL layer for the owned image.
    const bool implicitResolve = d.usage==MTLTextureUsageUnknown && d.storageMode==MTLStorageModeShared &&
        type==MTLTextureType2D && !multi && d.mipmapLevelCount==1 &&
        d.pixelFormat==MTLPixelFormatBGRA8Unorm_sRGB && d.width<=16384 && d.height<=16384;
    if (compute || render || privateGeneral || dsViewUsage || implicitResolve) {
        // Keep CPU-visible resources linear. Ask FDL for the exact layout
        // at the Metal row alignment. Never substitute a private layout.
        if (d.width > 16384 || d.height > 16384) return "dimensions";
        const NSUInteger alignment = std::max<NSUInteger>(64,texelBytes * 16);
        pitch = (pitch + alignment - 1) & ~(alignment - 1);
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        using namespace xmetal::a8xx;
        if (d.pixelFormat == MTLPixelFormatDepth32Float_Stencil8) {
            const bool uncompressedDS = allowUncompressedTarget && d.storageMode == MTLStorageModePrivate &&
                d.usage == MTLTextureUsageRenderTarget && !d.allowGPUOptimizedContents;
            if ((!d.allowGPUOptimizedContents && !uncompressedDS) || d.mipmapLevelCount != 1)
                return "depth-stencil-layout";
            if (render ? !privateAttachmentUsage(d.storageMode, d.pixelFormat, d.sampleCount, d.usage)
                       : !dsViewUsage)
                return "attachment-usage";
            DepthStencilLayout ds{};
            if (!layoutDepthStencil(d.storageMode, uint32_t(d.width), uint32_t(d.height),
                                    uint32_t(d.sampleCount), ds, d.allowGPUOptimizedContents))
                return "fdl";
            bytes = memoryless ? 0 : ds.totalBytes;
            pitch = ds.depthLayout.rowBytes;
        } else {
            ImageSpec spec{};
            spec.format = d.pixelFormat == MTLPixelFormatB5G6R5Unorm ? Format::B5G6R5Unorm :
                          d.pixelFormat == MTLPixelFormatRGBA32Float ? Format::RGBA32Float :
                          d.pixelFormat == MTLPixelFormatR16Uint ? Format::R16Uint : colorImageFormat(d.pixelFormat);
            spec.width = uint32_t(d.width);
            spec.height = uint32_t(d.height);
            spec.usage = ((render || implicitResolve) ? Color : 0u) | ((d.usage & MTLTextureUsageShaderRead) ? Sampled : 0u) |
                         ((d.usage & MTLTextureUsageShaderWrite) ? Storage : 0u);
            spec.swizzle = sampledSwizzle(d.swizzle);
            // FDL storage mip chains are linear even when their allocation is GPU-only.
            if (gpuOnly && !privateStorageMip) {
                if (render ? !privateAttachmentUsage(d.storageMode, d.pixelFormat, d.sampleCount, d.usage)
                           : (!privateMip && !privateGeneral && !narrowWritable))
                    return "attachment-usage";
                spec = attachmentImage(d.pixelFormat,d.storageMode,spec.width,spec.height,uint32_t(d.sampleCount),0);
                spec.swizzle = sampledSwizzle(d.swizzle);
                if (spec.usage != Stencil && (d.usage & MTLTextureUsageShaderRead)) spec.usage |= Sampled;
                if (privateMip) spec.usage |= Sampled;
                else if (privateGeneral) {
                    spec.usage = (d.usage & MTLTextureUsageShaderWrite)
                        ? (((d.usage & MTLTextureUsageShaderRead) ? Sampled : 0u) | Storage)
                        : (Color | Sampled);
                    if ((spec.usage&Storage) && spec.format==Format::BGRA8Unorm_sRGB)
                        spec.format=Format::BGRA8Unorm;
                } else if (narrowWritable) {
                    spec.usage = (render ? Color : 0u) |
                                 ((d.usage & MTLTextureUsageShaderRead) ? Sampled : 0u) |
                                 ((d.usage & MTLTextureUsageShaderWrite) ? Storage : 0u);
                }
                if (!d.allowGPUOptimizedContents) spec.placement = Placement::Tiled;
            }
            if (d.mipmapLevelCount > 1 && !memoryless) spec.levels = uint32_t(d.mipmapLevelCount);
            else if (!gpuOnly) spec.rowBytes = uint32_t(pitch);
            ImageLayout layout{};
            if (!layoutImage(spec, layout)) return "fdl";
            bytes = memoryless ? 0 : layout.bytes;
            pitch = layout.rowBytes;
        }
#else
        // The standalone buffer/blit diagnostic has no compiler or drawing backend.
        if (gpuOnly || d.mipmapLevelCount != 1) return "no-fdl";
        const NSUInteger rows = (d.height + 3) & ~NSUInteger(3);
        bytes = (pitch * rows + 4095) & ~NSUInteger(4095);
#endif
        if (array || volume) {
            const auto layout = LinearSliceLayout::measure(pitch, d.height);
            if (bytes > layout.stride || (volume && layout.stride > 15 * 4096)) return "layer-size";
            if (!layout.contains(std::min<NSUInteger>(device.maxBufferLength, UINT32_MAX), 0, 0, layers))
                return "allocation-size";
            bytes = layout.stride * layers;
        }
        if (bytes > device.maxBufferLength || bytes > UINT32_MAX) return "allocation-size";
    }
    *length = bytes;
    *row = pitch;
    return nullptr;
}

- (BOOL)measureTexture:(MTLTextureDescriptor *)d length:(NSUInteger *)length bytesPerRow:(NSUInteger *)row
{
    return !measureImage(self,d,length,row);
}

- (xMetalTexture *)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
                    allowUncompressedTarget:(BOOL)allowUncompressedTarget
{
    if (![descriptor isKindOfClass:MTLTextureDescriptor.class]) {
        logDeviceNil("texture-descriptor", descriptor != nil, 0, kIOReturnBadArgument);
        return nil;
    }
    MTLTextureDescriptor *d = [descriptor copy];
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    if (@available(macOS 26.0, iOS 26.0, *))
        if (d.placementSparsePageSize && !allowUncompressedTarget) return (id)sparse4::texture(self,d);
#endif
    NSUInteger pitch = 0, bytes = 0;
    const char *reason = measureImage(self,d,&bytes,&pitch,allowUncompressedTarget);
    const char *stage = "measure";
    Session::AllocDetail allocDetail{};
    IOReturn allocStatus = kIOReturnSuccess;
    auto failed = [&](bool allocated, const char *detail = nullptr) -> xMetalTexture * {
#if defined(XMETAL_DRIVER_BUNDLE)
        static std::atomic<uint64_t> seen[64]{};
        const char *detailStage = detail ?: (allocDetail.stage ?: "-");
        const IOReturn reportedError = allocDetail.stage ? allocDetail.error : allocStatus;
        uint64_t key = mixHash64(0, allocated ? 1u : 0u);
        key = mixCStr64(key, reason ?: "allocation");
        key = mixCStr64(key, stage);
        key = mixCStr64(key, detailStage);
        key = mixHash64(key, uint64_t(d.pixelFormat));
        key = mixHash64(key, uint64_t(d.textureType));
        key = mixHash64(key, uint64_t(d.usage));
        key = mixHash64(key, uint64_t(d.resourceOptions));
        key = mixHash64(key, uint64_t(d.storageMode));
        key = mixHash64(key, uint64_t(d.sampleCount));
        key = mixHash64(key, (d.mipmapLevelCount > 1 ? 1u : 0u) | (isIdentitySwizzle(d.swizzle) ? 0u : 2u));
        if (shouldLogNilKey(seen, std::size(seen), key)) {
            os_log_error(OS_LOG_DEFAULT, "xMetal texture failed measured=%{public}d type=%{public}lu "
                "format=%{public}lu size=%{public}lux%{public}lux%{public}lu levels=%{public}lu samples=%{public}lu "
                "usage=%{public}lx options=%{public}lx bytes=%{public}lu reason=%{public}s stage=%{public}s "
                "detail=%{public}s status=%{public}x cleanup=%{public}x "
                "allocated=%{public}lu storage=%{public}lu array=%{public}lu optimized=%{public}d compression=%{public}lu",
                allocated, (unsigned long)d.textureType, (unsigned long)d.pixelFormat,
                (unsigned long)d.width, (unsigned long)d.height, (unsigned long)d.depth,
                (unsigned long)d.mipmapLevelCount, (unsigned long)d.sampleCount,
                (unsigned long)d.usage, (unsigned long)d.resourceOptions, (unsigned long)bytes,
                reason ?: "allocation", stage, detailStage, unsigned(reportedError), unsigned(allocDetail.cleanup),
                (unsigned long)self.currentAllocatedSize, (unsigned long)d.storageMode, (unsigned long)d.arrayLength,
                d.allowGPUOptimizedContents, (unsigned long)d.compressionType);
        }
#else
        (void)allocated;
        (void)stage;
        (void)detail;
        (void)allocDetail;
        (void)allocStatus;
#endif
        return nil;
    };
    if (reason) return failed(false);
    xMetalBuffer *storage = nil;
    if (d.storageMode == MTLStorageModePrivate || d.storageMode == MTLStorageModeMemoryless) {
        std::unique_ptr<Buffer> image;
        stage = d.storageMode == MTLStorageModeMemoryless ? "memoryless-image" : "private-image";
        // ASTC uses the same checked linear block layout in both storage modes.
        // A private buffer keeps CPU access disabled without marking the blocks
        // as a tiled/UBWC render target in the sampling and copy encoders.
        if (d.storageMode == MTLStorageModePrivate && xmetal::astcBlock(d.pixelFormat)) {
            stage = "private-block-buffer";
            allocStatus = _session->newPrivateBuffer(bytes, image);
        } else {
            allocStatus = d.storageMode == MTLStorageModeMemoryless ? _session->newMemorylessImage(image, &allocDetail)
                                                                    : _session->newPrivateImage(bytes, image, &allocDetail,
                                                                          d.textureType == MTLTextureTypeCube);
        }
        if (allocStatus) return failed(true);
        stage = "buffer-init";
        storage = [[xMetalBuffer alloc] initWithDevice:self buffer:std::move(image) options:d.resourceOptions];
    } else {
        if (!validResourceOptions(d.resourceOptions, MTLResourceStorageModeShared)) {
            stage = "shared-options";
            allocStatus = kIOReturnBadArgument;
            return failed(true, "unsupported-options");
        }
        std::unique_ptr<Buffer> image;
        stage = "shared-buffer";
        allocStatus = _session->newBuffer(bytes, image, &allocDetail);
        if (allocStatus) return failed(true);
        stage = "buffer-init";
        storage = [[xMetalBuffer alloc] initWithDevice:self buffer:std::move(image) options:d.resourceOptions];
    }
    if (!storage) return failed(true, "objc-init-nil");
    stage = "texture-init";
    auto result = [[xMetalTexture alloc] initWithStorage:storage descriptor:d bytesPerRow:pitch];
    return result ?: failed(true, "objc-init-nil");
}

- (xMetalTexture *)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
{
    return [self newTextureWithDescriptor:descriptor allowUncompressedTarget:NO];
}

#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
- (xMetalTexture *)newSpillTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
{
    return [self newTextureWithDescriptor:descriptor allowUncompressedTarget:YES];
}
#endif

- (xMetalCommandQueue *)newCommandQueue
{
    return [self newCommandQueueWithMaxCommandBufferCount:64];
}
- (xMetalCommandQueue *)newCommandQueueWithMaxCommandBufferCount:(NSUInteger)count
{
    if (!count || count > LONG_MAX) {
        logDeviceNil("queue-count", count, 0, kIOReturnBadArgument);
        return nil;
    }
    auto queue = [[xMetalCommandQueue alloc] initWithDevice:self capacity:count];
    if (!queue) logDeviceNil("queue-init", count, 0, kIOReturnNoMemory);
    return queue;
}
- (xMetalCommandQueue *)newCommandQueueWithDescriptor:(MTLCommandQueueDescriptor *)descriptor
{
    if (![descriptor isKindOfClass:MTLCommandQueueDescriptor.class]) {
        logDeviceNil("queue-descriptor", descriptor != nil, 0, kIOReturnBadArgument);
        return nil;
    }
    MTLCommandQueueDescriptor *d = [descriptor copy];
    if (![d isKindOfClass:MTLCommandQueueDescriptor.class] || !validLog(d.logState,self)) {
        logDeviceNil("queue-descriptor-copy", d != nil, 0, kIOReturnBadArgument);
        return nil;
    }
    auto queue=[self newCommandQueueWithMaxCommandBufferCount:d.maxCommandBufferCount];
    queue.logState=(xMetalLogState *)d.logState;
    return queue;
}
@end

#include "System/ArgumentAccess.inc"

xMetalBuffer *xMetalOwnedGraphAlias(xMetalDevice *device, void *bytes, NSUInteger length) NS_RETURNS_RETAINED
{
    return [[xMetalBuffer alloc] initGraphAliasForDevice:device bytes:bytes length:length];
}

@implementation xMetalBuffer {
    // The worker may guard native storage while the command itself holds
    // only weak Objective-C references. Caller memory never has an
    // IOConnect CPU mapping token. Its native lease owns the retirement.
    std::shared_ptr<Buffer> _buffer;
    uint64_t _traceID;
    xMetalBuffer *_ubwcCompanion;
    BOOL _ubwcEligible;
    ArgumentAddressLease _addressLease;
    void *_importedBytes;
    NSUInteger _heapOffset;
    BOOL _linearImport;
#if defined(XMETAL_DRIVER_BUNDLE)
    MTLPurgeableState _purgeability;
    BOOL _allowReuse;
    NSMutableArray *_debugMarkers;
#endif
}
- (instancetype)initWithDevice:(xMetalDevice *)device buffer:(std::unique_ptr<Buffer>)buffer
                       options:(MTLResourceOptions)options
{
    return [self initWithDevice:device buffer:std::move(buffer) options:options importedBytes:nullptr linear:NO];
}
- (instancetype)initWithDevice:(xMetalDevice *)device buffer:(std::unique_ptr<Buffer>)buffer
                       options:(MTLResourceOptions)options importedBytes:(void *)bytes linear:(BOOL)linear
{
    return [self initWithDevice:device buffer:std::move(buffer) options:options
                  importedBytes:bytes linear:linear graphOwner:NO];
}
- (instancetype)initWithDevice:(xMetalDevice *)device buffer:(std::unique_ptr<Buffer>)buffer
                       options:(MTLResourceOptions)options importedBytes:(void *)bytes linear:(BOOL)linear
                    graphOwner:(BOOL)eligible
{
    if (!device || !buffer || (bytes && buffer->contents() && (!linear || bytes == buffer->contents()))) return nil;
    if ((self = [super init])) {
        _traceID = xMetalNextTraceObjectID();
        _device = device;
        _importedBytes = bytes;
        _linearImport = bytes && linear;
        try { _buffer = std::move(buffer); }
        catch (const std::bad_alloc &) { return nil; }
        // Keep the original import options separate from the public modes.
        // Device-created buffers default to tracked access.
        _unfilteredResourceOptions = options;
        _resourceOptions = options & (MTLResourceStorageModeMask | MTLResourceCPUCacheModeMask |
                                      MTLResourceHazardTrackingModeMask);
        if (!(_resourceOptions & MTLResourceHazardTrackingModeMask))
            _resourceOptions |= MTLResourceHazardTrackingModeTracked;
        const bool ordinary = eligible && !bytes && !linear && _resourceOptions == MTLResourceHazardTrackingModeTracked;
        if (!_addressLease.publish(self, device, _buffer->gpuAddress(),
                                   ordinary ? _buffer->contents() : nullptr)) return nil;
    }
    return self;
}
- (instancetype)initGraphAliasForDevice:(xMetalDevice *)device bytes:(void *)bytes length:(NSUInteger)length
{
    // The graph may pass a shared buffer's own contents back as a constant.
    // Reuse its native lifetime and hazard identity. A subrange would need
    // independent bounds in every encoder, so only exact spans qualify.
    if (!length) return nil;
    auto *peer = graphOwner(device, bytes);
    if (!peer || peer.device != device || peer.heap || peer->_importedBytes || !peer->_buffer ||
        peer.resourceOptions != MTLResourceHazardTrackingModeTracked ||
        peer->_buffer->length() != length || peer->_buffer->contents() != bytes) return nil;
    if ((self = [super init])) {
        _traceID = xMetalNextTraceObjectID();
        _device = device;
        _buffer = peer->_buffer;
        _resourceOptions = MTLResourceHazardTrackingModeTracked;
        _unfilteredResourceOptions = 1UL << 20;
        if (!_addressLease.publish(self, device, _buffer->gpuAddress(), bytes)) return nil;
    }
    return self;
}
- (instancetype)initWithHeap:(xMetalHeap *)heap buffer:(std::unique_ptr<Buffer>)buffer
                       bytes:(void *)bytes
{
    return [self initWithHeap:heap buffer:std::move(buffer) bytes:bytes
                       offset:[heap placementOffsetForAddress:bytes]];
}
- (instancetype)initWithHeap:(xMetalHeap *)heap buffer:(std::unique_ptr<Buffer>)buffer
                       bytes:(void *)bytes offset:(NSUInteger)offset
{
    if (!heap || (heap.storageMode == MTLStorageModeShared ? !bytes : bytes != nullptr)) return nil;
    if ((self = [self initWithDevice:heap.device buffer:std::move(buffer)
                             options:heap.resourceOptions importedBytes:bytes linear:NO])) {
        _heap = heap;
        _heapOffset = heap.type == MTLHeapTypePlacement ? offset : 0;
    }
    return self;
}
- (instancetype)initWithHeap:(xMetalHeap *)heap sparsePage:(std::shared_ptr<Buffer>)page offset:(NSUInteger)offset
{
    if (!page || !heap || !(self=[super init])) return nil;
    _traceID = xMetalNextTraceObjectID();
    _device=heap.device;
    _heap=heap;
    _heapOffset=offset;
    _unfilteredResourceOptions=_resourceOptions=heap.resourceOptions;
    _buffer=std::move(page);
    if (!_addressLease.publish(self,_device,_buffer->gpuAddress())) return nil;
    return self;
}
- (instancetype)initWithPlacementAlias:(xMetalBuffer *)peer
{
    if (!peer.heap || !peer->_buffer || (peer.storageMode == MTLStorageModeShared && !peer->_importedBytes)) return nil;
    if ((self = [super init])) {
        _traceID = xMetalNextTraceObjectID();
        _buffer = peer->_buffer;
        _device = peer.device;
        _heap = peer.heap;
        _heapOffset = peer->_heapOffset;
        _resourceOptions = peer.resourceOptions;
        _unfilteredResourceOptions = peer.unfilteredResourceOptions;
        _importedBytes = peer->_importedBytes;
        if (!_addressLease.publish(self, _device, _buffer->gpuAddress())) return nil;
    }
    return self;
}
- (NSUInteger)heapOffset { return _heap ? _heapOffset : 0; }
#if defined(XMETAL_DRIVER_BUNDLE)
- (void)addDebugMarker:(NSString *)marker range:(NSRange)r
{
    if (!marker || r.location > self.length || r.length > self.length - r.location)
        [NSException raise:NSInvalidArgumentException format:@"Invalid buffer marker"];
    @synchronized (self) {
        if (!_debugMarkers) _debugMarkers = [NSMutableArray array];
        [_debugMarkers addObject:@[[marker copy], [NSValue valueWithRange:r]]];
    }
}
- (void)removeAllDebugMarkers { @synchronized (self) { _debugMarkers = nil; } }
- (id<MTLTensor>)newTensorWithDescriptor:(MTLTensorDescriptor *)descriptor
                                  offset:(NSUInteger)offset error:(NSError **)error
{
    auto planes=[MTLTensorBufferAttachments new];
    [planes setBuffer:(id)self offset:offset forPlane:MTLTensorPlaneTypeData];
    return [self.device newTensorWithDescriptor:descriptor attachments:planes error:error];
}
- (BOOL)isAliasable { @synchronized (self) { return _allowReuse; } }
- (void)makeAliasable
{
    if (!_heap) [NSException raise:NSInvalidArgumentException format:@"Aliasing requires a heap"];
    // Native leases still pin the allocation until all recorded uses retire.
    @synchronized (self) { _allowReuse = YES; }
}
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state
{
    if (_heap) return [_heap setPurgeableState:state];
    @synchronized (self) {
        const auto previous = _purgeability ? _purgeability : MTLPurgeableStateNonVolatile;
        if (state == MTLPurgeableStateNonVolatile || state == MTLPurgeableStateVolatile ||
            state == MTLPurgeableStateEmpty) _purgeability = state;
        return previous;
    }
}
- (kern_return_t)setOwnerWithIdentity:(task_id_token_t)token
{
    return MACH_PORT_VALID(token) ? KERN_NOT_SUPPORTED : KERN_INVALID_ARGUMENT;
}
#else
- (BOOL)isAliasable { return NO; }
#endif
- (unsigned long long)protectionOptions { return 0; }
- (MTLStorageMode)storageMode
{
    return MTLStorageMode((_resourceOptions & MTLResourceStorageModeMask) >> MTLResourceStorageModeShift);
}
- (MTLCPUCacheMode)cpuCacheMode
{
    return (_resourceOptions & MTLResourceCPUCacheModeWriteCombined) ?
        MTLCPUCacheModeWriteCombined : MTLCPUCacheModeDefaultCache;
}
- (MTLHazardTrackingMode)hazardTrackingMode
{
    return MTLHazardTrackingMode((_resourceOptions & MTLResourceHazardTrackingModeMask) >>
                                 MTLResourceHazardTrackingModeShift);
}
- (NSUInteger)length { return _buffer->length(); }
- (NSUInteger)allocatedSize { return _buffer->allocatedSize(); }
- (NSUInteger)resourceSize { return self.allocatedSize; }
- (MTLGPUAddress)gpuAddress { return _buffer->gpuAddress(); }
- (uint64_t)parentGPUAddress { return 0; }
- (uint64_t)parentGPUSize { return 0; }
- (MTLBufferSparseTier)sparseBufferTier { return MTLBufferSparseTierNone; }
- (uint64_t)allocationID { return _traceID; }
- (uint64_t)resourceIndex { return _traceID; }
- (uint64_t)uniqueIdentifier { return _traceID; }
- (uint64_t)gpuHandle { return _buffer ? _buffer->gpuAddress() : _traceID; }
- (BOOL)isComplete { return YES; }
- (BOOL)isWriteComplete { return YES; }
- (BOOL)isPurgeable
{
#if defined(XMETAL_DRIVER_BUNDLE)
    @synchronized (self) { return _purgeability == MTLPurgeableStateVolatile || _purgeability == MTLPurgeableStateEmpty; }
#else
    return NO;
#endif
}
- (void)waitUntilComplete {}
- (void)didModifyRange:(NSRange)range { (void)range; }
- (BOOL)doesAliasResource:(id<MTLResource>)resource
{
    return resourceAliases(self, _buffer.get(), resource);
}
- (BOOL)doesAliasAllResources:(const id<MTLResource> *)resources count:(NSUInteger)count
{
    return resourceAliasesAll(self, _buffer.get(), resources, count);
}
- (BOOL)doesAliasAnyResources:(const id<MTLResource> *)resources count:(NSUInteger)count
{
    return resourceAliasesAny(self, _buffer.get(), resources, count);
}
- (Buffer *)backing { return _buffer.get(); }
- (xMetalBuffer *)ubwcCompanion
{
    @synchronized (self) {
        return _ubwcCompanion;
    }
}
- (void)attachUbwcCompanion:(xMetalBuffer *)companion
{
    @synchronized (self) {
        _ubwcCompanion = companion;
    }
}
- (BOOL)ubwcEligible
{
    @synchronized (self) {
        return _ubwcEligible;
    }
}
- (void)markUbwcEligible
{
    @synchronized (self) {
        _ubwcEligible = YES;
    }
}
- (std::shared_ptr<Buffer>)pinBacking { return _buffer; }
- (void *)contents { return _importedBytes ? _importedBytes : _buffer->contents(); }
- (xMetalTexture *)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
                                     offset:(NSUInteger)offset bytesPerRow:(NSUInteger)pitch
{
    return [self newLinearTextureWithDescriptor:descriptor offset:offset bytesPerRow:pitch bytesPerImage:0];
}
- (xMetalTexture *)newLinearTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
                                           offset:(NSUInteger)offset bytesPerRow:(NSUInteger)pitch
                                    bytesPerImage:(NSUInteger)image
{
    const auto bytes = _buffer ? _buffer->length() : 0;
    MTLTextureDescriptor *d = nil;
    auto rejected = [&](const char *reason) -> xMetalTexture * {
#if defined(XMETAL_DRIVER_BUNDLE)
        // Deduplicate by (reason, format, type, usage, options), up to 32 distinct signatures.
        // Do not expose addresses, buffer contents, labels or client IDs.
        static std::atomic<uint64_t> seen[32]{};
        uint64_t key = mixCStr64(0, reason);
        key = mixHash64(key, uint64_t(d.pixelFormat));
        key = mixHash64(key, uint64_t(d.textureType));
        key = mixHash64(key, uint64_t(d.usage));
        key = mixHash64(key, uint64_t(d.resourceOptions));
        if (shouldLogNilKey(seen, std::size(seen), key)) {
            os_log_error(OS_LOG_DEFAULT, "xMetal linear texture rejected reason=%{public}s "
                "type=%{public}lu format=%{public}lu size=%{public}lux%{public}lux%{public}lu "
                "usage=%{public}lx options=%{public}lx bufferOptions=%{public}lx imported=%{public}d "
                "offset=%{public}lu pitch=%{public}lu image=%{public}lu length=%{public}llu "
                "mapped=%{public}llu levels=%{public}lu samples=%{public}lu layers=%{public}lu",
                reason, (unsigned long)d.textureType, (unsigned long)d.pixelFormat,
                (unsigned long)d.width, (unsigned long)d.height, (unsigned long)d.depth,
                (unsigned long)d.usage, (unsigned long)d.resourceOptions, (unsigned long)_resourceOptions,
                int(_linearImport), (unsigned long)offset, (unsigned long)pitch, (unsigned long)image,
                (unsigned long long)bytes, (unsigned long long)(_buffer ? _buffer->allocatedSize() : 0),
                (unsigned long)d.mipmapLevelCount, (unsigned long)d.sampleCount, (unsigned long)d.arrayLength);
        }
#else
        (void)reason;
#endif
        return nil;
    };
    if (![self isMemberOfClass:xMetalBuffer.class] || !_buffer || (!_buffer->contents() && !_linearImport))
        return rejected("buffer");
    if (![descriptor isKindOfClass:MTLTextureDescriptor.class]) return rejected("descriptor");
    MTLTextureDescriptor *copy = [descriptor copy];
    if (![copy isKindOfClass:MTLTextureDescriptor.class]) return rejected("copy");
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    if (auto reason = DrawableFlags{}.error(copy)) {
        if (object_getClass(copy) == objc_lookUpClass("MTLTextureDescriptorInternal")) d = copy;
        return rejected(reason);
    }
    const bool writable = linearRenderUsage(copy.usage);
#else
    constexpr bool writable = false;
#endif
    d = copy;
    const LinearView v{d.textureType, d.pixelFormat, d.width, d.height, offset, pitch,
                       d.usage, d.allowGPUOptimizedContents, d.swizzle};
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_ICON_TRACE_TEST)
    if (v.type == MTLTextureType2D) traceLinearMask(v.format, v.usage, v.swizzle, false);
#endif
    const auto options = d.resourceOptions;
    if (_linearImport && (v.type != MTLTextureType2D || !(v.usage & MTLTextureUsageShaderRead)))
        return rejected("import-usage");
    const bool typed = v.type == MTLTextureTypeTextureBuffer;
    const bool sampledLinear = v.usage == MTLTextureUsageShaderRead ||
                               v.usage == (MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView);
    if (typed) {
        if (!bufferAlignment(v.format) || v.format == MTLPixelFormatBGR10A2Unorm ||
            v.format == MTLPixelFormatRG11B10Float ||
            v.format == MTLPixelFormatR8Unorm_sRGB || v.format == MTLPixelFormatRG8Unorm_sRGB ||
            v.format == MTLPixelFormatRGBA8Unorm_sRGB || v.format == MTLPixelFormatBGRA8Unorm_sRGB) return rejected("typed-format");
        if (v.usage == MTLTextureUsageShaderWrite && v.format != MTLPixelFormatRGBA8Unorm &&
            v.format != MTLPixelFormatRGBA32Float) return rejected("typed-write");
        if (v.height != 1 || (v.usage != MTLTextureUsageShaderRead &&
                             v.usage != MTLTextureUsageShaderWrite)) return rejected("typed-usage");
    } else if (v.type != MTLTextureType2D || (v.usage != MTLTextureUsageUnknown && !sampledLinear && !writable))
        return rejected("type-usage");
    if (!v.width || !v.height || d.depth != 1 || d.arrayLength != 1 ||
        d.mipmapLevelCount != 1 || d.sampleCount != 1) return rejected("shape");
    if (options != MTLResourceStorageModeShared && options != self.resourceOptions) return rejected("options");
    if (d.compressionType != MTLTextureCompressionTypeLossless) return rejected("compression");
    if (@available(macOS 26.0, iOS 26.0, *)) {
        if (d.placementSparsePageSize) return rejected("sparse");
    }
    if (!validBufferSwizzle(v.swizzle, v.format, v.usage, v.type == MTLTextureType2D))
        return rejected("swizzle");
    const auto block = xmetal::astcBlock(v.format);
    if (block && (v.type != MTLTextureType2D || !sampledLinear ||
                  v.width > 16384 || v.height > 16384)) return rejected("block");
    const NSUInteger rows = block ? block.rows(uint32_t(v.height)) : v.height;
    const NSUInteger columns = block ? block.rowBytes(uint32_t(v.width))/16 : v.width;
    if (narrowSample(v.format) && !sampledLinear && !writable) return rejected("narrow-usage");
    const bool srgbNarrow = v.format == MTLPixelFormatR8Unorm_sRGB || v.format == MTLPixelFormatRG8Unorm_sRGB;
    if (srgbNarrow && (v.type != MTLTextureType2D || !sampledLinear)) return rejected("r8-srgb-usage");
    const auto unit = block ? 16 : typed || extendedColor(v.format) || narrowSample(v.format) || srgbNarrow ?
                      texelSize(v.format) : viewAlignment(v.format);
    if (!unit) return rejected("format");
    auto align = typed ? bufferAlignment(v.format) : unit;
    auto offsetAlign = align;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    if (!typed && v.usage != MTLTextureUsageUnknown) {
        align = [_device minimumLinearTextureAlignmentForPixelFormat:v.format];
        offsetAlign = 64;
    }
#endif
    if (!pitch || !offsetAlign || !align || (offset & (offsetAlign - 1)) || (pitch & (align - 1)))
        return rejected("alignment");
    if (offset >= bytes || columns > pitch / unit || rows > (bytes - offset) / pitch)
        return rejected("extent");
    const NSUInteger minImage = (rows - 1) * pitch + columns * unit;
    if (image && (image < minImage || image > bytes-offset || image % unit)) return rejected("image-stride");
    if (v.type == MTLTextureType2D && v.usage != MTLTextureUsageUnknown) {
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        using namespace xmetal::a8xx;
        if (v.width > 16384 || v.height > 16384 || pitch > UINT32_MAX) return rejected("dimensions");
        const auto format = block ? static_cast<Format>(v.format) :
            v.format == MTLPixelFormatRGBA32Float ? Format::RGBA32Float : colorImageFormat(v.format);
        ImageSpec spec{format, Placement::Linear, uint32_t(v.width), uint32_t(v.height),
                       Sampled, 1, uint32_t(pitch), offset};
        spec.swizzle = sampledSwizzle(v.swizzle);
        if (writable) {
            // Rendering may touch full FDL rows, unlike a sampler-only view.
            // Never borrow the rest of a suballocation or expose the BO tail.
            if (!linearRenderFormat(v.format)) return rejected("render-format");
            if (offset || rows * pitch != bytes) return rejected("render-span");
            if (!writableLinearStorage(*_buffer)) return rejected("render-storage");
            spec.wholeBuffer = true;
            spec.usage = Color | Sampled | Storage;
            ImageView bound{};
            if (!bindImage(spec,_buffer->gpuAddress(),_buffer->allocatedSize(),bound) ||
                bound.layout.rowBytes != pitch || bound.layout.pixelOffset ||
                bound.layout.tiled || bound.layout.compressed)
                return rejected("render-layout");
            if (bufferHalfRows(spec.format,spec.width,spec.height,pitch,offset) &&
                uint64_t(pitch)*((rows+3)&~NSUInteger(3))+64 > _buffer->allocatedSize())
                return rejected("render-load-span");
        } else if (block) {
            ImageLayout layout{};
            if (!layoutImage(spec,layout) || layout.bytes > bytes || layout.pixelOffset != offset) return rejected("block-layout");
        } else {
            std::array<uint32_t,16> sampled{};
            if (!bindLinearSample(spec,_buffer->gpuAddress(),bytes,sampled)) return rejected("sample-layout");
        }
#else
        return rejected("no-fdl");
#endif
    }
    return [[xMetalTexture alloc] initWithStorage:self linearView:v] ?: rejected("allocation");
}
@end

#include "System/ResourceID.inc"
#include "System/TextureViewPool.inc"

@implementation xMetalTexture {
    xMetalBuffer *_storage;
    std::atomic<uint64_t> _traceID;
    NSUInteger _bytesPerRow;
    xMetalTexture *_mipRoot;
    xMetalTexture *_privateLuma, *_privateChroma;
    uint8_t _mipBase, _mipCount, _implicitRenderLevel;
    NSUInteger _samples, _layers, _sliceBase;
    NSUInteger _stencilOffset, _stencilBytes, _stencilRowBytes;
    BOOL _drawable, _framebufferOnly, _iosurface;
    uint8_t _displayRotation;
}
- (instancetype)initWithStorage:(xMetalBuffer *)storage linearView:(const LinearView &)view
{
    if ((self = [super init])) {
        _storage = storage;
        _textureType = view.type;
        _pixelFormat = view.format;
        _width = view.width;
        _height = view.height;
        _usage = view.usage;
        _allowGPUOptimizedContents = view.optimized;
        _compressionType = MTLTextureCompressionTypeLossless;
        _swizzle = view.swizzle;
        _bufferOffset = view.offset;
        _bufferBytesPerRow = _bytesPerRow = view.pitch;
    }
    return self;
}
- (instancetype)initWithStorage:(xMetalBuffer *)storage descriptor:(MTLTextureDescriptor *)descriptor
                    bytesPerRow:(NSUInteger)bytesPerRow
{
    return [self initWithStorage:storage descriptor:descriptor bytesPerRow:bytesPerRow iosurface:NO];
}
- (instancetype)initWithStorage:(xMetalBuffer *)storage descriptor:(MTLTextureDescriptor *)descriptor
                    bytesPerRow:(NSUInteger)bytesPerRow iosurface:(BOOL)iosurface
{
    if ((self = [super init])) {
        _storage = storage;
        _iosurface = iosurface;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        DrawableFlags flags;
        if (flags.error(descriptor, iosurface, iosurface)) return nil;
        _displayRotation = uint8_t(flags.rotation);
        _drawable = flags.drawable;
        _framebufferOnly = flags.framebufferOnly;
#endif
        _textureType = descriptor.textureType;
        _layers = _textureType==MTLTextureType3D ? descriptor.depth : descriptor.arrayLength;
        _samples = descriptor.sampleCount;
        _mipCount = uint8_t(descriptor.mipmapLevelCount);
        _bytesPerRow = bytesPerRow;
        _usage = descriptor.usage;
        _width = descriptor.width;
        _height = descriptor.height;
        _pixelFormat = descriptor.pixelFormat;
        // Shared resources stay linear. Private render targets use FDL.
        _allowGPUOptimizedContents = descriptor.allowGPUOptimizedContents;
        _compressionType = descriptor.compressionType;
        _swizzle = descriptor.swizzle;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        if (_pixelFormat==video420::combinedFormat && !iosurface) {
            if (storage.storageMode!=MTLStorageModePrivate) return nil;
            auto plane=[&](bool chroma,NSUInteger delta) -> xMetalTexture * {
                auto d=video420::planeDescriptor(descriptor,chroma);
                if (!storage.heap) return [storage.device newTextureWithDescriptor:d];
                if (storage.heap.type==MTLHeapTypeAutomatic) return [storage.heap newTextureWithDescriptor:d];
                if (delta>NSUIntegerMax-storage.heapOffset) return nil;
                return [storage.heap newTextureWithDescriptor:d offset:storage.heapOffset+delta];
            };
            _privateLuma=plane(false,storage.allocatedSize);
            if (!_privateLuma) return nil;
            _privateChroma=plane(true,storage.allocatedSize+_privateLuma.allocatedSize);
            if (!_privateChroma) return nil;
        }
        if (_pixelFormat == MTLPixelFormatDepth32Float_Stencil8) {
            DepthStencilLayout ds{};
            if (!layoutDepthStencil(storage.storageMode, uint32_t(_width), uint32_t(_height),
                                    uint32_t(self.sampleCount), ds, _allowGPUOptimizedContents))
                return nil;
            _stencilOffset = ds.stencilOffset;
            _stencilBytes = storage.storageMode == MTLStorageModeMemoryless ? 0 : ds.stencilLayout.bytes;
            _stencilRowBytes = ds.stencilLayout.rowBytes;
        }
        const BOOL eligibleUsage = (_usage == MTLTextureUsageRenderTarget ||
                                    _usage == (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead));
        if (_iosurface && !_displayRotation && _framebufferOnly && eligibleUsage) {
            [_storage markUbwcEligible];
        }
#endif
    }
    return self;
}
- (NSUInteger)stencilOffset { return _stencilOffset; }
- (NSUInteger)stencilBytes { return _stencilBytes; }
- (NSUInteger)stencilRowBytes { return _stencilRowBytes; }
- (xMetalDevice *)device { return _storage.device; }
- (xMetalTexture *)privateLuma { return _privateLuma; }
- (xMetalTexture *)privateChroma { return _privateChroma; }
- (NSUInteger)allocatedSize { return _storage.allocatedSize+_privateLuma.allocatedSize+_privateChroma.allocatedSize; }
- (NSUInteger)bytesPerRow { return _bytesPerRow; }
- (xMetalBuffer *)ubwcStorage { return _storage; }
- (xMetalBuffer *)ubwcCompanion
{
    if (_parentTexture || _mipRoot || _width != 1272 || _height != 2772 || _bytesPerRow != 5120 ||
        _samples != 1 || (_pixelFormat != MTLPixelFormatBGRA8Unorm && _pixelFormat != MTLPixelFormatBGRA8Unorm_sRGB))
        return nil;
    return _storage.ubwcCompanion;
}
- (NSUInteger)rotation { return _displayRotation; }
- (BOOL)ubwcDrawable
{
    if (_displayRotation) return NO;
    const BOOL eligibleUsage = (_usage == MTLTextureUsageRenderTarget ||
                                _usage == (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead));
    const BOOL direct = _framebufferOnly && eligibleUsage;
    return direct || (_iosurface && _usage == (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead) &&
                      _storage.ubwcEligible);
}
- (void)attachUbwcCompanion:(xMetalBuffer *)companion
{
    [_storage attachUbwcCompanion:companion];
}
- (Buffer *)anchorBacking { return _storage.backing; }
- (std::shared_ptr<Buffer>)pinAnchorBacking { return [_storage pinBacking]; }
- (xMetalBuffer *)buffer { return _bufferBytesPerRow ? _storage : nil; }
- (NSUInteger)depth { return _textureType==MTLTextureType3D ? _layers : 1; }
- (NSUInteger)mipmapLevelCount { return _mipCount ? _mipCount : 1; }
- (NSUInteger)mipBase { return _mipBase; }
- (xMetalTexture *)mipRoot { return _mipRoot ?: (_mipCount > 1 ? self : nil); }
- (BOOL)mip:(NSUInteger)level offset:(NSUInteger *)offset pitch:(NSUInteger *)pitch
{
    if (level >= self.mipmapLevelCount) return NO;
    if (!self.mipRoot) {
        NSUInteger base = _bufferOffset;
        if (_sliceBase) {
            const auto block = xmetal::astcBlock(_pixelFormat);
            const NSUInteger rows = block ? block.rows(uint32_t(_height)) : _height;
            const auto layout = LinearSliceLayout::measure(_bytesPerRow, rows);
            if (!layout.contains(_storage.length, base, _sliceBase, 1)) return NO;
            base += _sliceBase * layout.stride;
        }
        *offset = base;
        *pitch = _bytesPerRow;
        return YES;
    }
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    using namespace xmetal::a8xx;
    if (self.storageMode == MTLStorageModeMemoryless) {
        const uint32_t w = uint32_t(std::max<NSUInteger>(1, _width >> level));
        const uint32_t h = uint32_t(std::max<NSUInteger>(1, _height >> level));
        auto spec = attachmentImage(_pixelFormat, MTLStorageModeMemoryless, w, h,
                                    uint32_t(self.sampleCount), 0);
        ImageLayout layout{};
        if (!layoutImage(spec, layout)) return NO;
        *offset = 0;
        *pitch = layout.rowBytes;
        return YES;
    }
    auto spec = mipImage(self);
    spec.baseLevel += uint32_t(level);
    spec.viewLevels = 1;
    ImageLayout layout{};
    if (!layoutImage(spec,layout) || layout.bytes != _storage.length) return NO;
    *offset = layout.pixelOffset;
    *pitch = layout.rowBytes;
    return YES;
#else
    return NO;
#endif
}
- (NSUInteger)sampleCount { return _samples ? _samples : 1; }
- (NSUInteger)arrayLength { return _textureType==MTLTextureType2DArray || _textureType==MTLTextureTypeCubeArray ? _layers : 1; }
#include "xMetalTextureViews.inc"
- (NSUInteger)implicitRenderLevel { return _implicitRenderLevel; }
- (xMetalTexture *)renderViewAtLevel:(NSUInteger)level
{
    if (!level || !(_usage & MTLTextureUsageRenderTarget) ||
        (self.storageMode != MTLStorageModePrivate && self.storageMode != MTLStorageModeMemoryless))
        return nil;
    auto view = [self newTextureViewWithPixelFormat:_pixelFormat textureType:MTLTextureType2D
                                           levels:NSMakeRange(level, 1) slices:NSMakeRange(0, 1)];
    if (view) view->_implicitRenderLevel = uint8_t(level);
    return view;
}
- (int)responsibleProcess { return _storage.responsibleProcess; }
- (void)setResponsibleProcess:(int)pid { _storage.responsibleProcess = pid; }
- (unsigned long long)protectionOptions { return _storage.protectionOptions; }
- (uint64_t)gpuAddress { return _storage ? _storage.gpuAddress : 0; }
- (NSUInteger)resourceSize { return self.allocatedSize; }
- (MTLResourceID)gpuResourceID { return xMetalIDForResource(self.device,self); }
#if defined(XMETAL_DRIVER_BUNDLE)
#include "System/TextureQueries.inc"
#endif
- (NSUInteger)parentRelativeLevel { return _mipBase - _parentTexture.mipBase; }
- (NSUInteger)parentRelativeSlice { return _parentTexture ? _sliceBase - _parentTexture->_sliceBase : 0; }
- (BOOL)isShareable { return _sharingDescriptor!=nil; }
- (BOOL)isIOSurfaceBacked { return _iosurface; }
- (xMetalTexture *)newSharedAlias
{
    if (!_sharingDescriptor) return nil;
    auto t=[[xMetalTexture alloc] initWithStorage:_storage descriptor:_sharingDescriptor
                                      bytesPerRow:_bytesPerRow iosurface:_iosurface];
    t.sharingDescriptor=_sharingDescriptor;
    return t;
}
- (BOOL)isFramebufferOnly { return _framebufferOnly; }
- (BOOL)displayShaderRead
{
    return _iosurface && !_drawable &&
           (_usage & (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead)) ==
           (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
}
- (BOOL)isSparse { return NO; }
- (NSUInteger)firstMipmapInTail { return 0; }
- (NSUInteger)tailSizeInBytes { return 0; }
- (MTLTextureSparseTier)sparseTextureTier { return MTLTextureSparseTierNone; }
- (float)minLOD { return 0.0f; }
- (xMetalHeap *)heap { return _storage.heap; }
- (NSUInteger)heapOffset { return _storage.heapOffset; }
- (BOOL)isAliasable { return _storage.isAliasable; }
- (MTLStorageMode)storageMode { return _storage.storageMode; }
- (MTLCPUCacheMode)cpuCacheMode { return _storage.cpuCacheMode; }
- (MTLHazardTrackingMode)hazardTrackingMode { return _storage.hazardTrackingMode; }
- (MTLResourceOptions)resourceOptions { return _storage.resourceOptions; }
- (MTLResourceOptions)unfilteredResourceOptions { return _storage.unfilteredResourceOptions; }
- (uint64_t)ensureTraceID
{
    uint64_t id = _traceID.load(std::memory_order_acquire);
    if (!id) {
        const uint64_t fresh = xMetalNextTraceObjectID();
        if (_traceID.compare_exchange_strong(id, fresh, std::memory_order_acq_rel)) id = fresh;
    }
    return id;
}
- (uint64_t)allocationID { return [self ensureTraceID]; }
- (uint64_t)resourceIndex { return [self ensureTraceID]; }
- (uint64_t)uniqueIdentifier { return [self ensureTraceID]; }
- (uint64_t)gpuHandle { return self.gpuResourceID._impl; }
- (BOOL)isComplete { return _storage ? _storage.isComplete : YES; }
- (BOOL)isWriteComplete { return _storage ? _storage.isWriteComplete : YES; }
- (BOOL)isPurgeable { return _storage ? _storage.isPurgeable : NO; }
- (void)waitUntilComplete { if (_storage) [_storage waitUntilComplete]; }
- (BOOL)doesAliasResource:(id<MTLResource>)resource
{
    return resourceAliases(self, self.backing, resource);
}
- (BOOL)doesAliasAllResources:(const id<MTLResource> *)resources count:(NSUInteger)count
{
    return resourceAliasesAll(self, self.backing, resources, count);
}
- (BOOL)doesAliasAnyResources:(const id<MTLResource> *)resources count:(NSUInteger)count
{
    return resourceAliasesAny(self, self.backing, resources, count);
}
- (Buffer *)backing { return _storage.backing; }
- (std::shared_ptr<Buffer>)pinBacking { return [_storage pinBacking]; }
@end

IOReturn BorrowedResources::acquire(xMetalDevice *device, NSMutableArray *resolved,
                                    Pins &pins) const
{
    if (!resolved || resolved.count || !pins.buffers.empty() || !pins.programs.empty())
        return kIOReturnBadArgument;
    try {
        pins.buffers.reserve(objects_.size());
        for (const auto &entry : objects_) {
            // ARC weak load protects this exact object while acquiring the
            // underlying allocation. A replacement at the same VA cannot match.
            NSObject *resource = entry.object;
            if (entry.pin) {
                if (!entry.pin(device, resource, pins.programs)) return kIOReturnBadArgument;
                [resolved addObject:resource];
                continue;
            }
            std::shared_ptr<Buffer> storage;
            if ([resource isMemberOfClass:xMetalBuffer.class]) {
                auto *buffer = static_cast<xMetalBuffer *>(resource);
                if (buffer.device != device) return kIOReturnBadArgument;
                storage = [buffer pinBacking];
            } else if ([resource isMemberOfClass:xMetalTexture.class]) {
                auto *texture = static_cast<xMetalTexture *>(resource);
                if (texture.device != device) return kIOReturnBadArgument;
                if (entry.level) {
                    texture = [texture renderViewAtLevel:entry.level];
                    if (!texture) return kIOReturnBadArgument;
                    resource = texture;
                }
                storage = [texture pinBacking];
            } else return kIOReturnBadArgument;
            if (!storage || storage.get() != entry.identity) return kIOReturnBadArgument;
            pins.buffers.push_back(std::move(storage));
            [resolved addObject:resource];
        }
    } catch (const std::bad_alloc &) {
        return kIOReturnNoMemory;
    }
    return kIOReturnSuccess;
}

#include "xMetalFence.inc"

@implementation xMetalCommandQueue {
    uint64_t _traceID;
    NSMutableSet *_residency;
    std::atomic<NSUInteger> _activeCommands;
    std::atomic<NSUInteger> _pendingScheduled;
    std::atomic<NSUInteger> _pendingPublications;
    std::atomic<NSUInteger> _pendingCompleted;
    dispatch_group_t _issueGate;
    NSMutableArray<xMetalSlot *> *_pending;
    dispatch_queue_t _worker, _submissionTarget;
    dispatch_queue_t _retirement;
    dispatch_group_t _crossWait;
    dispatch_semaphore_t _capacity;
    std::mutex _priorityLock;
    NSUInteger _gpuPriority;
    NSUInteger _backgroundGPUPriority;
}

- (instancetype)initWithDevice:(xMetalDevice *)device capacity:(NSUInteger)count
{
    if (!device || !count || count > LONG_MAX) return nil;
#if defined(XMETAL_DRIVER_BUNDLE)
    MTLCommandQueueDescriptor *qd = [MTLCommandQueueDescriptor new];
    qd.maxCommandBufferCount = count;
    if ((self = [super initWithDevice:device descriptor:qd])) {
#else
    if ((self = [super init])) {
#endif
        _traceID = xMetalNextTraceObjectID();
        _device = device;
        const bool compositor = isCompositorProcess();
        _gpuPriority = compositor ? 0u : 1u;
        _backgroundGPUPriority = compositor ? 0u : 2u;
        std::atomic_init(&_activeCommands, NSUInteger{0});
        std::atomic_init(&_pendingScheduled, NSUInteger{0});
        std::atomic_init(&_pendingPublications, NSUInteger{0});
        std::atomic_init(&_pendingCompleted, NSUInteger{0});
        _capacity = dispatch_semaphore_create(static_cast<long>(count));
        if (!_capacity) return nil;
        _pending = [NSMutableArray array];
        [self setSubmissionQueue:nil];
        if (device.session->concurrentWait()) {
            _retirement = dispatch_queue_create("org.unixnu.xMetal.retire", serialQueueAttr());
            if (!_retirement) return nil;
        }
        _schedulingCallbacks = dispatch_queue_create("org.unixnu.xMetal.scheduled", serialQueueAttr());
        _completionCallbacks = dispatch_queue_create("org.unixnu.xMetal.completed", serialQueueAttr());
    }
    return self;
}
- (uint64_t)globalTraceObjectID { return _traceID; }
- (BOOL)isProfilingEnabled { return NO; }
- (id)availableCounters { return nil; }
- (int)requestCounters:(id)counters { (void)counters; return -1; }
- (id)availableCountersAndDict { return nil; }
- (id)counterInfo { return nil; }
- (id)getRequestedCounters { return nil; }
- (id)getSPIStats { return nil; }
- (id)subdivideCounterList:(id)list { (void)list; return nil; }
- (void)finish
{
    if (active.queue == (__bridge const void *)self) return;
    if (_worker) dispatch_sync(_worker, ^{});
    if (_retirement) dispatch_sync(_retirement, ^{});
    if (_completionCallbacks) dispatch_sync(_completionCallbacks, ^{});
}
- (void)returnCapacity { dispatch_semaphore_signal(_capacity); }
- (void)finishCommand
{
    --_activeCommands;
    [self returnCapacity];
}
- (BOOL)hasPendingScheduled { return _pendingScheduled.load(std::memory_order_acquire) != 0; }
- (void)beginScheduledCallback { _pendingScheduled.fetch_add(1, std::memory_order_acq_rel); }
- (void)endScheduledCallback { _pendingScheduled.fetch_sub(1, std::memory_order_acq_rel); }
// A delayed IOSurface notification owns a place in both the retirement and
// scheduled FIFOs. Route later notifications through the same serial retire
// queue until all such places have been forwarded. GPU issue stays concurrent.
- (void)beginPublication { ++_pendingPublications; }
- (void)finishPublication:(dispatch_block_t)callback
{
    dispatch_async(_schedulingCallbacks, callback);
    --_pendingPublications;
}
- (void)enqueueScheduled:(dispatch_block_t)callback
{
    if (!_pendingPublications.load(std::memory_order_acquire)) {
        dispatch_async(_schedulingCallbacks, callback);
        return;
    }
    [self beginPublication];
    dispatch_async(_retirement, ^{ [self finishPublication:callback]; });
}
- (BOOL)hasPendingCompleted { return _pendingCompleted.load(std::memory_order_acquire) != 0; }
- (void)beginCompletedCallback { _pendingCompleted.fetch_add(1, std::memory_order_acq_rel); }
- (void)endCompletedCallback { _pendingCompleted.fetch_sub(1, std::memory_order_acq_rel); }
#include "System/CompositorQueue.inc"
- (void)addResidencySet:(id<MTLResidencySet>)set
{
    __unsafe_unretained id<MTLResidencySet> item = set;
    [self addResidencySets:&item count:1];
}
- (void)removeResidencySet:(id<MTLResidencySet>)set
{
    __unsafe_unretained id<MTLResidencySet> item = set;
    [self removeResidencySets:&item count:1];
}
- (void)addResidencySets:(const id<MTLResidencySet> __unsafe_unretained *)sets count:(NSUInteger)n
{
    @synchronized (self) { editResidency(_residency,_device,sets,n,true); }
}
- (void)removeResidencySets:(const id<MTLResidencySet> __unsafe_unretained *)sets count:(NSUInteger)n
{
    @synchronized (self) { editResidency(_residency,_device,sets,n,false); }
}
#if defined(XMETAL_DRIVER_BUNDLE)
- (void)insertDebugCaptureBoundary
{
    static os_log_t log = os_log_create("org.unixnu.xMetal", "CommandQueue");
    os_signpost_event_emit(log, os_signpost_id_make_with_pointer(log, (__bridge const void *)self), "CaptureBoundary");
}
#endif
- (void)retireInOrder:(dispatch_block_t)block
{
    if (_retirement) dispatch_async(_retirement, block);
    else block();
}
- (void)resume:(xMetalCommandBuffer *)command after:(dispatch_group_t)gate
{
    dispatch_block_t step = ^{ @autoreleasepool { [command executeSegment:kIOReturnSuccess]; } };
    if (gate) dispatch_group_notify(gate, _worker, step);
    else dispatch_async(_worker, step);
}
- (xMetalCommandBuffer *)commandBuffer { return [self makeBufferRetaining:YES]; }
- (xMetalCommandBuffer *)commandBufferWithUnretainedReferences { return [self makeBufferRetaining:NO]; }
- (xMetalCommandBuffer *)makeBufferRetaining:(BOOL)retaining
{
    // Never hold the FIFO monitor or the session lock here. Both callback
    // queues are serial, so waiting on our own handlers could deadlock.
    const bool reentrant = active.queue == (__bridge const void *)self;
    uint64_t requested=0;
#if defined(XMETAL_DRIVER_BUNDLE)
    static const bool observedProcess = [] {
        const char *name=getprogname();
        return name && !std::strcmp(name,"backboardd");
    }();
    if (observedProcess && _device.session && _device.session->observeCompositor())
        requested=clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
#endif
    xmetal::videotrace::note(xmetal::videotrace::CommandRequested);
    if (dispatch_semaphore_wait(_capacity, reentrant ? DISPATCH_TIME_NOW : DISPATCH_TIME_FOREVER))
        return nil;
    const uint64_t admitted=requested ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
    auto buffer = [[xMetalCommandBuffer alloc] initWithQueue:self retaining:retaining
                                                  requested:requested admitted:admitted];
    if (buffer) xmetal::videotrace::note(xmetal::videotrace::CommandReady);
    if (!buffer) [self returnCapacity];
    return buffer;
}
- (xMetalCommandBuffer *)commandBufferWithDescriptor:(MTLCommandBufferDescriptor *)descriptor
{
    if (![descriptor isKindOfClass:MTLCommandBufferDescriptor.class]) return nil;
    MTLCommandBufferDescriptor *d = [descriptor copy];
    if (![d isKindOfClass:MTLCommandBufferDescriptor.class] ||
        (d.errorOptions & ~MTLCommandBufferErrorOptionEncoderExecutionStatus) || !validLog(d.logState,_device)) return nil;
    auto cmd=[self makeBufferRetaining:d.retainedReferences];
    cmd.requestedOptions=d.errorOptions;
    if (d.logState) cmd.logState=(xMetalLogState *)d.logState;
    return cmd;
}
// Each serial callback queue can have only one handler running. If that
// handler already waits on the other queue, the opposite direction would
// create a cycle. Retest completion while holding the queue monitor and
// never wait for callbacks while holding it.
- (void)waitAcrossCallbacks:(dispatch_group_t)target
{
    @synchronized (self) {
        if (!dispatch_group_wait(target, DISPATCH_TIME_NOW)) return;
        checkState(!_crossWait || !dispatch_group_wait(_crossWait, DISPATCH_TIME_NOW),
                   @"Callback waits on this queue would create a cycle");
        _crossWait = target;
    }
    dispatch_group_wait(target, DISPATCH_TIME_FOREVER);
    @synchronized (self) {
        if (_crossWait == target) _crossWait = nil;
    }
}
- (void)reserve:(xMetalSlot *)slot
{
    @synchronized (self) {
        [_pending addObject:slot];
        ++_activeCommands;
    }
}
- (dispatch_group_t)drainReady:(BOOL)inlineOne
          singleMarker:(dispatch_semaphore_t)marker consumed:(BOOL *)consumed
{
    while (_pending.firstObject.ready) {
        xMetalSlot *slot = _pending.firstObject;
        xMetalCommandBuffer *command = slot.ready;
        slot.ready = nil;
        [_pending removeObjectAtIndex:0];
        if (_issueGate && !dispatch_group_wait(_issueGate, DISPATCH_TIME_NOW)) _issueGate = nil;
        auto dependencies = [command publishFencesAfter:_issueGate];
        const bool drain = _retirement && command.waitsForQueue;
        if (!dependencies && !drain && !command.needsSegmentGate) {
            if (inlineOne) {
                _issueGate = dispatch_group_create();
                dispatch_group_enter(_issueGate);
                return _issueGate;
            }
            // Preserve worker affinity and FIFO even if a second caller
            // enters publish before the first submit reaches the kernel.
            // A marker is supplied only for a sole synchronous command.
            if (marker) *consumed=YES;
            dispatch_async(_worker, ^{
                @autoreleasepool { [command executeBatch:nil]; }
                if (marker) dispatch_semaphore_signal(marker);
            });
        } else {
            // Preserve FIFO without blocking this queue's submission worker
            // or depending on user callbacks to run a GPU producer.
            auto issued = dispatch_group_create();
            dispatch_group_enter(issued);
            _issueGate = issued;
            dispatch_block_t issue = ^{
                @autoreleasepool { [command executeBatch:issued]; }
            };
            dispatch_block_t start = issue;
            if (drain) {
                // Insert the marker from the submit worker, after prior jobs
                // have enqueued their receipts. Never wait on user callbacks.
                auto worker = _worker;
                auto retirement = _retirement;
                start = ^{ dispatch_async(retirement, ^{ dispatch_async(worker, issue); }); };
            }
            if (dependencies) dispatch_group_notify(dependencies, _worker, start);
            else dispatch_async(_worker, start);
        }
    }
    return nil;
}
- (BOOL)publish:(xMetalSlot *)slot buffer:(xMetalCommandBuffer *)buffer
      submitted:(dispatch_semaphore_t)submitted inlineGate:(dispatch_group_t *)gate
{
    @synchronized (self) {
        [buffer captureResidency:_residency];
        slot.ready = buffer;
        // A serial target cannot service a marker until this caller returns.
        const bool nested = submitted && dispatch_get_specific(&_submissionTarget) == &_submissionTarget;
        const bool retiring = active.queue == (__bridge const void *)self && active.phase == Phase::Completed;
        const bool sole = _pending.count == 1 && _activeCommands == 1;
        const bool fast = xmetal::driver::coalesceSubmitMarker(
            isCompositorProcess(), submitted != nil, _submissionTarget != nil, _retirement != nil,
            active.queue || self.hasPendingScheduled || self.hasPendingCompleted, sole);
        BOOL consumed=NO;
        *gate = [self drainReady:nested && _pending.count == 1 && _activeCommands == (retiring ? 2u : 1u)
                    singleMarker:fast && !nested ? submitted : nil consumed:&consumed];
        if (nested) return *gate != nil;
        if (_pending.count) return NO;
        if (submitted && !consumed) dispatch_async(_worker, ^{ dispatch_semaphore_signal(submitted); });
        return YES;
    }
}
- (void)abandon:(xMetalSlot *)slot
{
    @synchronized (self) {
        NSUInteger i = [_pending indexOfObjectIdenticalTo:slot];
        if (i == NSNotFound) return;
        [_pending removeObjectAtIndex:i];
        --_activeCommands;
        [self drainReady:NO singleMarker:nil consumed:nullptr];
    }
}
@end

// The session reports an accepted fence and any already-known result of a
// delayed publication. User callbacks run on the command queue.
static void acceptedSubmission(void *cookie, uint64_t fence, IOReturn result) noexcept
{
    [(__bridge xMetalCommandBuffer *)cookie submitted:fence result:result];
}

#if defined(XMETAL_DRIVER_BUNDLE)
namespace {
void reportCompositorWindow(xmetal::driver::CompositorTiming &c, bool segmented)
{
    using Window=xmetal::driver::CompositorWindow;
    static std::mutex lock;
    static Window active;
    static uint64_t sequence=0;
    uint64_t id;
    Window w;
    {
        std::lock_guard<std::mutex> hold(lock);
        if (!active.add(c,segmented)) return;
        w=active;
        active={};
        id=++sequence;
    }
    // Per phase: summed nanoseconds, then count exceeding two ms. Wait
    // and upload are subsets of session, video a subset of upload.
    os_log(OS_LOG_DEFAULT,
        "XMALL1 %{public}llu %{public}llu %{public}llu %{public}u %{public}u %{public}u "
        "%{public}llu %{public}llu %{public}u %{public}u %{public}u %{public}u "
        "%{public}llu %{public}u %{public}llu %{public}u %{public}llu %{public}u "
        "%{public}llu %{public}u %{public}llu %{public}u %{public}llu %{public}u "
        "%{public}llu %{public}u %{public}llu %{public}u %{public}llu %{public}u %{public}llu %{public}u "
        "%{public}llu %{public}llu %{public}llu %{public}llu",
        id,w.begin,w.end,w.accepted,w.split,w.invalid,w.recorded,w.expanded,w.large,w.over4,w.over8,w.over16,
        w.record.ns,w.record.over2,w.queued.ns,w.queued.over2,w.encode.ns,w.encode.over2,
        w.lock.ns,w.lock.over2,w.session.ns,w.session.over2,w.waiting.ns,w.waiting.over2,
        w.surface.ns,w.surface.over2,w.video.ns,w.video.over2,w.driver.ns,w.driver.over2,w.total.ns,w.total.over2,
        w.groups,w.skipped,w.emitted,w.vsc);
}
void reportCompositor(xmetal::driver::CompositorTiming &c, bool segmented)
{
    reportCompositorWindow(c,segmented);
    // Independent of the slow first-receipt threshold and XMHOST1 budget.
    // Under the serial submit worker, outside the session lock. Successful
    // packing has one real receipt and zeroes for the absent second one.
    if (c.takeSplit(segmented)) {
        const auto &p=c.split;
        os_log(OS_LOG_DEFAULT,
               "XMPAIR1 %{public}llu %{public}u %{public}u %{public}u %{public}u "
               "%{public}u %{public}u %{public}u %{public}u %{public}llu "
               "%{public}llu %{public}u %{public}llu %{public}llu",
               p.selected,unsigned(p.reason),unsigned(p.entries),unsigned(p.cut),unsigned(p.second),
               unsigned(p.roots),unsigned(p.parts),c.epoch,c.fence,c.submitted,c.accepted,
               p.fence,p.submitted,p.accepted);
    }
    if (c.published || !c.report()) return;
    c.published=true;
    // Runs outside the session lock on the submitting worker. The receipt
    // identifies the first accepted batch, never an inferred display fence.
    static std::mutex guard;
    static xmetal::driver::ReportBudget reports;
    xmetal::driver::ReportBudget stamp;
    {
        std::lock_guard<std::mutex> hold(guard);
        if (!reports.allowHost(clock_gettime_nsec_np(CLOCK_UPTIME_RAW),c.longFrame())) return;
        stamp=reports;
    }
    os_log(OS_LOG_DEFAULT,
           "XMHOST1 %{public}llu %{public}llu %{public}u %{public}u %{public}u %{public}u "
           "%{public}llu %{public}llu %{public}llu %{public}llu %{public}llu "
           "%{public}llu %{public}llu %{public}llu %{public}llu %{public}llu %{public}u %{public}u",
           stamp.sequence,stamp.omitted,c.fence,c.batches,c.retries,unsigned(segmented),
           c.previous,c.created,c.committed,c.dispatched,c.entered,
           c.locked,c.blocked,c.surfaces,c.submitted,c.accepted,unsigned(c.epochValid),c.epoch);
    if (c.requested && c.epochValid)
        os_log(OS_LOG_DEFAULT,
               "XMACQ1 %{public}llu %{public}u %{public}u %{public}llu %{public}llu "
               "%{public}llu %{public}llu %{public}u %{public}u",
               stamp.sequence,c.epoch,c.fence,c.submitted,c.requested,c.admitted,c.created,
               unsigned(c.syncSubmit),unsigned(c.inlineSubmit));
    // Match the existing sampled host receipt exactly. Keep the original
    // XMHOST1 format and budget, and never attribute a later batch to it.
    if (c.epochValid && !segmented && c.batches==1 && !c.retries && c.valid() &&
        c.video.elapsed<=c.surfaces && (c.video.conversions || c.surfaces>=2000000))
        os_log(OS_LOG_DEFAULT,
               "XM4201 %{public}llu %{public}u %{public}u %{public}llu "
               "%{public}u %{public}u %{public}llu %{public}llu",
               stamp.sequence,c.epoch,c.fence,c.submitted,c.video.conversions,
               c.video.parallel,c.video.pixels,c.video.elapsed);
}
}
#endif
@implementation xMetalCommandBuffer {
    uint64_t _traceID;
    NSMutableSet *_residency;
    NSSet *_resident;
    NSSet *_metal4Residency;
    NSData *_responsibleTasks;
    BOOL _deferredCallbacks, _didSchedule, _publishingSurface;
    SubmissionTimes _kernel;
    NSMutableArray<NSString *> *_debugGroups;
    std::vector<Copy> _copies;
    std::vector<PendingFill> _fills;
    std::map<uint8_t, std::unique_ptr<Buffer>> _fillPages;
    BOOL _retainResources;
    NSMutableArray<NSObject *> *_retained;
    BorrowedResources _borrowed;
    BorrowedResources::Pins _pins;
    NSMutableArray *_scheduledHandlers, *_completedHandlers;
    std::vector<Presentation> _presentations;
    xMetalSlot *_slot;
    dispatch_group_t _scheduled, _completed, _issued;
    BOOL _scheduledDone, _completedDone;
    MTLCommandBufferStatus _state;
    NSError *_failure;
    NSMutableArray<xMetalCommandBufferEncoderInfo *> *_details;
    NSMutableArray<NSString *> *_signposts;
    xMetalLogContainer *_logs;
    NSMutableDictionary *_userDictionary;
    BOOL _rejectedEncoder;
    uint64_t _fence;
    BOOL _encoding, _nativeEncoding;
    BOOL _queueBarrier;
    FencePoint _encoderStart;
    std::unique_ptr<FencePlan> _fences;
    std::unique_ptr<EventPlan> _events;
    std::vector<RecordedOperation> _operations;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    TransformStore _transforms;
    size_t _plainTransforms;
#endif
    os_unfair_lock _recordLock;
    void *_inlineArena;
    void (*_inlineArenaDestroy)(void *);
    size_t _blitRuns;
    size_t _encodeErrorOp;
    const char *_encodeErrorSource;
    const char *_failureStage;
    IOReturn _encodeError;
    BOOL _failureReported;
    BOOL _maySplitBatch, _splitPending;
    size_t _resumeOp, _resumeCopy, _resumeCut;
}
- (instancetype)initWithQueue:(xMetalCommandQueue *)queue retaining:(BOOL)retaining
                    requested:(uint64_t)requested admitted:(uint64_t)admitted
{
    if (!queue) return nil;
#if defined(XMETAL_DRIVER_BUNDLE)
    if ((self = [super initWithQueue:queue retainedReferences:retaining synchronousDebugMode:NO])) {
#else
    if ((self = [super init])) {
#endif
        _traceID = xMetalNextTraceObjectID();
        _commandQueue = queue;
        _logState=queue.logState;
#if defined(XMETAL_DRIVER_BUNDLE)
        if (requested) {
            _kernel.compositor.requested=requested;
            _kernel.compositor.admitted=admitted;
            _kernel.compositor.created=clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        }
#else
        (void)requested;
        (void)admitted;
#endif
        _retainResources = retaining;
        if (retaining) _retained = [NSMutableArray array];
        _recordLock = OS_UNFAIR_LOCK_INIT;
    }
    return self;
}
- (void **)inlineArenaSlotWithDestroy:(void (*)(void *))destroy
{
    if (!_inlineArenaDestroy) _inlineArenaDestroy = destroy;
    return &_inlineArena;
}
- (void)resetInlineArena
{
    if (_inlineArena && _inlineArenaDestroy) {
        _inlineArenaDestroy(_inlineArena);
        _inlineArena = nullptr;
    }
}
- (dispatch_group_t)scheduledGroupLocked
{
    if (!_scheduled) {
        _scheduled = dispatch_group_create();
        if (!_scheduledDone) dispatch_group_enter(_scheduled);
    }
    return _scheduled;
}
- (dispatch_group_t)completedGroupLocked
{
    if (!_completed) {
        _completed = dispatch_group_create();
        if (!_completedDone) dispatch_group_enter(_completed);
    }
    return _completed;
}
- (void)markScheduledDone
{
    dispatch_group_t g = nil;
    @synchronized (self) {
        if (_scheduledDone) return;
        _scheduledDone = YES;
        g = _scheduled;
    }
    if (g) dispatch_group_leave(g);
}
- (void)markCompletedDone
{
    dispatch_group_t g = nil;
    @synchronized (self) {
        if (_completedDone) return;
        _completedDone = YES;
        g = _completed;
    }
    if (g) dispatch_group_leave(g);
}
- (void)dealloc
{
    [self resetInlineArena];
    if (_state == MTLCommandBufferStatusEnqueued) [_commandQueue abandon:_slot];
    // Committed work is owned by the FIFO/worker until callbacks finish.
    if (_state < MTLCommandBufferStatusCommitted) [_commandQueue returnCapacity];
}
- (xMetalDevice *)device { return _commandQueue.device; }
- (uint64_t)globalTraceObjectID { return _traceID; }
- (BOOL)isProfilingEnabled { return NO; }
- (BOOL)retainedReferences { return _retainResources; }
- (MTLCommandBufferErrorOption)errorOptions { return _requestedOptions; }
- (id<MTLLogContainer>)logs
{
    @synchronized (self) {
        if (!_logs) _logs=[xMetalLogContainer new];
        return _logs;
    }
}
- (NSMutableDictionary *)userDictionary
{
    @synchronized (self) {
        if (!_userDictionary) _userDictionary = [NSMutableDictionary dictionary];
        return _userDictionary;
    }
}
- (void)recordSignpost:(NSString *)signpost
{
    if (!_requestedOptions || !signpost) return;
    @synchronized (self) {
        if (!_signposts) _signposts=[NSMutableArray array];
        [_signposts addObject:[signpost copy]];
    }
}
- (void)recordEncoderLabel:(NSString *)label
{
    if (!_requestedOptions && !_encodeError) return;
    @synchronized (self) {
        if (!_details) _details=[NSMutableArray array];
        auto info=[xMetalCommandBufferEncoderInfo new];
        info.label=[label copy] ?: @"";
        info.debugSignposts=[_signposts copy] ?: @[];
        _signposts=nil;
        if (_rejectedEncoder) info.errorState=MTLCommandEncoderErrorStatePending;
        else if (_encodeError) {
            info.errorState=MTLCommandEncoderErrorStateFaulted;
            _rejectedEncoder=YES;
        }
        [_details addObject:info];
    }
}
- (NSError *)failureWithCode:(IOReturn)code
{
    auto error=commandError(code);
    if (_encodeError) {
        auto item=[xMetalFunctionLog new];
        item.message=error.localizedDescription;
        for (xMetalCommandBufferEncoderInfo *info in _details)
            if (info.errorState==MTLCommandEncoderErrorStateFaulted) item.encoderLabel=info.label;
        auto logs=[xMetalLogContainer new];
        logs.entries=@[item];
        _logs=logs;
    }
    [_logState emit:error.localizedDescription];
    if (!_requestedOptions) return error;
    NSMutableDictionary *userInfo=[error.userInfo mutableCopy];
    userInfo[MTLCommandBufferEncoderInfoErrorKey]=[_details copy] ?: @[];
    return [NSError errorWithDomain:error.domain code:error.code userInfo:userInfo];
}
- (MTLCommandBufferStatus)status { @synchronized (self) { return _state; } }
- (NSError *)error { @synchronized (self) { return _failure; } }
- (uint64_t)submittedFence { @synchronized (self) { return _fence; } }

- (void)checkMutable
{
    checkState(_state < MTLCommandBufferStatusCommitted, @"The command buffer is already committed");
}
#include "System/CompositorBuffer.inc"
- (void)useResidencySet:(id<MTLResidencySet>)set
{
    __unsafe_unretained id<MTLResidencySet> item = set;
    [self useResidencySets:&item count:1];
}
- (void)useResidencySets:(const id<MTLResidencySet> __unsafe_unretained *)sets count:(NSUInteger)n
{
    @synchronized (self) {
        [self checkMutable];
        editResidency(_residency,self.device,sets,n,true);
    }
}
- (void)captureResidency:(NSSet *)queue
{
    if (!_residency.count && !queue.count) return;
    NSMutableSet *owners = [NSMutableSet set];
    for (xMetalResidencySet *s in queue) [owners addObjectsFromArray:s.snapshot];
    for (xMetalResidencySet *s in _residency) if (![queue containsObject:s]) [owners addObjectsFromArray:s.snapshot];
    xMetalExpandResidentHeaps(owners);
    _resident = [owners copy];
}
- (void)setMetal4ArgumentResidency:(NSSet *)residents
{
    // One native submission can contain several independent Metal 4
    // command buffers. Preserve each buffer's committed snapshot even
    // when it is empty. Only legacy operations inherit the queue union.
    @synchronized (self) {
        [self checkMutable];
        checkState(!_encoding, @"Cannot change residency inside an encoder");
        _metal4Residency = [residents copy];
    }
}
- (void)beginNativeEncoding
{
    @synchronized (self) {
        UnfairLockGuard recordGuard(_recordLock);
        [self checkMutable];
        checkState(!_encoding, @"End the active encoder before opening another");
        _encoderStart = {_operations.size(), _copies.size(), _encoderStart.encoder + 1};
        _encoding = _nativeEncoding = YES;
    }
}
- (BOOL)hasEvents { return _events != nullptr; }
- (BOOL)needsSegmentGate { return _events != nullptr || _maySplitBatch; }
- (void)requireSegmentGate
{
    @synchronized (self) {
        UnfairLockGuard recordGuard(_recordLock);
        [self checkMutable];
        _maySplitBatch = YES;
    }
}
- (BOOL)waitsForQueue
{
    // A signal without a local prefix must still follow earlier receipts.
    if (_events) for (const auto &p : _events->points) {
        if (p.operations || p.copies) break;
        if (p.signal) return YES;
    }
    return _queueBarrier;
}
- (void)recordQueueBarrier
{
    @synchronized (self) {
        [self checkMutable];
        checkState(_encoding, @"No active barrier encoder");
        _queueBarrier = YES;
        if (!_encoderStart.operations && !_encoderStart.copies) return;
        try {
            if (!_fences) _fences = std::make_unique<FencePlan>();
            auto &cuts = _fences->boundaries;
            if (cuts.empty() || cuts.back().operations != _encoderStart.operations ||
                cuts.back().copies != _encoderStart.copies)
                cuts.push_back(_encoderStart);
        } catch (const std::bad_alloc &) {
            [self recordFirstEncodeError:kIOReturnNoMemory source:"barrier-oom"];
        }
    }
}
- (void)recordFirstEncodeError:(IOReturn)error source:(const char *)source
{
    if (!error || _encodeError) return;
    _encodeError = error;
    _encodeErrorOp = _operations.size();
    _encodeErrorSource = source;
}
- (void)recordEncoderError:(IOReturn)error
{
    @synchronized (self) {
        UnfairLockGuard recordGuard(_recordLock);
        [self checkMutable];
        checkState(_encoding, @"No active encoder");
        [self recordFirstEncodeError:error source:"encoder"];
    }
}
- (void)recordEncodeError:(IOReturn)error source:(const char *)source
{
    @synchronized (self) {
        UnfairLockGuard recordGuard(_recordLock);
        [self checkMutable];
        checkState(_encoding, @"No active encoder");
        [self recordFirstEncodeError:error source:(source ?: "encode")];
    }
}
- (void)recordFence:(xMetalFence *)fence update:(BOOL)update
{
    @synchronized (self) {
        [self checkMutable];
        checkState(_encoding, @"No active fence encoder");
        if (object_getClass(fence) != xMetalFence.class || fence.device != self.device) {
            [self recordFirstEncodeError:kIOReturnBadArgument source:"fence-device"];
            return;
        }
        try {
            if (!_fences) _fences = std::make_unique<FencePlan>();
            if (_retainResources) [_retained addObject:fence];
            if (auto error = _fences->record(fence,update,_encoderStart))
                [self recordFirstEncodeError:error source:"fence-record"];
        } catch (const std::bad_alloc &) {
            [self recordFirstEncodeError:kIOReturnNoMemory source:"fence-oom"];
        }
    }
}
- (dispatch_group_t)publishFencesAfter:(dispatch_group_t)prior
{
    return _fences ? _fences->publish(prior) : prior;
}
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
- (void)recordTransform:(const TransformCapture &)capture
{
    UnfairLockGuard guard(_recordLock);
    [self checkMutable];
    checkState(_nativeEncoding && _retainResources, @"No active retained native encoder");
    if (_encodeError) return;
    const size_t start = _operations.empty() ? 0 : _operations.back().copiesBefore;
    const size_t nextRuns = _blitRuns + (_copies.size() != start);
    if (_operations.size() + nextRuns >= xmetal::maxCommandOperations) {
        [self recordFirstEncodeError:kIOReturnNoSpace source:"stage-no-space"];
        return;
    }
    try {
        auto *draw = _transforms.capture(capture);
        if (!draw) return;
        // A split parks this command on the retirement queue. Bind the FIFO
        // gate before publication so later commands cannot pass its tail.
        if (!_maySplitBatch && (!_operations.empty() || !_copies.empty()) && TransformStore::maySplitBatch(*draw))
            _maySplitBatch = YES;
        _operations.push_back({_copies.size(), _encoderStart.encoder, nil, nil, _metal4Residency, draw});
        if (!_metal4Residency) ++_plainTransforms;
        _blitRuns = nextRuns;
    } catch (const std::bad_alloc &) {
        [self recordFirstEncodeError:kIOReturnNoMemory source:"stage-oom"];
    }
}
#endif
- (void)recordWork:(id<xMetalRecordedWork>)work error:(IOReturn)error
{
    @synchronized (self) {
        UnfairLockGuard recordGuard(_recordLock);
        [self checkMutable];
        checkState(_nativeEncoding, @"No active native encoder");
        [self stageWork:work error:error];
    }
}
// Called with the command buffer lock held and the appropriate encoder
// checked. Preserve exact ordering relative to adjacent linear blits.
- (void)stageWork:(id<xMetalRecordedWork>)work error:(IOReturn)error
{
    if (_encodeError) return;
    if (error) {
        [self recordFirstEncodeError:error source:(work ? object_getClassName(work) : "stage-work")];
    } else if (!work) {
        [self recordFirstEncodeError:kIOReturnBadArgument source:"missing-work"];
    } else {
        const size_t start = _operations.empty() ? 0 : _operations.back().copiesBefore;
        const size_t nextRuns = _blitRuns + (_copies.size() != start);
        if (_operations.size() + nextRuns >= xmetal::maxCommandOperations) {
            [self recordFirstEncodeError:kIOReturnNoSpace source:"stage-no-space"];
            return;
        }
        try {
            if ([work respondsToSelector:@selector(maySplitBatch)] && [work maySplitBatch])
                _maySplitBatch = YES;
            if (_retainResources) {
                _operations.push_back({_copies.size(), _encoderStart.encoder, work, nil, _metal4Residency});
            } else {
                if (![work respondsToSelector:@selector(borrowResources:)]) {
                    [self recordFirstEncodeError:kIOReturnUnsupported source:"stage-borrow-unsupported"];
                    return;
                }
                auto resolve = [work borrowResources:_borrowed];
                if (!resolve) {
                    [self recordFirstEncodeError:kIOReturnNoMemory source:"stage-borrow-oom"];
                    return;
                }
                _operations.push_back({_copies.size(), _encoderStart.encoder, nil, resolve, _metal4Residency});
            }
            _blitRuns = nextRuns;
        } catch (const std::bad_alloc &) {
            [self recordFirstEncodeError:kIOReturnNoMemory source:"stage-oom"];
        }
    }
}
- (void)recordTimestamp:(id)samples index:(NSUInteger)index barrier:(BOOL)barrier
{
    @synchronized (self) {
        [self checkMutable];
        checkState(_encoding,@"Timestamp requires an active encoder");
        if ((object_getClass(samples)!=xMetalCounterSampleBuffer.class && object_getClass(samples)!=xMetal4CounterHeap.class) ||
            ![(xMetalCounterStorage *)samples valid:NSMakeRange(index,1)] ||
            [(xMetalCounterStorage *)samples storage].device!=self.device) {
            [self recordFirstEncodeError:kIOReturnBadArgument source:"timestamp-args"];
            return;
        }
        auto work=[xMetalTimestamp new];
        work.storage=[(xMetalCounterStorage *)samples storage];
        work.index=index;
        work.barrier=barrier;
        [self stageWork:work error:kIOReturnSuccess];
    }
}
- (void)endNativeEncoding
{
    @synchronized (self) {
        UnfairLockGuard recordGuard(_recordLock);
        checkState(_nativeEncoding, @"No active native encoder");
        _nativeEncoding = _encoding = NO;
    }
}
- (xMetalBlitCommandEncoder *)blitCommandEncoderWithDescriptor:(MTLBlitPassDescriptor *)descriptor
{
    if (!defaultPass(descriptor, [MTLBlitPassDescriptor blitPassDescriptor])) return nil;
    return [self blitCommandEncoder];
}
- (xMetalBlitCommandEncoder *)blitCommandEncoder
{
    @synchronized (self) {
        UnfairLockGuard recordGuard(_recordLock);
        [self checkMutable];
        checkState(!_encoding, @"End the active encoder before opening another");
        _encoderStart = {_operations.size(), _copies.size(), _encoderStart.encoder + 1};
        _encoding = YES;
        return [[xMetalBlitCommandEncoder alloc] initWithBuffer:self];
    }
}
- (void)trackBlitResource:(id)resource
{
    if (_retainResources) {
        [_retained addObject:resource];
        return;
    }
    try {
        if ([resource isMemberOfClass:xMetalTexture.class])
            _borrowed.bind(static_cast<xMetalTexture *>(resource));
        else if ([resource isMemberOfClass:xMetalBuffer.class])
            _borrowed.bind(static_cast<xMetalBuffer *>(resource));
        else [self recordFirstEncodeError:kIOReturnBadArgument source:"blit-resource"];
    } catch (const std::bad_alloc &) {
        [self recordFirstEncodeError:kIOReturnNoMemory source:"blit-resource-oom"];
    }
}
- (void)trackEncoderResource:(id)resource
{
    @synchronized (self) {
        [self checkMutable];
        checkState(_encoding, @"No active encoder");
        const Class cls = object_getClass(resource);
        bool heap = false;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        heap = cls == xMetalHeap.class || xMetalTableResource(resource);
#endif
        if ((cls != xMetalTexture.class && cls != xMetalBuffer.class && !heap) ||
            [(xMetalBuffer *)resource device] != self.device) {
            [self recordFirstEncodeError:kIOReturnBadArgument source:"encoder-resource"];
            return;
        }
        if (!heap || _retainResources) [self trackBlitResource:resource];
        else {
            try { _borrowed.descriptor((xMetalHeap *)resource); }
            catch (const std::bad_alloc &) {
                [self recordFirstEncodeError:kIOReturnNoMemory source:"encoder-resource-oom"];
            }
        }
    }
}
- (void)trackRenderAttachment:(xMetalTexture *)texture
{
    if (!texture) return;
    @synchronized (self) {
        [self checkMutable];
        checkState(_nativeEncoding, @"No active render pass");
        [self trackBlitResource:texture];
    }
}
- (void)keepInternalResource:(id)resource
{
    if (!resource) return;
    @synchronized (self) {
        [self checkMutable];
        checkState(_encoding, @"No active encoder");
        if (_retainResources) {
            [_retained addObject:resource];
            return;
        }
        try {
            _borrowed.keepResource(resource);
        } catch (const std::bad_alloc &) {
            [self recordFirstEncodeError:kIOReturnNoMemory source:"internal-resource-oom"];
        }
    }
}
- (void)recordSource:(xMetalBuffer *)src at:(NSUInteger)sourceOffset destination:(xMetalBuffer *)dst
                  at:(NSUInteger)destinationOffset length:(NSUInteger)length
{
    @synchronized (self) {
        [self checkMutable];
        checkState(_encoding && !_nativeEncoding, @"No active blit encoder");
        if (_encodeError) return;
        if (![src isMemberOfClass:xMetalBuffer.class] || ![dst isMemberOfClass:xMetalBuffer.class] ||
            src.device != self.device || dst.device != self.device) {
            [self recordFirstEncodeError:kIOReturnBadArgument source:"blit-copy-args"];
            return;
        }
        if (_copies.size() >= maxCopies) {
            [self recordFirstEncodeError:kIOReturnNoSpace source:"blit-copy-space"];
            return;
        }
        try {
            _copies.push_back({src.backing, sourceOffset, dst.backing, destinationOffset, length});
        } catch (const std::bad_alloc &) {
            [self recordFirstEncodeError:kIOReturnNoMemory source:"blit-copy-oom"];
            return;
        }
        [self trackBlitResource:src];
        [self trackBlitResource:dst];
    }
}
- (void)recordFill:(xMetalBuffer *)dst range:(NSRange)range value:(uint8_t)value
{
    @synchronized (self) {
        [self checkMutable];
        checkState(_encoding && !_nativeEncoding, @"No active blit encoder");
        if (_encodeError) return;
        if (![dst isMemberOfClass:xMetalBuffer.class] || dst.device != self.device ||
            !range.length || range.location >= dst.length ||
            range.length > dst.length - range.location) {
            [self recordFirstEncodeError:kIOReturnBadArgument source:"blit-fill-args"];
            return;
        }
        if ((range.location | range.length) & 3) {
            [self recordFirstEncodeError:kIOReturnUnsupported source:"blit-fill-align"];
            return;
        }
        constexpr NSUInteger page = sm8850gpu::blit::pageBytes;
        const NSUInteger count = 1 + (range.length - 1) / page;
        if (count > maxCopies - _copies.size()) {
            [self recordFirstEncodeError:kIOReturnNoSpace source:"blit-fill-space"];
            return;
        }
        // Preserve interleaved fill/copy order. The queue worker binds the
        // private source pages only after commit, before session validation.
        try {
            _fills.push_back({_copies.size(), count, value});
            auto *dest = dst.backing;
            for (NSUInteger i = 0; i < count; ++i) {
                const auto at = i * page;
                _copies.push_back({nullptr, 0, dest, range.location + at, std::min(page, range.length - at)});
            }
        } catch (const std::bad_alloc &) {
            [self recordFirstEncodeError:kIOReturnNoMemory source:"blit-fill-oom"];
            return;
        }
        [self trackBlitResource:dst];
    }
}
- (void)recordTexture:(xMetalTexture *)texture slice:(NSUInteger)slice level:(NSUInteger)level
               origin:(MTLOrigin)origin size:(MTLSize)size buffer:(xMetalBuffer *)buffer
               offset:(NSUInteger)offset stride:(NSUInteger)stride imageBytes:(NSUInteger)imageBytes
               upload:(BOOL)upload options:(MTLBlitOption)options
{
    @synchronized (self) {
        [self checkMutable];
        checkState(_encoding && !_nativeEncoding, @"No active blit encoder");
        if (_encodeError) return;
        // Reject the entire shared-BO case, including cross-row aliases.
        const bool dsCombined = [texture isMemberOfClass:xMetalTexture.class] &&
            texture.pixelFormat == MTLPixelFormatDepth32Float_Stencil8;
        const bool dsOptionsOK = dsCombined
            ? (options == MTLBlitOptionDepthFromDepthStencil || options == MTLBlitOptionStencilFromDepthStencil)
            : (options == MTLBlitOptionNone);
        if (![texture isMemberOfClass:xMetalTexture.class] || ![buffer isMemberOfClass:xMetalBuffer.class] ||
            texture.device != self.device || buffer.device != self.device || texture.backing == buffer.backing ||
            video420::planarFormat(texture.pixelFormat) ||
            texture.isFramebufferOnly || !dsOptionsOK || slice >= textureSlices(texture.textureType,texture.arrayLength) || origin.z ||
            size.depth != 1 || !size.width || !size.height) {
            [self recordFirstEncodeError:kIOReturnBadArgument source:"blit-texbuf-args"];
            return;
        }
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        xmetal::a8xx::ImageSpec transferSpec{};
        const bool privateImage = !dsCombined && privateBufferImage(texture,transferSpec);
#else
        constexpr bool privateImage = false;
#endif
        if (dsCombined && (texture.storageMode != MTLStorageModePrivate || texture.sampleCount != 1 || level || slice || texture.mipRoot)) {
            [self recordFirstEncodeError:kIOReturnBadArgument source:"blit-texbuf-ds"];
            return;
        }
        // Metal permits a nonzero bytesPerImage for a single 2D plane.
        // Bound the declared plane and the separately computed final row.
        const bool sharedPlane = texture.storageMode == MTLStorageModeShared && imageBytes &&
            !cubeTextureType(texture.textureType);
        const bool linearCube = texture.backing && texture.backing->privateLinearCube();
        const bool linearBlocks = texture.backing && texture.storageMode == MTLStorageModePrivate &&
            xmetal::astcBlock(texture.pixelFormat) && !texture.backing->privateImageLayout();
        if ((privateImage && slice) || (!privateImage && !dsCombined && !linearCube && !linearBlocks && texture.storageMode != MTLStorageModeShared) ||
            (sharedPlane && texture.textureType != MTLTextureType2D && texture.textureType != MTLTextureType2DArray)) {
#if defined(XMETAL_DRIVER_BUNDLE)
            // Bound diagnostics by format and direction. Do not log resource
            // identities, addresses, or contents.
            static std::atomic<uint64_t> seen[16]{};
            uint64_t key = mixHash64(texture.pixelFormat,texture.textureType);
            key = mixHash64(key,texture.storageMode);
            key = mixHash64(key,upload != NO);
            if (shouldLogNilKey(seen,std::size(seen),key)) {
                os_log_error(OS_LOG_DEFAULT, "xMetal blit storage rejected pixel=%{public}lu type=%{public}lu "
                    "storage=%{public}lu usage=%{public}lx samples=%{public}lu levels=%{public}lu "
                    "upload=%{public}d row=%{public}lu image=%{public}lu",
                    (unsigned long)texture.pixelFormat, (unsigned long)texture.textureType,
                    (unsigned long)texture.storageMode, (unsigned long)texture.usage, (unsigned long)texture.sampleCount,
                    (unsigned long)texture.mipmapLevelCount, int(upload), (unsigned long)stride, (unsigned long)imageBytes);
            }
#endif
            [self recordFirstEncodeError:kIOReturnBadArgument source:"blit-texbuf-storage"];
            return;
        }
        NSUInteger base, pitch;
        if (![texture mip:level offset:&base pitch:&pitch]) {
            [self recordFirstEncodeError:kIOReturnBadArgument source:"blit-texbuf-mip"];
            return;
        }
        const auto width = std::max(NSUInteger(1),texture.width >> level);
        const auto height = std::max(NSUInteger(1),texture.height >> level);
        if (origin.x >= width || size.width > width - origin.x ||
            origin.y >= height || size.height > height - origin.y) {
            [self recordFirstEncodeError:kIOReturnBadArgument source:"blit-texbuf-bounds"];
            return;
        }
        const auto block = xmetal::astcBlock(texture.pixelFormat);
        if (block && !blockRegion(block,width,height,origin,size)) {
            [self recordFirstEncodeError:kIOReturnBadArgument source:"blit-texbuf-block"];
            return;
        }
        const NSUInteger texelBytes = dsCombined
            ? (options == MTLBlitOptionStencilFromDepthStencil ? 1 : 4)
            : (block ? 16 : texelSize(texture.pixelFormat));
        const NSUInteger row = size.width * texelBytes;
        // A one-row linear texture can span at most maxBufferLength bytes.
        // The last row needs only its actual texels, never trailing padding.
        // Check every subtraction before using it and never multiply an
        // unchecked caller-supplied stride by the height.
        const bool declaredPlane = sharedPlane || ((privateImage || linearCube || linearBlocks) && !texture.mipRoot && imageBytes);
        if (!texelBytes || ((offset | stride) & (texelBytes - 1)) || stride < row || stride > self.device.maxBufferLength ||
            offset > buffer.length || row > buffer.length - offset ||
            (declaredPlane && (imageBytes > buffer.length - offset || (imageBytes & (texelBytes - 1)))) ||
            size.height - 1 > (buffer.length - offset - row) / stride ||
            (imageBytes && (imageBytes < row || size.height - 1 > (imageBytes - row) / stride))) {
            [self recordFirstEncodeError:kIOReturnBadArgument source:"blit-texbuf-stride"];
            return;
        }
        if (dsCombined) {
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
            if (stride > UINT32_MAX) {
                [self recordFirstEncodeError:kIOReturnUnsupported source:"blit-texbuf-pitch"];
                return;
            }
            const DepthStencilBufferTransfer region{
                {uint32_t(origin.x), uint32_t(origin.y), uint32_t(size.width), uint32_t(size.height)},
                offset, uint32_t(stride), bool(upload), options == MTLBlitOptionStencilFromDepthStencil};
            auto work = [[xMetalDepthStencilBufferTransfer alloc] initWithTexture:texture buffer:buffer region:region];
            [self stageWork:work error:work ? kIOReturnSuccess : kIOReturnNoMemory];
#else
            [self recordFirstEncodeError:kIOReturnUnsupported source:"blit-texbuf-ds"];
#endif
            return;
        }
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        if (privateImage) {
            if (stride > UINT32_MAX) {
                [self recordFirstEncodeError:kIOReturnUnsupported source:"blit-texbuf-pitch"];
                return;
            }
            const MipBufferTransfer region{transferSpec,
                {uint32_t(origin.x),uint32_t(origin.y),uint32_t(size.width),uint32_t(size.height)},
                offset,uint32_t(stride),uint32_t(level),bool(upload)};
            auto work = [[xMetalMipBufferTransfer alloc] initWithTexture:texture buffer:buffer region:region];
            [self stageWork:work error:work ? kIOReturnSuccess : kIOReturnNoMemory];
            return;
        }
#endif
        const bool packed = stride == row && pitch == row;
        const NSUInteger count = packed ? 1 : size.height;
        if (count > maxCopies - _copies.size()) {
            [self recordFirstEncodeError:kIOReturnNoSpace source:"blit-texbuf-space"];
            return;
        }
        if (slice) {
            const NSUInteger rows = block ? block.rows(uint32_t(height)) : height;
            const auto layout = LinearSliceLayout::measure(pitch, rows);
            if (!layout.contains(texture.backing->length(), base, slice, 1)) {
                [self recordFirstEncodeError:kIOReturnBadArgument source:"blit-texbuf-slice"];
                return;
            }
            base += slice * layout.stride;
        }
        const NSUInteger start = base + origin.y * pitch + origin.x * texelBytes;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        if (linearCube && ((start | offset | row | stride) & 3)) {
            if (stride > UINT32_MAX) {
                [self recordFirstEncodeError:kIOReturnUnsupported source:"blit-texbuf-pitch"];
                return;
            }
            transferSpec.offset = start;
            transferSpec.rowBytes = uint32_t(pitch);
            const MipBufferTransfer region{transferSpec,{0,0,uint32_t(size.width),uint32_t(size.height)},
                                            offset,uint32_t(stride),0,bool(upload)};
            auto work = [[xMetalMipBufferTransfer alloc] initWithTexture:texture buffer:buffer region:region];
            [self stageWork:work error:work ? kIOReturnSuccess : kIOReturnNoMemory];
            return;
        }
#endif
        const NSUInteger bytes = packed ? row * size.height : row;
        Buffer *tex = texture.backing, *buf = buffer.backing;
        try {
            // Session validates the entire batch and splits each contiguous
            // span into native A840 CP_MEMCPY packets before its one submission.
            for (NSUInteger i = 0; i < count; ++i) {
                const NSUInteger b = offset + i * stride, t = start + i * pitch;
                _copies.push_back(upload ? Copy{buf, b, tex, t, bytes} : Copy{tex, t, buf, b, bytes});
            }
        } catch (const std::bad_alloc &) {
            [self recordFirstEncodeError:kIOReturnNoMemory source:"blit-texbuf-oom"];
            return;
        }
        [self trackBlitResource:buffer];
        [self trackBlitResource:texture];
    }
}
- (void)recordMipmaps:(xMetalTexture *)texture
{
    @synchronized (self) {
        [self checkMutable];
        checkState(_encoding && !_nativeEncoding, @"No active blit encoder");
        if (_encodeError) return;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        if (object_getClass(texture) != xMetalTexture.class || texture.device != self.device ||
            texture.storageMode == MTLStorageModeMemoryless ||
            texture.mipmapLevelCount < 2 || !texture.mipRoot) {
            [self recordFirstEncodeError:kIOReturnBadArgument source:"blit-mipmaps-args"];
            return;
        }
        auto work = [[xMetalGenerateMipmaps alloc] initWithTexture:texture];
        [self stageWork:work error:work ? kIOReturnSuccess : kIOReturnNoMemory];
#else
        (void)texture;
        [self recordFirstEncodeError:kIOReturnUnsupported source:"blit-mipmaps-unsupported"];
#endif
    }
}
- (void)recordImage:(xMetalTexture *)src slice:(NSUInteger)ss level:(NSUInteger)sl
             origin:(MTLOrigin)so size:(MTLSize)size
               into:(xMetalTexture *)dst slice:(NSUInteger)ds level:(NSUInteger)dl
             origin:(MTLOrigin)target whole:(BOOL)whole valid:(BOOL)valid
{
    @synchronized (self) {
        [self checkMutable];
        checkState(_encoding && !_nativeEncoding, @"No active blit encoder");
        if (_encodeError) return;
        const bool sameType = [src isMemberOfClass:xMetalTexture.class] &&
                              [dst isMemberOfClass:xMetalTexture.class] &&
                              src.textureType == dst.textureType;
        const bool layeredPair = [src isMemberOfClass:xMetalTexture.class] &&
                                 [dst isMemberOfClass:xMetalTexture.class] &&
            (src.textureType == MTLTextureType2D || src.textureType == MTLTextureType2DArray || cubeTextureType(src.textureType)) &&
            (dst.textureType == MTLTextureType2D || dst.textureType == MTLTextureType2DArray || cubeTextureType(dst.textureType));
        if (!valid || ![src isMemberOfClass:xMetalTexture.class] ||
            ![dst isMemberOfClass:xMetalTexture.class] || src.device != self.device ||
            dst.device != self.device ||
            (src.backing == dst.backing && src.storageMode != MTLStorageModePrivate && ss == ds && sl == dl) ||
            video420::planarFormat(src.pixelFormat) || video420::planarFormat(dst.pixelFormat) ||
            src.isFramebufferOnly || dst.isFramebufferOnly ||
            src.storageMode == MTLStorageModeMemoryless || dst.storageMode == MTLStorageModeMemoryless ||
            (!sameType && !layeredPair) || src.pixelFormat != dst.pixelFormat ||
            ss >= textureSlices(src.textureType,src.arrayLength) || ds >= textureSlices(dst.textureType,dst.arrayLength) ||
            sl >= src.mipmapLevelCount || dl >= dst.mipmapLevelCount) {
            [self recordFirstEncodeError:kIOReturnBadArgument source:"blit-image-args"];
            return;
        }
        const auto sw = std::max(NSUInteger(1),src.width >> sl), sh = std::max(NSUInteger(1),src.height >> sl);
        const auto dw = std::max(NSUInteger(1),dst.width >> dl), dh = std::max(NSUInteger(1),dst.height >> dl);
        if (whole) {
            if (sw != dw || sh != dh) {
                [self recordFirstEncodeError:kIOReturnBadArgument source:"blit-image-size"];
                return;
            }
            size = MTLSizeMake(sw, sh, 1);
        }
        auto fits = [&](NSUInteger width, NSUInteger height, MTLOrigin at) {
            return !at.z && at.x < width && size.width <= width - at.x &&
                   at.y < height && size.height <= height - at.y;
        };
        if (!size.width || !size.height || size.depth != 1 || !fits(sw,sh,so) || !fits(dw,dh,target)) {
            [self recordFirstEncodeError:kIOReturnBadArgument source:"blit-image-bounds"];
            return;
        }
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        const bool cubeCopy = src.backing && dst.backing &&
            (src.backing->privateLinearCube() || dst.backing->privateLinearCube());
        const bool linearPrivatePair = src.backing && dst.backing && src.pixelFormat != MTLPixelFormatDepth32Float_Stencil8 &&
            (cubeCopy || xmetal::astcBlock(src.pixelFormat) ||
             (src.storageMode == MTLStorageModePrivate && dst.storageMode == MTLStorageModePrivate)) &&
            !src.backing->privateImageLayout() && !dst.backing->privateImageLayout();
#else
        constexpr bool cubeCopy = false, linearPrivatePair = false;
#endif
        if (linearPrivatePair && !cubeCopy && src.backing == dst.backing && ss == ds && sl == dl) {
            [self recordFirstEncodeError:kIOReturnBadArgument source:"blit-image-args"];
            return;
        }
        if (!linearPrivatePair && (src.storageMode != MTLStorageModeShared || dst.storageMode != MTLStorageModeShared)) {
            if ((ss && !(cubeCopy && src.backing->privateLinearCube())) ||
                (ds && !(cubeCopy && dst.backing->privateLinearCube()))) {
                [self recordFirstEncodeError:kIOReturnUnsupported source:"blit-image-private-slice"];
                return;
            }
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
            if (src.width > 16384 || src.height > 16384 || dst.width > 16384 || dst.height > 16384) {
                [self recordFirstEncodeError:kIOReturnUnsupported source:"blit-image-extent"];
                return;
            }
            ImageTransfer region{{uint32_t(so.x),uint32_t(so.y),uint32_t(size.width),uint32_t(size.height)},
                                 uint32_t(target.x),uint32_t(target.y),uint32_t(sl),uint32_t(dl)};
            region.srcSlice=uint32_t(ss);
            region.dstSlice=uint32_t(ds);
            if (src.pixelFormat == MTLPixelFormatDepth32Float_Stencil8) {
                if (src.storageMode != MTLStorageModePrivate || dst.storageMode != MTLStorageModePrivate ||
                    src.sampleCount != 1 || dst.sampleCount != 1 || sl || dl) {
                    [self recordFirstEncodeError:kIOReturnBadArgument source:"blit-image-ds"];
                    return;
                }
                auto work = [[xMetalDepthStencilTextureTransfer alloc] initWithSource:src destination:dst region:region];
                [self stageWork:work error:work ? kIOReturnSuccess : kIOReturnNoMemory];
                return;
            }
#if XMETAL_ESTIMATED_FRAGMENTS
            if (_retainResources && !_fences && _operations.size() > _encoderStart.operations &&
                _operations.back().copiesBefore == _copies.size() &&
                src.storageMode == MTLStorageModePrivate && dst.storageMode == MTLStorageModePrivate) {
                auto prior = _operations.back().work;
                if (object_getClass(prior) == xMetalImageTransfer.class &&
                    [(xMetalImageTransfer *)prior matchesSource:src destination:dst region:region]) return;
            }
#endif
            auto work = [[xMetalImageTransfer alloc] initWithSource:src destination:dst region:region];
            [self stageWork:work error:work ? kIOReturnSuccess : kIOReturnNoMemory];
#else
            [self recordFirstEncodeError:kIOReturnUnsupported source:"blit-image-private"];
#endif
            return;
        }
        // Bounds above use the immutable logical dimension of each owned
        // resource. Its padded allocation has already been checked in full.
        const auto block = xmetal::astcBlock(src.pixelFormat);
        auto targetSize = size;
        if (block && (!blockRegion(block,src.width,src.height,so,size) ||
                      !blockRegion(block,dst.width,dst.height,target,targetSize))) {
            [self recordFirstEncodeError:kIOReturnBadArgument source:"blit-image-block"];
            return;
        }
        const NSUInteger elem = block ? 16 : texelSize(src.pixelFormat), row = size.width * elem;
        NSUInteger sp, dp, from, to;
        if (![src mip:sl offset:&from pitch:&sp] || ![dst mip:dl offset:&to pitch:&dp]) {
            [self recordFirstEncodeError:kIOReturnBadArgument source:"blit-image-mip"];
            return;
        }
        if (ss) {
            const NSUInteger sRows = block ? block.rows(uint32_t(sh)) : sh;
            const auto slice=LinearSliceLayout::measure(sp,sRows);
            if (!slice.contains(src.backing->length(),from,ss,1)) {
                [self recordFirstEncodeError:kIOReturnBadArgument source:"blit-image-slice"];
                return;
            }
            from += ss * slice.stride;
        }
        if (ds) {
            const NSUInteger dRows = block ? block.rows(uint32_t(dh)) : dh;
            const auto slice=LinearSliceLayout::measure(dp,dRows);
            if (!slice.contains(dst.backing->length(),to,ds,1)) {
                [self recordFirstEncodeError:kIOReturnBadArgument source:"blit-image-slice"];
                return;
            }
            to += ds * slice.stride;
        }
        const NSUInteger sa = from + so.y * sp + so.x * elem;
        const NSUInteger da = to + target.y * dp + target.x * elem;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        if (cubeCopy && src.backing == dst.backing && from == to) {
            [self recordFirstEncodeError:kIOReturnBadArgument source:"blit-image-alias"];
            return;
        }
        if (cubeCopy && ((sa | da | row | sp | dp) & 3)) {
            const ImageTransfer region{{0,0,uint32_t(size.width),uint32_t(size.height)},0,0,0,0,
                                       sa,da,uint32_t(sp),uint32_t(dp)};
            auto work = [[xMetalImageTransfer alloc] initWithSource:src destination:dst region:region];
            [self stageWork:work error:work ? kIOReturnSuccess : kIOReturnNoMemory];
            return;
        }
#endif
        const bool packed = sp == row && dp == row && !(cubeCopy && src.backing == dst.backing);
        const NSUInteger count = packed ? 1 : size.height;
        if (count > maxCopies - _copies.size()) {
            [self recordFirstEncodeError:kIOReturnNoSpace source:"blit-image-space"];
            return;
        }
        try {
            for (NSUInteger i = 0; i < count; ++i)
                _copies.push_back({src.backing, sa + i * sp, dst.backing, da + i * dp,
                                   packed ? row * size.height : row});
        } catch (const std::bad_alloc &) {
            [self recordFirstEncodeError:kIOReturnNoMemory source:"blit-image-oom"];
            return;
        }
        [self trackBlitResource:src];
        [self trackBlitResource:dst];
    }
}
- (IOReturn)prepareFills
{
    // Only write the upload page here. Each destination write goes through
    // the same validated CP_MEMCPY and fence path as a normal buffer copy.
    constexpr NSUInteger page = sm8850gpu::blit::pageBytes;
    try {
        for (const auto &fill : _fills) {
            auto &pattern = _fillPages[fill.value];
            if (!pattern) {
                if (auto error = self.device.session->newBuffer(page, pattern)) return error;
                std::memset(pattern->contents(), fill.value, page);
            }
            for (size_t i = 0; i < fill.count; ++i)
                _copies[fill.first + i].source = pattern.get();
        }
    } catch (const std::bad_alloc &) {
        return kIOReturnNoMemory;
    }
    return kIOReturnSuccess;
}
- (void)endBlit
{
    @synchronized (self) {
        UnfairLockGuard recordGuard(_recordLock);
        checkState(_encoding && !_nativeEncoding, @"No active blit encoder");
        _encoding = NO;
    }
}
- (void)recordPresentation:(id<MTLDrawable>)drawable mode:(PresentMode)mode time:(CFTimeInterval)time
{
    xmetal::videotrace::note(xmetal::videotrace::PresentRequested);
    // Query external objects outside the command lock. Do not adopt a
    // foreign layer's texture, or silently collapse timed requests.
    SEL operation = mode == PresentMode::Immediate ? @selector(present) :
        mode == PresentMode::Absolute ? @selector(presentAtTime:) : @selector(presentAfterMinimumDuration:);
    bool valid = std::isfinite(time) && time >= 0 &&
                 [drawable conformsToProtocol:@protocol(MTLDrawable)] && [drawable respondsToSelector:operation];
    if (valid && [drawable conformsToProtocol:@protocol(CAMetalDrawable)]) {
        id texture = [(id<CAMetalDrawable>)drawable texture];
        valid = object_getClass(texture) == xMetalTexture.class && [(xMetalTexture *)texture device] == self.device;
    }
    @synchronized (self) {
        [self checkMutable];
        checkState(!_encoding, @"End encoding before requesting presentation");
        for (const auto &p : _presentations) if (p.drawable == drawable) valid = false;
        if (!valid) {
            [self recordFirstEncodeError:kIOReturnBadArgument source:"present-args"];
            return;
        }
        try { _presentations.push_back({drawable, mode, time}); }
        catch (const std::bad_alloc &) {
            [self recordFirstEncodeError:kIOReturnNoMemory source:"present-oom"];
        }
    }
}
- (void)presentDrawable:(id<MTLDrawable>)drawable
{
    [self recordPresentation:drawable mode:PresentMode::Immediate time:0];
}
- (void)presentDrawable:(id<MTLDrawable>)drawable atTime:(CFTimeInterval)time
{
    [self recordPresentation:drawable mode:PresentMode::Absolute time:time];
}
- (void)presentDrawable:(id<MTLDrawable>)drawable afterMinimumDuration:(CFTimeInterval)duration
{
    [self recordPresentation:drawable mode:PresentMode::MinimumDuration time:duration];
}
- (void)addScheduledHandler:(xMetalCommandBufferHandler)handler
{
    @synchronized (self) {
        // QuartzCore transfers its submitted callbacks after a partial queue drain.
        if (!_deferredCallbacks) [self checkMutable];
        if (_state >= MTLCommandBufferStatusScheduled && !_publishingSurface) {
            if (!_didSchedule) return;
            dispatch_group_t sched = [self scheduledGroupLocked];
            dispatch_group_t comp = [self completedGroupLocked];
            dispatch_group_enter(comp);
            [_commandQueue beginScheduledCallback];
            dispatch_group_enter(sched);
            [_commandQueue enqueueScheduled:^{
                @autoreleasepool {
                    HandlerScope scope(self, Phase::Scheduled);
                    handler(self);
                    dispatch_group_leave(comp);
                    dispatch_group_leave(sched);
                    [self->_commandQueue endScheduledCallback];
                }
            }];
            return;
        }
        if (!_scheduledHandlers) _scheduledHandlers = [NSMutableArray array];
        [_scheduledHandlers addObject:[handler copy]];
    }
}
- (void)addCompletedHandler:(xMetalCommandBufferHandler)handler
{
    @synchronized (self) {
        [self checkMutable];
        if (!_completedHandlers) _completedHandlers = [NSMutableArray array];
        [_completedHandlers addObject:[handler copy]];
    }
}
- (void)reserve
{
    _slot = [xMetalSlot new];
    [_commandQueue reserve:_slot];
    _state = MTLCommandBufferStatusEnqueued;
}
- (void)enqueue
{
    @synchronized (self) {
        checkState(_state == MTLCommandBufferStatusNotEnqueued, @"Already enqueued");
        [self reserve];
    }
}
- (void)commit
{
    [self commitToQueue:nil];
}
- (BOOL)commitToQueue:(dispatch_semaphore_t)submitted
{
    xmetal::videotrace::note(xmetal::videotrace::Commit);
    dispatch_group_t gate = nil;
    BOOL drained;
    @synchronized (self) {
        {
            UnfairLockGuard recordGuard(_recordLock);
            [self checkMutable];
            checkState(!_encoding, @"End encoding before commit");
            if (_state == MTLCommandBufferStatusNotEnqueued) [self reserve];
            // A reserved slot can hold back the ready FIFO past a producer's
            // failure. Arm waits at commit, but consume them only at their
            // recorded positions. Metal 4 queue waits are already armed.
            if (_events && !_encodeError) try {
                for (auto &p : _events->points) if (!p.signal && !p.wait)
                    p.wait = SharedEvents::arm(p.event, p.value, false);
            } catch (const std::bad_alloc &) {
                [self recordFirstEncodeError:kIOReturnNoMemory source:"commit-events-oom"];
            }
#if defined(XMETAL_DRIVER_BUNDLE)
            if (_kernel.compositor.created) {
                _kernel.compositor.syncSubmit=submitted != nil;
                _kernel.compositor.committed=clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            }
#endif
            _state = MTLCommandBufferStatusCommitted;
        }
        drained = [_commandQueue publish:_slot buffer:self submitted:submitted inlineGate:&gate];
        _deferredCallbacks = submitted && !drained;
    }
    if (gate) {
#if defined(XMETAL_DRIVER_BUNDLE)
        _kernel.compositor.inlineSubmit=true;
#endif
        [self executeBatch:gate];
    }
    else if (submitted && drained) dispatch_semaphore_wait(submitted, DISPATCH_TIME_FOREVER);
    return drained;
}
- (void)submitted:(uint64_t)fence result:(IOReturn)result
{
    BOOL fast = NO;
    @synchronized (self) {
        // An event can split a single command into multiple real receipts.
        // Publish the latest fence, but schedule the application only once.
        if (fence) _fence = fence;
        if (result) {
            // An accepted command still has a scheduled callback. Publish
            // the known error before handing the command to that callback.
            _failure = [self failureWithCode:result];
            _state = MTLCommandBufferStatusError;
        }
        if (_didSchedule) return;
        _didSchedule = YES;
        if (!result) _state = MTLCommandBufferStatusScheduled;
        fast = !_scheduledHandlers.count && !_deferredCallbacks && !_commandQueue.hasPendingScheduled;
        if (_publishingSurface) return; // Its retirement slot forwards the callback.
        if (!fast) {
            [_commandQueue beginScheduledCallback];
            [_commandQueue enqueueScheduled:^{ [self deliverScheduled:fence]; }];
        }
    }
    if (fast) {
#if defined(XMETAL_DRIVER_BUNDLE)
        if (fence) {
            static dispatch_once_t first;
            dispatch_once(&first, ^{
                os_log(OS_LOG_DEFAULT, "xMetal submitted fence=%{public}llu ops=%{public}zu copies=%{public}zu",
                       (unsigned long long)fence, self->_operations.size(), self->_copies.size());
            });
        }
#endif
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_ICON_TRACE_TEST)
        icontrace::stage(self->_kernel.iconSequence.load(std::memory_order_acquire),
                         "scheduled", fence != 0);
#endif
        [self markScheduledDone];
        return;
    }
}
- (void)deliverScheduled:(uint64_t)fence
{
    @autoreleasepool {
#if defined(XMETAL_DRIVER_BUNDLE)
        if (fence) {
            static dispatch_once_t first;
            dispatch_once(&first, ^{
                os_log(OS_LOG_DEFAULT, "xMetal submitted fence=%{public}llu ops=%{public}zu copies=%{public}zu",
                       (unsigned long long)fence, self->_operations.size(), self->_copies.size());
            });
        }
#endif
        HandlerScope scope(self, Phase::Scheduled);
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_ICON_TRACE_TEST)
        icontrace::stage(self->_kernel.iconSequence.load(std::memory_order_acquire),
                         "scheduled", fence != 0);
#endif
        for (xMetalCommandBufferHandler handler in self->_scheduledHandlers) handler(self);
        self->_scheduledHandlers = nil;
        [self markScheduledDone];
        [self->_commandQueue endScheduledCallback];
    }
}
- (void)finishCompletion:(IOReturn)retired runHandlers:(BOOL)runHandlers
{
    IOReturn outcome = retired;
    if (runHandlers) {
        // Wait only for this command's scheduled handlers. A
        // later scheduled handler may wait on this completion.
        dispatch_group_t sched = nil;
        @synchronized (self) {
            if (!self->_scheduledDone) sched = [self scheduledGroupLocked];
            else sched = self->_scheduled;
        }
        if (sched) dispatch_group_wait(sched, DISPATCH_TIME_FOREVER);
        HandlerScope scope(self, Phase::Completed);
        // The display server has no importable native fence yet.
        // Reuse this queue's existing retirement, without waiting
        // on the submit worker or synthesizing a display timestamp.
        if (!outcome && self.status == MTLCommandBufferStatusScheduled) {
            @try {
                for (const auto &p : self->_presentations) p.forward();
                if (!self->_presentations.empty()) xmetal::videotrace::note(xmetal::videotrace::PresentForwarded);
            } @catch (NSException *) {
                outcome = kIOReturnIOError;
            }
        }
        if (outcome) {
            [self reportFailure:(retired ? "retire" : "present") error:outcome
                             op:0 source:(retired ? "retire" : "present")];
        }
        @synchronized (self) {
            if (self->_state != MTLCommandBufferStatusError) {
                self->_failure = outcome ? [self failureWithCode:outcome] : nil;
                self->_state = outcome ? MTLCommandBufferStatusError
                                       : MTLCommandBufferStatusCompleted;
            }
        }
        self->_presentations.clear();
        self->_resident = nil;
        self->_residency = nil;
        self->_responsibleTasks = nil;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_ICON_TRACE_TEST)
        icontrace::stage(self->_kernel.iconSequence.load(std::memory_order_acquire),
                         "completed", !outcome);
#endif
        for (xMetalCommandBufferHandler handler in self->_completedHandlers) handler(self);
        self->_completedHandlers = nil;
        self->_operations.clear();
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        self->_transforms.clear();
#endif
        [self resetInlineArena];
        self->_copies.clear();
        self->_fills.clear();
        self->_fillPages.clear();
        [self->_retained removeAllObjects];
        self->_borrowed.clear();
        [self->_commandQueue finishCommand];
        [self markCompletedDone];
        [self->_commandQueue endCompletedCallback];
        return;
    }
    if (outcome) {
        [self reportFailure:"retire" error:outcome op:0 source:"retire"];
    }
    @synchronized (self) {
        if (self->_state != MTLCommandBufferStatusError) {
            self->_failure = outcome ? [self failureWithCode:outcome] : nil;
            self->_state = outcome ? MTLCommandBufferStatusError
                                   : MTLCommandBufferStatusCompleted;
        }
    }
    self->_presentations.clear();
    self->_resident = nil;
    self->_residency = nil;
    self->_responsibleTasks = nil;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_ICON_TRACE_TEST)
    icontrace::stage(self->_kernel.iconSequence.load(std::memory_order_acquire),
                     "completed", !outcome);
#endif
    self->_operations.clear();
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    self->_transforms.clear();
#endif
    [self resetInlineArena];
    self->_copies.clear();
    self->_fills.clear();
    self->_fillPages.clear();
    [self->_retained removeAllObjects];
    self->_borrowed.clear();
    [self->_commandQueue finishCommand];
    [self markCompletedDone];
}
- (void)reportFailure:(const char *)stage error:(IOReturn)error op:(size_t)op source:(const char *)source
{
    if (!error) return;
    @synchronized (self) {
        if (_failureReported) return;
        _failureReported = YES;
        _failureStage = stage;
    }
#if defined(XMETAL_DRIVER_BUNDLE)
    commandFailure(stage, error, _operations.size(), _copies.size(), op, source ?: "-");
#else
    (void)op;
    (void)source;
#endif
}
#if !defined(XMETAL_DRIVER_BUNDLE)
- (const char *)failureStage
{
    @synchronized (self) { return _failureStage; }
}
#endif
- (IOReturn)executeMixed:(Completion &)done ticket:(Session::Ticket &)ticket notice:(SubmissionNotice)notice
                   empty:(bool &)empty
{
    // The command retains native backing stores through retirement while
    // the temporary Objective-C snapshot ends before entering the driver.
    _splitPending = NO;
    Session::Batch batch(*self.device.session);
    @autoreleasepool {
        NSMutableArray *resolved = nil;
        if (!_retainResources) {
            resolved = [NSMutableArray array];
            if (auto error = _borrowed.acquire(self.device, resolved, _pins)) {
                [self reportFailure:"acquire" error:error op:0 source:"borrowed"];
                return error;
            }
            if (!_fills.empty() && _fillPages.empty()) {
                if (auto error = [self prepareFills]) {
                    [self reportFailure:"fills" error:error op:0 source:"fills"];
                    return error;
                }
            }
        }
        const auto *stop = _events ? _events->boundary() : nullptr;
        const size_t last = stop ? stop->operations : _operations.size();
        const size_t limit = stop ? stop->copies : _copies.size();
        const size_t firstOp = _events ? _events->operations : _resumeOp;
        size_t start = _events ? _events->copies : _resumeCopy;
        size_t cut = _events ? _events->cut : _resumeCut;
        if (auto error = batch.reserve(last - firstOp)) {
            [self reportFailure:"reserve" error:error op:firstOp source:"operations"];
            return error;
        }
        auto appendError = [&](IOReturn error, size_t i, const char *source) -> IOReturn {
            if (error == kXMetalBatchSplitRequired) {
                // Never park without an issue gate. A future work class that
                // forgets to declare a split must fail before issuing its prefix.
                if (!batch.empty() && _issued) {
                    _splitPending = YES;
                    _resumeOp = i;
                    _resumeCopy = start;
                    _resumeCut = cut;
                    return kIOReturnSuccess;
                }
                error = kIOReturnBadArgument;
            }
            [self reportFailure:"append" error:error op:i source:source];
            return error;
        };
        auto flush = [&](size_t end, size_t opIndex) -> IOReturn {
            if (end < start || end > limit) {
                [self reportFailure:"blit" error:kIOReturnBadArgument op:opIndex source:"blit-range"];
                return kIOReturnBadArgument;
            }
            if (end == start) return kIOReturnSuccess;
            auto result = batch.blit(_copies.data() + start, end - start);
            if (result == kXMetalBatchSplitRequired) return appendError(result, opIndex, "blit");
            start = end;
            if (result) [self reportFailure:"blit" error:result op:opIndex source:"blit"];
            return result;
        };
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        // A retained draw-only command has one immutable residency scope.
        // Preserve the original operation indices for split/retry and errors.
        if (!_events && !_fences && _copies.empty() && _plainTransforms == _operations.size()) {
            ArgumentResidency residency(_resident);
            for (size_t i = firstOp; i < last; ++i) {
                const auto &op = _operations[i];
                batch.setEncoderIndex(op.encoder);
                if (auto status = TransformStore::append(*op.transform, batch)) {
                    if (auto error = appendError(status, i, "xMetalTransformDraw")) return error;
                    break;
                }
            }
        } else
#endif
        for (size_t i = firstOp; i <= last; ++i) {
            while (_fences && cut < _fences->boundaries.size() &&
                   _fences->boundaries[cut].operations == i && _fences->boundaries[cut].copies <= limit) {
                if (auto error = flush(_fences->boundaries[cut].copies, i)) return error;
                if (_splitPending) break;
                ++cut;
                batch.encoderBoundary();
            }
            if (_splitPending || i == last) break;
            const auto &op = _operations[i];
            if (auto error = flush(op.copiesBefore, i)) return error;
            if (_splitPending) break;
            batch.setEncoderIndex(op.encoder);
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
            if (op.transform) {
                ArgumentResidency residency(op.metal4Residency ?: _resident, bool(op.metal4Residency));
                if (auto status = TransformStore::append(*op.transform, batch)) {
                    if (auto error = appendError(status, i, "xMetalTransformDraw")) return error;
                    break;
                }
                continue;
            }
#endif
            if (!op.work && !op.resolve) {
                [self reportFailure:"missing-op" error:kIOReturnBadArgument op:i source:"missing-op"];
                return kIOReturnBadArgument;
            }
            id<xMetalRecordedWork> work = op.work ?: op.resolve(resolved);
            if (!work) {
                [self reportFailure:"resolve-op" error:kIOReturnNoMemory op:i source:"resolve-op"];
                return kIOReturnNoMemory;
            }
            ArgumentResidency residency(op.metal4Residency ?: _resident,op.metal4Residency && op.work);
            if (auto status = [work appendToBatch:batch]) {
                if (auto error = appendError(status, i, object_getClassName(work))) return error;
                break;
            }
        }
        if (!_splitPending) {
            if (auto error = flush(limit, last)) return error;
            if (_events) _events->cut = cut;
        }
    }
    if ((empty=batch.empty())) return kIOReturnSuccess;
#if defined(XMETAL_DRIVER_BUNDLE)
    if (_kernel.compositor.created) {
        _kernel.compositor.recorded=_operations.size();
        _kernel.compositor.expanded=batch.operationCount();
    }
#endif
    if (self.device.session->concurrentWait())
        return batch.submit(1000000000ULL, ticket, notice);
    return batch.execute(1000000000ULL, done, notice);
}
- (void)executeBatch:(dispatch_group_t)issued
{
#if defined(XMETAL_DRIVER_BUNDLE)
    if (_kernel.compositor.created) {
        _kernel.compositor.dispatched=clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    }
#endif
    _issued = issued;
    IOReturn result = _encodeError;
    if (!result && _fences) result = _fences->validate();
    const auto preceding = _operations.empty() ? 0 : _operations.back().copiesBefore;
    const size_t count = _operations.size() + _blitRuns + (_copies.size() != preceding);
    if (!result && count > xmetal::maxCommandOperations) result = kIOReturnNoSpace;
    [self executeSegment:result];
}
- (void)executeSegment:(IOReturn)result
{
    // The prior prefix (if any) has retired. Consume only events at this
    // position. Waiting parks the continuation, never a worker, a retirement
    // queue, a session lock or the application's callback target.
    while (!result && _events) {
        auto p = _events->boundary();
        if (!p || p->operations != _events->operations || p->copies != _events->copies) break;
        if (p->signal) {
            result = EventPlan::signal(*p);
        } else {
            if (dispatch_group_wait(p->wait->ready, DISPATCH_TIME_NOW)) {
                [_commandQueue resume:self after:p->wait->ready];
                return;
            }
            result = p->wait->status.load(std::memory_order_acquire);
            if (!result && !_retainResources && !p->event) result = kIOReturnBadArgument;
        }
        if (!result) ++_events->next;
    }
    Completion done{};
    Session::Ticket ticket;
    auto stop = _events ? _events->boundary() : nullptr;
    bool empty = _events ? _events->operations == _operations.size() && _events->copies == _copies.size()
                         : _resumeOp == _operations.size() && _resumeCopy == _copies.size();
    if (!result && empty && !_retainResources)
        result = _borrowed.acquire(self.device, [NSMutableArray array], _pins);
    if (!result && !empty && _retainResources && !_fills.empty() && _fillPages.empty())
        result = [self prepareFills];
    if (result) {
        [self reportFailure:(_encodeError ? "encode" : "prepare") error:result
                         op:(_encodeError ? _encodeErrorOp : 0)
                     source:(_encodeError ? _encodeErrorSource : "prepare")];
    }
    if (!result) {
        const SubmissionNotice notice{acceptedSubmission, (__bridge void *)self, &_kernel};
        if (!empty && (_events || _fences || self.device.session->concurrentWait() ||
                       !_retainResources || !_operations.empty())) {
            // A single draw uses exactly the same resident-code contract
            // as a batch. No Metal command can trigger a one-shot upload.
            result = [self executeMixed:done ticket:ticket notice:notice empty:empty];
        } else if (!empty) {
            result = self.device.session->execute(_copies.data(), _copies.size(), 1000000000ULL, done, notice);
        }
#if defined(XMETAL_DRIVER_BUNDLE)
        if (!result && !empty && _kernel.compositor.created)
            reportCompositor(_kernel.compositor,bool(_events) || _splitPending);
#endif
        if (!result && empty && !stop) [self submitted:0 result:kIOReturnSuccess];
        if (!empty && !result && !ticket && (!done.retired || !done.fence)) result = kIOReturnNotReady;
        if (result) [self reportFailure:"submit" error:result op:0 source:"submit"];
    }
    // Reserve the scheduled position of a rejected buffer immediately.
    // A later submission must not bypass that position while an earlier
    // GPU job is still pending on the retirement queue.
    // A direct/staged IOSurface publication defers scheduled notification until
    // retirement finishes syncSurfaces(true) on the retirement queue (without
    // blocking Session::lock_ or _worker).
    bool deferredSchedule = false;
    bool didSchedule;
    @synchronized (self) {
        didSchedule = _didSchedule;
        if (!result && ticket && !didSchedule) {
            _publishingSurface = deferredSchedule = true;
            [_commandQueue beginScheduledCallback];
            [_commandQueue beginPublication];
        }
    }
    if ((result || !empty || !stop) && !didSchedule && !deferredSchedule) {
        if (!result) result = kIOReturnNotReady;
        [self reportFailure:"submit" error:result op:0 source:"submit"];
        // commitAndWaitUntilSubmitted must observe the rejection even if an
        // earlier scheduled handler is blocked (or is the submitting caller).
        BOOL fastReject = NO;
        @synchronized (self) {
            _failure = [self failureWithCode:result];
            _state = MTLCommandBufferStatusError;
            fastReject = !_commandQueue.hasPendingScheduled;
            if (fastReject) _scheduledHandlers = nil;
            else [_commandQueue beginScheduledCallback];
        }
        if (fastReject) {
            [self markScheduledDone];
        } else {
            [_commandQueue enqueueScheduled:^{
                @autoreleasepool {
                    self->_scheduledHandlers = nil;
                    [self markScheduledDone];
                    [self->_commandQueue endScheduledCallback];
                }
            }];
        }
    }
    // Empty commands and errors occupy the same FIFO as accepted jobs.
    // Waiting never runs on the submission or application callback queue.
    const bool split = !result && _splitPending;
    const bool prefix = !result && (stop || split);
    auto issued = _issued;
    [_commandQueue retireInOrder:^{
        @autoreleasepool {
            IOReturn retired = result;
            if (ticket) {
                Completion completed{};
                retired = self.device.session->retire(ticket, completed);
                if (!retired && (!completed.retired || !completed.fence ||
                                 completed.fence != self.submittedFence))
                    retired = kIOReturnNotReady;
                if (deferredSchedule) {
                    @synchronized (self) {
                        self->_publishingSurface = NO;
                        if (!self->_didSchedule) {
                            if (!retired) retired = kIOReturnNotReady;
                            self->_failure = [self failureWithCode:retired];
                            self->_state = MTLCommandBufferStatusError;
                            self->_scheduledHandlers = nil;
                        }
                        const auto fence = self->_fence;
                        [self->_commandQueue finishPublication:^{
                            if (fence) [self deliverScheduled:fence];
                            else {
                                [self markScheduledDone];
                                [self->_commandQueue endScheduledCallback];
                            }
                        }];
                    }
                }
            }
            self->_pins = {};
            if (prefix && !retired) {
                if (split) {
                    if (self->_events) {
                        self->_events->operations = self->_resumeOp;
                        self->_events->copies = self->_resumeCopy;
                        self->_events->cut = self->_resumeCut;
                    }
                } else {
                    self->_events->operations = stop->operations;
                    self->_events->copies = stop->copies;
                }
                [self->_commandQueue resume:self after:nil];
                return;
            }
            if (self->_events) {
                if (retired) self->_events->fail(retired);
                self->_events.reset();
            }
            if (self->_fences) {
                self->_fences->complete(retired);
                self->_fences.reset();
            }
            if (prefix) dispatch_group_leave(issued); // A failed prefix has no continuation.
            BOOL fastComplete = NO;
            if (!self->_completedHandlers.count && self->_presentations.empty() &&
                !self->_commandQueue.hasPendingCompleted) {
                @synchronized (self) {
                    const bool schedReady = self->_scheduledDone &&
                        (!self->_scheduled || !dispatch_group_wait(self->_scheduled, DISPATCH_TIME_NOW));
                    fastComplete = schedReady && !self->_deferredCallbacks;
                }
            }
            if (fastComplete) {
                [self finishCompletion:retired runHandlers:NO];
                return;
            }
            [self->_commandQueue beginCompletedCallback];
            dispatch_async(self->_commandQueue.completionCallbacks, ^{
                @autoreleasepool {
                    [self finishCompletion:retired runHandlers:YES];
                }
            });
        }
    }];
    // Later commands are free to issue only once the final receipt (or
    // rejection) has taken its place in the retirement FIFO.
    if (!prefix && issued) dispatch_group_leave(issued);
}
- (void)beginWait
{
    @synchronized (self) {
        checkState(_state >= MTLCommandBufferStatusCommitted, @"Commit before waiting");
        if (active.command != (__bridge const void *)self) _deferredCallbacks = NO;
    }
}
- (void)waitUntilScheduled
{
    [self beginWait];
    if (active.command == (__bridge const void *)self) return;
    dispatch_group_t sched = nil;
    @synchronized (self) {
        if (_scheduledDone && (!_scheduled || !dispatch_group_wait(_scheduled, DISPATCH_TIME_NOW))) return;
        sched = [self scheduledGroupLocked];
    }
    if (active.queue == (__bridge const void *)_commandQueue) {
        if (active.phase == Phase::Scheduled) {
            checkState(!dispatch_group_wait(sched, DISPATCH_TIME_NOW),
                       @"A scheduled handler cannot wait for another pending handler on its own queue");
        } else {
            [_commandQueue waitAcrossCallbacks:sched];
        }
        return;
    }
    dispatch_group_wait(sched, DISPATCH_TIME_FOREVER);
}
- (void)waitUntilCompleted
{
    [self beginWait];
    if (active.command == (__bridge const void *)self) {
        checkState(active.phase == Phase::Completed,
                   @"A scheduled handler cannot block its own completion callback");
        return;
    }
    if (active.queue == (__bridge const void *)_commandQueue) {
        if (active.phase == Phase::Completed) {
            bool done = false;
            @synchronized (self) {
                done = _completedDone && (!_completed || !dispatch_group_wait(_completed, DISPATCH_TIME_NOW));
            }
            checkState(done,
                       @"A completion handler cannot wait for a later completion on its own queue");
            return;
        }
        bool schedDone = false;
        dispatch_group_t comp = nil;
        @synchronized (self) {
            schedDone = _scheduledDone && (!_scheduled || !dispatch_group_wait(_scheduled, DISPATCH_TIME_NOW));
            if (schedDone && !(_completedDone && (!_completed || !dispatch_group_wait(_completed, DISPATCH_TIME_NOW))))
                comp = [self completedGroupLocked];
        }
        checkState(schedDone,
                   @"A scheduled handler cannot wait for a command pending on its own queue");
        if (comp) [_commandQueue waitAcrossCallbacks:comp];
        return;
    }
    dispatch_group_t comp = nil;
    @synchronized (self) {
        if (_completedDone && (!_completed || !dispatch_group_wait(_completed, DISPATCH_TIME_NOW))) return;
        comp = [self completedGroupLocked];
    }
    dispatch_group_wait(comp, DISPATCH_TIME_FOREVER);
}
@end

#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
#include "System/MetalIO.inc"
#endif

@implementation xMetalBlitCommandEncoder {
    uint64_t _traceID;
    xMetalCommandBuffer *_owner;
    NSMutableArray<NSString *> *_debugGroups;
    NSString *_signpost;
}
- (void)checkActive { checkState(_owner != nil, @"Blit encoder already ended"); }
#include "System/EncoderCommands.inc"
- (void)optimizeContentsForGPUAccess:(xMetalTexture *)texture
{
    [self optimizeContentsForGPUAccess:texture slice:0 level:0];
}
- (void)optimizeContentsForGPUAccess:(xMetalTexture *)texture slice:(NSUInteger)slice level:(NSUInteger)level
{
    [self checkActive];
    if (object_getClass(texture) != xMetalTexture.class || texture.device != self.device ||
        slice >= texture.arrayLength || level >= texture.mipmapLevelCount ||
        texture.isFramebufferOnly || texture.storageMode == MTLStorageModeMemoryless) {
        [_owner recordEncoderError:kIOReturnBadArgument];
        return;
    }
    // FDL layouts are fixed at allocation. Do not relocate a shared IOSurface.
    [_owner trackEncoderResource:texture];
}
- (void)optimizeContentsForCPUAccess:(xMetalTexture *)texture
{
    [self optimizeContentsForCPUAccess:texture slice:0 level:0];
}
- (void)optimizeContentsForCPUAccess:(xMetalTexture *)texture slice:(NSUInteger)slice level:(NSUInteger)level
{
    [self optimizeContentsForGPUAccess:texture slice:slice level:level];
    if (object_getClass(texture) == xMetalTexture.class && texture.storageMode == MTLStorageModeShared)
        [_owner recordQueueBarrier];
}
- (instancetype)initWithBuffer:(xMetalCommandBuffer *)buffer
{
    if (!buffer) return nil;
#if defined(XMETAL_DRIVER_BUNDLE)
    if ((self = [super initWithCommandBuffer:buffer])) {
#else
    if ((self = [super init])) {
#endif
        _traceID = xMetalNextTraceObjectID();
        _owner = buffer;
        _device = buffer.device;
    }
    return self;
}
- (uint64_t)globalTraceObjectID { return _traceID; }
- (NSUInteger)getType { return 2; }
- (uint64_t)getDriverUniqueID { return _traceID; }
- (id<MTLCommandBuffer>)commandBuffer { return (id<MTLCommandBuffer>)_owner; }
- (void)copyFromBuffer:(xMetalBuffer *)src sourceOffset:(NSUInteger)srcOffset
              toBuffer:(xMetalBuffer *)dst destinationOffset:(NSUInteger)dstOffset size:(NSUInteger)size
{
    checkState(_owner != nil, @"Blit encoder already ended");
    [_owner recordSource:src at:srcOffset destination:dst at:dstOffset length:size];
}
- (void)copyFromBuffer:(xMetalBuffer *)src sourceOffset:(NSUInteger)offset
     sourceBytesPerRow:(NSUInteger)stride sourceBytesPerImage:(NSUInteger)imageBytes
            sourceSize:(MTLSize)size toTexture:(xMetalTexture *)dst
      destinationSlice:(NSUInteger)slice destinationLevel:(NSUInteger)level
     destinationOrigin:(MTLOrigin)origin
{
    checkState(_owner != nil, @"Blit encoder already ended");
    [_owner recordTexture:dst slice:slice level:level origin:origin size:size buffer:src
                  offset:offset stride:stride imageBytes:imageBytes upload:YES options:MTLBlitOptionNone];
}
- (void)copyFromTexture:(xMetalTexture *)src sourceSlice:(NSUInteger)slice
            sourceLevel:(NSUInteger)level sourceOrigin:(MTLOrigin)origin sourceSize:(MTLSize)size
               toBuffer:(xMetalBuffer *)dst destinationOffset:(NSUInteger)offset
 destinationBytesPerRow:(NSUInteger)stride destinationBytesPerImage:(NSUInteger)imageBytes
{
    checkState(_owner != nil, @"Blit encoder already ended");
    [_owner recordTexture:src slice:slice level:level origin:origin size:size buffer:dst
                  offset:offset stride:stride imageBytes:imageBytes upload:NO options:MTLBlitOptionNone];
}
- (void)copyFromBuffer:(xMetalBuffer *)src sourceOffset:(NSUInteger)offset
     sourceBytesPerRow:(NSUInteger)stride sourceBytesPerImage:(NSUInteger)imageBytes
            sourceSize:(MTLSize)size toTexture:(xMetalTexture *)dst
      destinationSlice:(NSUInteger)slice destinationLevel:(NSUInteger)level
     destinationOrigin:(MTLOrigin)origin options:(MTLBlitOption)options
{
    checkState(_owner != nil, @"Blit encoder already ended");
    [_owner recordTexture:dst slice:slice level:level origin:origin size:size buffer:src
                  offset:offset stride:stride imageBytes:imageBytes upload:YES options:options];
}
- (void)copyFromTexture:(xMetalTexture *)src sourceSlice:(NSUInteger)slice
            sourceLevel:(NSUInteger)level sourceOrigin:(MTLOrigin)origin sourceSize:(MTLSize)size
               toBuffer:(xMetalBuffer *)dst destinationOffset:(NSUInteger)offset
 destinationBytesPerRow:(NSUInteger)stride destinationBytesPerImage:(NSUInteger)imageBytes options:(MTLBlitOption)options
{
    checkState(_owner != nil, @"Blit encoder already ended");
    [_owner recordTexture:src slice:slice level:level origin:origin size:size buffer:dst
                  offset:offset stride:stride imageBytes:imageBytes upload:NO options:options];
}
- (void)copyFromTexture:(xMetalTexture *)src sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl
           sourceOrigin:(MTLOrigin)so sourceSize:(MTLSize)size toTexture:(xMetalTexture *)dst
       destinationSlice:(NSUInteger)ds destinationLevel:(NSUInteger)dl destinationOrigin:(MTLOrigin)target
{
    checkState(_owner != nil, @"Blit encoder already ended");
    [_owner recordImage:src slice:ss level:sl origin:so size:size
                   into:dst slice:ds level:dl origin:target whole:NO valid:YES];
}
- (void)copyFromTexture:(xMetalTexture *)src sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl
              toTexture:(xMetalTexture *)dst destinationSlice:(NSUInteger)ds destinationLevel:(NSUInteger)dl
             sliceCount:(NSUInteger)slices levelCount:(NSUInteger)levels
{
    checkState(_owner != nil, @"Blit encoder already ended");
    const auto zero = MTLOriginMake(0, 0, 0);
    const bool trusted = object_getClass(src) == xMetalTexture.class && object_getClass(dst) == xMetalTexture.class;
    const auto sourceSlices=trusted ? textureSlices(src.textureType,src.arrayLength) : 0;
    const auto destinationSlices=trusted ? textureSlices(dst.textureType,dst.arrayLength) : 0;
    const bool valid = trusted && slices && levels && levels <= 15 &&
                       sl <= 15 - levels && dl <= 15 - levels &&
                       ss < sourceSlices && slices <= sourceSlices - ss &&
                       ds < destinationSlices && slices <= destinationSlices - ds;
    if (!valid) {
        [_owner recordImage:src slice:ss level:sl origin:zero size:MTLSizeMake(0,0,0)
                       into:dst slice:ds level:dl origin:zero whole:YES valid:NO];
        return;
    }
    for (NSUInteger s = 0; s < slices; ++s) {
        for (NSUInteger i = 0; i < levels; ++i) {
            [_owner recordImage:src slice:ss+s level:sl+i origin:zero size:MTLSizeMake(0,0,0)
                           into:dst slice:ds+s level:dl+i origin:zero whole:YES valid:YES];
        }
    }
}
- (void)generateMipmapsForTexture:(xMetalTexture *)texture
{
    checkState(_owner != nil, @"Blit encoder already ended");
    [_owner recordMipmaps:texture];
}
- (void)copyFromTexture:(xMetalTexture *)src toTexture:(xMetalTexture *)dst
{
    const bool trusted = object_getClass(src) == xMetalTexture.class && object_getClass(dst) == xMetalTexture.class;
    const NSUInteger slices = trusted ? textureSlices(src.textureType,src.arrayLength) : 0;
    const bool valid = trusted && src.mipmapLevelCount == dst.mipmapLevelCount &&
                       slices == textureSlices(dst.textureType,dst.arrayLength);
    const NSUInteger levels = valid ? src.mipmapLevelCount : 0;
    [self copyFromTexture:src sourceSlice:0 sourceLevel:0 toTexture:dst destinationSlice:0
         destinationLevel:0 sliceCount:slices levelCount:levels];
}
- (void)fillBuffer:(xMetalBuffer *)buffer range:(NSRange)range value:(uint8_t)value
{
    checkState(_owner != nil, @"Blit encoder already ended");
    [_owner recordFill:buffer range:range value:value];
}
- (void)updateFence:(xMetalFence *)fence
{
    checkState(_owner != nil, @"Blit encoder already ended");
    [_owner recordFence:fence update:YES];
}
- (void)waitForFence:(xMetalFence *)fence
{
    checkState(_owner != nil, @"Blit encoder already ended");
    [_owner recordFence:fence update:NO];
}
- (void)endEncoding
{
    checkState(_owner != nil, @"Blit encoder already ended");
    [_owner recordEncoderLabel:self.label];
    [_owner endBlit];
    _owner = nil;
#if defined(XMETAL_DRIVER_BUNDLE)
    [super endEncoding];
#endif
}
- (void)sampleCountersInBuffer:(id<MTLCounterSampleBuffer>)samples atSampleIndex:(NSUInteger)i withBarrier:(BOOL)b
{
    [self checkActive];
    [_owner recordTimestamp:samples index:i barrier:b];
}
- (void)resolveCounters:(id<MTLCounterSampleBuffer>)samples inRange:(NSRange)r
       destinationBuffer:(id<MTLBuffer>)destination destinationOffset:(NSUInteger)offset
{
    [self checkActive];
    auto storage=(xMetalCounterStorage *)samples;
    if (object_getClass(samples)!=xMetalCounterSampleBuffer.class || ![storage valid:r] ||
        storage.storage.device!=self.device || (offset&7)) {
        [_owner recordEncoderError:kIOReturnBadArgument];
        return;
    }
    if (!r.length) return;
    [self copyFromBuffer:storage.storage sourceOffset:8*r.location toBuffer:(id)destination
       destinationOffset:offset size:8*r.length];
}
- (void)getTextureAccessCounters:(id<MTLTexture>)texture region:(MTLRegion)region mipLevel:(NSUInteger)mipLevel
                           slice:(NSUInteger)slice resetCounters:(BOOL)resetCounters
                  countersBuffer:(id<MTLBuffer>)countersBuffer countersBufferOffset:(NSUInteger)countersBufferOffset
{
    (void)texture; (void)region; (void)mipLevel; (void)slice; (void)resetCounters;
    (void)countersBuffer; (void)countersBufferOffset;
    [self checkActive];
    [NSException raise:NSInvalidArgumentException format:@"Texture access counters require a sparse texture"];
}
- (void)resetTextureAccessCounters:(id<MTLTexture>)texture region:(MTLRegion)region
                          mipLevel:(NSUInteger)mipLevel slice:(NSUInteger)slice
{
    (void)texture; (void)region; (void)mipLevel; (void)slice;
    [self checkActive];
    [NSException raise:NSInvalidArgumentException format:@"Texture access counters require a sparse texture"];
}
@end

#include "System/ResourceState.inc"
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
#include "System/Tensor.inc"
#include "System/Metal4.inc"
#include "System/Indirect.inc"
#include "System/SPIAdoption.inc"
#endif
