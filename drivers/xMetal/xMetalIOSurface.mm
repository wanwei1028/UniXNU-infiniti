// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "System/VideoTrace.hpp"
#if defined(XMETAL_SURFACE_TRACE_TEST)
#include <cstdio>
#endif
#if __has_include("System/LibraryTrace.hpp")
#include "System/LibraryTrace.hpp"
#endif
#import "xMetalIOSurface.h"
#import "xMetalScanout.hpp"
#import "System/SharedTexture.h"
#import <IOSurface/IOSurfaceObjC.h>
#include <IOKit/IOMapTypes.h>
#import <objc/runtime.h>
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
#include "System/Drawable.hpp"
#endif
#if defined(XMETAL_DRIVER_BUNDLE)
#include <os/log.h>
#endif
#include "NativeAllocation.hpp"
#include "NativeAdrenoFlexABI.hpp"
#include "A840ImageLayout.hpp"
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
#include "NativeTextureFormat.hpp"
#include "NativeImage.hpp"
#include "NativeCompute.hpp"
#include "xMetalAir.hpp"
#endif
#include "System/HeapLedger.hpp"
#include "System/DeviceCapabilities.hpp"
#include "System/Video420.hpp"
#include "System/TextureBlocks.hpp"
#include "System/TextureSlices.hpp"
#include <sys/mman.h>
#include <mach/mach.h>
#include <mach/vm_behavior.h>
#include <mach/vm_map.h>
#include <mach/vm_region.h>
#include <mach/vm_statistics.h>
#include "System/ExportVM.hpp"
#include <atomic>
#if defined(__aarch64__)
#include <arm_neon.h>
#endif
#include <map>
#include <vector>
#include "NativeInline.hpp"
#include <algorithm>
#include <array>
#include <new>
#include <cstring>
#include <unistd.h>
#include <dispatch/dispatch.h>
#import "RecordedWork.hpp"

extern "C" uint32_t IOSurfaceGetCacheMode(IOSurfaceRef);

namespace xmetal::driver {
namespace {
constexpr uintptr_t page = sm8850gpu::blit::pageBytes;
constexpr uint32_t bgra = 0x42475241u, rgba = 0x52474241u, rgha = 0x52476841u;
constexpr uint32_t l10r = 0x6c313072u, la08 = 0x4c413038u, l008 = 0x4c303038u, twoC08 = 0x32433038u;
constexpr uint32_t l016 = 0x4c303136u, twoC16 = 0x32433136u, l64r = 0x6c363472u;
constexpr uint32_t l00h = 0x4c303068u, twoC0h = 0x32433068u;
constexpr auto surfaceUsageMask = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead |
                                  MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
static_assert(page == 4096 && sizeof(uintptr_t) == 8);

#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
// The staging BO is allocated before newTextureWithDescriptor supplies
// its row pitch. Reserve at most one extra GPU page (at most 25%) if a
// whole-buffer layout with a pitch up to one page can use it. Never pad
// the host claim. Larger layouts still need the normal bindImage checks.
static size_t stagedTextureBytes(size_t bytes, uint64_t limit)
{
    if (bytes < 4*page || bytes > 16384*page || (bytes & 63)) return bytes;
    const size_t rounded = (bytes + page-1) & ~(page-1);
    if (rounded + page > limit) return bytes;
    for (size_t pitch = 64; pitch <= page; pitch += 64) {
        if (bytes % pitch) continue;
        const size_t rows = bytes / pitch;
        if (rows > 16384) continue;
        // A 16x4 LOAD may read another 64 bytes for compact RGBA16F.
        const size_t end = ((rows + 3) & ~size_t(3))*pitch + (pitch & 64);
        if (end > rounded && end <= rounded + page) return rounded + page;
    }
    return bytes;
}
#endif

struct VMRegionSpan {
    uintptr_t start = 0;
    uintptr_t end = 0;
    uint64_t objectId = 0;
    uint64_t objectOffset = 0;
    uint16_t shadowDepth = 0;
    vm_behavior_t behavior = VM_BEHAVIOR_DEFAULT;
    bool cowWritable = false;
};

enum class HostState { Live, Stale };

bool queryLeafRegion(uintptr_t cursor, vm_address_t &region, vm_size_t &size,
                     vm_region_submap_info_data_64_t &info, uint64_t &objId,
                     kern_return_t *outKr = nullptr) noexcept
{
    if (outKr) *outKr = KERN_SUCCESS;
    natural_t depth = 0;
    for (unsigned step = 0; step < 16; ++step) {
        region = static_cast<vm_address_t>(cursor);
        size = 0;
        info = {};
        mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_V2_COUNT_64;
        const auto kr = vm_region_recurse_64(mach_task_self(), &region, &size, &depth,
                                             reinterpret_cast<vm_region_recurse_info_t>(&info), &count);
        if (kr != KERN_SUCCESS) {
            if (outKr) *outKr = kr;
            return false;
        }
        if (!size || region > cursor || size > UINTPTR_MAX - region || region + size <= cursor) {
            if (outKr) *outKr = KERN_INVALID_ADDRESS;
            return false;
        }
        if (info.is_submap) {
            ++depth;
            continue;
        }
        objId = info.object_id_full;
        return true;
    }
    if (outKr) *outKr = KERN_FAILURE;
    return false;
}

bool captureHostSpans(uintptr_t base, size_t bytes, VMRegionSpan &primary,
                      std::vector<VMRegionSpan> &extra, bool &writable, bool markVM = true,
                      bool *vmQueryDenied = nullptr) noexcept
{
    primary = {};
    extra.clear();
    writable = false;
    if (vmQueryDenied) *vmQueryDenied = false;
    if (!base || !bytes || bytes > UINTPTR_MAX - base) return false;
    // Isolate anonymous entries from adjacent XNU vm_object coalescing so
    // munmap + MAP_FIXED resets behavior back to VM_BEHAVIOR_DEFAULT.
    // Never touch VM behavior on sub-page slices that share an OS page.
    static const size_t granule = size_t(getpagesize());
    if (markVM && granule && !(base % granule) && !(bytes % granule))
        (void)vm_behavior_set(mach_task_self(), static_cast<vm_address_t>(base),
                              static_cast<vm_size_t>(bytes), VM_BEHAVIOR_SEQUENTIAL);
    uintptr_t cursor = base;
    const uintptr_t end = base + bytes;
    bool allWritable = true;
    bool havePrimary = false;
    while (cursor < end) {
        vm_address_t region = 0;
        vm_size_t regionSize = 0;
        vm_region_submap_info_data_64_t info{};
        uint64_t objId = 0;
        kern_return_t kr = KERN_SUCCESS;
        if (!queryLeafRegion(cursor, region, regionSize, info, objId, &kr) ||
            (info.protection & VM_PROT_READ) != VM_PROT_READ) {
            if (kr == KERN_PROTECTION_FAILURE && vmQueryDenied) *vmQueryDenied = true;
            primary = {};
            extra.clear();
            return false;
        }
        const uintptr_t spanEnd = std::min(end, static_cast<uintptr_t>(region + regionSize));
        if (spanEnd <= cursor) {
            primary = {};
            extra.clear();
            return false;
        }
        allWritable = allWritable && ((info.protection & VM_PROT_WRITE) == VM_PROT_WRITE);
        const uint64_t delta = static_cast<uint64_t>(cursor - region);
        if (delta > UINT64_MAX - info.offset) {
            primary = {};
            extra.clear();
            return false;
        }
        const VMRegionSpan span{
            cursor,
            spanEnd,
            objId,
            info.offset + delta,
            info.shadow_depth,
            info.behavior,
            (info.share_mode == SM_COW) && ((info.max_protection & VM_PROT_WRITE) != 0)
        };
        if (!havePrimary) {
            primary = span;
            havePrimary = true;
        } else {
            try {
                extra.push_back(span);
            } catch (const std::bad_alloc &) {
                primary = {};
                extra.clear();
                return false;
            }
        }
        cursor = spanEnd;
    }
    writable = allWritable;
    return havePrimary;
}

HostState probeHostSpans(uintptr_t base, size_t bytes, const VMRegionSpan &primary,
                         const std::vector<VMRegionSpan> &extra, vm_prot_t &minProt) noexcept
{
    minProt = 0;
    if (!base || !bytes || bytes > UINTPTR_MAX - base || !primary.start || primary.end <= primary.start)
        return HostState::Stale;
    vm_prot_t prot = VM_PROT_ALL;
    uintptr_t expectedCursor = base;
    const uintptr_t expectedEnd = base + bytes;
    const size_t total = 1 + extra.size();
    for (size_t i = 0; i < total; ++i) {
        const VMRegionSpan &span = i == 0 ? primary : extra[i - 1];
        if (span.start != expectedCursor || span.end <= span.start || span.end > expectedEnd)
            return HostState::Stale;
        uintptr_t cursor = span.start;
        while (cursor < span.end) {
            vm_address_t region = 0;
            vm_size_t regionSize = 0;
            vm_region_submap_info_data_64_t info{};
            uint64_t objId = 0;
            if (!queryLeafRegion(cursor, region, regionSize, info, objId))
                return HostState::Stale;
            const uintptr_t next = std::min(span.end, static_cast<uintptr_t>(region + regionSize));
            if (next <= cursor) return HostState::Stale;
            if (span.behavior != VM_BEHAVIOR_DEFAULT && info.behavior != span.behavior)
                return HostState::Stale;
            if (span.objectId != 0) {
                const uint64_t curDelta = static_cast<uint64_t>(cursor - region);
                const uint64_t spanDelta = static_cast<uint64_t>(cursor - span.start);
                if (curDelta > UINT64_MAX - info.offset ||
                    spanDelta > UINT64_MAX - span.objectOffset)
                    return HostState::Stale;
                const uint64_t curObjOffset = info.offset + curDelta;
                const uint64_t expectedObjOffset = span.objectOffset + spanDelta;
                if (objId != span.objectId || curObjOffset != expectedObjOffset) {
                    const bool cowPromoted =
                        span.cowWritable && (info.max_protection & VM_PROT_WRITE) &&
                        (((info.share_mode == SM_PRIVATE || info.share_mode == SM_PRIVATE_ALIASED) &&
                          !info.external_pager) ||
                         (info.share_mode == SM_COW && info.shadow_depth > span.shadowDepth));
                    if (!cowPromoted) return HostState::Stale;
                }
            }
            prot &= info.protection;
            cursor = next;
        }
        expectedCursor = span.end;
    }
    if (expectedCursor != expectedEnd) return HostState::Stale;
    minProt = prot;
    return HostState::Live;
}

bool spansOverlapBacking(const VMRegionSpan &a, const VMRegionSpan &b) noexcept
{
    if (!a.objectId || a.objectId != b.objectId) return false;
    const uint64_t aLen = static_cast<uint64_t>(a.end - a.start);
    const uint64_t bLen = static_cast<uint64_t>(b.end - b.start);
    if (!aLen || !bLen) return false;
    if (aLen > UINT64_MAX - a.objectOffset || bLen > UINT64_MAX - b.objectOffset) return true;
    return a.objectOffset < b.objectOffset + bLen && b.objectOffset < a.objectOffset + aLen;
}

bool claimSpansOverlapBacking(const VMRegionSpan &ap, const std::vector<VMRegionSpan> &ae,
                              const VMRegionSpan &bp, const std::vector<VMRegionSpan> &be) noexcept
{
    if (!ap.objectId || !bp.objectId) return false;
    auto checkOne = [&](const VMRegionSpan &a) noexcept {
        if (spansOverlapBacking(a, bp)) return true;
        for (const auto &b : be)
            if (spansOverlapBacking(a, b)) return true;
        return false;
    };
    if (checkOne(ap)) return true;
    for (const auto &a : ae)
        if (checkOne(a)) return true;
    return false;
}

bool spanBackingMatchesVa(const VMRegionSpan &a, const VMRegionSpan &b) noexcept
{
    if (a.start >= b.start)
        return a.objectOffset >= b.objectOffset &&
               uint64_t(a.start - b.start) == (a.objectOffset - b.objectOffset);
    return b.objectOffset >= a.objectOffset &&
           uint64_t(b.start - a.start) == (b.objectOffset - a.objectOffset);
}

bool hasDisjointVaBackingOverlap(const VMRegionSpan &ap, const std::vector<VMRegionSpan> &ae,
                                 const VMRegionSpan &bp, const std::vector<VMRegionSpan> &be) noexcept
{
    if (!ap.objectId || !bp.objectId) return false;
    auto checkOne = [&](const VMRegionSpan &a) noexcept {
        if (spansOverlapBacking(a, bp) && !spanBackingMatchesVa(a, bp)) return true;
        for (const auto &b : be)
            if (spansOverlapBacking(a, b) && !spanBackingMatchesVa(a, b)) return true;
        return false;
    };
    if (checkOne(ap)) return true;
    for (const auto &a : ae)
        if (checkOne(a)) return true;
    return false;
}

// VM protections alone do not distinguish a caller's memory from a device
// mapping. Only stage private VM storage and copy-on-write mappings (including
// read-only SM_COW CA::Render::Shmem mappings with max_protection == VM_PROT_READ).
// A tag can veto CPU access, but is never evidence of GPU cache coherence.
bool ordinaryHostRegion(const vm_region_submap_info_data_64_t &info) noexcept
{
    if (info.user_tag == VM_MEMORY_IOKIT || info.user_tag == VM_MEMORY_IOSURFACE ||
        info.user_tag == VM_MEMORY_IOACCELERATOR || info.user_tag == VM_MEMORY_COREGRAPHICS_FRAMEBUFFERS)
        return false;
    if (info.share_mode == SM_COW)
        return !info.external_pager || (info.max_protection & VM_PROT_WRITE) != 0 ||
               info.shadow_depth != 0;
    return !info.external_pager && (info.share_mode == SM_EMPTY || info.share_mode == SM_PRIVATE ||
                                    info.share_mode == SM_PRIVATE_ALIASED || info.share_mode == SM_TRUESHARED ||
                                    info.share_mode == SM_SHARED || info.share_mode == SM_SHARED_ALIASED);
}

bool hostMemoryAccessible(uintptr_t base, size_t bytes, vm_prot_t required, bool ordinaryOnly = false,
                          bool *vmQueryDenied = nullptr) noexcept
{
    if (vmQueryDenied) *vmQueryDenied = false;
    if (!base || !bytes || bytes > UINTPTR_MAX - base) return false;
    uintptr_t cursor = base;
    const uintptr_t end = base + bytes;
    while (cursor < end) {
        vm_address_t region = 0;
        vm_size_t regionSize = 0;
        vm_region_submap_info_data_64_t info{};
        uint64_t objId = 0;
        kern_return_t kr = KERN_SUCCESS;
        if (!queryLeafRegion(cursor, region, regionSize, info, objId, &kr) ||
            (info.protection & required) != required || (ordinaryOnly && !ordinaryHostRegion(info))) {
            if (kr == KERN_PROTECTION_FAILURE && vmQueryDenied) *vmQueryDenied = true;
            return false;
        }
        const uintptr_t next = region + regionSize;
        if (next <= cursor) return false;
        cursor = next;
    }
    return true;
}

// MPSGraph may pack multiple constants into one writable external
// mapping, or use an immutable file. Only accept a single untagged leaf.
// Repeated imports can change SM_PRIVATE into SM_SHARED.
bool graphFileSpan(uintptr_t base, size_t bytes, VMRegionSpan &span, bool &writable) noexcept
{
    vm_address_t region = 0;
    vm_size_t size = 0;
    vm_region_submap_info_data_64_t info{};
    uint64_t object = 0;
    if (!base || !bytes || !queryLeafRegion(base,region,size,info,object) || !object ||
        bytes > region+size-base || info.user_tag || !info.external_pager || info.shadow_depth ||
        (info.share_mode != SM_PRIVATE && info.share_mode != SM_PRIVATE_ALIASED &&
         info.share_mode != SM_SHARED && info.share_mode != SM_SHARED_ALIASED) ||
        info.offset > UINT64_MAX-(base-region)) return false;
    constexpr auto rw = VM_PROT_READ | VM_PROT_WRITE;
    if ((info.protection != VM_PROT_READ && info.protection != rw) ||
        (info.max_protection & rw) != info.protection) return false;
    writable = info.protection == rw;
    span = {base,base+bytes,object,info.offset+(base-region),info.shadow_depth,info.behavior,false};
    return bytes <= UINT64_MAX-span.objectOffset;
}

// A mapped file can be shorter than its VM region. Read through a small
// CPU scratch range so a failed or partial read rejects the upload, and
// VM copy optimizations never replace any of the GPU's backing pages.
bool transferGraphFile(void *staging, uintptr_t host, size_t bytes, bool writeback) noexcept
{
    uint8_t scratch[4096];
    auto *bo = static_cast<uint8_t *>(staging);
    while (bytes) {
        const auto n = std::min(bytes,sizeof(scratch));
        vm_size_t got = 0;
        const auto temporary = reinterpret_cast<vm_address_t>(scratch);
        if (writeback) std::memcpy(scratch,bo,n);
        const auto status = vm_read_overwrite(mach_task_self(),writeback ? temporary : host,n,
                                              writeback ? host : temporary,&got);
        if (status != KERN_SUCCESS || got != n) return false;
        if (!writeback) std::memcpy(bo,scratch,n);
        host += n;
        bo += n;
        bytes -= n;
    }
    return true;
}

struct GraphImport {
    const char *stage = "range";
    IOReturn status = kIOReturnBadArgument;
    enum Path : unsigned { Failed, Direct, Staged, FileRO, FileRW, Owned, Paths };
    void report(Path path, void *pointer, NSUInteger length) const noexcept
    {
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_GRAPH_TRACE_TEST)
        static std::atomic<unsigned> counts[Paths]{};
        const auto n = counts[path].fetch_add(1,std::memory_order_relaxed);
        if (n >= (path == Failed ? 8u : 2u)) return;
        static constexpr const char *paths[]{"failed","direct","staged","file-ro","file-rw","owned"};
        const auto granule = size_t(getpagesize());
        const unsigned aligned = !(uintptr_t(pointer) % granule);
        const unsigned whole = !(length % granule);
#if defined(XMETAL_DRIVER_BUNDLE)
        os_log(OS_LOG_DEFAULT,"xMetal graph import path=%{public}s stage=%{public}s status=%{public}x "
               "bytes=%{public}lu aligned=%{public}u whole=%{public}u",paths[path],stage,
               unsigned(status),(unsigned long)length,aligned,whole);
#else
        std::fprintf(stderr,"xMetal graph import path=%s stage=%s status=%x bytes=%lu aligned=%u whole=%u\n",
                     paths[path],stage,unsigned(status),(unsigned long)length,aligned,whole);
#endif
#else
        (void)path; (void)pointer; (void)length;
#endif
    }
};

constexpr uint32_t fourCC(MTLPixelFormat format)
{
    switch (format) {
    case MTLPixelFormatBGRA8Unorm: case MTLPixelFormatBGRA8Unorm_sRGB: return bgra;
    case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatRGBA8Unorm_sRGB: return rgba;
    case MTLPixelFormatRGBA16Float: return rgha;
    case MTLPixelFormatBGR10A2Unorm: return l10r;
    case MTLPixelFormatR8Unorm: case MTLPixelFormatR8Unorm_sRGB:
    case MTLPixelFormatA8Unorm: return l008;
    case MTLPixelFormatRG8Unorm: case MTLPixelFormatRG8Unorm_sRGB: return la08;
    case MTLPixelFormatR16Unorm: return l016;
    case MTLPixelFormatRG16Unorm: return twoC16;
    case MTLPixelFormatRGBA16Unorm: return l64r;
    case MTLPixelFormatR16Float: return l00h;
    case MTLPixelFormatRG16Float: return twoC0h;
    default: return 0;
    }
}

constexpr bool fourCCMatches(MTLPixelFormat format, uint32_t surfaceFormat)
{
    if (!surfaceFormat) return false;
    if (format == MTLPixelFormatRG8Unorm || format == MTLPixelFormatRG8Unorm_sRGB)
        return surfaceFormat == la08 || surfaceFormat == twoC08;
    return surfaceFormat == fourCC(format);
}

constexpr bool supportedSurfaceFormat(uint32_t format)
{
    return format == bgra || format == rgba || format == rgha || format == l10r ||
           format == la08 || format == twoC08 || format == l008 ||
           format == l016 || format == twoC16 || format == l64r ||
           format == l00h || format == twoC0h;
}

constexpr size_t formatPixelBytes(uint32_t format)
{
    if (format == l008) return 1;
    if (format == la08 || format == twoC08 || format == l016 || format == l00h) return 2;
    if (format == rgha || format == l64r) return 8;
    return 4;
}

constexpr bool isSrgbPixelFormat(MTLPixelFormat format)
{
    return format == MTLPixelFormatBGRA8Unorm_sRGB || format == MTLPixelFormatRGBA8Unorm_sRGB ||
           format == MTLPixelFormatR8Unorm_sRGB || format == MTLPixelFormatRG8Unorm_sRGB;
}

bool directLinearSampleLayoutOK(uint32_t format, size_t width, size_t height,
                                size_t surfaceWidth, size_t surfaceHeight,
                                size_t pitch, size_t bytes, bool allowPartialTail = false) noexcept
{
    if (!width || width > 16384 || !height || height > 16384 ||
        !surfaceWidth || surfaceWidth > 16384 || !surfaceHeight || surfaceHeight > 16384 ||
        width > surfaceWidth || height > surfaceHeight ||
        !bytes || (!allowPartialTail && (bytes % page)))
        return false;
    // LA08 uses a private padded staging layout, even for page-sized imports.
    if (format == la08) return false;
    const size_t pixel = formatPixelBytes(format);
    if (pitch < pixel * surfaceWidth || pitch > 0xffffffu / 8 || surfaceHeight > SIZE_MAX / pitch)
        return false;
    const size_t surfaceSpan = pitch * surfaceHeight;
    if (bytes < surfaceSpan || (pitch & 63)) return false;
    const size_t rowAlign = pixel == 8 ? 64u : std::max<size_t>(64, 16 * pixel);
    return !(pitch % rowAlign);
}

constexpr bool partialTailSampleEligible(uint32_t format, size_t planes, bool packedView, uint32_t cache) noexcept
{
    return (format == bgra || format == rgba || format == rgha) && !planes && !packedView &&
           (cache == kIOSurfaceMapDefaultCache || cache == kIOSurfaceMapWriteCombineCache);
}

bool directReadOnlyTailPageBounds(uintptr_t base, size_t bytes, size_t granule, size_t &alignedOut) noexcept
{
    if (!base || !bytes || !granule || (granule % page) || (base % granule)) return false;
    if (bytes > SIZE_MAX - (granule - 1)) return false;
    const size_t aligned = (bytes + granule - 1) & ~(granule - 1);
    if (aligned > UINTPTR_MAX - base) return false;
    vm_address_t region = 0;
    vm_size_t regionSize = 0;
    vm_region_submap_info_data_64_t info{};
    uint64_t objId = 0;
    if (!queryLeafRegion(base, region, regionSize, info, objId)) return false;
    if ((info.protection & VM_PROT_READ) != VM_PROT_READ) return false;
    if (base < region || aligned > regionSize - (base - region)) return false;
    alignedOut = aligned;
    return true;
}

#if defined(XMETAL_FDL) && !defined(XMETAL_DRIVER_BUNDLE)
extern "C" bool xMetalTestTailPageBounds(uintptr_t base, size_t bytes, size_t granule, size_t *alignedOut) noexcept
{
    size_t aligned = 0;
    if (!directReadOnlyTailPageBounds(base, bytes, granule, aligned)) return false;
    if (alignedOut) *alignedOut = aligned;
    return true;
}
#endif

void copyFromWC(void *dst, const void *src, size_t bytes) noexcept
{
#if defined(__aarch64__)
    auto *d = static_cast<uint8_t *>(dst);
    const auto *s = static_cast<const uint8_t *>(src);
    while (bytes >= 64) {
        const uint8x16_t v0 = vld1q_u8(s);
        const uint8x16_t v1 = vld1q_u8(s + 16);
        const uint8x16_t v2 = vld1q_u8(s + 32);
        const uint8x16_t v3 = vld1q_u8(s + 48);
        vst1q_u8(d, v0);
        vst1q_u8(d + 16, v1);
        vst1q_u8(d + 32, v2);
        vst1q_u8(d + 48, v3);
        s += 64;
        d += 64;
        bytes -= 64;
    }
    if (bytes) std::memcpy(d, s, bytes);
#else
    std::memcpy(dst, src, bytes);
#endif
}

// The GPU sees a padded linear image in logical coordinates. Transpose 4x4
// BGRA tiles so neither side uses the other side's row pitch. Start each tile
// with four contiguous reads and finish with four contiguous stores.
void turnDisplay(const uint8_t *src, size_t sp, uint8_t *dst, size_t dp,
                 size_t width, size_t height, bool reverseX, bool reverseY) noexcept
{
    using Row = uint32_t __attribute__((ext_vector_type(4)));
    for (size_t x=0; x<width; x+=4) {
        const size_t dy = reverseY ? width-1-x : x;
        for (size_t y=0; y<height; y+=4) {
            Row a,b,c,d;
            auto load = [&](Row &v, size_t i) {
                std::memcpy(&v, src+(reverseX ? height-1-y-i : y+i)*sp+4*x, sizeof(v));
            };
            load(a,0); load(b,1); load(c,2); load(d,3);
            auto ab0=__builtin_shufflevector(a,b,0,4,1,5);
            auto ab1=__builtin_shufflevector(a,b,2,6,3,7);
            auto cd0=__builtin_shufflevector(c,d,0,4,1,5);
            auto cd1=__builtin_shufflevector(c,d,2,6,3,7);
            auto store = [&](size_t i, Row v) {
                std::memcpy(dst+(reverseY ? dy-i : dy+i)*dp+4*y,&v,sizeof(v));
            };
            store(0,__builtin_shufflevector(ab0,cd0,0,1,4,5));
            store(1,__builtin_shufflevector(ab0,cd0,2,3,6,7));
            store(2,__builtin_shufflevector(ab1,cd1,0,1,4,5));
            store(3,__builtin_shufflevector(ab1,cd1,2,3,6,7));
        }
    }
}

bool directRenderLayoutOK(uint32_t format, size_t width, size_t height,
                          size_t surfaceWidth, size_t surfaceHeight,
                          size_t pitch, size_t bytes, bool allowExactHeight = false) noexcept
{
    if (!width || width > 16384 || !height || height > 16384 ||
        !surfaceWidth || surfaceWidth > 16384 || !surfaceHeight || surfaceHeight > 16384 ||
        width > surfaceWidth || height > surfaceHeight ||
        !bytes || (bytes % page))
        return false;
    // LA08 uses a private padded staging layout, even for page-sized imports.
    if (format == la08) return false;
    if ((height & 3) && !(allowExactHeight && height == surfaceHeight)) return false;
    const size_t pixel = formatPixelBytes(format);
    if (pitch < pixel * surfaceWidth || pitch > 0xffffffu / 8 || surfaceHeight > SIZE_MAX / pitch)
        return false;
    const size_t surfaceSpan = pitch * surfaceHeight;
    if (bytes < surfaceSpan || bytes - surfaceSpan >= 16384u) return false;
    if (format == rgha && width == surfaceWidth && height == surfaceHeight &&
        a8xx::compactHalfRows(a8xx::Format::RGBA16Float, uint32_t(width), uint32_t(height), pitch, 0))
        return bytes - surfaceSpan < 16384u;
    const size_t rowAlign = std::max<size_t>(64, 16 * pixel);
    if (pitch % rowAlign) return false;
    if (height & 3) {
        const uint64_t gmemLastY = uint64_t(height - 1) | 3u;
        const uint64_t gmemEndX = (uint64_t(width) + 15u) & ~15ull;
        if (gmemLastY * pitch + gmemEndX * pixel > bytes) return false;
    }
    return true;
}

// Some offscreen targets round the stride to 16 texels and the allocation
// to 16 rows. Match that exact shape, never arbitrary slack.
bool paddedColorLayout(uint32_t format, size_t width, size_t height,
                       size_t surfaceWidth, size_t surfaceHeight, size_t pitch, size_t bytes) noexcept
{
    return (format == bgra || format == rgba) && width && width <= 16384 && height <= 16384 &&
           width == surfaceWidth && height == surfaceHeight && (height & 15) &&
           pitch == ((width * 4 + 63) & ~size_t(63)) && bytes == pitch * ((height + 15) & ~size_t(15));
}

bool descriptorOK(MTLTextureDescriptor *d, bool combined = false, bool allowSrgbWrite = false)
{
    if (!d || (d.cpuCacheMode != MTLCPUCacheModeDefaultCache &&
               d.cpuCacheMode != MTLCPUCacheModeWriteCombined)) return false;
    const MTLResourceOptions options = d.cpuCacheMode == MTLCPUCacheModeWriteCombined ?
        (MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined) : MTLResourceStorageModeShared;
    if (d.textureType != MTLTextureType2D || d.depth != 1 || d.arrayLength != 1 ||
        d.sampleCount != 1 || d.mipmapLevelCount != 1 || (!combined && !fourCC(d.pixelFormat)) ||
        !d.width || !d.height || d.width > 16384 || d.height > 16384 ||
        !d.usage || (d.usage & ~surfaceUsageMask) ||
        ((d.usage & MTLTextureUsageShaderWrite) && isSrgbPixelFormat(d.pixelFormat) && !allowSrgbWrite) ||
        d.storageMode != MTLStorageModeShared ||
        (d.resourceOptions != options &&
         d.resourceOptions != (options | MTLResourceHazardTrackingModeTracked) &&
         d.resourceOptions != (options | MTLResourceHazardTrackingModeUntracked)) ||
        d.compressionType != MTLTextureCompressionTypeLossless) return false;
    if (@available(macOS 26.0, iOS 26.0, *)) {
        if (d.placementSparsePageSize) return false;
    }
    const auto sw = d.swizzle;
    const bool identity = sw.red == MTLTextureSwizzleRed && sw.green == MTLTextureSwizzleGreen &&
                          sw.blue == MTLTextureSwizzleBlue && sw.alpha == MTLTextureSwizzleAlpha;
    if (identity) return true;
    return (d.usage & MTLTextureUsageShaderRead) &&
           !(d.usage & MTLTextureUsageShaderWrite) &&
           unsigned(sw.red) <= MTLTextureSwizzleAlpha && unsigned(sw.green) <= MTLTextureSwizzleAlpha &&
           unsigned(sw.blue) <= MTLTextureSwizzleAlpha && unsigned(sw.alpha) <= MTLTextureSwizzleAlpha;
}

// Correlate each rejected view with the compositor's IOSurface ID.
// Only layout metadata and fixed local reason strings may be logged.
static inline void reportSurfaceIssue(const char *reason, IOReturn result, IOSurfaceRef s,
                                      MTLTextureDescriptor *d, NSUInteger plane, NSUInteger slice)
{
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_SURFACE_TRACE_TEST)
#if defined(XMETAL_DRIVER_BUNDLE)
    os_log(OS_LOG_DEFAULT, "xMetal surface refused reason=%{public}s status=%{public}x id=0x%{public}x "
        "plane=%{public}lu slice=%{public}lu view=%{public}lux%{public}lu pixel=%{public}lu usage=%{public}lu "
        "surface=%{public}zux%{public}zu row=%{public}zu bytes=%{public}zu fourcc=%{public}x bpe=%{public}zu "
        "planes=%{public}zu surfaceCache=%{public}x options=%{public}lx",
#else
    std::fprintf(stderr, "xMetal surface refused reason=%s status=%x id=0x%x "
        "plane=%lu slice=%lu view=%lux%lu pixel=%lu usage=%lu "
        "surface=%zux%zu row=%zu bytes=%zu fourcc=%x bpe=%zu planes=%zu surfaceCache=%x options=%lx\n",
#endif
        reason, unsigned(result), s ? IOSurfaceGetID(s) : 0u,
        (unsigned long)plane, (unsigned long)slice, (unsigned long)d.width, (unsigned long)d.height,
        (unsigned long)d.pixelFormat, (unsigned long)d.usage, s ? IOSurfaceGetWidth(s) : size_t(0),
        s ? IOSurfaceGetHeight(s) : size_t(0), s ? IOSurfaceGetBytesPerRow(s) : size_t(0),
        s ? IOSurfaceGetAllocSize(s) : size_t(0), s ? IOSurfaceGetPixelFormat(s) : 0u,
        s ? IOSurfaceGetBytesPerElement(s) : size_t(0), s ? IOSurfaceGetPlaneCount(s) : size_t(0),
        s ? IOSurfaceGetCacheMode(s) : 0u, (unsigned long)d.resourceOptions);
#else
    (void)reason; (void)result; (void)s; (void)d; (void)plane; (void)slice;
#endif
}

// The linked list covers this driver instance across its devices. An ID
// compares identities only. It is never used to look up another surface.
struct Claim;
bool reapStaleClaimLocked(Claim **link) noexcept;
std::mutex claimsLock;
Claim *claims = nullptr;
bool isolated = false;
std::atomic<uint64_t> gBoundsSeq{0};
std::atomic<size_t> gClaimCount{0};
std::atomic<uintptr_t> gMinClaimAddr{UINTPTR_MAX};
std::atomic<uintptr_t> gMaxClaimEnd{0};
std::atomic<size_t> gHeapCallerCount{0};
std::atomic<uintptr_t> gMinHeapCallerAddr{UINTPTR_MAX};
std::atomic<uintptr_t> gMaxHeapCallerEnd{0};

inline uintptr_t safeClaimEnd(uintptr_t base, size_t bytes) noexcept
{
    return bytes > UINTPTR_MAX - base ? UINTPTR_MAX : base + bytes;
}
void rebuildClaimBoundsLocked() noexcept;
void rebuildHeapCallerBoundsLocked() noexcept;
inline void noteClaimInsertedLocked(uintptr_t base, size_t bytes) noexcept
{
    const uintptr_t end = safeClaimEnd(base, bytes);
    const uint64_t seq = gBoundsSeq.fetch_add(1, std::memory_order_seq_cst);
    const size_t n = gClaimCount.load(std::memory_order_relaxed);
    if (!n) {
        gMinClaimAddr.store(base, std::memory_order_relaxed);
        gMaxClaimEnd.store(end, std::memory_order_relaxed);
    } else {
        if (base < gMinClaimAddr.load(std::memory_order_relaxed))
            gMinClaimAddr.store(base, std::memory_order_relaxed);
        if (end > gMaxClaimEnd.load(std::memory_order_relaxed))
            gMaxClaimEnd.store(end, std::memory_order_relaxed);
    }
    gClaimCount.store(n + 1, std::memory_order_relaxed);
    gBoundsSeq.store(seq + 2, std::memory_order_release);
}
inline void noteClaimRemovedLocked(uintptr_t base, size_t bytes) noexcept
{
    const uintptr_t end = safeClaimEnd(base, bytes);
    const uint64_t seq = gBoundsSeq.fetch_add(1, std::memory_order_seq_cst);
    const size_t n = gClaimCount.load(std::memory_order_relaxed);
    if (n <= 1) {
        gClaimCount.store(0, std::memory_order_relaxed);
        gMinClaimAddr.store(UINTPTR_MAX, std::memory_order_relaxed);
        gMaxClaimEnd.store(0, std::memory_order_relaxed);
    } else {
        gClaimCount.store(n - 1, std::memory_order_relaxed);
        if (base == gMinClaimAddr.load(std::memory_order_relaxed) ||
            end == gMaxClaimEnd.load(std::memory_order_relaxed))
            rebuildClaimBoundsLocked();
    }
    gBoundsSeq.store(seq + 2, std::memory_order_release);
}
inline void noteHeapCallerInsertedLocked(uintptr_t begin, uintptr_t end) noexcept
{
    const uint64_t seq = gBoundsSeq.fetch_add(1, std::memory_order_seq_cst);
    const size_t n = gHeapCallerCount.load(std::memory_order_relaxed);
    if (!n) {
        gMinHeapCallerAddr.store(begin, std::memory_order_relaxed);
        gMaxHeapCallerEnd.store(end, std::memory_order_relaxed);
    } else {
        if (begin < gMinHeapCallerAddr.load(std::memory_order_relaxed))
            gMinHeapCallerAddr.store(begin, std::memory_order_relaxed);
        if (end > gMaxHeapCallerEnd.load(std::memory_order_relaxed))
            gMaxHeapCallerEnd.store(end, std::memory_order_relaxed);
    }
    gHeapCallerCount.store(n + 1, std::memory_order_relaxed);
    gBoundsSeq.store(seq + 2, std::memory_order_release);
}
inline void noteHeapCallerRemovedLocked(uintptr_t begin, uintptr_t end) noexcept
{
    const uint64_t seq = gBoundsSeq.fetch_add(1, std::memory_order_seq_cst);
    const size_t n = gHeapCallerCount.load(std::memory_order_relaxed);
    if (n <= 1) {
        gHeapCallerCount.store(0, std::memory_order_relaxed);
        gMinHeapCallerAddr.store(UINTPTR_MAX, std::memory_order_relaxed);
        gMaxHeapCallerEnd.store(0, std::memory_order_relaxed);
    } else {
        gHeapCallerCount.store(n - 1, std::memory_order_relaxed);
        if (begin == gMinHeapCallerAddr.load(std::memory_order_relaxed) ||
            end == gMaxHeapCallerEnd.load(std::memory_order_relaxed))
            rebuildHeapCallerBoundsLocked();
    }
    gBoundsSeq.store(seq + 2, std::memory_order_release);
}

// A call with non-Metal memory must not turn a live imported surface
// into an unguarded source or destination. Reserve this interval while
// copying without holding the process registry over a system call.
struct CallerRange;
CallerRange *callers = nullptr;
struct CallerRange {
    const uintptr_t begin, end;
    CallerRange *next = nullptr;
    bool linked = false;
    const bool heap;
    CallerRange(uintptr_t start, size_t span, bool wholeHeap = false)
        : begin(start), end(start + span), heap(wholeHeap) {}
    CallerRange(const CallerRange &) = delete;
    CallerRange &operator=(const CallerRange &) = delete;
    bool reserve(const Session *readSession = nullptr);
    ~CallerRange()
    {
        if (!linked) return;
        std::lock_guard<std::mutex> guard(claimsLock);
        auto **link = &callers;
        while (*link != this) link = &(*link)->next;
        *link = next;
        if (heap) noteHeapCallerRemovedLocked(begin, end);
    }
};
void rebuildHeapCallerBoundsLocked() noexcept
{
    size_t count = 0;
    uintptr_t lo = UINTPTR_MAX, hi = 0;
    for (auto *r = callers; r; r = r->next) {
        if (!r->heap) continue;
        if (r->begin < lo) lo = r->begin;
        if (r->end > hi) hi = r->end;
        ++count;
    }
    gHeapCallerCount.store(count, std::memory_order_relaxed);
    gMinHeapCallerAddr.store(count ? lo : UINTPTR_MAX, std::memory_order_relaxed);
    gMaxHeapCallerEnd.store(count ? hi : 0, std::memory_order_relaxed);
}

#include "xMetalHeapStorage.inc"

// A packed ASTC claim always describes the caller's exact bytes. Padding
// belongs only to the private staging allocation, never the caller's VM.
struct PackedBlocks {
    uint32_t rowBytes = 0, rows = 0, gpuPitch = 0;
    uint64_t gpuBytes = 0;
    explicit operator bool() const noexcept { return rowBytes != 0; }

    bool valid(size_t length, uint64_t limit) const noexcept
    {
        return rowBytes && !(rowBytes % 16) && rows && uint64_t(rowBytes) * rows == length &&
               gpuPitch == ((uint64_t(rowBytes) + 255) & ~uint64_t(255)) &&
               uint64_t(gpuPitch) * rows <= gpuBytes && gpuBytes <= limit;
    }

    void transfer(uintptr_t base, void *address, bool writeback) const noexcept
    {
        auto *host = reinterpret_cast<uint8_t *>(base);
        auto *gpu = static_cast<uint8_t *>(address);
        for (size_t y = 0; y < rows; ++y) {
            if (writeback) std::memcpy(host + y*rowBytes, gpu + y*gpuPitch, rowBytes);
            else std::memcpy(gpu + y*gpuPitch, host + y*rowBytes, rowBytes);
        }
    }
};

// Public planar formats provide separate CPU rows. The aggregate row
// does not describe either plane (including when plane 0 has a prefix).
// IOSurface attachments can change without advancing its producer seed.
// Subsampled chroma requires centered reconstruction. Full-resolution
// chroma is co-sited with the luma independently of siting metadata.
static video420::Matrix surfaceMatrix(IOSurfaceRef s,bool fullChroma)
{
    using video420::Matrix;
    if (!fullChroma) {
        for (auto key:{CFSTR("IOSurfaceChromaLocationTopField"),CFSTR("IOSurfaceChromaLocationBottomField")}) {
            auto value=IOSurfaceCopyValue(s,key);
            if (!value) continue;
            const bool center=CFGetTypeID(value)==CFStringGetTypeID() && CFEqual(value,CFSTR("Center"));
            CFRelease(value);
            if (!center) return Matrix::None;
        }
    }
    auto value=IOSurfaceCopyValue(s,CFSTR("IOSurfaceYCbCrMatrix"));
    if (!value) return Matrix::BT601;
    auto result=Matrix::None;
    if (CFGetTypeID(value)==CFStringGetTypeID()) {
        if (CFEqual(value,CFSTR("ITU_R_601_4"))) result=Matrix::BT601;
        else if (CFEqual(value,CFSTR("ITU_R_709_2")) ||
                 (fullChroma && CFEqual(value,CFSTR("SMPTE_240M_1995")))) result=Matrix::BT709;
        else if (CFEqual(value,CFSTR("ITU_R_2020"))) result=Matrix::BT2020;
    }
    CFRelease(value);
    return result;
}

struct Video420 {
    static constexpr uint32_t full = 0x34323066, video = 0x34323076;
    static constexpr uint32_t full10 = 0x78663230, video10 = 0x78343230; // xf20, x420
    static constexpr uint32_t planar8 = 0x79343230; // y420
    static constexpr uint32_t full444 = 0x34343466, video444 = 0x34343476;
    static bool biplanar8(uint32_t f) noexcept { return f == full || f == video || fullChroma(f); }
    static bool tenBit(uint32_t f) noexcept { return f == full10 || f == video10; }
    static bool fullChroma(uint32_t f) noexcept { return f == full444 || f == video444; }
    static bool fullRange(uint32_t f) noexcept { return f == full || f == full10 || f == full444; }
    static bool supports(uint32_t f) noexcept
    {
        return f == full || f == video || f == planar8 || tenBit(f) || fullChroma(f);
    }
    static MTLPixelFormat planePixelFormat(uint32_t f, size_t plane) noexcept
    {
        if (tenBit(f)) return plane ? MTLPixelFormatRG16Unorm : MTLPixelFormatR16Unorm;
        return plane && f != planar8 ? MTLPixelFormatRG8Unorm : MTLPixelFormatR8Unorm;
    }
    bool rgb10() const noexcept { return rgb10View; }
    bool planar() const noexcept { return format == planar8; }
    unsigned planeCount() const noexcept { return planar() ? 3 : 2; }
    uint32_t format = 0;
    unsigned index = 0;
    bool combined = false;
    bool rgb8 = false;
    bool rgb10View = false;
    size_t aggregate = 0;
    std::array<size_t,3> offset{}, row{};
    explicit operator bool() const noexcept { return format != 0; }
    size_t planeExtent(size_t extent, size_t plane) const noexcept
    {
        return plane && !fullChroma(format) ? video420::chromaExtent(extent) : extent;
    }
    bool sameLayout(const Video420 &other) const noexcept
    {
        return combined == other.combined && rgb8 == other.rgb8 && rgb10View == other.rgb10View &&
               sameStorageLayout(other);
    }
    bool sameStorageLayout(const Video420 &other) const noexcept
    {
        return format == other.format && aggregate == other.aggregate && offset == other.offset && row == other.row;
    }
    bool read(IOSurfaceRef s, size_t plane) noexcept
    {
        format = IOSurfaceGetPixelFormat(s);
        if (!supports(format) || plane >= planeCount() || IOSurfaceGetPlaneCount(s) != planeCount() ||
            (planar() && (combined || rgb8)) ||
            IOSurfaceGetBytesPerElement(s) != 1 || IOSurfaceGetElementWidth(s) != 1 ||
            IOSurfaceGetElementHeight(s) != 1) return false;
        const auto sub = IOSurfaceGetSubsampling(s);
        const auto expectedSub = fullChroma(format) ? kIOSurfaceSubsamplingNone : kIOSurfaceSubsampling420;
        if (sub != kIOSurfaceSubsamplingUnknown && sub != expectedSub) return false;
        const uintptr_t base = uintptr_t(IOSurfaceGetBaseAddress(s));
        const size_t bytes = IOSurfaceGetAllocSize(s), w = IOSurfaceGetWidth(s), h = IOSurfaceGetHeight(s);
        if (!base || !bytes || bytes > UINT32_MAX || bytes > UINTPTR_MAX-base ||
            !w || !h || w > 16384 || h > 16384) return false;
        // The writable RGB8/RGB10 adapters resolve complete 2x2 blocks.
        if ((rgb8 || rgb10()) && ((w | h) & 1)) return false;
        index = unsigned(plane);
        aggregate = IOSurfaceGetBytesPerRow(s);
        const bool ten = tenBit(format);
        const size_t word = ten ? 2 : 1;
        const auto range = fullRange(format) ? kIOSurfaceComponentRangeFullRange : kIOSurfaceComponentRangeVideoRange;
        size_t end[3]{};
        for (unsigned i = 0; i < planeCount(); ++i) {
            const uintptr_t address = uintptr_t(IOSurfaceGetBaseAddressOfPlane(s,i));
            const size_t components = planar() ? 1 : 1+i;
            const size_t element = word*components;
            const size_t width = planeExtent(w,i), height = planeExtent(h,i);
            if (address < base || address >= base + bytes || (address % element) ||
                IOSurfaceGetWidthOfPlane(s,i) != width ||
                IOSurfaceGetHeightOfPlane(s,i) != height ||
                IOSurfaceGetBytesPerElementOfPlane(s,i) != element ||
                IOSurfaceGetElementWidthOfPlane(s,i) != 1 || IOSurfaceGetElementHeightOfPlane(s,i) != 1)
                return false;
            offset[i] = address-base;
            row[i] = IOSurfaceGetBytesPerRowOfPlane(s,i);
            if (row[i] < width*element || (row[i] % element) || row[i] > 0xffffffu / 8 ||
                height > (bytes-offset[i]) / row[i]) return false;
            end[i] = offset[i]+row[i]*height;
            for (unsigned j = 0; j < i; ++j)
                if (offset[i] < end[j] && offset[j] < end[i]) return false;
            const size_t count = IOSurfaceGetNumberOfComponentsOfPlane(s,i);
            if (count && count != components) return false;
            for (size_t j = 0; j < count; ++j) {
                const auto name = !i ? kIOSurfaceComponentNameLuma :
                                  (planar() ? i == 2 : j != 0) ?
                                      kIOSurfaceComponentNameChromaRed : kIOSurfaceComponentNameChromaBlue;
                const auto actual = IOSurfaceGetNameOfComponentOfPlane(s,i,j);
                // CoreVideo's public y420 factory reports Red for plane 2.
                const bool validName = actual == name ||
                                       (planar() && i == 2 && actual == kIOSurfaceComponentNameRed);
                const auto type = IOSurfaceGetTypeOfComponentOfPlane(s,i,j);
                const auto bits = IOSurfaceGetBitOffsetOfComponentOfPlane(s,i,j);
                // CoreVideo also reports zero offsets for both 8-bit chroma components.
                if (!validName ||
                    IOSurfaceGetRangeOfComponentOfPlane(s,i,j) != range ||
                    (type != kIOSurfaceComponentTypeUnknown && type != kIOSurfaceComponentTypeUnsignedInteger) ||
                    IOSurfaceGetBitDepthOfComponentOfPlane(s,i,j) != (ten ? 10u : 8u) ||
                    (bits && bits != (ten ? 16*j+6 : 8*j))) return false;
            }
        }
        return true;
    }
};

// These are plane operations, never a displayed-frame count. Only log
// sparse milestones, with no surface identity, timestamps or pixel data.
enum class PlanarOp : unsigned {
    Request, Refused, Reopened, Cropped, Queued, Uploaded, Validated, Stale, Released, Count
};
static void notePlanar(PlanarOp op, unsigned plane) noexcept
{
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_VIDEO_TRACE_TEST)
    constexpr const char *names[] = {"request", "refused", "reopened", "cropped", "queued",
                                     "uploaded", "validated", "stale", "released"};
    static_assert(sizeof(names) / sizeof(names[0]) == unsigned(PlanarOp::Count));
    static std::atomic<unsigned> hits[unsigned(PlanarOp::Count)][3]{};
    if (plane > 2) return;
    auto &count = hits[unsigned(op)][plane];
    if (count.load(std::memory_order_relaxed) >= 32) return;
    const auto n = count.fetch_add(1, std::memory_order_relaxed) + 1;
    if (n != 1 && (plane || (n != 2 && n != 32))) return;
#if defined(XMETAL_DRIVER_BUNDLE)
    os_log(OS_LOG_DEFAULT, "xMetal video y420 op=%{public}s plane=%{public}u count=%{public}u",
           names[unsigned(op)], plane, n);
#else
    std::fprintf(stderr, "xMetal video y420 op=%s plane=%u count=%u\n", names[unsigned(op)], plane, n);
#endif
#else
    (void)op;
    (void)plane;
#endif
}

struct PlaneReadUse final {
    IOSurfaceRef const surface;
    explicit PlaneReadUse(IOSurfaceRef s) noexcept : surface(s)
    {
        if (surface) IOSurfaceIncrementUseCount(surface);
    }
    PlaneReadUse(const PlaneReadUse &) = delete;
    PlaneReadUse &operator=(const PlaneReadUse &) = delete;
    ~PlaneReadUse() { if (surface) IOSurfaceDecrementUseCount(surface); }
    explicit operator bool() const noexcept { return !surface || IOSurfaceIsInUse(surface); }
};

struct Claim final {
    const Video420 video{};
    const PackedBlocks blocks{};
    std::unique_ptr<HeapSlot> heap;
    IOSurfaceRef const surface;
    const IOSurfaceID id;
    const uint32_t format = 0;
    const uint32_t cache = kIOSurfaceMapDefaultCache;
    const uintptr_t base;
    const size_t width, height, surfaceWidth, surfaceHeight, pitch, bytes;
    const size_t planes = 0, elementBytes = 0;
    bool packedView = false;
    bool exportCandidate = false;
    Claim *next = nullptr;
    bool linked = false;
    bool staged = false;
    bool stagedWC = false;
    bool paddedColorRows = false;
    uint8_t displayRotation = 0;
    bool sampleOnly = false;
    bool exactHeight = false;
    bool vmProbingDenied = false;
    bool graphFile = false;
    bool surfaceCounted = false;
    enum class GOP { None, Source, Target };
    GOP gop = GOP::None;
    Session *ownerSession = nullptr;
    SurfaceMap hostMapMode = SurfaceMap::Coherent;
    bool retiring = false;
    bool initiallyWritable = false;
    std::atomic<bool> detachable{false};
    std::atomic<bool> detached{false};
    VMRegionSpan primarySpan{};
    std::vector<VMRegionSpan> extraSpans;
    __weak xMetalBuffer *sampleStorage = nil;
    bool sampleAliasable = false;
    // A tracked, non-drawable half-float render view can be reopened
    // only on an existing, identical RW import, never a sampled-only view.
    bool renderView = false;
    // Separate from direct render views. Only an identical tracked RT-cache
    // BGRA read/render import may reuse this padded, writable allocation.
    bool stagedRenderView = false;
    bool bgraUintView = false;
    // Armed only after a no-copy buffer has been constructed successfully.
    void (^deallocator)(void *, NSUInteger) = nil;

    Claim(void *address, size_t length, PackedBlocks layout = {}) :
        blocks(layout), surface(nullptr), id(0), base(uintptr_t(address)),
        width(0), height(0), surfaceWidth(0), surfaceHeight(0), pitch(0), bytes(length) {}
    Claim(IOSurfaceRef s, size_t w, size_t h, uint32_t f, Video420 v = {}) :
        video(v),
        surface(s), id(IOSurfaceGetID(s)), format(f), cache(IOSurfaceGetCacheMode(s)),
        base(uintptr_t(IOSurfaceGetBaseAddress(s))),
        width(w), height(h), surfaceWidth(IOSurfaceGetWidth(s)), surfaceHeight(IOSurfaceGetHeight(s)),
        pitch(v ? v.row[v.index] : IOSurfaceGetBytesPerRow(s)), bytes(IOSurfaceGetAllocSize(s)),
        planes(IOSurfaceGetPlaneCount(s)), elementBytes(IOSurfaceGetBytesPerElement(s))
    {
        CFRetain(surface);
    }
    Claim(const Claim &) = delete;
    Claim &operator=(const Claim &) = delete;
    ~Claim()
    {
        {
            std::lock_guard<std::mutex> guard(claimsLock);
            if (linked) {
                auto **link = &claims;
                while (*link && *link != this) link = &(*link)->next;
                if (*link == this) {
                    *link = next;
                    noteClaimRemovedLocked(base, bytes);
                }
                next = nullptr;
                linked = false;
            }
        }
        if (surfaceCounted && surface) IOSurfaceDecrementUseCount(surface);
        if (surface) CFRelease(surface);
    }

    HostState probe(vm_prot_t &prot) const noexcept
    {
        return probeHostSpans(base, bytes, primarySpan, extraSpans, prot);
    }

    void markDetached() noexcept
    {
        std::lock_guard<std::mutex> guard(claimsLock);
        if (linked) {
            auto **link = &claims;
            while (*link && *link != this) link = &(*link)->next;
            if (*link == this) {
                *link = next;
                noteClaimRemovedLocked(base, bytes);
            }
            next = nullptr;
            linked = false;
        }
        detached.store(true, std::memory_order_release);
    }

    bool detachIfStale() noexcept
    {
        if (detached.load(std::memory_order_acquire)) return true;
        if (!detachable.load(std::memory_order_acquire)) return false;
        vm_prot_t prot = 0;
        if (probe(prot) == HostState::Stale) {
            markDetached();
            return true;
        }
        return false;
    }

    static void returnBytes(void *context)
    {
        @autoreleasepool {
            // Keep the range excluded through the callback. No session or
            // registry mutex is held while user code or captures run.
            std::unique_ptr<Claim> claim(static_cast<Claim *>(context));
            claim->deallocator(reinterpret_cast<void *>(claim->base), claim->bytes);
        }
    }

    uintptr_t pixelAddress() const noexcept { return base + video.offset[video.index]; }
    // Cached read-only views retain the IOSurface object. The CPU takes a
    // temporary producer-pool use while snapshotting into separate GPU storage.
    IOSurfaceRef planeReadSurface() const noexcept
    {
        return staged && sampleOnly && video && !video.rgb8 && !video.rgb10() &&
               (!video.combined || Video420::biplanar8(video.format))
                   ? surface : nullptr;
    }
    bool hasRequiredSurfaceUse() const noexcept
    {
        return !surface || planeReadSurface() || IOSurfaceIsInUse(surface);
    }
    // Mach-port lookup can recreate a wrapper for the same kernel surface.
    // Both claims must describe the same read-only source in this session.
    // Matrix attachments and the producer seed belong to that source.
    bool sameWrappedVideoSource(const Claim &p) const noexcept
    {
        if (!Video420::biplanar8(video.format) || !planeReadSurface() || !p.planeReadSurface() ||
            surface == p.surface || !id || id != p.id || !base || base != p.base || bytes != p.bytes ||
            !ownerSession || ownerSession != p.ownerSession || p.retiring ||
            p.detached.load(std::memory_order_acquire) || cache != kIOSurfaceMapDefaultCache ||
            p.cache != cache || displayRotation || p.displayRotation || packedView || p.packedView ||
            surfaceWidth != p.surfaceWidth || surfaceHeight != p.surfaceHeight ||
            planes != p.planes || elementBytes != p.elementBytes || !video.sameStorageLayout(p.video))
            return false;
        const auto seed=IOSurfaceGetSeed(surface);
        if (video.combined || p.video.combined) {
            const bool fullChroma=Video420::fullChroma(video.format);
            const auto matrix=surfaceMatrix(surface,fullChroma);
            if (matrix == video420::Matrix::None || matrix != surfaceMatrix(p.surface,fullChroma))
                return false;
        }
        return seed == IOSurfaceGetSeed(p.surface) && seed == IOSurfaceGetSeed(surface);
    }

    // Independent planes and combined 8-bit views read the same retained
    // source. Each representation has its own read-only GPU allocation.
    bool otherVideoReadView(const Claim &p) const noexcept
    {
        const bool distinctPlanes = video.index != p.video.index && video.sameLayout(p.video);
        const bool biplanarViews = Video420::biplanar8(video.format) && video.combined != p.video.combined &&
            planeReadSurface() && p.planeReadSurface() && video.sameStorageLayout(p.video);
        if (!video || !p.video || (!distinctPlanes && !biplanarViews)) return false;
        if (surface != p.surface) return sameWrappedVideoSource(p);
        return staged && p.staged && sampleOnly && p.sampleOnly &&
               id && id == p.id && ownerSession && ownerSession == p.ownerSession &&
               base == p.base && bytes == p.bytes && cache == p.cache &&
               surfaceWidth == p.surfaceWidth && surfaceHeight == p.surfaceHeight;
    }
    size_t pixelBytes() const noexcept
    {
        return bgraUintView ? 16 : formatPixelBytes(format);
    }
    bool croppedBgraUint() const noexcept
    {
        return bgraUintView && width * pixelBytes() < pitch;
    }
    size_t gpuPitch() const noexcept
    {
        const size_t align = std::max<size_t>(64, 16 * pixelBytes());
        if (displayRotation || video.rgb10() || video.rgb8) return (width * 4 + 63) & ~size_t(63);
        if (video.combined) return (width * 8 + 127) & ~size_t(127);
        return staged ? (pitch + align - 1) & ~(align - 1) : pitch;
    }

    static bool invalid(const char **issue, const char *reason) noexcept
    {
        if (issue) *issue = reason;
        return false;
    }

    // The VM object behind an external IOSurface can itself be purgeable.
    // Require one writable anonymous VM object for the complete staged
    // export. Never change its protections or purge state.
    bool exportMemory(VMRegionSpan *first, ExportVMState &vm) const noexcept
    {
        if (!exportCandidate || !staged || packedView || planes || cache != kIOSurfaceMapDefaultCache ||
            width != surfaceWidth || height != surfaceHeight ||
            pitch != width * pixelBytes() || bytes != pitch * height) return false;
        vm_address_t region = 0;
        vm_size_t length = 0;
        vm_region_submap_info_data_64_t info{};
        uint64_t object = 0;
        if (!queryLeafRegion(base,region,length,info,object) || !object ||
            length - (base - region) < bytes || info.protection != (VM_PROT_READ | VM_PROT_WRITE) ||
            info.external_pager || info.shadow_depth || !ordinaryHostRegion(info) ||
            (info.share_mode != SM_TRUESHARED && info.share_mode != SM_PRIVATE) ||
            info.offset > UINT64_MAX - (base - region)) return false;
        if (!vm.check(base)) return false;
        const uint64_t offset = info.offset + (base - region);
        if (first) {
            *first = {base,base+bytes,object,offset,info.shadow_depth,info.behavior,false};
            return true;
        }
        return primarySpan.objectId == object && primarySpan.objectOffset == offset &&
               primarySpan.behavior == info.behavior;
    }

    bool valid(const char **issue = nullptr, VMRegionSpan *firstExport = nullptr,
               bool checkPurgeable = true) const noexcept
    {
        if (!surface) {
            if (!base || !bytes || bytes > UINT32_MAX || bytes > UINTPTR_MAX - base)
                return false;
            if (gop != GOP::None) {
                // Only inspect VM metadata. Even a byte read can fault on a framebuffer.
                const vm_prot_t required = gop == GOP::Target ? VM_PROT_READ | VM_PROT_WRITE : VM_PROT_READ;
                vm_prot_t prot = 0;
                return !heap && !staged && !(base % page) && !(bytes % page) &&
                       probe(prot) == HostState::Live && (prot & required) == required;
            }
            if (staged) return true;
            // Caller-supplied memory must not share an OS page with
            // unrelated data. KMD verifies writability and cache mode.
            static const size_t granule = size_t(getpagesize());
            return granule && !(granule % page) && !(base % granule) && !(bytes % granule);
        }
        const size_t pixel = pixelBytes();
        if ((!video.rgb10() && !video.rgb8 && !supportedSurfaceFormat(format)) || IOSurfaceGetPixelFormat(surface) != (video ? video.format : format))
            return invalid(issue,"format");
        if (!id || IOSurfaceGetID(surface) != id) return invalid(issue,"identity");
        static const size_t granule = size_t(getpagesize());
        const size_t baseAlign = staged ? page : std::max(page, granule);
        if (!base || (base % baseAlign) || uintptr_t(IOSurfaceGetBaseAddress(surface)) != base)
            return invalid(issue,"base");
        if (IOSurfaceGetCacheMode(surface) != cache) return invalid(issue,"surface-cache");
        if (!bytes || bytes > UINTPTR_MAX - base || bytes > UINT32_MAX ||
            IOSurfaceGetAllocSize(surface) != bytes) return invalid(issue,"allocation-size");
        if (!width || width > 16384 || !height || height > 16384 ||
            !surfaceWidth || surfaceWidth > 16384 || !surfaceHeight || surfaceHeight > 16384 ||
            IOSurfaceGetWidth(surface) != surfaceWidth || IOSurfaceGetHeight(surface) != surfaceHeight ||
            (!displayRotation && (width > surfaceWidth || height > surfaceHeight)))
            return invalid(issue,"dimensions");
        if (displayRotation && (!staged || sampleOnly || video || packedView || planes || format != bgra ||
            width != surfaceHeight || height != surfaceWidth || ((width | height) & 3) ||
            (pitch & 15) || (displayRotation != 1 && displayRotation != 3 && displayRotation != 4)))
            return invalid(issue,"rotated-layout");
        if (video) {
            Video420 current;
            current.combined=video.combined;
            current.rgb8=video.rgb8;
            current.rgb10View=video.rgb10View;
            if ((video.combined || video.rgb10() || video.rgb8) && video.index) return invalid(issue,"video-plane");
            if ((!sampleOnly && !video.rgb10() && !video.rgb8) || !staged || packedView ||
                planes != video.planeCount() || cache != kIOSurfaceMapDefaultCache ||
                !current.read(surface,video.index) || !video.sameLayout(current) ||
                width != video.planeExtent(surfaceWidth,video.index) ||
                height != video.planeExtent(surfaceHeight,video.index) ||
                format != (video.rgb10() ? video.format : video.rgb8 ? rgba : video.combined ? rgha :
                           fourCC(Video420::planePixelFormat(video.format,video.index))) || gpuPitch() > 0xffffffu / 8)
                return invalid(issue,"video-layout");
            uint32_t state = kIOSurfacePurgeableKeepCurrent;
            return (IOSurfaceSetPurgeable(surface,kIOSurfacePurgeableKeepCurrent,&state) == KERN_SUCCESS &&
                    state == kIOSurfacePurgeableNonVolatile) || invalid(issue,"video-purgeable");
        }
        if (pitch < formatPixelBytes(format) * surfaceWidth || pitch > 0xffffffu / 8 ||
            surfaceHeight > SIZE_MAX / pitch || IOSurfaceGetBytesPerRow(surface) != pitch)
            return invalid(issue,"pitch");
        const size_t surfaceSpan = pitch * surfaceHeight;
        // A uint4 names four BGRA pixels. A single group may be left
        // untouched at row end. Bound the extra snapshot per lease.
        const bool crop = surfaceWidth == 4 * (width + 1) && surfaceSpan <= 16u * 1024u * 1024u;
        const bool rawUint = bgraUintView && staged && format == bgra && !planes &&
            !packedView && !sampleOnly && !displayRotation && elementBytes == 4 &&
            IOSurfaceAllowsPixelSizeCasting(surface) && (cache == kIOSurfaceMapDefaultCache || cache == kIOMapCopybackCache) &&
            (surfaceWidth == 4 * width || crop) &&
            height == surfaceHeight && pitch == surfaceWidth * elementBytes &&
            bytes >= surfaceSpan && bytes - surfaceSpan < page;
        if (bgraUintView && !rawUint) return invalid(issue,"bgra-uint-layout");
        if (format == la08) {
            // Compact read-only masks may round their external rows to
            // 16 or 32 bytes. Only visible texels go into the GPU's
            // separately aligned staging rows. Keep write targets strict.
            const size_t visible = pixel * width;
            const bool compactSample = sampleOnly && width == surfaceWidth && height == surfaceHeight &&
                bytes == surfaceSpan && (pitch == visible || pitch == ((visible + 15) & ~size_t(15)) ||
                                         pitch == ((visible + 31) & ~size_t(31)));
            if (!staged || cache != kIOSurfaceMapDefaultCache || ((pitch & 63) && !compactSample))
                return invalid(issue,"mask-layout");
        }
        if (staged) {
            // Offscreen l10r rows are already 64-byte aligned. Pad only
            // the GPU storage and never import the partial surface page.
            const bool tenBit = format == l10r && cache == kIOSurfaceMapDefaultCache &&
                                !(pitch & 63) && bytes == surfaceSpan;
            // A padded WC IOSurface stays CPU-side. Only its visible BGRA/RGBA/RGhA
            // rows cross the existing locked, seed-checked staging path.
            const bool wc = stagedWC && cache == kIOSurfaceMapWriteCombineCache &&
                            (format == bgra || format == rgba || format == rgha) &&
                            !planes && !packedView && elementBytes == pixel && !(pitch & 63);
            const bool realTime = (format == rgha || format == bgra || format == rgba) && cache == kIOMapRealTimeCache;
            const bool compactHalf = format == rgha && width == surfaceWidth && height == surfaceHeight &&
                                     a8xx::compactHalfRows(a8xx::Format::RGBA16Float, uint32_t(width), uint32_t(height),
                                                           pitch, 0);
            const bool page16KSlack = ((height & 3) != 0 || compactHalf) &&
                                      (cache == kIOSurfaceMapDefaultCache || realTime || wc) &&
                                      !planes && !packedView && elementBytes == pixel &&
                                      !(bytes % page) && bytes >= surfaceSpan && bytes - surfaceSpan < 16384u;
            // This exception is only for a tracked, offscreen color view.
            // Copies stop at the visible edge. Do not import padded pages.
            const bool tileRows = paddedColorRows && cache == kIOSurfaceMapDefaultCache &&
                !planes && !packedView && elementBytes == 4 &&
                paddedColorLayout(format,width,height,surfaceWidth,surfaceHeight,pitch,bytes);
            const bool spanOK = rawUint || bytes == surfaceSpan || page16KSlack || tileRows ||
                (!(bytes % page) && bytes >= surfaceSpan && bytes - surfaceSpan < page);
            const bool stagedFormat = format != l10r || tenBit;
            if (!stagedFormat || !spanOK || pitch % pixel ||
                gpuPitch() > 0xffffffu / 8 || (cache != kIOSurfaceMapDefaultCache && !realTime && !wc && !rawUint))
                return invalid(issue,"staged-layout");
        } else if (sampleOnly
                       ? !directLinearSampleLayoutOK(format,width,height,surfaceWidth,surfaceHeight,pitch,bytes,
                                                     partialTailSampleEligible(format,planes,packedView,cache))
                       : !directRenderLayoutOK(format,width,height,surfaceWidth,surfaceHeight,pitch,bytes,exactHeight)) {
            return invalid(issue,"direct-layout");
        }
        if (IOSurfaceGetPlaneCount(surface) != planes || planes > 1 || (planes && !packedView))
            return invalid(issue,"plane-count");
        if (IOSurfaceGetElementWidth(surface) != 1 || IOSurfaceGetElementHeight(surface) != 1)
            return invalid(issue,"element-shape");
        if (IOSurfaceGetBytesPerElement(surface) != elementBytes ||
            (!rawUint && elementBytes != pixel && !(packedView && elementBytes == 1)))
            return invalid(issue,"element-bytes");
        // IOSurface defaults kIOSurfaceBytesPerElement to 1 when omitted.
        // Only a known packed format and exact visible extent can supply that
        // missing information. Never import its host pages into the GPU.
        if (packedView && (!staged || (format != bgra && format != rgba && format != rgha) ||
            cache != kIOSurfaceMapDefaultCache || width != surfaceWidth || height != surfaceHeight ||
            pitch != width * pixel || bytes != surfaceSpan))
            return invalid(issue,"packed-extent");
        if (planes && (IOSurfaceGetWidthOfPlane(surface,0) != surfaceWidth ||
            IOSurfaceGetHeightOfPlane(surface,0) != surfaceHeight || IOSurfaceGetBytesPerRowOfPlane(surface,0) != pitch ||
            IOSurfaceGetBytesPerElementOfPlane(surface,0) != pixel ||
            IOSurfaceGetElementWidthOfPlane(surface,0) != 1 || IOSurfaceGetElementHeightOfPlane(surface,0) != 1))
            return invalid(issue,"plane-layout");
        const auto subsampling = IOSurfaceGetSubsampling(surface);
        const size_t components = IOSurfaceGetNumberOfComponentsOfPlane(surface,0);
        if ((!rawUint || subsampling != kIOSurfaceSubsamplingNone) &&
            subsampling != kIOSurfaceSubsamplingUnknown) return invalid(issue,"subsampling");
        if (components && (!rawUint || components != 4)) return invalid(issue,"components");
        if (components) {
            constexpr IOSurfaceComponentName names[]{kIOSurfaceComponentNameBlue, kIOSurfaceComponentNameGreen,
                                                    kIOSurfaceComponentNameRed, kIOSurfaceComponentNameAlpha};
            unsigned channels = 0;
            for (size_t i = 0; i < components; ++i) {
                const size_t offset = IOSurfaceGetBitOffsetOfComponentOfPlane(surface,0,i);
                if (offset > 24 || offset % 8 || IOSurfaceGetBitDepthOfComponentOfPlane(surface,0,i) != 8 ||
                    IOSurfaceGetNameOfComponentOfPlane(surface,0,i) != names[offset/8])
                    return invalid(issue,"bgra-uint-components");
                channels |= 1u << (offset/8);
            }
            if (channels != 15) return invalid(issue,"bgra-uint-components");
        }
        if (uintptr_t(IOSurfaceGetBaseAddressOfPlane(surface,0)) != base) return invalid(issue,"plane-base");
        if (!checkPurgeable && surfaceCounted && !primarySpan.objectId) return true;
        uint32_t state = kIOSurfacePurgeableKeepCurrent;
        const auto result = IOSurfaceSetPurgeable(surface,kIOSurfacePurgeableKeepCurrent,&state);
        if (result == KERN_SUCCESS && state == kIOSurfacePurgeableNonVolatile && !primarySpan.objectId)
            return true;
        // A previously verified export must retain its object and offset
        // even if a later surface query succeeds after taking a use count.
        // Recheck the VM state at each transfer without changing it.
        ExportVMState vm;
        const bool wrapped = state == kIOSurfacePurgeableNonVolatile &&
            (result == KERN_INVALID_ARGUMENT || (result == KERN_SUCCESS && primarySpan.objectId)) &&
            (firstExport || primarySpan.objectId) && exportMemory(firstExport,vm);
#if defined(XMETAL_DRIVER_BUNDLE)
        static std::atomic_bool observed[3][8]{};
        const unsigned kind = wrapped ? (vm.result == KERN_SUCCESS ? 6 : 0) :
            vm.result == KERN_SUCCESS ? 7 : result == KERN_INVALID_ARGUMENT ? 1 : result != KERN_SUCCESS ? 2 :
            state == kIOSurfacePurgeableVolatile ? 3 : state == kIOSurfacePurgeableEmpty ? 4 : 5;
        if (!observed[format == bgra ? 0 : format == rgha ? 1 : 2][kind].exchange(true,std::memory_order_relaxed))
            os_log(OS_LOG_DEFAULT, "xMetal IOSurface purge rc=%{public}x state=%{public}x vmRC=%{public}d "
                   "fourcc=%{public}x size=%{public}zux%{public}zu row=%{public}zu "
                   "staged=%{public}d counted=%{public}d wrapped=%{public}d vmState=%{public}d",
                   unsigned(result),state,vm.result,format,width,height,pitch,staged,surfaceCounted,wrapped,
                   vm.result == KERN_SUCCESS ? vm.state : -1);
#endif
        return wrapped || invalid(issue,"purgeable");
    }

    bool isPlainHostBytes() const noexcept
    {
        return !surface && !heap && gop == GOP::None && !blocks;
    }

    bool canAliasHostBytesWithSpans(const Claim &other, const VMRegionSpan &ap,
                                    const std::vector<VMRegionSpan> &ae,
                                    bool thisStaged, SurfaceMap thisMapMode) const noexcept
    {
        if (!isPlainHostBytes() || !other.isPlainHostBytes()) return false;
        if (!ownerSession || other.ownerSession != ownerSession) return false;
        if (other.retiring || other.detached.load(std::memory_order_acquire)) return false;
        if (!(base < other.base + other.bytes && other.base < base + bytes)) return false;
        if (!thisStaged && !other.staged && thisMapMode != other.hostMapMode) return false;
        return !hasDisjointVaBackingOverlap(ap, ae, other.primarySpan, other.extraSpans);
    }

    bool reserve(xMetalBuffer *__strong *sample = nullptr, bool allowStagedSample = false,
                 bool *gopStagedConflict = nullptr, const char **issue = nullptr,
                 bool lookupOnly = false)
    {
        VMRegionSpan backing{};
        if (!valid(issue,exportCandidate ? &backing : nullptr)) return false;
        if (backing.objectId) primarySpan = backing;
        {
            std::lock_guard<std::mutex> guard(claimsLock);
            if (isolated) return invalid(issue,"isolation");
            for (auto *r = callers; r; r = r->next) {
                if (heap && r == &heap->arena->boundary) continue;
                if (base < r->end && r->begin < base + bytes) return invalid(issue,"caller-overlap");
            }
            for (auto **link = &claims; *link; ) {
                auto *p = *link;
                const bool vaOverlap = base < p->base + p->bytes && p->base < base + bytes;
                const bool backingOverlap = (staged || p->staged) &&
                                            claimSpansOverlapBacking(primarySpan, extraSpans,
                                                                     p->primarySpan, p->extraSpans);
                if ((!id || id != p->id) && !vaOverlap && !backingOverlap) {
                    link = &p->next;
                    continue;
                }
                if (!lookupOnly && reapStaleClaimLocked(link)) continue;
                if (otherVideoReadView(*p) ||
                    canAliasHostBytesWithSpans(*p, primarySpan, extraSpans, staged, hostMapMode)) {
                    link = &p->next;
                    continue;
                }
                // A second wrapper of the same live IOSurface may sample an
                // existing ordinary staging BO. The checks below still require
                // the original VA and complete view and carrier layout.
                const bool stagedSample = sampleOnly && staged && p->staged && !video && !p->video &&
                    cache == kIOSurfaceMapDefaultCache && !packedView && !p->packedView &&
                    !primarySpan.objectId && !p->primarySpan.objectId;
                const bool sameSurface = surface == p->surface ||
                    (p->surface && id && id == p->id && ((!staged && !p->staged) || stagedSample)) ||
                    (sample && sameWrappedVideoSource(*p));
                if (vaOverlap && sample && surface && sameSurface && id == p->id && base == p->base &&
                    ownerSession && ownerSession == p->ownerSession &&
                    !p->retiring && !p->detached.load(std::memory_order_acquire) &&
                    video.index == p->video.index && video.sameLayout(p->video) &&
                    !displayRotation && !p->displayRotation && width == p->width && height == p->height &&
                    surfaceWidth == p->surfaceWidth && surfaceHeight == p->surfaceHeight &&
                    pitch == p->pitch && bytes == p->bytes &&
                    format == p->format && cache == p->cache && planes == p->planes &&
                    elementBytes == p->elementBytes && packedView == p->packedView && p->sampleAliasable &&
                    (!renderView || (p->renderView && !staged && !p->staged)) &&
                    (!stagedRenderView || (p->stagedRenderView && staged && p->staged && surface == p->surface)) &&
                    (staged == p->staged || (allowStagedSample && p->staged))) {
                    // The first import may have learned that the KMD cannot
                    // map these pages. Its padded row pitch belongs to all aliases.
                    staged = p->staged;
                    *sample = p->sampleStorage;
                } else if (vaOverlap && sample && gop == GOP::Source && !surface &&
                           p->surface && p->base == base && p->bytes >= bytes) {
                    if (p->staged) {
                        if (gopStagedConflict) *gopStagedConflict = true;
                    } else {
                        *sample = p->sampleStorage;
                    }
                }
                return invalid(issue,id && id == p->id ? "live-surface" : "claim-overlap");
            }
            // Shader-read-only aliases can share an existing export but cannot
            // establish a new claim on caller memory.
            if (surface && primarySpan.objectId && sample) return invalid(issue,"external-no-owner");
            if (lookupOnly) return false;
            next = claims;
            claims = this;
            linked = true;
            noteClaimInsertedLocked(base, bytes);
        }
        if (!surface) return true;
        // Pool accounting is independent of CF ownership and GPU ordering.
        // No CPU pixel access in this path, hence no IOSurfaceLock interval.
        if (!planeReadSurface()) {
            IOSurfaceIncrementUseCount(surface);
            surfaceCounted = true;
            if (!IOSurfaceIsInUse(surface)) return invalid(issue,"use-count");
        }
        if (!valid(issue)) return false;
        verifiedSeed = IOSurfaceGetSeed(surface);
        return true;
    }
    bool submitVerified = false;
    uint32_t verifiedSeed = 0;
};

void rebuildClaimBoundsLocked() noexcept
{
    size_t count = 0;
    uintptr_t lo = UINTPTR_MAX, hi = 0;
    for (auto *p = claims; p; p = p->next) {
        const uintptr_t end = safeClaimEnd(p->base, p->bytes);
        if (p->base < lo) lo = p->base;
        if (end > hi) hi = end;
        ++count;
    }
    gClaimCount.store(count, std::memory_order_relaxed);
    gMinClaimAddr.store(count ? lo : UINTPTR_MAX, std::memory_order_relaxed);
    gMaxClaimEnd.store(count ? hi : 0, std::memory_order_relaxed);
}

bool reapStaleClaimLocked(Claim **link) noexcept
{
    Claim *p = *link;
    if (!p || !p->detachable.load(std::memory_order_acquire)) return false;
    vm_prot_t prot = 0;
    if (p->probe(prot) != HostState::Stale) return false;
    *link = p->next;
    noteClaimRemovedLocked(p->base, p->bytes);
    p->next = nullptr;
    p->linked = false;
    p->detached.store(true, std::memory_order_release);
    return true;
}

bool CallerRange::reserve(const Session *readSession)
{
    std::lock_guard<std::mutex> guard(claimsLock);
    if (heap && isolated) return false;
    bool covered = !readSession;
    for (auto *r = callers; r; r = r->next)
        if ((heap || r->heap) && begin < r->end && r->begin < end) return false;
    for (auto **link = &claims; *link; ) {
        auto *p = *link;
        if (begin >= p->base + p->bytes || p->base >= end) {
            link = &p->next;
            continue;
        }
        if (reapStaleClaimLocked(link)) continue;
        // While a texture upload holds this session's lock, one or more live
        // no-copy MTLBuffers on this session can cover the caller span. Never
        // allow an IOSurface, heap, scanout, packed ASTC, retiring claim, or
        // a second device's claim.
        if (!readSession || heap || !p->linked || !p->isPlainHostBytes() ||
            p->ownerSession != readSession || p->retiring ||
            p->detached.load(std::memory_order_acquire))
            return false;
        if (begin >= p->base && end <= p->base + p->bytes) covered = true;
        link = &p->next;
    }
    if (!covered) return false;
    next = callers;
    callers = this;
    linked = true;
    if (heap) noteHeapCallerInsertedLocked(begin, end);
    return true;
}

struct Lease final : SurfaceHold {
    bool pooledDrawable = false;
    bool teardownHold = false;
    bool adjustDrawableUse(DrawableUse op) noexcept override
    {
        if (!pooledDrawable) return false;
        if (op == DrawableUse::Release) IOSurfaceDecrementUseCount(claim->surface);
        else if (op == DrawableUse::Acquire || !teardownHold) {
            IOSurfaceIncrementUseCount(claim->surface);
            if (op == DrawableUse::Hold) teardownHold = true;
        }
        return true;
    }
    bool adjustFrameSourceUse(bool acquire) noexcept override
    {
        if (!stagedBytes || mapMode != SurfaceMap::ReadOnly || !iosurface()) return false;
        auto source = claim->planeReadSurface();
        if (!source) return false;
        if (acquire) IOSurfaceIncrementUseCount(source);
        else IOSurfaceDecrementUseCount(source);
        if (claim->video.planar())
            notePlanar(acquire ? PlanarOp::Queued : PlanarOp::Released, claim->video.index);
        return true;
    }

    std::unique_ptr<Claim> claim;
    // mapMode describes the GPU mapping. CPU snapshots and writeback have
    // independent permissions and must also pass the live VA checks below.
    bool hostReadable = false;
    bool hostWritable = false;
    uint32_t seed = 0;
    uint32_t uploadedSeed = 0;
    video420::Matrix uploadedMatrix=video420::Matrix::None;
    std::unique_ptr<uint8_t[]> videoSnapshot;
    std::unique_ptr<uint8_t[]> croppedBgraSnapshot;
    bool uploadedValid = false, loadedRGB10 = false;
    std::mutex videoStageLock_;
    Lease(uintptr_t address, HeapIdentityRef group, bool tracked = true)
        : SurfaceHold(address,std::move(group),tracked) {}
    uint64_t manifestCpuTag() const noexcept override
    {
        if (!claim || !claim->surface || stagedBytes) return 0;
        return (UINT64_C(1) << 63) | uint64_t(IOSurfaceGetSeed(claim->surface));
    }
    bool valid() const noexcept override { return validIdentity(wcHandle.has_value()); }
    bool validForSubmitVideoLocked() const noexcept
    {
        return uploadedValid && claim->valid() &&
               (!claim->video.combined || surfaceMatrix(claim->surface,Video420::fullChroma(claim->video.format)) == uploadedMatrix) &&
               IOSurfaceGetSeed(claim->surface) == uploadedSeed;
    }
    bool validForSubmit() noexcept override
    {
        if (!claim) return false;
        if (!claim->surface) return validIdentity(wcHandle.has_value());
        if (!claim->hasRequiredSurfaceUse()) return false;
        // Called after all staged uploads, immediately before submission.
        // A producer racing the two plane snapshots must invalidate the pair.
        if (claim->video) {
            if (claim->video.combined || claim->video.rgb10() || claim->video.rgb8) {
                std::lock_guard<std::mutex> guard(videoStageLock_);
                return validForSubmitVideoLocked();
            }
            const bool ok = validForSubmitVideoLocked();
            if (claim->video.planar())
                notePlanar(ok ? PlanarOp::Validated : PlanarOp::Stale, claim->video.index);
            return ok;
        }
        const uint32_t currentSeed = IOSurfaceGetSeed(claim->surface);
        if (claim->surfaceCounted && !claim->primarySpan.objectId &&
            claim->submitVerified && currentSeed == claim->verifiedSeed) {
            const auto mode = IOSurfaceGetCacheMode(claim->surface);
            if (mode != claim->cache) return false;
            if (!wcHandle.has_value()) return true;
            return mode == kIOSurfaceMapWriteCombineCache || mode == kIOMapRealTimeCache;
        }
        const bool fastCache = claim->cache == kIOMapRealTimeCache ||
                               claim->cache == kIOSurfaceMapWriteCombineCache;
        const bool skipPurge = claim->surfaceCounted && !claim->primarySpan.objectId &&
            currentSeed == claim->verifiedSeed && (fastCache && !claim->staged);
        if (!claim->valid(nullptr, nullptr, !skipPurge)) return false;
        if (claim->surfaceCounted && !claim->primarySpan.objectId) {
            claim->verifiedSeed = currentSeed;
            claim->submitVerified = true;
        }
        if (!wcHandle.has_value()) return true;
        const auto mode = IOSurfaceGetCacheMode(claim->surface);
        return mode == kIOSurfaceMapWriteCombineCache || mode == kIOMapRealTimeCache;
    }
    bool validForScanout() const noexcept
    {
        // This mirrors bindClaim's direct IOSurface rule without reading
        // the WC handle while another queue renews the mapping.
        return validIdentity(iosurface() && mapMode != SurfaceMap::Coherent && mapMode != SurfaceMap::ReadOnly);
    }
    bool validIdentity(bool checkCache) const noexcept
    {
        if (!claim || !claim->valid() || (!pooledDrawable && !claim->hasRequiredSurfaceUse()))
            return false;
        if (!checkCache) return true;
        if (!claim->surface) return false;
        const auto mode = IOSurfaceGetCacheMode(claim->surface);
        return mode == kIOSurfaceMapWriteCombineCache || mode == kIOMapRealTimeCache;
    }
    bool detached() const noexcept override
    {
        return claim && claim->detached.load(std::memory_order_acquire);
    }
    bool detachIfStale() noexcept override
    {
        return claim && claim->detachIfStale();
    }
    bool detachedWritable() const noexcept override
    {
        return claim && claim->initiallyWritable;
    }
    bool iosurface() const noexcept override
    {
        return claim && claim->surface != nullptr;
    }
    bool hostBuffer(bool write) const noexcept override
    {
        if (!claim || claim->surface || released || wcHandle || !(write ? hostWritable : hostReadable) || !valid() ||
            base != claim->base || (stagedBytes && stagedBytes != claim->bytes)) return false;
        if (claim->detached.load(std::memory_order_acquire)) return false;
        const vm_prot_t need = write ? (VM_PROT_READ | VM_PROT_WRITE) : VM_PROT_READ;
        if (claim->detachable.load(std::memory_order_acquire)) {
            vm_prot_t prot = 0;
            return claim->probe(prot) == HostState::Live && (prot & need) == need;
        }
        if (claim->vmProbingDenied) return !stagedBytes && (write ? hostWritable : hostReadable);
        return hostMemoryAccessible(base, claim->bytes, need, stagedBytes != 0);
    }
    const void *readableHostBytes(void *address) noexcept override
    {
        if (!claim) return nullptr;
        if (claim->detached.load(std::memory_order_acquire))
            return stagedBytes && address ? address : nullptr;
        if (claim->detachable.load(std::memory_order_acquire)) {
            vm_prot_t prot = 0;
            const auto state = claim->probe(prot);
            if (state == HostState::Stale) {
                claim->markDetached();
                return stagedBytes && address ? address : nullptr;
            }
            if (claim->surface || released || wcHandle || !hostReadable || !valid() ||
                base != claim->base || (stagedBytes && stagedBytes != claim->bytes))
                return nullptr;
            return state == HostState::Live && (prot & VM_PROT_READ) == VM_PROT_READ ?
                   reinterpret_cast<const void *>(base) : nullptr;
        }
        if (claim->surface || released || wcHandle || !hostReadable || !valid() ||
            base != claim->base || (stagedBytes && stagedBytes != claim->bytes))
            return nullptr;
        if (claim->vmProbingDenied)
            return !stagedBytes ? reinterpret_cast<const void *>(base) : nullptr;
        return hostMemoryAccessible(base, claim->bytes, VM_PROT_READ, stagedBytes != 0) ?
               reinterpret_cast<const void *>(base) : nullptr;
    }
    bool publish(bool writeback) noexcept override
    {
        // This GPU does not attach an Apple IOSurface fence. Do not touch CPU
        // pixels or hold a lock across submission. Only mark a successfully
        // retired direct write when no other producer has advanced the seed.
        if (!publishDirect || stagedBytes || released || wcHandle || !hostWritable ||
            mapMode != SurfaceMap::Coherent || !iosurface() || detached() ||
            claim->cache != kIOSurfaceMapDefaultCache || !supportedSurfaceFormat(claim->format) ||
            claim->staged || !valid()) return false;
        const auto surface = claim->surface;
        const uint32_t initial = IOSurfaceGetSeed(surface);
        if (writeback && initial != seed) return false;
        const auto flags = IOSurfaceLockOptions(kIOSurfaceLockAvoidSync |
            (writeback ? IOSurfaceLockOptions(0) : kIOSurfaceLockReadOnly));
        uint32_t before = 0, after = 0;
        if (IOSurfaceLock(surface, flags, &before) != KERN_SUCCESS) return false;
        const auto status = IOSurfaceUnlock(surface, flags, &after);
        const uint32_t expected = initial + unsigned(writeback);
        if (status != KERN_SUCCESS || (before != initial && before != expected) ||
            after != expected) return false;
        seed = after;
        if (claim->surfaceCounted && !claim->primarySpan.objectId) {
            claim->verifiedSeed = after;
            claim->submitVerified = true;
        }
        return true;
    }
    bool transferRange(void *address, bool writeback, size_t offset, size_t length) noexcept override
    {
        if (!claim || claim->surface || claim->blocks) return transfer(address, writeback);
        if (!address || !stagedBytes || !valid()) return false;
        const auto &c = *claim;
        if (c.heap || c.bytes != stagedBytes || (writeback && !hostWritable) ||
            offset > c.bytes || length > c.bytes - offset) return false;
        if (!length) return true;
        if (c.detached.load(std::memory_order_acquire))
            return !writeback || c.initiallyWritable;
        const vm_prot_t need = writeback ? (VM_PROT_READ | VM_PROT_WRITE) : VM_PROT_READ;
        if (c.detachable.load(std::memory_order_acquire)) {
            vm_prot_t prot = 0;
            if (c.probe(prot) == HostState::Stale) {
                claim->markDetached();
                return !writeback || c.initiallyWritable;
            }
            if ((prot & need) != need) return false;
        } else if (!hostMemoryAccessible(c.base, c.bytes, need, true)) {
            return false;
        }
        auto *host = reinterpret_cast<uint8_t *>(c.base) + offset;
        auto *bo = static_cast<uint8_t *>(address) + offset;
        if (c.graphFile) return transferGraphFile(bo,c.base+offset,length,writeback);
        if (writeback) std::memcpy(host, bo, length);
        else std::memcpy(bo, host, length);
        return true;
    }
    bool transfer(void *address, bool writeback) noexcept override
    {
        return transferImpl(address,writeback,nullptr);
    }
    bool stageUpload(void *address, VideoUploadTiming *timing) noexcept override
    {
        return transferImpl(address,false,timing);
    }
    void convertBiplanar(const Claim &c, video420::Matrix matrix, const uint8_t *luma, const uint8_t *chroma,
                         uint8_t *bo, VideoUploadTiming *timing) noexcept
    {
        size_t lumaRow = c.video.row[0], chromaRow = c.video.row[1];
        if (Video420::biplanar8(c.video.format)) {
            const size_t chromaHeight = c.video.planeExtent(c.height,1);
            const size_t chromaBytes = 2 * c.video.planeExtent(c.width,1);
            const size_t lumaSize = c.width * c.height;
            const bool compare = videoSnapshot && uploadedValid;
            // A byte-for-byte snapshot is optional. Convert large frames directly
            // rather than retaining another copy for every surface in a pool.
            const size_t bytes = lumaSize + chromaBytes * chromaHeight;
            if (!videoSnapshot && bytes <= 16u * 1024u * 1024u)
                videoSnapshot.reset(new (std::nothrow) uint8_t[bytes]);
            if (videoSnapshot) {
                // The seed checks the lock interval. A producer can update
                // mapped pixels independently of that counter, so compare
                // visible input bytes before reusing the converted image.
                bool changed = false;
                auto refresh = [&](const uint8_t *source, size_t srcRow, uint8_t *dest,
                                   size_t visible, size_t rows) {
                    for (size_t row = 0; row < rows; ++row, source += srcRow, dest += visible) {
                        if (compare && !std::memcmp(source, dest, visible)) continue;
                        std::memcpy(dest, source, visible);
                        changed = true;
                    }
                };
                refresh(luma, lumaRow, videoSnapshot.get(), c.width, c.height);
                refresh(chroma, chromaRow, videoSnapshot.get() + lumaSize, chromaBytes, chromaHeight);
                if (!changed && matrix == uploadedMatrix) return;
                luma = videoSnapshot.get();
                chroma = luma + lumaSize;
                lumaRow = c.width;
                chromaRow = chromaBytes;
            }
        }
        const auto start = timing ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
        const auto parts = video420::convert(video420::transform(Video420::fullRange(c.video.format),matrix),
                                            luma,lumaRow,chroma,chromaRow,c.width,c.height,bo,c.gpuPitch(),
                                            Video420::fullChroma(c.video.format));
        if (timing) timing->record(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)-start,c.width,c.height,parts);
    }
    bool transferImpl(void *address, bool writeback, VideoUploadTiming *timing) noexcept
    {
        if (!address || !stagedBytes || !valid()) return false;
        const auto &c = *claim;
        if (!c.surface) {
            if (c.heap || c.bytes != stagedBytes || (writeback && !hostWritable)) return false;
            if (c.detached.load(std::memory_order_acquire))
                return !writeback || c.initiallyWritable;
            const vm_prot_t need = writeback ? (VM_PROT_READ | VM_PROT_WRITE) : VM_PROT_READ;
            if (c.detachable.load(std::memory_order_acquire)) {
                vm_prot_t prot = 0;
                if (c.probe(prot) == HostState::Stale) {
                    claim->markDetached();
                    return !writeback || c.initiallyWritable;
                }
                if ((prot & need) != need) return false;
            } else if (!hostMemoryAccessible(c.base, c.bytes, need, true)) {
                return false;
            }
            if (c.graphFile) return transferGraphFile(address,c.base,c.bytes,writeback);
            if (c.blocks) {
                c.blocks.transfer(c.base, address, writeback);
                return true;
            }
            auto *host = reinterpret_cast<uint8_t *>(c.base);
            auto *bo = static_cast<uint8_t *>(address);
            if (writeback) std::memcpy(host, bo, c.bytes);
            else std::memcpy(bo, host, c.bytes);
            return true;
        }
        if (writeback && c.video && ((!c.video.rgb10() && !c.video.rgb8) || !hostWritable)) return false;
        std::unique_lock<std::mutex> videoGuard(videoStageLock_, std::defer_lock);
        if (c.video.combined || c.video.rgb10() || c.video.rgb8) videoGuard.lock();
        const PlaneReadUse use(c.planeReadSurface());
        if (!use) {
            uploadedValid = false;
            return false;
        }
        const auto flags = writeback ? IOSurfaceLockOptions(0) : kIOSurfaceLockReadOnly;
        const uint32_t initial = IOSurfaceGetSeed(c.surface);
        if (writeback && initial != seed) {
            uploadedValid = false;
            return false;
        }
        const bool croppedUint = c.croppedBgraUint();
        const size_t rowBytes = c.width * c.pixelBytes();
        if (croppedUint) {
            if (!writeback && !croppedBgraSnapshot)
                croppedBgraSnapshot.reset(new (std::nothrow) uint8_t[rowBytes * c.height]);
            if (!croppedBgraSnapshot || (writeback && !uploadedValid)) {
                uploadedValid = false;
                return false;
            }
        }
        // A synchronized producer can write the carrier through another
        // device without advancing its CPU seed. Refresh the cropped view
        // every time so untouched visible texels survive a partial store.
        if (!c.video && !croppedUint && !writeback && uploadedValid && initial == uploadedSeed && validForSubmit()) {
            seed = initial;
            return true;
        }
        uint32_t before = 0, after = 0;
        if (IOSurfaceLock(c.surface, flags, &before) != KERN_SUCCESS) {
            uploadedValid = false;
            return false;
        }
        const uint32_t expected = initial + unsigned(writeback);
        const bool fullChroma=Video420::fullChroma(c.video.format);
        const auto matrix=c.video.combined ? surfaceMatrix(c.surface,fullChroma) : video420::Matrix::None;
        bool ok = (before == initial || before == expected) && valid() &&
                  (!croppedUint || IOSurfaceGetSeed(c.surface) == before) &&
                  (!c.video.combined || matrix!=video420::Matrix::None);
        if (ok) {
            auto *pixels = reinterpret_cast<uint8_t *>(c.pixelAddress());
            auto *bo = static_cast<uint8_t *>(address);
            const auto gpuPitch = c.gpuPitch();
            const bool wcRead = !writeback && c.cache == kIOSurfaceMapWriteCombineCache;
            if (c.displayRotation) {
                // 1 stores clockwise, 3 counterclockwise. Apple rotation 4
                // loads the transpose but stores clockwise, so never reuse
                // its pre-store image for a subsequent LOAD.
                if (writeback)
                    turnDisplay(bo,gpuPitch,pixels,c.pitch,c.width,c.height,c.displayRotation!=3,c.displayRotation==3);
                else
                    turnDisplay(pixels,c.pitch,bo,gpuPitch,c.surfaceWidth,c.surfaceHeight,
                                c.displayRotation==3,c.displayRotation==1);
            } else if (c.video.rgb10()) {
                auto *br=reinterpret_cast<uint8_t *>(c.base+c.video.offset[1]);
                if (writeback)
                    video420::storeRGB10(pixels,c.pitch,br,c.video.row[1],c.width,c.height,bo,gpuPitch,loadedRGB10);
                else
                    video420::loadRGB10(pixels,c.pitch,br,c.video.row[1],c.width,c.height,bo,gpuPitch);
                loadedRGB10 = !writeback;
            } else if (c.video.rgb8) {
                auto *uv=reinterpret_cast<uint8_t *>(c.base+c.video.offset[1]);
                if (writeback)
                    video420::storeRGB8(pixels,c.pitch,uv,c.video.row[1],c.width,c.height,bo,gpuPitch,loadedRGB10);
                else
                    video420::loadRGB8(pixels,c.pitch,uv,c.video.row[1],c.width,c.height,bo,gpuPitch);
                loadedRGB10 = !writeback;
            } else if (c.video.combined) {
                const auto *uv=reinterpret_cast<const uint8_t *>(c.base+c.video.offset[1]);
                convertBiplanar(c,matrix,pixels,uv,bo,timing);
            } else if (croppedUint) {
                auto *snapshot = croppedBgraSnapshot.get();
                if (writeback) {
                    // On Apple Silicon the write lock can itself add one to
                    // the seed. Verify all visible bytes before any stores.
                    for (size_t y = 0; ok && y < c.height; ++y)
                        ok = !std::memcmp(snapshot + y*rowBytes,pixels + y*c.pitch,rowBytes);
                    ok = ok && IOSurfaceGetSeed(c.surface) == before;
                    if (ok)
                        for (size_t y = 0; y < c.height; ++y)
                            std::memcpy(pixels + y*c.pitch,bo + y*gpuPitch,rowBytes);
                } else {
                    for (size_t y = 0; y < c.height; ++y) {
                        auto *snapshotRow = snapshot + y*rowBytes;
                        std::memcpy(snapshotRow,pixels + y*c.pitch,rowBytes);
                        std::memcpy(bo + y*gpuPitch,snapshotRow,rowBytes);
                    }
                }
            } else if (c.pitch == gpuPitch && rowBytes == c.pitch) {
                const size_t totalBytes = rowBytes * c.height;
                if (writeback) std::memcpy(pixels, bo, totalBytes);
                else if (wcRead) copyFromWC(bo, pixels, totalBytes);
                else std::memcpy(bo, pixels, totalBytes);
            } else {
                for (size_t y = 0; y < c.height; ++y) {
                    if (writeback) std::memcpy(pixels + y*c.pitch, bo + y*gpuPitch, rowBytes);
                    else if (wcRead) copyFromWC(bo + y*gpuPitch, pixels + y*c.pitch, rowBytes);
                    else std::memcpy(bo + y*gpuPitch, pixels + y*c.pitch, rowBytes);
                }
            }
        }
        if (IOSurfaceUnlock(c.surface, flags, &after) != KERN_SUCCESS || !ok || after != expected ||
            (c.video.combined && matrix!=surfaceMatrix(c.surface,fullChroma))) {
            uploadedValid = false;
            return false;
        }
        if (!writeback && c.video.planar()) {
            xmetal::videotrace::note(xmetal::videotrace::Uploaded);
            notePlanar(PlanarOp::Uploaded, c.video.index);
        }
        seed = after;
        uploadedMatrix=matrix;
        uploadedSeed = after;
        uploadedValid = !(writeback && (c.displayRotation == 4 || c.video.rgb10() || c.video.rgb8));
        if (claim->surfaceCounted && !claim->primarySpan.objectId) {
            claim->verifiedSeed = after;
            claim->submitVerified = true;
        }
        return true;
    }
    bool prepareWriteOnly() noexcept override
    {
        if (!claim || !claim->surface || !stagedBytes) return false;
        if (claim->video) {
            if ((!claim->video.rgb10() && !claim->video.rgb8) || !hostWritable || !valid()) return false;
            std::lock_guard<std::mutex> guard(videoStageLock_);
            loadedRGB10 = false;
            uploadedSeed = seed = IOSurfaceGetSeed(claim->surface);
            uploadedValid = true;
            return true;
        }
        auto &c = *claim;
        if (c.croppedBgraUint() || !IOSurfaceIsInUse(c.surface) || !validForSubmit()) {
            uploadedValid = false;
            return false;
        }
        seed = IOSurfaceGetSeed(c.surface);
        uploadedValid = false;
        return true;
    }
    void isolate() noexcept override
    {
        std::lock_guard<std::mutex> guard(claimsLock);
        adjustDrawableUse(DrawableUse::Hold);
        isolated = true;
    }
    ~Lease() override
    {
        if (!claim) return;
        if (released) {
            if (teardownHold) IOSurfaceDecrementUseCount(claim->surface);
            // Lease destruction follows successful BoFree, including
            // deferred retirement while command buffers pin this backing.
            // Never invoke user code directly from Session::release.
            if (claim->deallocator) {
                {
                    std::lock_guard<std::mutex> guard(claimsLock);
                    claim->retiring = true;
                }
                dispatch_async_f(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0),
                                 claim.release(), Claim::returnBytes);
            }
            return;
        }
        // Ambiguous pin, submit, wait or free. Client close does not give
        // us a retirement receipt. Keep the registered claim, CF reference
        // and pool count for process lifetime. Stop accepting new imports
        // so a repeated transport fault cannot grow this quarantine.
        isolate();
        (void)claim.release();
    }
};

struct CompanionLease final : SurfaceHold {
    IOSurfaceRef surface = nullptr;
    size_t allocBytes = 0;
    bool counted = false;
    CompanionLease(IOSurfaceRef s, uintptr_t address, size_t bytes)
        : SurfaceHold(address, {}, true), surface(s), allocBytes(bytes)
    {
        if (surface) {
            CFRetain(surface);
            IOSurfaceIncrementUseCount(surface);
            counted = true;
        }
    }
    bool valid() const noexcept override
    {
        return surface && IOSurfaceIsInUse(surface) &&
               IOSurfaceGetCacheMode(surface) == kIOSurfaceMapWriteCombineCache &&
               IOSurfaceGetAllocSize(surface) == allocBytes &&
               uintptr_t(IOSurfaceGetBaseAddress(surface)) == base;
    }
    void isolate() noexcept override
    {
        std::lock_guard<std::mutex> guard(claimsLock);
        isolated = true;
    }
    bool iosurface() const noexcept override { return false; }
    ~CompanionLease() override
    {
        if (!surface) return;
        if (released) {
            if (counted) IOSurfaceDecrementUseCount(surface);
            CFRelease(surface);
        } else {
            isolate();
        }
    }
};

bool dpuUbwcEnabled() noexcept
{
    const char *env = std::getenv("XMETAL_DPU_UBWC");
    return !(env && env[0] == '0' && env[1] == '\0');
}

struct PrivateHeapHold final : HeapHold {
    std::unique_ptr<HeapSlot> slot;
    PrivateHeapHold(HeapIdentityRef group, bool tracked)
        : HeapHold(std::move(group), tracked) {}
    ~PrivateHeapHold() override
    {
        if (!released) (void)slot.release();
    }
};

} // namespace

struct SurfaceImport {
    static void poolDrawable(const Buffer &buffer)
    {
        auto &session = *buffer.owner_;
        std::lock_guard<std::mutex> guard(session.lock_);
        auto &lease = *static_cast<Lease *>(buffer.storage_->surface.get());
        if (session.failure_ || lease.stagedBytes || !lease.claim->surfaceCounted ||
            lease.mapMode != SurfaceMap::Uncached || lease.claim->primarySpan.objectId) return;
        // CAMetalLayer can cache a texture across frames. Keep CF ownership
        // and the BO mapping, releasing the import count before publication.
        // validForSubmit still requires a live count and rechecks purgeability.
        lease.pooledDrawable = true;
        lease.claim->surfaceCounted = false;
        IOSurfaceDecrementUseCount(lease.claim->surface);
    }

    static void publishSample(xMetalBuffer *storage, bool aliasable = true)
    {
        auto *lease = static_cast<Lease *>(storage.backing->storage_->surface.get());
        std::lock_guard<std::mutex> guard(claimsLock);
        lease->claim->sampleStorage = storage;
        if (aliasable) lease->claim->sampleAliasable = true;
    }

    static bool staged(const Buffer *buffer)
    {
        return buffer && buffer->storage_->surface->stagedBytes;
    }

    static bool directIOSurface(const Buffer *buffer)
    {
        return buffer && buffer->storage_ && buffer->storage_->surface &&
               buffer->storage_->surface->iosurface() && !buffer->storage_->surface->stagedBytes;
    }

#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    static bool encodedPair(const Buffer &source, const Buffer &target, uint32_t width, uint32_t height)
    {
        if (!source.owner_ || source.owner_ != target.owner_ || &source == &target ||
            !target.length_ || target.length_ % 4 || target.length_ > UINT64_MAX/2 ||
            bool(width) != bool(height) || width > 16384 || height > 16384 ||
            (width && uint64_t(width)*height*4 != target.length_)) return false;
        // Both Buffer references stay alive for the complete call. The
        // external flag, release state and dimensions cannot change while
        // retained. Recheck live VM and IOSurface metadata here and under
        // the submission lock in NativeCompute, without reading a WC handle.
        const auto *src = source.storage_, *dst = target.storage_;
        auto direct = [](const Allocation *bo) -> const Lease * {
            if (!bo || !bo->external || !bo->surface || bo->surface->stagedBytes ||
                bo->surface->hazardGroup || bo->surface->released || bo->surface->detached() ||
                !static_cast<const Lease *>(bo->surface.get())->validForScanout()) return nullptr;
            return static_cast<const Lease *>(bo->surface.get());
        };
        const auto *in = direct(src), *out = direct(dst);
        if (!in || !out || !in->claim || !out->claim ||
            out->claim->gop != Claim::GOP::Target || out->mapMode != SurfaceMap::Uncached ||
            !out->claim->initiallyWritable || dst->mapping.bytes < target.length_ ||
            dst->mapping.bytes - target.length_ >= page) return false;

        const auto bytes = target.length_ * 2;
        if (src->mapping.bytes < bytes || src->mapping.bytes - bytes >= page ||
            source.length_ < bytes || source.length_ > src->mapping.bytes ||
            in->base == out->base || (in->base < out->base ?
                out->base - in->base < src->mapping.bytes : in->base - out->base < dst->mapping.bytes))
            return false;
        const auto &c = *in->claim;
        if (c.gop == Claim::GOP::Source)
            return in->mapMode == SurfaceMap::ReadOnly && source.length_ == bytes;
        // The GOP may borrow an already-bound IOSurface. Do not extend
        // this to arbitrary imported buffers, other formats or padded rows.
        return c.surface && c.format == rgha && c.pitch == c.width*8 &&
               c.pitch*c.height == bytes && c.bytes == source.length_ &&
               (!width || (width == c.width && height == c.height));
    }

    static bool stridedPair(const Buffer &source, const Buffer &target, const air::StridedLayout &layout)
    {
        if (!layout.enabled() || !source.owner_ || source.owner_ != target.owner_ || &source == &target)
            return false;
        const uint64_t rowBytes = uint64_t(layout.rowElems) * layout.elemBytes;
        const uint64_t srcStride = uint64_t(layout.srcStrideElems) * layout.elemBytes;
        if (!rowBytes || (rowBytes & 3u) || rowBytes / 4 > 16384 || layout.rows > 16384)
            return false;
        const uint64_t srcMin = layout.srcBytes();
        const uint64_t dstMin = layout.dstBytes();
        if (source.length_ < srcMin || target.length_ < dstMin)
            return false;
        const auto *src = source.storage_, *dst = target.storage_;
        auto direct = [](const Allocation *bo) -> const Lease * {
            if (!bo || !bo->external || !bo->surface || bo->surface->stagedBytes ||
                bo->surface->hazardGroup || bo->surface->released || bo->surface->detached() ||
                !static_cast<const Lease *>(bo->surface.get())->validForScanout()) return nullptr;
            return static_cast<const Lease *>(bo->surface.get());
        };
        const auto *in = direct(src), *out = direct(dst);
        if (!in || !out || !in->claim || !out->claim ||
            out->claim->gop != Claim::GOP::Target || out->mapMode != SurfaceMap::Uncached ||
            !out->claim->initiallyWritable || dst->mapping.bytes < target.length_ ||
            dst->mapping.bytes - target.length_ >= page ||
            src->mapping.bytes < source.length_ ||
            in->base == out->base || (in->base < out->base ?
                out->base - in->base < src->mapping.bytes : in->base - out->base < dst->mapping.bytes))
            return false;
        const auto &c = *in->claim;
        if (c.gop == Claim::GOP::Source)
            return in->mapMode == SurfaceMap::ReadOnly && src->mapping.bytes - source.length_ < page &&
                   source.length_ >= srcMin;
        return c.surface && c.format == bgra && c.width == c.surfaceWidth && c.height == c.surfaceHeight &&
               c.pitch == srcStride &&
               uint64_t(c.width) * 4 == rowBytes && c.height == layout.rows &&
               c.bytes == source.length_;
    }
#endif

    static const char *aliasMapName(const Buffer *buffer)
    {
        if (!buffer || !buffer->storage_ || !buffer->storage_->surface) return "-";
        switch (buffer->storage_->surface->mapMode) {
        case SurfaceMap::Uncached: return "alias-uncached";
        case SurfaceMap::WriteCombined: return "alias-wc";
        case SurfaceMap::Coherent: return "alias-coherent";
        case SurfaceMap::ReadOnly: return "alias-ro";
        }
        return "-";
    }

    static NSUInteger plane(const Buffer *buffer)
    {
        if (!buffer || !buffer->storage_ || !buffer->storage_->surface) return 0;
        return static_cast<const Lease *>(buffer->storage_->surface.get())->claim->video.index;
    }

    static IOSurfaceRef borrowed(const Buffer *buffer)
    {
        if (!buffer || !buffer->storage_ || !buffer->storage_->surface) return nullptr;
        return static_cast<const Lease *>(buffer->storage_->surface.get())->claim->surface;
    }

    static IOReturn bind(Session &s, IOSurfaceRef surface, size_t width, size_t height, uint32_t format,
                         MTLCPUCacheMode mode, std::unique_ptr<Buffer> &out, size_t &pitch,
                         MTLResourceOptions &granted, bool stageEligible = false, xMetalBuffer *__strong *sample = nullptr,
                         bool packedEligible = false, const char **issue = nullptr, bool renderView = false,
                         bool allowStagedWC = false, bool publishEligible = false,
                         bool sampleOnly = false, bool allowExactHeight = false,
                         bool paddedColorRows = false, Video420 video = {}, uint8_t displayRotation = 0,
                         bool stagedRenderView = false, bool bgraUintView = false)
    {
        if (out || !surface || CFGetTypeID(surface) != IOSurfaceGetTypeID()) return kIOReturnBadArgument;
        auto claim = std::unique_ptr<Claim>(new (std::nothrow) Claim(surface, width, height, format, video));
        if (claim) {
            claim->sampleOnly = sampleOnly;
            claim->exactHeight = allowExactHeight;
            claim->paddedColorRows = paddedColorRows;
            claim->displayRotation = displayRotation;
            claim->bgraUintView = bgraUintView;
        }
        if (claim && packedEligible && stageEligible && (format == bgra || format == rgba || format == rgha) &&
            mode == MTLCPUCacheModeDefaultCache && claim->cache == kIOSurfaceMapDefaultCache &&
            (claim->elementBytes == 1 || claim->planes == 1)) claim->packedView = true;
        const bool partialTailCandidate = claim && sampleOnly &&
            partialTailSampleEligible(format, claim->planes, claim->packedView, claim->cache) &&
            !publishEligible &&
            (claim->cache == kIOSurfaceMapWriteCombineCache
                 ? (stageEligible && mode == MTLCPUCacheModeWriteCombined)
                 : (mode == MTLCPUCacheModeDefaultCache && (s.rawParamsFlags() & abi::ParamsSubmitManifestFlex)));
        const bool directOK = claim && (sampleOnly
            ? directLinearSampleLayoutOK(format, width, height, claim->surfaceWidth, claim->surfaceHeight,
                                         claim->pitch, claim->bytes, partialTailCandidate)
            : directRenderLayoutOK(format, width, height, claim->surfaceWidth, claim->surfaceHeight,
                                   claim->pitch, claim->bytes, allowExactHeight));
        const bool layoutNeedsStage = claim && (displayRotation || video || claim->packedView || claim->cache == kIOMapRealTimeCache || bgraUintView || !directOK);
        if (claim && stageEligible && (video.rgb10() || supportedSurfaceFormat(format)) &&
            mode == MTLCPUCacheModeDefaultCache && layoutNeedsStage)
            claim->staged = true;
        // No explicit WC descriptor, direct import fallback, drawable or
        // buffer may acquire this exception. Retain it for lease checks.
        if (claim && claim->staged && allowStagedWC && claim->cache == kIOSurfaceMapWriteCombineCache)
            claim->stagedWC = true;
        // packedEligible limits this to tracked, non-drawable BGRA/RGBA/RGhA
        // read+render targets and their shader-read aliases.
        if (claim && claim->staged && packedEligible && !claim->stagedWC) claim->exportCandidate = true;
        const bool cacheMatches = claim && (mode == MTLCPUCacheModeWriteCombined ?
            (claim->cache == kIOSurfaceMapWriteCombineCache || claim->cache == kIOMapRealTimeCache) :
            claim->cache == kIOSurfaceMapDefaultCache);
        if (claim && !claim->staged && !cacheMatches) {
            if (issue) *issue = "cache-mode";
            return kIOReturnUnsupported;
        }
        if (renderView) {
            const bool rvFormat = (format == rgha && claim && claim->elementBytes == 8) ||
                                  (format == bgra && claim && claim->elementBytes == 4);
            if (!claim || !sample || !stageEligible || !rvFormat ||
                mode != MTLCPUCacheModeWriteCombined || claim->cache != kIOMapRealTimeCache ||
                claim->planes || claim->packedView)
                return kIOReturnBadArgument;
            claim->renderView = true;
        }
        if (stagedRenderView) {
            if (!claim || !sample || !stageEligible || !claim->staged || claim->sampleOnly ||
                directOK || renderView || displayRotation || video || claim->planes || claim->packedView ||
                format != bgra || claim->elementBytes != 4 || claim->cache != kIOMapRealTimeCache ||
                mode != MTLCPUCacheModeDefaultCache) return kIOReturnBadArgument;
            claim->stagedRenderView = true;
        }
        const bool publish = publishEligible && !sample && mode == MTLCPUCacheModeDefaultCache;
        return bindClaim(s, std::move(claim), mode, out, pitch, granted, stageEligible, sample, issue, 0, publish, allowStagedWC);
    }

    static Claim *bindBytes(Session &s, void *address, size_t length, std::unique_ptr<Buffer> &out,
                            MTLCPUCacheMode mode = MTLCPUCacheModeDefaultCache, PackedBlocks blocks = {},
                            GraphImport *graph = nullptr)
    {
        if (!address || !length || length > s.maxBufferLength() || out) return nullptr;
        if (blocks && (mode != MTLCPUCacheModeDefaultCache || !blocks.valid(length, s.maxBufferLength())))
            return nullptr;
        auto claim = std::unique_ptr<Claim>(new (std::nothrow) Claim(address, length, blocks));
        if (!claim) {
            if (graph) { graph->stage = "claim-allocation"; graph->status = kIOReturnNoMemory; }
            return nullptr;
        }
        if (blocks) claim->staged = true;
        if (graph && !blocks && mode == MTLCPUCacheModeDefaultCache &&
            graphFileSpan(claim->base,length,claim->primarySpan,claim->initiallyWritable))
            claim->staged = claim->graphFile = true;
        size_t pitch = 0;
        MTLResourceOptions granted = MTLResourceStorageModeShared;
        const auto status = bindClaim(s, std::move(claim), mode, out, pitch, granted, false,
                                      nullptr, graph ? &graph->stage : nullptr);
        if (graph) graph->status = status;
        if (status) return nullptr;
        return static_cast<Lease *>(out->storage_->surface.get())->claim.get();
    }

    static bool sameGOPSource(Session &s, xMetalBuffer *sample, const Claim &claim, size_t logical)
    {
        auto *peer = sample ? [sample backing] : nullptr;
        return peer && peer->owner_.get() == &s && peer->storage_ && peer->storage_->surface &&
               peer->storage_->surface->iosurface() && !peer->storage_->surface->stagedBytes &&
               peer->storage_->surface->base == claim.base && peer->storage_->mapping.bytes >= claim.bytes &&
               peer->length() >= logical &&
               static_cast<const Lease *>(peer->storage_->surface.get())->validForScanout();
    }

    static IOReturn bindGOP(Session &s, void *base, const scanout::ImportSpan &range, bool target,
                            std::unique_ptr<Buffer> &out, xMetalBuffer *__strong *borrowed, const char *&stage)
    {
        stage = "import-range";
        if (!base || !range.visible || range.visible > range.logical || range.logical > range.imported ||
            range.imported - range.logical >= page || range.imported > s.maxBufferLength() ||
            range.imported > range.authorized || range.imported > range.mapped) return kIOReturnBadArgument;
        auto claim = std::unique_ptr<Claim>(new (std::nothrow) Claim(base, range.imported));
        if (!claim) return kIOReturnNoMemory;
        claim->gop = target ? Claim::GOP::Target : Claim::GOP::Source;
        // Keep the original VM identity through submission, including on
        // cached offers. Never mark, read or write the handoff pages.
        stage = "import-vm";
        if (!captureHostSpans(claim->base, claim->bytes, claim->primarySpan, claim->extraSpans,
                              claim->initiallyWritable, false) || (target && !claim->initiallyWritable))
            return kIOReturnNotPermitted;
        claim->primarySpan.cowWritable = false;
        for (auto &span : claim->extraSpans) span.cowWritable = false;
        // Promote an already published source for this frame only. The
        // lookup checks all normal VM, caller and claim conflicts without
        // touching the registry. A miss still uses the regular locked path.
        if (!target && borrowed) {
            xMetalBuffer *sample = nil;
            (void)claim->reserve(&sample, false, nullptr, nullptr, true);
            if (sample) {
                stage = "import-capability";
                {
                    std::lock_guard<std::mutex> guard(s.scanoutLock_);
                    if (!s.scanoutOpen_) return kIOReturnNotOpen;
                    if (s.failure_) return s.failure_;
                    constexpr uint32_t required = NativeAdrenoParamsHostImport | NativeAdrenoParamsOwnedCoherent;
                    if ((s.client_.info().flags & required) != required) return kIOReturnUnsupported;
                }
                stage = "import-claim";
                if (!sameGOPSource(s, sample, *claim, range.logical)) return kIOReturnBadArgument;
                *borrowed = sample;
                return kIOReturnSuccess;
            }
        }
        size_t pitch = 0;
        MTLResourceOptions granted = MTLResourceStorageModeShared;
        auto error = bindClaim(s, std::move(claim), MTLCPUCacheModeDefaultCache, out, pitch,
                               granted, false, target ? nullptr : borrowed, &stage, range.logical);
        if (!error && out) out->length_ = range.logical; // Never expose the BO page tail to encoders.
        return error;
    }

    static bool canSizeHeap(const Session &s, MTLStorageMode mode = MTLStorageModeShared)
    {
        return mode == MTLStorageModePrivate
            ? s.canSizePrivateHeap_.load(std::memory_order_acquire)
            : s.canSizeSharedHeap_.load(std::memory_order_acquire);
    }
    static bool canAliasOwned(Session &s)
    {
        std::lock_guard<std::mutex> guard(s.lock_);
        return s.client_.isOpen() && !s.failure_;
    }
    static bool supportsHeap(Session &s, MTLStorageMode mode = MTLStorageModeShared)
    {
        std::lock_guard<std::mutex> guard(s.lock_);
        if (!s.client_.isOpen() || s.failure_) return false;
        if (mode == MTLStorageModePrivate) return true;
        constexpr auto required = Session::sharedHeapFlags;
        return (s.client_.info().flags & required) == required;
    }
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    static IOReturn bindUbwcCompanion(Session &s, const Buffer &anchor, MTLPixelFormat pixelFormat,
                                      uint32_t width, uint32_t height,
                                      std::unique_ptr<Buffer> &out)
    {
        if (out || width != 1272 || height != 2772) return kIOReturnBadArgument;
        a8xx::Format fmt = a8xx::Format::Invalid;
        switch (pixelFormat) {
        case MTLPixelFormatBGRA8Unorm: fmt = a8xx::Format::BGRA8Unorm; break;
        case MTLPixelFormatBGRA8Unorm_sRGB: fmt = a8xx::Format::BGRA8Unorm_sRGB; break;
        default: return kIOReturnUnsupported;
        }
        auto logCompanion = [](const char *stage, IOReturn status, unsigned cacheMode, bool paired) {
#if defined(XMETAL_DRIVER_BUNDLE)
            static std::atomic_flag once[2] = {ATOMIC_FLAG_INIT, ATOMIC_FLAG_INIT};
            if (!once[paired ? 1 : 0].test_and_set(std::memory_order_relaxed)) {
                if (paired) {
                    os_log(OS_LOG_DEFAULT, "xMetal UBWC companion paired stage=%{public}s status=%{public}x cache=%{public}u",
                           stage, unsigned(status), cacheMode);
                } else {
                    os_log_error(OS_LOG_DEFAULT, "xMetal UBWC companion refused stage=%{public}s status=%{public}x cache=%{public}u",
                                 stage, unsigned(status), cacheMode);
                }
            }
#else
            (void)stage; (void)status; (void)cacheMode; (void)paired;
#endif
        };
        uint64_t anchorHandle = 0;
        {
            std::lock_guard<std::mutex> guard(s.lock_);
            if (!s.client_.isOpen() || s.failure_) return kIOReturnNotOpen;
            if (anchor.owner_.get() != &s || !anchor.storage_ ||
                anchor.storage_->privateImage || anchor.storage_->privateBuffer ||
                !anchor.storage_->surface || anchor.storage_->surface->stagedBytes)
                return kIOReturnUnsupported;
            const uint32_t flags = s.client_.info().flags;
            constexpr uint32_t required = NativeAdrenoParamsHostImport | NativeAdrenoParamsOwnedCoherent |
                                          NativeAdrenoParamsImportUncachedProbe;
            if ((flags & required) != required) {
                logCompanion("caps", kIOReturnUnsupported, 0, false);
                return kIOReturnUnsupported;
            }
            anchorHandle = anchor.storage_->liveHandle();
            if (!anchorHandle) return kIOReturnUnsupported;
            const auto dpuq = s.client_.setMetadata(anchorHandle, "DPUQ", 4);
            // Only a positively identified scanout surface may redirect its
            // writes. An ordinary IOSurface consumer still reads the anchor.
            if (dpuq != kIOReturnSuccess) {
                if (dpuq != kIOReturnNotFound) logCompanion("dpuq", dpuq, 0, false);
                return dpuq;
            }
        }

        a8xx::ImageSpec spec{fmt, a8xx::Placement::PreferCompressed, width, height, a8xx::Color, 1, 0};
        a8xx::ImageLayout layout{};
        if (!a8xx::layoutImage(spec, layout) || !layout.compressed || !layout.metadataBytes ||
            !layout.pixelOffset || layout.pixelOffset >= layout.bytes ||
            layout.bytes > UINT32_MAX || (layout.bytes & (page - 1)) ||
            (layout.pixelOffset & (page - 1)) ||
            !layout.rowBytes || layout.rowBytes > 0xFFFFu ||
            !layout.metadataPitch || layout.metadataPitch > 0xFFFFu)
            return kIOReturnUnsupported;

        NSDictionary *props = @{
            (id)kIOSurfaceAllocSize: @(layout.bytes),
            (id)kIOSurfaceCacheMode: @(kIOSurfaceMapWriteCombineCache),
        };
        IOSurfaceRef compSurf = IOSurfaceCreate((__bridge CFDictionaryRef)props);
        if (!compSurf) {
            logCompanion("create", kIOReturnNoMemory, 0, false);
            return kIOReturnNoMemory;
        }
        auto releaseSurf = [&]() { CFRelease(compSurf); };
        const unsigned compCache = unsigned(IOSurfaceGetCacheMode(compSurf));
        if (IOSurfaceGetCacheMode(compSurf) != kIOSurfaceMapWriteCombineCache) {
            logCompanion("cache-mode", kIOReturnUnsupported, compCache, false);
            releaseSurf();
            return kIOReturnUnsupported;
        }
        if (IOSurfaceLock(compSurf, 0, nullptr) != KERN_SUCCESS) {
            releaseSurf();
            return kIOReturnNotReady;
        }
        const size_t compBytes = IOSurfaceGetAllocSize(compSurf);
        const uintptr_t compBase = uintptr_t(IOSurfaceGetBaseAddress(compSurf));
        if (!compBase || (compBase % page) || compBytes < layout.bytes ||
            compBytes > UINT32_MAX || (compBytes % page) || compBytes > UINTPTR_MAX - compBase) {
            (void)IOSurfaceUnlock(compSurf, 0, nullptr);
            releaseSurf();
            return kIOReturnBadArgument;
        }
        std::memset(reinterpret_cast<void *>(compBase), 0xFF, layout.pixelOffset);
        if (IOSurfaceUnlock(compSurf, 0, nullptr) != KERN_SUCCESS) {
            releaseSurf();
            return kIOReturnIOError;
        }

        std::unique_ptr<Buffer> buffer;
        uint64_t compHandle = 0;
        {
            std::lock_guard<std::mutex> guard(s.lock_);
            if (!s.client_.isOpen() || s.failure_) {
                releaseSurf();
                return kIOReturnNotOpen;
            }
            for (auto *p = s.head_; p; p = p->next) {
                if (!p->disjoint(compBase, compBytes)) {
                    releaseSurf();
                    return kIOReturnBadArgument;
                }
            }
            buffer.reset(new (std::nothrow) Buffer);
            auto lease = std::unique_ptr<CompanionLease>(new (std::nothrow) CompanionLease(compSurf, compBase, compBytes));
            if (!buffer || !lease) {
                releaseSurf();
                return kIOReturnNoMemory;
            }
            if (!lease->valid()) {
                lease->released = true;
                releaseSurf();
                return kIOReturnNotReady;
            }
            Session::VaReservation vaGuard(s);
            if (!vaGuard.reserve(compBytes)) {
                lease->released = true;
                releaseSurf();
                return kIOReturnNoSpace;
            }
            auto slot = std::unique_ptr<Allocation>(new (std::nothrow) Allocation);
            if (!slot) {
                lease->released = true;
                releaseSurf();
                return kIOReturnNoMemory;
            }
            const NativeAdrenoAbiBoImport request{compBase, compBytes};
            NativeAdrenoAbiBoAllocReply reply{};
            const auto status = s.channel_->call(NativeAdrenoMethodBoImport, &request, sizeof(request),
                                                  &reply, sizeof(reply));
            if (!reply.handle && SurfaceHold::refused(status)) {
                lease->released = true;
                releaseSurf();
                return status;
            }
            if (status || !reply.handle || s.hasLiveHandle(reply.handle)) {
                lease->released = true;
                releaseSurf();
                return s.poison(status ? status : kIOReturnBadMessageID);
            }
            slot->mapping = {reply.handle, vaGuard.va, compBytes};
            slot->surface = std::move(lease);
            slot->ubwcCompanion = true;
            vaGuard.commit();
            Allocation *target = slot.release();
            s.linkAllocation(target);
            ++s.surfaceCount_;
            s.allocated_.fetch_add(compBytes, std::memory_order_relaxed);
            target->surface->mapMode = SurfaceMap::WriteCombined;
            target->surface->wcHandle = reply.handle;
            const auto mapErr = s.mapSurface(*target, SurfaceMap::WriteCombined);
            if (mapErr) {
                logCompanion("map-wc", mapErr, compCache, false);
                const auto cleanup = s.release(target);
                releaseSurf();
                return cleanup ? cleanup : mapErr;
            }
            target->external = true;
            buffer->storage_ = target;
            buffer->length_ = compBytes;
            buffer->owner_ = s.shared_from_this();
            compHandle = reply.handle;
        }
        releaseSurf();
        if (!s.pairUbwcCompanion(anchorHandle, compHandle,
                                 layout.pixelOffset, layout.rowBytes,
                                 layout.metadataPitch, uint32_t(layout.bytes))) {
            logCompanion("ubw5-pair", kIOReturnUnsupported, compCache, false);
            buffer.reset();
            return kIOReturnUnsupported;
        }
        logCompanion("ok", kIOReturnSuccess, compCache, true);
        out = std::move(buffer);
        return kIOReturnSuccess;
    }
#endif

    static bool isPrivateImage(const Buffer *buffer)
    {
        return buffer && buffer->storage_ && buffer->storage_->privateImage;
    }
    static bool bindPrivateHeap(Session &s, std::unique_ptr<HeapSlot> slot, size_t logical,
                                bool privateImage, bool linearCube, std::unique_ptr<Buffer> &out)
    {
        if (!slot || !logical || logical > slot->bytes || slot->bytes > s.maxBufferLength() || out)
            return false;
        std::lock_guard<std::mutex> guard(s.lock_);
        if (!s.client_.isOpen() || s.failure_) return false;
        auto buffer = std::unique_ptr<Buffer>(new (std::nothrow) Buffer);
        const bool tracked = slot->arena->hazardTrackingMode == MTLHazardTrackingModeTracked;
        auto hold = std::unique_ptr<PrivateHeapHold>(new (std::nothrow) PrivateHeapHold(slot->arena->group, tracked));
        if (!buffer || !hold) return false;
        const size_t extent = slot->bytes;
        Allocation *target = nullptr;
        const auto placement = privateImage ? Session::Placement::PrivateImage : Session::Placement::PrivateBuffer;
        if (s.allocate(extent, false, target, placement)) return false;
        if (target->mapping.bytes != extent) {
            (void)s.release(target);
            return false;
        }
        slot->markMapped();
        hold->slot = std::move(slot);
        target->heapHold = std::move(hold);
        target->external = true;
        buffer->storage_ = target;
        buffer->length_ = logical;
        buffer->linearCube_ = linearCube;
        buffer->owner_ = s.shared_from_this();
        out = std::move(buffer);
        return true;
    }
    static bool bindHeap(Session &s, std::unique_ptr<HeapSlot> slot, size_t logical,
                         std::unique_ptr<Buffer> &out)
    {
        if (!slot || !logical || logical > slot->bytes || slot->bytes > s.maxBufferLength() || out) return false;
        auto claim = std::unique_ptr<Claim>(new (std::nothrow) Claim(slot->address(), slot->bytes));
        if (!claim) return false;
        claim->heap = std::move(slot);
        size_t pitch = 0;
        MTLResourceOptions granted = MTLResourceStorageModeShared;
        if (bindClaim(s, std::move(claim), MTLCPUCacheModeDefaultCache, out, pitch, granted, false)) return false;
        out->length_ = logical;
        return true;
    }
private:
    static IOReturn bindClaim(Session &s, std::unique_ptr<Claim> claim, MTLCPUCacheMode mode,
                              std::unique_ptr<Buffer> &out, size_t &pitch, MTLResourceOptions &granted,
                              bool stageEligible = false, xMetalBuffer *__strong *sample = nullptr,
                              const char **importStage = nullptr, size_t gopLogical = 0,
                              bool publish = false, bool allowWcTailStage = false)
    {
        if (importStage) *importStage = "import-capability";
        if (!claim) return kIOReturnNoMemory;
        std::lock_guard<std::mutex> guard(s.lock_);
        if (!s.client_.isOpen()) return kIOReturnNotOpen;
        if (s.failure_) return s.failure_;
        const bool wc = mode == MTLCPUCacheModeWriteCombined;
        if (!wc && mode != MTLCPUCacheModeDefaultCache) return kIOReturnUnsupported;
        const bool gop = claim->gop != Claim::GOP::None;
        const bool hostBytes = !claim->surface && !claim->heap && !gop;
        const uint32_t flags = s.client_.info().flags;
        // A default-cache descriptor may be promoted to a noncoherent
        // import for a real-time surface. Preserve its original staging
        // eligibility. Explicit WC requests and strict WC pages stay strict.
        const bool stageRealTime = wc && stageEligible && claim->surface && claim->cache == kIOMapRealTimeCache;
        static const size_t granule = size_t(getpagesize());
        const bool pageAligned = granule && !(granule % page) &&
                                 !(claim->base % granule) && !(claim->bytes % granule);
        SurfaceMap mapMode = SurfaceMap::Coherent;
        bool ordinaryHost = false;
        bool directReadOnlyFallback = false;
        bool directWcTailFallback = false;
        size_t importBytes = claim->bytes;
        if (gop) {
            // No generic host import retries, CPU mappings or staging for the GOP.
            mapMode = claim->gop == Claim::GOP::Target ? SurfaceMap::Uncached : SurfaceMap::ReadOnly;
        } else if (claim->surface) {
            if (stageRealTime && !(flags & NativeAdrenoParamsImportUncachedProbe))
                claim->staged = true;
            // On backboardd with Flex/RO-coherent KMD support, aligned read-only
            // DefaultCache IOSurfaces map directly as IO-coherent GPU-RO without CPU staging.
            // Never map WC (0x400) or RT (0x700) surfaces as ReadOnly (aliasClass mismatch).
            const bool roCapable =
                !wc && (sample || claim->sampleOnly) && !publish && !claim->staged &&
                !claim->packedView && !claim->planes &&
                claim->cache == kIOSurfaceMapDefaultCache &&
                (s.rawParamsFlags() & abi::ParamsSubmitManifestFlex);
            const bool directReadOnlyAligned =
                roCapable && !(flags & NativeAdrenoParamsImportRwCoherent) &&
                (claim->sampleOnly
                     ? directLinearSampleLayoutOK(claim->format, claim->width, claim->height,
                                                  claim->surfaceWidth, claim->surfaceHeight,
                                                  claim->pitch, claim->bytes)
                     : directRenderLayoutOK(claim->format, claim->width, claim->height,
                                            claim->surfaceWidth, claim->surfaceHeight,
                                            claim->pitch, claim->bytes, claim->exactHeight));
            size_t tailAligned = 0;
            const bool directReadOnlyTailSample =
                !directReadOnlyAligned && roCapable && claim->sampleOnly &&
                partialTailSampleEligible(claim->format, claim->planes, claim->packedView, claim->cache) &&
                (claim->bytes % page) != 0 &&
                directLinearSampleLayoutOK(claim->format, claim->width, claim->height,
                                           claim->surfaceWidth, claim->surfaceHeight,
                                           claim->pitch, claim->bytes, true) &&
                directReadOnlyTailPageBounds(claim->base, claim->bytes, granule, tailAligned);
            const bool wcTailCandidate =
                wc && stageEligible && claim->sampleOnly && !publish && !claim->staged &&
                claim->cache == kIOSurfaceMapWriteCombineCache &&
                partialTailSampleEligible(claim->format, claim->planes, claim->packedView, claim->cache) &&
                (claim->bytes % page) != 0;
            const bool directWcTail =
                wcTailCandidate &&
                directLinearSampleLayoutOK(claim->format, claim->width, claim->height,
                                           claim->surfaceWidth, claim->surfaceHeight,
                                           claim->pitch, claim->bytes, true) &&
                directReadOnlyTailPageBounds(claim->base, claim->bytes, granule, tailAligned);
            directWcTailFallback = directWcTail && allowWcTailStage;
            if (directReadOnlyAligned || directReadOnlyTailSample) {
                mapMode = SurfaceMap::ReadOnly;
                directReadOnlyFallback = true;
                if (directReadOnlyTailSample) importBytes = tailAligned;
            } else if (directWcTail) {
                importBytes = tailAligned;
            } else if (wcTailCandidate) {
                if (!allowWcTailStage) return kIOReturnUnsupported;
                claim->staged = true;
                claim->stagedWC = true;
            } else if (!wc && (claim->bytes % page) != 0 && stageEligible) {
                claim->staged = true;
            } else if (!wc && !(flags & NativeAdrenoParamsImportRwCoherent) &&
                       (sample || (stageEligible && (claim->format == bgra || claim->format == rgba)))) {
                claim->staged = true;
            }
            if (!claim->staged && wc) {
                const bool exactWc = claim->cache == kIOSurfaceMapWriteCombineCache &&
                                     !(flags & NativeAdrenoParamsImportRwCoherent);
                mapMode = exactWc ? SurfaceMap::WriteCombined : SurfaceMap::Uncached;
            }
        } else if (hostBytes && !claim->graphFile) {
            if (!(flags & NativeAdrenoParamsOwnedCoherent)) return kIOReturnUnsupported;
            if (importStage) *importStage = "host-vm";
            constexpr uint32_t directCoherent = NativeAdrenoParamsHostImport | NativeAdrenoParamsOwnedCoherent |
                                                NativeAdrenoParamsImportRwCoherent;
            constexpr uint32_t directUncached = NativeAdrenoParamsHostImport | NativeAdrenoParamsOwnedCoherent |
                                                NativeAdrenoParamsImportUncachedProbe;
            bool vmDenied = false;
            ordinaryHost = hostMemoryAccessible(claim->base, claim->bytes, VM_PROT_READ, true, &vmDenied);
            if (vmDenied) {
                if (importStage) *importStage = "host-vm-denied";
                // Sandbox denied vm_region_recurse_64 (KERN_PROTECTION_FAILURE).
                // Allow page-aligned direct hostBytes to proceed to KMD BoImport/BoMap,
                // which validates backing pages, writability and cache attributes in-kernel.
                if (!pageAligned) return kIOReturnUnsupported;
                if (wc) {
                    if ((flags & directUncached) == directUncached) mapMode = SurfaceMap::Uncached;
                    else return kIOReturnUnsupported;
                } else if ((flags & directCoherent) == directCoherent) {
                    mapMode = SurfaceMap::Coherent;
                } else if ((flags & directUncached) == directUncached) {
                    mapMode = SurfaceMap::Uncached;
                } else {
                    return kIOReturnUnsupported;
                }
                claim->vmProbingDenied = true;
            } else {
                // RequireUncached can also accept device/posted pages. Keep
                // those GPU-only, even if the caller requested DefaultCache.
                // For ordinary DefaultCache VM use the same staged storage in
                // the bundle and on the host when coherent RW is unavailable.
                if (!ordinaryHost && importStage) *importStage = "host-nonordinary";
                if (!ordinaryHost && (!pageAligned || (flags & directUncached) != directUncached))
                    return kIOReturnUnsupported;
                if (!pageAligned) {
                    claim->staged = true;
                } else if (wc || !ordinaryHost) {
                    if ((flags & directUncached) == directUncached) mapMode = SurfaceMap::Uncached;
                    else claim->staged = true;
                } else if ((flags & directCoherent) == directCoherent) {
                    mapMode = SurfaceMap::Coherent;
                } else {
                    claim->staged = true;
                }
            }
        }
        uint32_t required = (claim->staged && hostBytes) ? NativeAdrenoParamsOwnedCoherent :
                            (NativeAdrenoParamsHostImport | NativeAdrenoParamsOwnedCoherent);
        if (!claim->staged && mapMode != SurfaceMap::ReadOnly)
            required |= mapMode == SurfaceMap::Coherent ? NativeAdrenoParamsImportRwCoherent
                                                        : NativeAdrenoParamsImportUncachedProbe;
        // Capability bits can rule a request out. Only BoMap can establish
        // the role, writable mapping and actual cache type of the backing.
        if ((flags & required) != required)
            return kIOReturnUnsupported;

        if (hostBytes && !claim->vmProbingDenied && !claim->graphFile) {
            if (importStage) *importStage = "host-spans";
            bool capDenied = false;
            if (!captureHostSpans(claim->base, claim->bytes, claim->primarySpan,
                                  claim->extraSpans, claim->initiallyWritable, false, &capDenied)) {
                if (capDenied && pageAligned && !claim->staged) claim->vmProbingDenied = true;
                else return kIOReturnBadArgument;
            }
        }
        if (hostBytes && !claim->staged && !claim->vmProbingDenied && !claim->initiallyWritable) {
            if (!ordinaryHost) return kIOReturnUnsupported;
            claim->staged = true;
        }
        claim->ownerSession = &s;
        claim->hostMapMode = mapMode;
        if (importStage) *importStage = "import-claim";
        bool gopStagedConflict = false;
        const char **issue = (claim->surface || hostBytes) ? importStage : nullptr;
        const bool allowStagedSample = stageRealTime ||
            (stageEligible && claim->surface && claim->sampleOnly &&
             ((claim->cache == kIOSurfaceMapDefaultCache && mode == MTLCPUCacheModeDefaultCache) ||
              (claim->cache == kIOSurfaceMapWriteCombineCache && allowWcTailStage)));
        if (!claim->reserve(sample, allowStagedSample, &gopStagedConflict, issue)) {
            if (gop) {
                if (gopStagedConflict) return kIOReturnUnsupported;
                if (claim->gop != Claim::GOP::Source) return kIOReturnBadArgument;
                return sample && sameGOPSource(s, *sample, *claim, gopLogical) ?
                       kIOReturnSuccess : kIOReturnBadArgument;
            }
            auto *peer = sample && *sample ? [*sample backing] : nullptr;
            if (!peer || peer->owner_.get() != &s || !peer->storage_ || !peer->storage_->surface ||
                !peer->storage_->surface->valid()) return kIOReturnBadArgument;
            if (claim->sampleOnly && claim->staged && !claim->video) {
                const auto &lease = *static_cast<const Lease *>(peer->storage_->surface.get());
                if (lease.stagedBytes != claim->bytes || !lease.hostReadable ||
                    (*sample).hazardTrackingMode != MTLHazardTrackingModeTracked) return kIOReturnBadArgument;
            }
            if (claim->renderView) {
                const auto &lease = peer->storage_->surface;
                if (lease->stagedBytes || lease->mapMode != SurfaceMap::Uncached ||
                    (*sample).cpuCacheMode != MTLCPUCacheModeWriteCombined) return kIOReturnBadArgument;
            }
            if (claim->stagedRenderView) {
                const auto &lease = *static_cast<const Lease *>(peer->storage_->surface.get());
                if (lease.stagedBytes != claim->bytes || !lease.hostReadable || !lease.hostWritable ||
                    (*sample).cpuCacheMode != MTLCPUCacheModeDefaultCache ||
                    (*sample).hazardTrackingMode != MTLHazardTrackingModeTracked) return kIOReturnBadArgument;
            }
            pitch = claim->gpuPitch();
            granted = claim->renderView ? (MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined) :
                                          MTLResourceStorageModeShared;
            return kIOReturnSuccess;
        }
        if (issue) *issue = "allocation-overlap";
        const uintptr_t base = claim->base;
        const uint64_t bytes = claim->bytes;
        const uint64_t mapBytes = claim->staged ? bytes : uint64_t(importBytes);
        if (hostBytes && !claim->vmProbingDenied && !hostMemoryAccessible(base, bytes, VM_PROT_READ))
            return kIOReturnBadArgument;
        auto sessionAllocationCompatible = [&](const Allocation *p, const Claim &c) noexcept {
            if (p->disjoint(base, mapBytes)) return true;
            if (p->surface && p->surface->detachIfStale() && p->disjoint(base, mapBytes)) return true;
            if (c.video && p->surface && p->surface->stagedBytes && p->disjointStagingMapping(base,mapBytes)) {
                const auto &peer = static_cast<const Lease *>(p->surface.get())->claim;
                return peer && c.otherVideoReadView(*peer);
            }
            if (c.isPlainHostBytes() && p->surface) {
                if (!p->disjointStagingMapping(base, mapBytes)) return false;
                auto *pl = static_cast<const Lease *>(p->surface.get());
                return pl->claim && pl->claim->isPlainHostBytes() && !pl->claim->retiring;
            }
            return false;
        };
        for (auto *p = s.head_; p; p = p->next)
            if (!sessionAllocationCompatible(p, *claim))
                return kIOReturnBadArgument;
        uint64_t va = 0;
        auto buffer = std::unique_ptr<Buffer>(new (std::nothrow) Buffer);
        auto group = claim->heap ? claim->heap->arena->group : HeapIdentityRef{};
        const bool tracked = !claim->heap || claim->heap->arena->hazardTrackingMode == MTLHazardTrackingModeTracked;
        auto lease = std::unique_ptr<Lease>(new (std::nothrow) Lease(base,group,tracked));
        if (!buffer || !lease) return kIOReturnNoMemory;
        Completion before{};
        if (importStage) *importStage = "import-status";
        if (auto error = s.checkStatus(before)) return error;
        auto allocateStaged = [&]() -> IOReturn {
            if (!claim->staged) {
                // A direct probe was refused. Keep the same claim and pool
                // use count while switching to the padded GPU layout, and
                // reject if another live claim aliases the same VM backing.
                std::lock_guard<std::mutex> guard(claimsLock);
                if (!claim->surface) {
                    for (auto **link = &claims; *link; ) {
                        auto *p = *link;
                        if (p == claim.get() ||
                            !claimSpansOverlapBacking(claim->primarySpan, claim->extraSpans,
                                                      p->primarySpan, p->extraSpans)) {
                            link = &p->next;
                            continue;
                        }
                        if (reapStaleClaimLocked(link)) continue;
                        if (claim->canAliasHostBytesWithSpans(*p, claim->primarySpan, claim->extraSpans, true, mapMode)) {
                            link = &p->next;
                            continue;
                        }
                        return kIOReturnBadArgument;
                    }
                }
                claim->staged = true;
            }
            if (issue) *issue = "staged-use";
            if (claim->surface && (!claim->valid(issue) || !claim->hasRequiredSurfaceUse()))
                return kIOReturnNotReady;
            const size_t row = claim->gpuPitch();
            if (claim->graphFile) {
                vm_prot_t prot = 0;
                const auto expected = VM_PROT_READ | (claim->initiallyWritable ? VM_PROT_WRITE : 0);
                if (claim->probe(prot) != HostState::Live || prot != expected)
                    return kIOReturnNotPermitted;
            } else if (!claim->surface && (!ordinaryHost || !hostMemoryAccessible(base, bytes, VM_PROT_READ, true)))
                return kIOReturnBadArgument;
            const size_t allocBytes = claim->surface ? row * ((claim->height + 3) & ~size_t(3)) :
                                      claim->blocks ? claim->blocks.gpuBytes : bytes;
            if ((claim->displayRotation || claim->video.combined || claim->video.rgb10() || claim->video.rgb8) && allocBytes>s.maxBufferLength()) return kIOReturnNoSpace;
            size_t physical = allocBytes;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
            if (hostBytes && !claim->graphFile && !claim->blocks && !pageAligned && !wc && claim->initiallyWritable)
                physical = stagedTextureBytes(allocBytes,s.maxBufferLength());
#endif
            Allocation *target = nullptr;
            if (issue) *issue = "staged-allocation";
            // Use the existing GPU-read-only allocation path also used for
            // descriptors. It exposes no client-readable CPU buffer range.
            const bool readOnly = (claim->graphFile && !claim->initiallyWritable) ||
                                  (claim->video && claim->sampleOnly);
            auto allocation = s.allocate(physical, readOnly, target);
            if (physical != allocBytes && !target && !s.failure_ &&
                (allocation == kIOReturnNoSpace || allocation == kIOReturnNoMemory))
                allocation = s.allocate(allocBytes, readOnly, target);
            if (allocation) return allocation;
            if (!target->disjoint(base, bytes)) {
                if (issue) *issue = "staged-overlap";
                const auto error = s.release(target);
                return error ? error : kIOReturnBadArgument;
            }
            if (!claim->surface) {
                if (claim->graphFile) {
                    if (issue) *issue = "file-read";
                    if (!transferGraphFile(target->address,base,bytes,false)) {
                        const auto error = s.release(target);
                        return error ? error : kIOReturnNotReadable;
                    }
                    std::memset(static_cast<uint8_t *>(target->address)+bytes,0,target->mapping.bytes-bytes);
                    if (readOnly) lease->mapMode = SurfaceMap::ReadOnly;
                } else if (claim->blocks) {
                    std::memset(target->address, 0, target->mapping.bytes);
                    claim->blocks.transfer(base, target->address, false);
                } else {
                    std::memcpy(target->address, reinterpret_cast<const void *>(base), bytes);
                    if (physical != allocBytes && target->mapping.bytes > bytes)
                        std::memset(static_cast<uint8_t *>(target->address)+bytes,0,target->mapping.bytes-bytes);
                }
                if (claim->graphFile) {
                    // Keep exact object identity on sub-page slices too.
                    // Never change the caller's VM behavior or protections.
                    claim->detachable.store(true, std::memory_order_release);
                } else if (pageAligned) {
                    VMRegionSpan newPrimary{};
                    std::vector<VMRegionSpan> newExtra;
                    bool newWritable = false;
                    if (!captureHostSpans(base, bytes, newPrimary, newExtra, newWritable)) {
                        const auto error = s.release(target);
                        return error ? error : kIOReturnBadArgument;
                    }
                    bool backingConflict = false;
                    {
                        std::lock_guard<std::mutex> guard(claimsLock);
                        for (auto **link = &claims; *link; ) {
                            auto *p = *link;
                            if (p == claim.get() ||
                                !claimSpansOverlapBacking(newPrimary, newExtra, p->primarySpan, p->extraSpans)) {
                                link = &p->next;
                                continue;
                            }
                            if (reapStaleClaimLocked(link)) continue;
                            if (claim->canAliasHostBytesWithSpans(*p, newPrimary, newExtra, true, mapMode)) {
                                link = &p->next;
                                continue;
                            }
                            backingConflict = true;
                            break;
                        }
                        if (!backingConflict) {
                            claim->primarySpan = newPrimary;
                            claim->extraSpans = std::move(newExtra);
                            claim->initiallyWritable = newWritable;
                        }
                    }
                    if (backingConflict) {
                        const auto error = s.release(target);
                        return error ? error : kIOReturnBadArgument;
                    }
                    claim->detachable.store(true, std::memory_order_release);
                } else {
                    claim->initiallyWritable = hostMemoryAccessible(base, bytes, VM_PROT_READ | VM_PROT_WRITE);
                }
            }
            // Retain the full host exclusion range. Only the selected visible
            // rows ever enter the private staging allocation, with zero padding.
            if (claim->displayRotation || claim->video) {
                std::memset(target->address,0,allocBytes);
                if (readOnly) lease->mapMode = SurfaceMap::ReadOnly;
            }
            lease->stagedBytes = bytes;
            lease->hostReadable = !hostBytes || !wc;
            lease->hostWritable = !readOnly && (!hostBytes || claim->initiallyWritable);
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_ICON_TRACE_TEST)
            if (claim->surface)
                lease->iconResource = icontrace::resource(claim->width, claim->height, claim->pitch,
                                                         claim->gpuPitch(), claim->format, claim->staged);
#endif
            lease->claim = std::move(claim);
            target->surface = std::move(lease);
            ++s.surfaceCount_;
            ++s.stagedCount_;
            target->external = true;
            target->clientLength = allocBytes;
            buffer->storage_ = target;
            buffer->length_ = allocBytes;
            buffer->owner_ = s.shared_from_this();
            pitch = row;
            granted = MTLResourceStorageModeShared;
            out = std::move(buffer);
            return kIOReturnSuccess;
        };
        if (claim->staged) return allocateStaged();
        if (importStage) *importStage = "import-space";
        Session::VaReservation vaGuard(s);
        if (!vaGuard.reserve(importBytes)) return kIOReturnNoSpace;
        va = vaGuard.va;
        auto slot = std::unique_ptr<Allocation>(new (std::nothrow) Allocation);
        if (!slot) return kIOReturnNoMemory;
        if (importStage) *importStage = "bo-import";
        const NativeAdrenoAbiBoImport request{base, importBytes};
        NativeAdrenoAbiBoAllocReply reply{};
        const auto status = s.channel_->call(NativeAdrenoMethodBoImport, &request, sizeof(request),
                                              &reply, sizeof(reply));
        if (!reply.handle && SurfaceHold::refused(status)) {
            if ((stageRealTime && status == kIOReturnUnsupported) ||
                ((directReadOnlyFallback || directWcTailFallback) &&
                 (status == kIOReturnUnsupported || status == kIOReturnNotPermitted || status == kIOReturnBadArgument))) {
                if (directWcTailFallback) claim->stagedWC = true;
                return allocateStaged();
            }
            if (hostBytes && ordinaryHost && (status == kIOReturnNotPermitted || status == kIOReturnUnsupported))
                return allocateStaged();
            return status;
        }
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_ICON_TRACE_TEST)
        if (claim->surface)
            lease->iconResource = icontrace::resource(claim->width, claim->height, claim->pitch,
                                                     claim->gpuPitch(), claim->format, claim->staged);
#endif
        lease->claim = std::move(claim);
        if (status || !reply.handle) return s.poison(status ? status : kIOReturnBadMessageID);
        if (s.hasLiveHandle(reply.handle)) return s.poison(kIOReturnBadMessageID);

        slot->mapping = {reply.handle, va, importBytes};
        slot->surface = std::move(lease);
        vaGuard.commit();
        Allocation *target = slot.release();
        s.linkAllocation(target);
        ++s.surfaceCount_;
        s.allocated_.fetch_add(importBytes, std::memory_order_relaxed);
        if (auto &slot = static_cast<Lease *>(target->surface.get())->claim->heap) slot->markMapped();
        target->surface->mapMode = mapMode;
        if (target->surface->iosurface() && mapMode != SurfaceMap::Coherent && mapMode != SurfaceMap::ReadOnly)
            target->surface->wcHandle = reply.handle;
        if (importStage) *importStage = "bo-map";
        auto error = s.mapSurface(*target, mapMode);
        if (error == kIOReturnBadArgument && hostBytes && mapMode == SurfaceMap::Coherent &&
            (flags & NativeAdrenoParamsImportUncachedProbe)) {
            target->surface->mapMode = SurfaceMap::Uncached;
            error = s.mapSurface(*target, SurfaceMap::Uncached);
            if (!error) mapMode = SurfaceMap::Uncached;
        }
        if (error) {
            if ((stageRealTime && error == kIOReturnUnsupported) ||
                ((directReadOnlyFallback || directWcTailFallback) &&
                 (error == kIOReturnUnsupported || error == kIOReturnNotPermitted || error == kIOReturnBadArgument))) {
                auto *mappedLease = static_cast<Lease *>(target->surface.get());
                claim = std::move(mappedLease->claim);
                if (auto cleanup = s.release(target)) {
                    // An unconfirmed free leaves the original BO quarantined.
                    mappedLease->claim = std::move(claim);
                    return cleanup;
                }
                lease.reset(new (std::nothrow) Lease(base, {}));
                if (!lease) return kIOReturnNoMemory;
                if (directWcTailFallback) claim->stagedWC = true;
                return allocateStaged();
            }
            // A failed cleanup poisons the session. Preserve the original
            // mapping error for the presenter's first-failure report.
            if (auto cleanup = s.release(target)) return gop ? error : cleanup;
            if (hostBytes && ordinaryHost && (error == kIOReturnUnsupported || error == kIOReturnNotPermitted)) {
                claim.reset(new (std::nothrow) Claim(reinterpret_cast<void *>(base), bytes));
                lease.reset(new (std::nothrow) Lease(base, {}));
                if (!claim || !lease) return kIOReturnNoMemory;
                claim->staged = true;
                claim->ownerSession = &s;
                claim->hostMapMode = SurfaceMap::Coherent;
                if (!captureHostSpans(claim->base, claim->bytes, claim->primarySpan,
                                      claim->extraSpans, claim->initiallyWritable, false))
                    return kIOReturnBadArgument;
                if (!claim->reserve()) return kIOReturnBadArgument;
                for (auto *p = s.head_; p; p = p->next)
                    if (!sessionAllocationCompatible(p, *claim))
                        return kIOReturnBadArgument;
                return allocateStaged();
            }
            return error;
        }
        auto *boundLease = static_cast<Lease *>(target->surface.get());
        if (hostBytes) {
            auto &c = *boundLease->claim;
            if (c.vmProbingDenied) {
                c.hostMapMode = mapMode;
                c.initiallyWritable = true;
            } else {
                // Only fault in coherent VM pages. KMD already pinned any
                // GPU-only import, whose CPU access width may be restricted.
                if (mapMode == SurfaceMap::Coherent) for (size_t off = 0; off < bytes; off += granule) {
                    volatile uint8_t touch = *reinterpret_cast<const volatile uint8_t *>(base + off);
                    (void)touch;
                }
                VMRegionSpan newPrimary{};
                std::vector<VMRegionSpan> newExtra;
                bool newWritable = false;
                bool postDenied = false;
                if (!captureHostSpans(base, bytes, newPrimary, newExtra, newWritable,
                                      mapMode == SurfaceMap::Coherent, &postDenied)) {
                    if (postDenied) {
                        c.vmProbingDenied = true;
                        c.hostMapMode = mapMode;
                        c.initiallyWritable = true;
                    } else {
                        if (auto cleanup = s.release(target)) return cleanup;
                        return kIOReturnBadArgument;
                    }
                } else {
                    bool backingConflict = false;
                    const bool modeChanged = (mapMode != c.hostMapMode);
                    {
                        std::lock_guard<std::mutex> guard(claimsLock);
                        for (auto **link = &claims; *link; ) {
                            auto *p = *link;
                            if (p == &c) {
                                link = &p->next;
                                continue;
                            }
                            const bool vaModeConflict = modeChanged && !p->staged &&
                                                        base < p->base + p->bytes && p->base < base + bytes &&
                                                        p->hostMapMode != mapMode;
                            const bool stagedOverlap = p->staged &&
                                                       claimSpansOverlapBacking(newPrimary, newExtra, p->primarySpan, p->extraSpans);
                            if (!vaModeConflict && !stagedOverlap) {
                                link = &p->next;
                                continue;
                            }
                            if (reapStaleClaimLocked(link)) continue;
                            if (!vaModeConflict && c.canAliasHostBytesWithSpans(*p, newPrimary, newExtra, false, mapMode)) {
                                link = &p->next;
                                continue;
                            }
                            backingConflict = true;
                            break;
                        }
                        if (!backingConflict) {
                            c.hostMapMode = mapMode;
                            c.primarySpan = newPrimary;
                            c.extraSpans = std::move(newExtra);
                            c.initiallyWritable = newWritable;
                        }
                    }
                    if (backingConflict) {
                        if (auto cleanup = s.release(target)) return cleanup;
                        return kIOReturnBadArgument;
                    }
                    c.detachable.store(true, std::memory_order_release);
                }
            }
        }
        boundLease->publishDirect = publish && !gop && mapMode == SurfaceMap::Coherent;
        if (boundLease->publishDirect) ++s.directPublishCount_;
        boundLease->hostReadable = !gop && (mapMode == SurfaceMap::Coherent || mapMode == SurfaceMap::ReadOnly);
        boundLease->hostWritable = !gop && mapMode == SurfaceMap::Coherent && (!hostBytes || boundLease->claim->initiallyWritable);
        target->external = true;
        buffer->storage_ = target;
        buffer->length_ = bytes;
        buffer->owner_ = s.shared_from_this();
        pitch = boundLease->claim->gpuPitch();
        granted = (mapMode == SurfaceMap::Coherent || mapMode == SurfaceMap::ReadOnly) ?
            MTLResourceStorageModeShared :
            (MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined);
        out = std::move(buffer);
        return kIOReturnSuccess;
    }
};

// One immediate transfer. The session protects mappings and already
// executing work, but cannot order uncommitted or pending command buffers.
// The caller must wait for the last command using the region to complete.
struct TextureAccess {
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    static bool writable(const Buffer &buffer) noexcept
    {
        if (!buffer.owner_) return false;
        std::lock_guard<std::mutex> guard(buffer.owner_->lock_);
        auto *bo = buffer.storage_;
        if (!bo || !bo->external || bo->privateImage || !bo->mapping.handle ||
            !buffer.length_ || buffer.length_ > bo->mapping.bytes) return false;
        if (!bo->surface)
            return bo->token && bo->address && bo->clientLength == buffer.length_;
        // The import can be read-only even if its staging BO is writable.
        // The submission and retirement paths recheck the live lease.
        const auto &surface = *bo->surface;
        return !surface.hazardGroup && !surface.iosurface() && surface.hostBuffer(true);
    }
#endif
    static bool snapshot(Session &session, void *destination, const void *source, size_t bytes) noexcept
    {
        const auto start = uintptr_t(source), dest = uintptr_t(destination);
        if (!start || !dest || !bytes || bytes > 4096 || bytes > UINTPTR_MAX - start ||
            bytes > UINTPTR_MAX - dest || (dest < start + bytes && start < dest + bytes)) return false;
        std::lock_guard<std::mutex> guard(session.viewsLock_);
        if (!session.acceptingSnapshots_) return false;
        // The first interval ending after the requested start is the
        // only possible containing view. Reject cross-allocation reads.
        const auto &views = session.views_;
        auto allowed = [&](uintptr_t base, bool read) {
            auto it = std::upper_bound(views.begin(), views.end(), base,
                [](uintptr_t address, const auto &view) { return address < view.end; });
            if (it == views.end() || it->start >= base + bytes) return true;
            return read && base >= it->start && base + bytes <= it->readableEnd;
        };
        if (!allowed(dest, false) || !allowed(start, true)) return false;
        // O(1) bounds fast-reject: skip claimsLock and list traversal when both ranges
        // lie strictly outside all registered claims and heap caller reservations.
        bool copied = false;
        const uint64_t seq1 = gBoundsSeq.load(std::memory_order_acquire);
        if (!(seq1 & 1u)) {
            const size_t cCount = gClaimCount.load(std::memory_order_relaxed);
            const uintptr_t cMin = gMinClaimAddr.load(std::memory_order_relaxed);
            const uintptr_t cMax = gMaxClaimEnd.load(std::memory_order_relaxed);
            const size_t hCount = gHeapCallerCount.load(std::memory_order_relaxed);
            const uintptr_t hMin = gMinHeapCallerAddr.load(std::memory_order_relaxed);
            const uintptr_t hMax = gMaxHeapCallerEnd.load(std::memory_order_relaxed);
            std::atomic_thread_fence(std::memory_order_acquire);
            const uint64_t seq2 = gBoundsSeq.load(std::memory_order_relaxed);
            const bool claimMaybe = cCount && cMin <= cMax &&
                                    ((start < cMax && cMin < start + bytes) ||
                                     (dest < cMax && cMin < dest + bytes));
            const bool heapMaybe = hCount && hMin <= hMax &&
                                   ((start < hMax && hMin < start + bytes) ||
                                    (dest < hMax && hMin < dest + bytes));
            if (seq1 == seq2 && !claimMaybe && !heapMaybe) {
                std::memcpy(destination, source, bytes);
                copied = true;
                std::atomic_thread_fence(std::memory_order_acq_rel);
                if (gBoundsSeq.load(std::memory_order_acquire) == seq1) return true;
            }
        }
        // Claim and copy share a short exclusion window. No IOKit or
        // IOSurface calls are made while accessing the bounded payload.
        std::lock_guard<std::mutex> claimsGuard(claimsLock);
        for (auto *r = callers; r; r = r->next)
            if (r->heap && ((start < r->end && r->begin < start + bytes) ||
                            (dest < r->end && r->begin < dest + bytes))) return false;
        for (auto **link = &claims; *link; ) {
            auto *p = *link;
            if (!((start < p->base + p->bytes && p->base < start + bytes) ||
                  (dest < p->base + p->bytes && p->base < dest + bytes))) {
                link = &p->next;
                continue;
            }
            if (reapStaleClaimLocked(link)) continue;
            return false;
        }
        if (!copied) std::memcpy(destination, source, bytes);
        return true;
    }

    struct Transfer {
        const char *reason = "ok";
        size_t pitch = 0;
        size_t minimum = 0;
    };
    static IOReturn copy(xMetalTexture *t, MTLRegion region, size_t level, size_t slice,
                         const void *source, void *destination, size_t stride, size_t image,
                         Transfer &info)
    {
        auto failure = [&](const char *reason, IOReturn status) {
            info.reason = reason;
            return status;
        };
        const bool upload = source != nullptr;
        if (upload == (destination != nullptr) || !region.size.depth || !region.size.width || !region.size.height ||
            ![t isMemberOfClass:xMetalTexture.class] || slice>=textureSlices(t.textureType,t.arrayLength) ||
            region.origin.z>=t.depth || region.size.depth>t.depth-region.origin.z) return failure("arguments", kIOReturnBadArgument);
        if ((t.textureType!=MTLTextureType2D && t.textureType!=MTLTextureType1D &&
             t.textureType!=MTLTextureType2DArray && t.textureType!=MTLTextureType3D && !cubeTextureType(t.textureType)) ||
            t.sampleCount != 1 || t.isFramebufferOnly ||
            t.storageMode != MTLStorageModeShared ||
            (t.cpuCacheMode != MTLCPUCacheModeDefaultCache &&
             t.cpuCacheMode != MTLCPUCacheModeWriteCombined) ||
            (t.resourceOptions != (MTLResourceStorageModeShared | MTLResourceHazardTrackingModeTracked) &&
             t.resourceOptions != (MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked) &&
             t.resourceOptions != (MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined | MTLResourceHazardTrackingModeTracked) &&
             t.resourceOptions != (MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined | MTLResourceHazardTrackingModeUntracked)))
            return failure("texture-mode", kIOReturnUnsupported);
        const auto block = astcBlock(t.pixelFormat);
        size_t pixel;
        switch (t.pixelFormat) {
        case MTLPixelFormatR8Unorm:
        case MTLPixelFormatR8Unorm_sRGB:
        case MTLPixelFormatR8Snorm:
        case MTLPixelFormatA8Unorm: pixel = 1; break;
        case MTLPixelFormatRG8Unorm:
        case MTLPixelFormatRG8Unorm_sRGB:
        case MTLPixelFormatB5G6R5Unorm:
        case MTLPixelFormatR16Uint:
        case MTLPixelFormatR16Unorm:
        case MTLPixelFormatR16Float: pixel = 2; break;
        case MTLPixelFormatR32Float:
        case MTLPixelFormatRG16Float:
        case MTLPixelFormatRG16Uint:
        case MTLPixelFormatRG16Unorm:
        case MTLPixelFormatBGRA8Unorm_sRGB:
        case MTLPixelFormatRGB10A2Unorm:
        case MTLPixelFormatBGR10A2Unorm:
        case MTLPixelFormatRGBA8Unorm_sRGB:
        case MTLPixelFormatBGRA8Unorm:
        case MTLPixelFormatRGBA8Unorm: pixel = 4; break;
        case MTLPixelFormatRG32Float:
        case MTLPixelFormatRG32Uint:
        case MTLPixelFormatRGBA16Unorm:
        case MTLPixelFormatRGBA16Float: pixel = 8; break;
        case MTLPixelFormatRGBA32Float:
        case MTLPixelFormatRGBA32Uint: pixel = 16; break;
        default:
            if (!block) return failure("pixel-format", kIOReturnUnsupported);
            pixel = 16;
        }
        NSUInteger offset, pitch;
        if (![t mip:level offset:&offset pitch:&pitch]) return failure("mip-layout", kIOReturnBadArgument);
        info.pitch = pitch;
        size_t width = std::max(NSUInteger(1),t.width >> level);
        size_t height = std::max(NSUInteger(1),t.height >> level);
        if (block) {
            if (!blockRegion(block,width,height,region.origin,region.size)) return failure("block-region", kIOReturnBadArgument);
            width = block.rowBytes(uint32_t(width))/16;
            height = block.rows(uint32_t(height));
        }
        const auto at = region.origin;
        const size_t columns = region.size.width, rows = region.size.height;
        auto *buffer = t.backing;
        const bool view = t.bufferBytesPerRow != 0;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        const bool whole = view && wholeBufferTexture(t);
#else
        constexpr bool whole = false;
#endif
        if (!buffer || !buffer->owner_ || !buffer->storage_ || !pitch || pitch % pixel ||
            (!view && offset && !t.mipRoot && !t.parentTexture) ||
            (view && (t.bufferBytesPerRow != pitch || t.buffer.backing != buffer ||
                      ((t.usage & ~(MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView)) &&
                       !whole))) ||
            offset % pixel || offset >= buffer->length_ || width > pitch / pixel ||
            height > (buffer->length_ - offset) / pitch ||
            at.x >= width || at.y >= height || columns > width - at.x || rows > height - at.y)
            return failure("texture-bounds", kIOReturnBadArgument);
        // Creation and this check both use the logical length. The BO's
        // page tail is never available, even for the last row of a view.
        const size_t planes = region.size.depth;
        const size_t firstLayer = t.textureType == MTLTextureType3D ? at.z : slice;
        size_t layerPitch = 0;
        if (firstLayer || planes > 1) {
            const auto layout = LinearSliceLayout::measure(pitch, height);
            if (!layout.contains(buffer->length_, offset, firstLayer, planes))
                return failure("layer-bounds", kIOReturnBadArgument);
            layerPitch = layout.stride;
        }
        const size_t row = pixel * columns, first = offset + firstLayer * layerPitch + at.x * pixel;
        info.minimum = row;
        if (!stride && rows == 1) stride = row;
        const size_t limit = upload ? 32767u : INT32_MAX;
        if (stride < row || stride % pixel || stride / pixel >= limit ||
            rows - 1 > (SIZE_MAX - row) / stride) return failure("row-stride", kIOReturnBadArgument);
        const size_t plane=(rows-1)*stride+row;
        if ((image && (image<plane || image%pixel)) ||
            (planes>1 && (!image || planes-1>(SIZE_MAX-plane)/image))) return failure("image-stride", kIOReturnBadArgument);
        const size_t span=(planes-1)*image+plane;
        const auto start = uintptr_t(upload ? source : destination);
        if (span > UINTPTR_MAX - start) return failure("span-overflow", kIOReturnBadArgument);

        auto &session = *buffer->owner_;
        std::unique_lock<std::mutex> guard(session.lock_);
        // CPU uploads into an idle owned texture need no wait for unrelated
        // draws. Test BOTH endpoints while submission is excluded. Imported
        // targets, potential device sources and CPU readbacks keep the full
        // retirement barrier (including staged writeback and lease checks).
        if (session.pending_) {
            bool wait = !upload || buffer->storage_->surface || session.pinned(buffer->storage_);
            for (auto *p = session.head_; !wait && p; p = p->next)
                wait = !p->disjoint(start, span);
            if (wait) session.drain(guard);
        }
        if (!session.client_.isOpen()) return failure("device-closed", kIOReturnNotOpen);
        if (session.failure_) return failure("session-failure", session.failure_);
        auto *slot = buffer->storage_;
        if (slot->surface) (void)slot->surface->detachIfStale();
        if (!slot->external || !slot->mapping.handle ||
            buffer->length_ > slot->mapping.bytes) return failure("target-storage", kIOReturnBadArgument);
        if (!slot->disjoint(start, span)) return failure("target-alias", kIOReturnBadArgument);
        const Session *readSession = nullptr;
        bool readCovered = false;
        for (auto *p = session.head_; p; p = p->next) {
            if (p->disjoint(start, span)) continue;
            if (p->surface && p->surface->detachIfStale() && p->disjoint(start, span)) continue;
            // A separate public MTLBuffer.contents may be supplied. Never
            // cross its logical length into page padding or another mapping.
            if (p->surface) {
                // Only a separately allocated, CPU-readable client span is
                // public. The page tail and the GPU staging BO are never valid
                // sources. Check the lease again following any pending writes.
                const auto &lease = *static_cast<Lease *>(p->surface.get());
                const Claim *claim = lease.claim.get();
                if (!upload || !p->external || !p->disjointStagingMapping(start, span) ||
                    !claim || !claim->isPlainHostBytes() || claim->retiring ||
                    !lease.hostBuffer(false))
                    return failure("caller-import", kIOReturnBadArgument);
                readSession = &session;
                if (start >= claim->base && span <= claim->bytes &&
                    start - claim->base <= claim->bytes - span)
                    readCovered = true;
                continue;
            }
            if (p->slabBacking) {
                if (!session.slabSliceAllowsCaller(p, start, span, upload))
                    return failure("caller-mapping", kIOReturnBadArgument);
                continue;
            }
            const auto base = uintptr_t(p->address);
            if (!p->external || !base || start < base ||
                span > p->clientLength || start - base > p->clientLength - span ||
                (!upload && p == session.lastBGRA_.target)) return failure("caller-mapping", kIOReturnBadArgument);
        }
        if (readSession && !readCovered) return failure("caller-import", kIOReturnBadArgument);
        CallerRange caller(start, span);
        if (!caller.reserve(readSession)) return failure("caller-claim", kIOReturnBadArgument);

        const auto transfer = [&](uint8_t *pixels, size_t rowPitch) noexcept {
            if (upload && slot == session.lastBGRA_.target) session.lastBGRA_ = {};
            for (size_t z=0;z<planes;++z) for (size_t y=0;y<rows;++y) {
                auto *texels=pixels+first+z*layerPitch+(at.y+y)*rowPitch;
                auto cpu=z*image+y*stride;
                if (upload) std::memcpy(texels,static_cast<const uint8_t *>(source)+cpu,row);
                else std::memcpy(static_cast<uint8_t *>(destination)+cpu,texels,row);
            }
        };
        if (!slot->surface) {
            if (!slot->address || !slot->token || slot->clientLength != buffer->length_)
                return failure("target-mapping", kIOReturnNotReady);
            // Also guard the mapped BO against a conflicting import from
            // a different device instance in this process.
            CallerRange owned(uintptr_t(slot->address), slot->mapping.bytes);
            if (!owned.reserve()) return failure("target-claim", kIOReturnBadArgument);
            transfer(static_cast<uint8_t *>(slot->address),pitch);
            return kIOReturnSuccess;
        }

        auto &lease = *static_cast<Lease *>(slot->surface.get());
        if (!lease.hostReadable || (upload && !lease.hostWritable)) return failure("host-permission", kIOReturnUnsupported);
        if ((!lease.stagedBytes && (slot->address || slot->token)) || !lease.valid())
            return failure("host-lease", kIOReturnNotReady);
        const auto &c = *lease.claim;
        if (c.blocks) {
            if (view || !block || c.heap || c.surface || !slot->address || !slot->token ||
                offset || slice || at.z || planes != 1 || c.bytes != lease.stagedBytes ||
                width * pixel != c.blocks.rowBytes || height != c.blocks.rows ||
                pitch != c.blocks.gpuPitch || buffer->length_ != c.blocks.gpuBytes)
                return failure("packed-layout", kIOReturnBadArgument);
            if (!lease.detachIfStale()) {
                if (!lease.hostBuffer(upload)) return failure("packed-access", kIOReturnBadArgument);
                transfer(reinterpret_cast<uint8_t *>(c.base), c.blocks.rowBytes);
                if (!upload) return kIOReturnSuccess;
            } else if (upload && !c.initiallyWritable) {
                return failure("packed-detached", kIOReturnBadArgument);
            }
            transfer(static_cast<uint8_t *>(slot->address), pitch);
            return kIOReturnSuccess;
        }
        if (view) {
            if (c.heap || c.surface || !c.base || c.bytes != buffer->length_ ||
                (lease.stagedBytes ? c.bytes > slot->mapping.bytes : c.bytes != slot->mapping.bytes) ||
                !(t.usage & MTLTextureUsageShaderRead))
                return failure("buffer-view", kIOReturnBadArgument);
            if (lease.detachIfStale()) {
                if (!lease.stagedBytes || !slot->address || (upload && !c.initiallyWritable))
                    return failure("detached-view", kIOReturnBadArgument);
                transfer(static_cast<uint8_t *>(slot->address), pitch);
                return kIOReturnSuccess;
            }
            if (!lease.hostBuffer(upload)) return failure("host-access", kIOReturnBadArgument);
            transfer(reinterpret_cast<uint8_t *>(c.base), pitch);
            if (upload && lease.stagedBytes && slot->address)
                transfer(static_cast<uint8_t *>(slot->address), pitch);
            return kIOReturnSuccess;
        }
        if (c.heap) {
            if (c.surface || !c.heap->mapped || uintptr_t(c.heap->address()) != c.base ||
                c.heap->bytes != c.bytes || c.bytes != slot->mapping.bytes ||
                buffer->length_ > c.bytes) return failure("heap-layout", kIOReturnBadArgument);
            transfer(reinterpret_cast<uint8_t *>(c.base),pitch);
            return kIOReturnSuccess;
        }
        // A read-only planar view may stop before the decoder's padded bottom
        // rows. The request was already bounded by the logical view above.
        const bool croppedPlane = !upload && c.video.planar() && c.planeReadSurface() && height < c.height;
        if (c.displayRotation || offset || slice || at.z || planes != 1 || width != c.width ||
            (height != c.height && !croppedPlane) ||
            pitch != c.gpuPitch() ||
            !(c.bgraUintView ? t.pixelFormat == MTLPixelFormatRGBA32Uint : fourCCMatches(t.pixelFormat, c.format)) ||
            (lease.stagedBytes ? c.bytes != lease.stagedBytes || c.pitch * c.height > buffer->length_ :
             c.bytes != buffer->length_ || c.bytes != slot->mapping.bytes)) return failure("surface-layout", kIOReturnBadArgument);
        const PlaneReadUse use(c.planeReadSurface());
        if (!use) return failure("surface-use", kIOReturnNotReady);
        const IOSurfaceLockOptions options = upload ? 0 : kIOSurfaceLockReadOnly;
        // Some implementations bump the write seed at lock, others at
        // unlock. Check the whole interval and never use the seed as a fence.
        const uint32_t initial = IOSurfaceGetSeed(c.surface);
        const uint32_t expected = initial + unsigned(upload);
        uint32_t before = 0, after = 0;
        if (IOSurfaceLock(c.surface, options, &before) != KERN_SUCCESS) return failure("surface-lock", kIOReturnNotReady);
        // Nothing in this interval can throw or invoke a caller callback.
        // Unlock exactly once with the flags used by the successful lock.
        const bool valid = (before == initial || before == expected) && lease.valid();
        if (valid) transfer(reinterpret_cast<uint8_t *>(c.pixelAddress()),c.pitch);
        const auto status = IOSurfaceUnlock(c.surface, options, &after);
        if (status != KERN_SUCCESS || !valid || after != expected || !lease.valid())
            return failure("surface-unlock", session.poison(kIOReturnIOError));
        return kIOReturnSuccess;
    }
};

bool directIOSurfaceStorage(const Buffer &buffer) noexcept
{
    return SurfaceImport::directIOSurface(&buffer);
}

#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
bool encodedScanoutBuffers(const Buffer &source, const Buffer &target,
                           uint32_t width, uint32_t height) noexcept
{
    return SurfaceImport::encodedPair(source, target, width, height);
}

bool stridedScanoutBuffers(const Buffer &source, const Buffer &target,
                           const air::StridedLayout &layout) noexcept
{
    return SurfaceImport::stridedPair(source, target, layout);
}

bool writableLinearStorage(const Buffer &buffer) noexcept
{
    return TextureAccess::writable(buffer);
}
#endif

bool copyInlineBytes(Session &session, void *snapshot, const void *source, size_t length) noexcept
{
    return TextureAccess::snapshot(session, snapshot, source, length);
}

// Unlocked pre-staging entry point for combined video surfaces (XM4201).
// Caller must guarantee bo stays alive and is not actively read by an in-flight
// GPU submission. Synchronized against concurrent syncSurfaces/validForSubmit
// via Lease::videoStageLock_.
bool prestageVideoSurface(Allocation *bo, VideoUploadTiming *timing) noexcept
{
    if (!bo || !bo->address || !bo->surface || !bo->surface->stagedBytes) return true;
    auto *lease = static_cast<Lease *>(bo->surface.get());
    if (!lease->claim || !lease->claim->video.combined) return true;
    return lease->stageUpload(bo->address, timing);
}
} // namespace xmetal::driver

using namespace xmetal::driver;

@interface xMetalDevice (SurfaceInternals)
- (std::shared_ptr<HeapLedger>)heapLedger;
- (BOOL)measureTexture:(MTLTextureDescriptor *)d length:(NSUInteger *)length bytesPerRow:(NSUInteger *)row;
- (Session *)session;
@end
@interface xMetalBuffer (SurfaceInternals)
- (instancetype)initWithHeap:(xMetalHeap *)heap buffer:(std::unique_ptr<Buffer>)buffer
                       bytes:(void *)bytes;
- (instancetype)initWithHeap:(xMetalHeap *)heap buffer:(std::unique_ptr<Buffer>)buffer
                       bytes:(void *)bytes offset:(NSUInteger)offset;
- (instancetype)initWithDevice:(xMetalDevice *)device buffer:(std::unique_ptr<Buffer>)buffer
                       options:(MTLResourceOptions)options;
- (instancetype)initWithDevice:(xMetalDevice *)device buffer:(std::unique_ptr<Buffer>)buffer
                       options:(MTLResourceOptions)options importedBytes:(void *)bytes linear:(BOOL)linear;
@end
@interface xMetalTexture (SurfaceInternals)
- (instancetype)initWithStorage:(xMetalBuffer *)storage descriptor:(MTLTextureDescriptor *)descriptor
                    bytesPerRow:(NSUInteger)bytesPerRow;
- (instancetype)initWithStorage:(xMetalBuffer *)storage descriptor:(MTLTextureDescriptor *)descriptor
                    bytesPerRow:(NSUInteger)bytesPerRow iosurface:(BOOL)iosurface;
- (Buffer *)backing;
@end

#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
IOReturn xmetal::scanout::importGOP(id<MTLDevice> device, void *base, ImportSpan &span, bool target,
                                     id<MTLBuffer> __strong &out, bool &borrowed, const char *&stage)
{
    borrowed = false;
    stage = "import-device";
    if (out || object_getClass(device) != xMetalDevice.class) return kIOReturnBadArgument;
    auto *dev = (xMetalDevice *)device;
    auto *session = dev.session;
    if (!session) return kIOReturnNotOpen;
    std::unique_ptr<Buffer> storage;
    xMetalBuffer *peer = nil;
    span.requested = target ? "uncached-rw" : "coherent-ro";
    if (auto error = SurfaceImport::bindGOP(*session, base, span, target, storage,
                                            target ? nullptr : &peer, stage))
        return error;
    if (peer) {
        if (peer.device != dev) return kIOReturnBadArgument;
        borrowed = true;
        span.granted = SurfaceImport::aliasMapName(peer.backing);
        out = (id<MTLBuffer>)peer;
        return kIOReturnSuccess;
    }
    span.granted = span.requested;
    stage = "import-wrapper";
    // Only the private source wrapper needs the linear-view constructor.
    // It never escapes the presenter. Both leases deny all CPU transfers.
    out = (id<MTLBuffer>)[[xMetalBuffer alloc] initWithDevice:dev buffer:std::move(storage)
                                                   options:MTLResourceStorageModeShared
                                             importedBytes:target ? nullptr : base linear:!target];
    return out ? kIOReturnSuccess : kIOReturnNoMemory;
}

id<MTLTexture> xmetal::scanout::sourceTexture(id<MTLDevice> device, id<MTLBuffer> buffer,
                                              MTLPixelFormat pixelFormat,
                                              uint32_t width, uint32_t height, size_t stride)
{
    if (object_getClass(device) != xMetalDevice.class || object_getClass(buffer) != xMetalBuffer.class)
        return nil;
    auto *xbuf = (xMetalBuffer *)buffer;
    if (xbuf.device != device) return nil;
    const NSUInteger alignment = [device minimumLinearTextureAlignmentForPixelFormat:pixelFormat];
    if (!alignment || stride % alignment) return nil;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pixelFormat
                                                                                  width:width
                                                                                 height:height
                                                                              mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead;
    auto *backing = xbuf.backing;
    // Borrowed direct IOSurfaces have no public linear buffer mapping.
    // Validate their private read-only view without probing that API.
    if (!SurfaceImport::directIOSurface(backing))
        return [buffer newTextureWithDescriptor:td offset:0 bytesPerRow:stride];
    if (!width || width > 16384 || !height || height > 16384 || stride > UINT32_MAX) return nil;
    a8xx::Format fmt = a8xx::Format::Invalid;
    if (pixelFormat == MTLPixelFormatBGRA8Unorm) fmt = a8xx::Format::BGRA8Unorm;
    else if (pixelFormat == MTLPixelFormatRGBA16Float) fmt = a8xx::Format::RGBA16Float;
    else return nil;
    const a8xx::ImageSpec spec{fmt, a8xx::Placement::Linear, width, height,
                               a8xx::Sampled, 1, uint32_t(stride), 0};
    std::array<uint32_t, 16> sampled{};
    if (!a8xx::bindLinearSample(spec, backing->gpuAddress(), backing->length(), sampled))
        return nil;
    return (id<MTLTexture>)[[xMetalTexture alloc] initWithStorage:xbuf descriptor:td
                                                      bytesPerRow:stride iosurface:YES];
}
#endif

#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
#include "System/TextureLayout.inc"
#endif

extern xMetalBuffer *xMetalOwnedGraphAlias(xMetalDevice *, void *, NSUInteger) NS_RETURNS_RETAINED;

@implementation xMetalDevice (IOSurfaceStorage)
#if defined(XMETAL_DRIVER_BUNDLE)
- (BOOL)supportsBufferWithIOSurface
{
    auto *session = self.session;
    return session && SurfaceImport::supportsHeap(*session);
}
#endif
- (xMetalBuffer *)newBufferWithBytesNoCopy:(void *)pointer length:(NSUInteger)length
                                  options:(MTLResourceOptions)options
                              deallocator:(void (^)(void *, NSUInteger))deallocator
{
    // MPSGraph uses bit 20 for shared no-copy constants on 24A446.
    // It does not change the public modes or relax VM and lease checks.
    constexpr MTLResourceOptions graphImport = 1UL << 20;
    constexpr MTLResourceOptions allowed = graphImport |
        MTLResourceStorageModeMask | MTLResourceCPUCacheModeMask | MTLResourceHazardTrackingModeMask;
    const MTLResourceOptions storage = options & MTLResourceStorageModeMask;
    const MTLResourceOptions cache = options & MTLResourceCPUCacheModeMask;
    const MTLResourceOptions hazard = options & MTLResourceHazardTrackingModeMask;
    if ((options & ~allowed) ||
        storage != MTLResourceStorageModeShared ||
        (cache != MTLResourceCPUCacheModeDefaultCache && cache != MTLResourceCPUCacheModeWriteCombined) ||
        (hazard != MTLResourceHazardTrackingModeDefault &&
         hazard != MTLResourceHazardTrackingModeTracked &&
         hazard != MTLResourceHazardTrackingModeUntracked))
        return nil;
    auto *session = self.session;
    if (!session) return nil;
    std::unique_ptr<Buffer> buffer;
    const MTLCPUCacheMode cpuMode = cache == MTLResourceCPUCacheModeWriteCombined ?
        MTLCPUCacheModeWriteCombined : MTLCPUCacheModeDefaultCache;
    GraphImport trace;
    const bool graph = options == graphImport && !deallocator;
    Claim *claim = SurfaceImport::bindBytes(*session, pointer, length, buffer, cpuMode, {},
                                           graph ? &trace : nullptr);
    if (!claim) {
        if (!graph) return nil;
        const bool candidate = (trace.status == kIOReturnBadArgument || trace.status == kIOReturnUnsupported) &&
            (!std::strcmp(trace.stage,"host-nonordinary") || !std::strcmp(trace.stage,"allocation-overlap"));
        auto owned = candidate && SurfaceImport::canAliasOwned(*session) &&
            hostMemoryAccessible(uintptr_t(pointer),length,VM_PROT_READ | VM_PROT_WRITE)
            ? xMetalOwnedGraphAlias(self,pointer,length) : nil;
        if (owned) { trace.stage = "ready"; trace.status = kIOReturnSuccess; }
        trace.report(owned ? GraphImport::Owned : GraphImport::Failed,pointer,length);
        return owned;
    }
    const auto path = claim->graphFile ? (claim->initiallyWritable ? GraphImport::FileRW : GraphImport::FileRO) :
                      claim->staged ? GraphImport::Staged : GraphImport::Direct;
    auto result = [[xMetalBuffer alloc] initWithDevice:self buffer:std::move(buffer)
                                               options:options importedBytes:pointer linear:YES];
    if (graph) {
        const bool ready = result && result.device == self;
        trace.stage = ready ? "ready" : result ? "device" : "wrapper";
        trace.status = ready ? kIOReturnSuccess : kIOReturnError;
        trace.report(ready ? path : GraphImport::Failed,pointer,length);
    }
    // Keep ownership with the caller on all factory failures. A successful
    // wrapper pins the native lease until its last retained or borrowed use.
    if (result) claim->deallocator = [deallocator copy];
    return result;
}

#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
- (id<xMetalTextureLayout>)newTextureLayoutWithDescriptor:(MTLTextureDescriptor *)descriptor
                                    isHeapOrBufferBacked:(BOOL)backed
{
    if (![descriptor isKindOfClass:MTLTextureDescriptor.class] || !self.session) return nil;
    MTLTextureDescriptor *d = [descriptor copy];
    if (![d isKindOfClass:MTLTextureDescriptor.class]) return nil;
    SnapshotLayout shape{};
    const char *error = backed ? "backed" : shape.measure(d, self.maxBufferLength);
    reportTextureLayout(d, error ? error : "ready", backed);
    if (error) return nil;
    return [[xMetalASTCLayout alloc] initWithShape:shape];
}

- (xMetalTexture *)newTextureWithBytesNoCopy:(void *)pointer length:(NSUInteger)length
                                  descriptor:(MTLTextureDescriptor *)descriptor
                                 deallocator:(void (^)(void *, NSUInteger))deallocator
{
    if (![descriptor isKindOfClass:MTLTextureDescriptor.class] || !self.session) return nil;
    MTLTextureDescriptor *d = [descriptor copy];
    if (![d isKindOfClass:MTLTextureDescriptor.class] || !d.width || d.width > 16384 ||
        !d.height || d.height > 16384 || d.storageMode != MTLStorageModeShared ||
        d.cpuCacheMode != MTLCPUCacheModeDefaultCache || d.usage != MTLTextureUsageShaderRead) return nil;
    const auto block = xmetal::astcBlock(d.pixelFormat);
    NSUInteger pitch = block ? block.rowBytes(uint32_t(d.width)) :
        d.width * xmetal::air::colorTexelBytes(storageFormat(d.pixelFormat));
    const auto rows = block ? block.rows(uint32_t(d.height)) : d.height;
    if (!pitch || length > self.maxBufferLength) return nil;
    SnapshotLayout shape{};
    if (block && !shape.measure(d, self.maxBufferLength)) {
        if (length == shape.bytes) {
            if (pitch != shape.blocks.gpuPitch || length < shape.blocks.gpuBytes) {
                // The caller owns packed blocks, not the FDL pitch or tail.
                // Do not expose the larger GPU allocation as a buffer view.
                std::unique_ptr<Buffer> storage;
                auto claim = SurfaceImport::bindBytes(*self.session, pointer, length, storage,
                                                      MTLCPUCacheModeDefaultCache, shape.blocks);
                if (!claim) return nil;
                auto b = [[xMetalBuffer alloc] initWithDevice:self buffer:std::move(storage)
                                                      options:MTLResourceStorageModeShared];
                if (!b) return nil;
                auto t = [[xMetalTexture alloc] initWithStorage:b descriptor:d bytesPerRow:shape.blocks.gpuPitch];
                if (t) claim->deallocator = [deallocator copy];
                return t;
            }
        } else if (length == shape.paddedBytes) {
            // Preserve explicit native imports from the previous layout.
            pitch = shape.blocks.gpuPitch;
        } else return nil;
    } else if (rows * pitch != length) return nil;
    std::unique_ptr<Buffer> buffer;
    auto claim = SurfaceImport::bindBytes(*self.session,pointer,length,buffer);
    if (!claim) return nil;
    auto b = [[xMetalBuffer alloc] initWithDevice:self buffer:std::move(buffer)
                                          options:MTLResourceStorageModeShared importedBytes:pointer linear:YES];
    auto t = [b newLinearTextureWithDescriptor:d offset:0 bytesPerRow:pitch bytesPerImage:length];
    if (t) claim->deallocator = [deallocator copy];
    return t;
}
#endif

- (xMetalBuffer *)newBufferWithIOSurface:(IOSurfaceRef)surface
{
    auto *session = self.session;
    if (!session || !surface || CFGetTypeID(surface) != IOSurfaceGetTypeID() ||
        IOSurfaceGetAllocSize(surface) > self.maxBufferLength) return nil;
    std::unique_ptr<Buffer> buffer;
    size_t pitch = 0;
    MTLResourceOptions granted = MTLResourceStorageModeShared;
    if (SurfaceImport::bind(*session, surface, IOSurfaceGetWidth(surface), IOSurfaceGetHeight(surface), IOSurfaceGetPixelFormat(surface),
                            MTLCPUCacheModeDefaultCache, buffer, pitch, granted)) return nil;
    // Keep the surface claim, use count and GPU mapping bound to the same
    // allocation through retirement. Never expose a WC mapping as coherent.
    void *address = IOSurfaceGetBaseAddress(surface);
    if (!address || granted != MTLResourceStorageModeShared ||
        buffer->length() != IOSurfaceGetAllocSize(surface)) return nil;
    auto result = [[xMetalBuffer alloc] initWithDevice:self buffer:std::move(buffer)
                                       options:granted importedBytes:address linear:NO];
    if (result && !SurfaceImport::staged(result.backing))
        SurfaceImport::publishSample(result, false);
    return result;
}

- (xMetalTexture *)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
                                  iosurface:(IOSurfaceRef)surface plane:(NSUInteger)plane
{
    return [self newTextureWithDescriptor:descriptor iosurface:surface plane:plane slice:0];
}

- (xMetalTexture *)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
                                  iosurface:(IOSurfaceRef)surface plane:(NSUInteger)plane
                                      slice:(NSUInteger)slice
{
    if (!surface || CFGetTypeID(surface) != IOSurfaceGetTypeID()) {
        reportSurfaceIssue("invalid-surface", kIOReturnBadArgument, nullptr, nil, plane, slice);
        return nil;
    }
    if (![descriptor isMemberOfClass:[MTLTextureDescriptor new].class]) {
        reportSurfaceIssue("descriptor-class", kIOReturnBadArgument, surface, nil, plane, slice);
        return nil;
    }
    MTLTextureDescriptor *d = [descriptor copy];
    auto *session = self.session;
    std::unique_ptr<Buffer> buffer;
    size_t pitch = 0;
    MTLResourceOptions granted = MTLResourceStorageModeShared;
    auto refused = [&](const char *reason, IOReturn result = kIOReturnUnsupported) -> xMetalTexture * {
        reportSurfaceIssue(reason, result, surface, d, plane, slice);
        return nil;
    };
    if (plane > 2 || slice) return refused("plane-slice", kIOReturnBadArgument);
    if (!session) return refused("session", kIOReturnNotReady);
    if (!d) return refused("descriptor-copy", kIOReturnNoMemory);
    const auto surfaceMode = IOSurfaceGetCacheMode(surface);
    const uint32_t surfaceFmt = IOSurfaceGetPixelFormat(surface);
    const bool planar8 = surfaceFmt == Video420::planar8;
    if (planar8) notePlanar(PlanarOp::Request, unsigned(plane));
    const bool tenBit = Video420::tenBit(surfaceFmt);
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    DrawableFlags flags;
    const bool layout = !flags.error(d,true,true);
    const uint8_t displayRotation = layout ? uint8_t(flags.rotation) : 0;
    if (layout && flags.drawable) xmetal::videotrace::note(xmetal::videotrace::Drawable);
    const bool offscreen = layout && !flags.drawable && !flags.framebufferOnly;
#else
    const bool offscreen = true;
    constexpr uint8_t displayRotation = 0;
#endif
    // Default-usage planes and the read-only combined 8-bit view use staging.
    const bool defaultVideoRead = d.pixelFormat == Video420::planePixelFormat(surfaceFmt,plane) ||
        (!plane && Video420::biplanar8(surfaceFmt) && video420::combinedSamplingFormat(d.pixelFormat));
    if (Video420::supports(surfaceFmt) && offscreen && defaultVideoRead && d.usage == MTLTextureUsageUnknown)
        d.usage = MTLTextureUsageShaderRead;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    // Non-framebuffer-only sRGB drawables can arrive with unspecified
    // usage. Materialize the supported render/read pair on the private
    // descriptor copy. Keep shader writes and non-drawable imports strict.
    if (layout && flags.drawable && !flags.framebufferOnly && d.usage == MTLTextureUsageUnknown &&
        d.cpuCacheMode == MTLCPUCacheModeDefaultCache && surfaceMode == kIOMapRealTimeCache &&
        d.hazardTrackingMode != MTLHazardTrackingModeUntracked &&
        (d.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB || d.pixelFormat == MTLPixelFormatRGBA8Unorm_sRGB))
        d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
#endif
    const bool fullChroma=Video420::fullChroma(surfaceFmt);
    const bool combined=video420::combinedSamplingFormat(d.pixelFormat);
    const bool rgb8=d.pixelFormat==video420::rgb8Format;
    const bool rgb10=d.pixelFormat==video420::rgb10Format;
    // The general compute backend can encode BGRA sRGB stores using the
    // linear BGRA storage descriptor. Restrict this to tracked, offscreen
    // read/write render targets on aligned IOSurfaces. A pooled surface
    // may be larger than its logical texture.
    bool srgbTarget = false;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    srgbTarget = offscreen && d.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB &&
        d.usage == (MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget) &&
        d.hazardTrackingMode != MTLHazardTrackingModeUntracked && d.cpuCacheMode == MTLCPUCacheModeDefaultCache &&
        surfaceFmt == bgra && surfaceMode == kIOSurfaceMapDefaultCache && !plane &&
        !IOSurfaceGetPlaneCount(surface) && IOSurfaceGetBytesPerElement(surface) == 4;
#endif
    const bool bgraUintView = offscreen && !displayRotation && !plane && surfaceFmt == bgra &&
        (surfaceMode == kIOSurfaceMapDefaultCache || surfaceMode == kIOMapCopybackCache) &&
        d.pixelFormat == MTLPixelFormatRGBA32Uint && d.usage == MTLTextureUsageShaderWrite &&
        d.cpuCacheMode == MTLCPUCacheModeDefaultCache && d.hazardTrackingMode != MTLHazardTrackingModeUntracked;
    const bool basic = descriptorOK(d, combined || rgb8 || rgb10 || bgraUintView, srgbTarget);
    bool accepted = basic;
    bool packedEligible = false;
    bool renderViewEligible = false;
    bool publishEligible = (d.usage & (MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite)) != 0;
    bool wcTarget = (d.usage & MTLTextureUsageShaderRead) != 0 ||
                    (d.usage & MTLTextureUsageShaderWrite) != 0;
    bool drawableRenderTarget = false;
    bool tenBitView = false, allowStagedColor = false, paddedColorRows = false;
    bool sampleOnly = d.usage == MTLTextureUsageShaderRead ||
                      d.usage == (MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView);
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    accepted &= layout && (d.pixelFormat != MTLPixelFormatRG8Unorm || (!flags.drawable && !flags.framebufferOnly));
    sampleOnly &= !flags.drawable && !flags.framebufferOnly;
    publishEligible &= !flags.drawable && !flags.framebufferOnly;
    packedEligible = !flags.drawable && !flags.framebufferOnly &&
        d.hazardTrackingMode != MTLHazardTrackingModeUntracked &&
        (d.pixelFormat == MTLPixelFormatBGRA8Unorm || d.pixelFormat == MTLPixelFormatRGBA8Unorm ||
         d.pixelFormat == MTLPixelFormatRGBA16Float) &&
        (d.usage == MTLTextureUsageShaderRead ||
         d.usage == (MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget));
    const bool rvPixel = d.pixelFormat == MTLPixelFormatRGBA16Float ||
                         d.pixelFormat == MTLPixelFormatBGRA8Unorm ||
                         d.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB;
    renderViewEligible = !flags.drawable &&
        d.hazardTrackingMode != MTLHazardTrackingModeUntracked &&
        rvPixel &&
        d.usage == (MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget);
    tenBitView = !flags.drawable && !flags.framebufferOnly &&
        d.hazardTrackingMode != MTLHazardTrackingModeUntracked && d.pixelFormat == MTLPixelFormatBGR10A2Unorm &&
        ((d.usage & (MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite)) != 0);
    constexpr MTLTextureUsage stagedColorUsageMask =
        MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
    allowStagedColor = !flags.drawable && d.hazardTrackingMode != MTLHazardTrackingModeUntracked &&
        (d.pixelFormat == MTLPixelFormatBGRA8Unorm || d.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB ||
         d.pixelFormat == MTLPixelFormatRGBA8Unorm || d.pixelFormat == MTLPixelFormatRGBA8Unorm_sRGB ||
         d.pixelFormat == MTLPixelFormatRGBA16Float) &&
        d.cpuCacheMode == MTLCPUCacheModeDefaultCache &&
        (d.usage & (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead)) != 0 &&
        !(d.usage & ~stagedColorUsageMask);
    paddedColorRows = accepted && allowStagedColor && !flags.framebufferOnly &&
        surfaceMode == kIOSurfaceMapDefaultCache && !IOSurfaceGetPlaneCount(surface) &&
        IOSurfaceGetBytesPerElement(surface) == 4 &&
        paddedColorLayout(fourCC(d.pixelFormat),d.width,d.height,IOSurfaceGetWidth(surface),
                          IOSurfaceGetHeight(surface),IOSurfaceGetBytesPerRow(surface),IOSurfaceGetAllocSize(surface));
    drawableRenderTarget = flags.drawable && flags.framebufferOnly && d.usage == MTLTextureUsageRenderTarget;
    wcTarget |= drawableRenderTarget;
    wcTarget |= flags.drawable && capabilities::drawableView(d.usage,d.pixelFormat);
#endif
    Video420 video;
    if (rgb10 && !tenBit) return refused("rgb10-carrier");
    if (rgb8 && (plane || planar8 || tenBit || fullChroma || !Video420::supports(surfaceFmt))) return refused("rgb8-carrier");
    if (combined)
        accepted = accepted && offscreen && !plane && !planar8 && !tenBit && Video420::supports(surfaceFmt) &&
            d.pixelFormat == (fullChroma ? video420::combined444Format : video420::combinedFormat) &&
            surfaceMatrix(surface,fullChroma) != video420::Matrix::None;
    if (rgb10) {
        video.rgb10View = true;
        accepted = accepted && !plane && (sampleOnly || publishEligible) &&
            !(d.usage & ~(MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget)) &&
            d.hazardTrackingMode != MTLHazardTrackingModeUntracked &&
            surfaceMode == kIOSurfaceMapDefaultCache && d.cpuCacheMode == MTLCPUCacheModeDefaultCache &&
            video.read(surface,plane);
    } else if (rgb8) {
        video.rgb8 = true;
        accepted = accepted && !plane && (sampleOnly || publishEligible) &&
            !(d.usage & ~(MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget)) &&
            d.hazardTrackingMode != MTLHazardTrackingModeUntracked &&
            surfaceMode == kIOSurfaceMapDefaultCache && d.cpuCacheMode == MTLCPUCacheModeDefaultCache &&
            video.read(surface,plane);
    } else if (Video420::supports(surfaceFmt)) {
        video.combined=combined;
        const auto pixel = Video420::planePixelFormat(surfaceFmt,plane);
        accepted = accepted && sampleOnly && d.usage == MTLTextureUsageShaderRead &&
            d.hazardTrackingMode != MTLHazardTrackingModeUntracked &&
            surfaceMode == kIOSurfaceMapDefaultCache && d.cpuCacheMode == MTLCPUCacheModeDefaultCache &&
            (combined || d.pixelFormat == pixel) &&
            video.read(surface,plane);
    } else if (plane) return refused("unexpected-plane");
    const uint32_t fmt = rgb10 ? surfaceFmt : rgb8 ? rgba : combined ? rgha :
        bgraUintView || fourCCMatches(d.pixelFormat, surfaceFmt) ? surfaceFmt : fourCC(d.pixelFormat);
    const bool allowExactHeight = !(d.usage & MTLTextureUsageShaderWrite) &&
        (d.usage & MTLTextureUsageRenderTarget) != 0 && fmt != la08;
    const bool partialTailSample = !video && fmt && sampleOnly && !plane && !publishEligible &&
        d.cpuCacheMode == MTLCPUCacheModeDefaultCache &&
        !IOSurfaceGetPlaneCount(surface) &&
        IOSurfaceGetBytesPerElement(surface) == formatPixelBytes(fmt) &&
        partialTailSampleEligible(fmt, 0, false, surfaceMode);
    const bool alignedLayout = !displayRotation && !video && fmt && (sampleOnly
        ? directLinearSampleLayoutOK(fmt, d.width, d.height,
            IOSurfaceGetWidth(surface), IOSurfaceGetHeight(surface),
            IOSurfaceGetBytesPerRow(surface), IOSurfaceGetAllocSize(surface), partialTailSample)
        : directRenderLayoutOK(fmt, d.width, d.height,
            IOSurfaceGetWidth(surface), IOSurfaceGetHeight(surface),
            IOSurfaceGetBytesPerRow(surface), IOSurfaceGetAllocSize(surface), allowExactHeight));
    if (srgbTarget && !alignedLayout) {
        // A pooled view can end inside a four-row GPU tile. Require the
        // carrier to cover the entire tile, but pass the real extent to
        // bind so it stages the write and preserves adjacent pool bytes.
        accepted = accepted && (d.height & 3) && !displayRotation &&
            directRenderLayoutOK(fmt, d.width, (d.height + 3) & ~size_t(3),
                IOSurfaceGetWidth(surface), IOSurfaceGetHeight(surface),
                IOSurfaceGetBytesPerRow(surface), IOSurfaceGetAllocSize(surface));
    }
    auto cache = d.cpuCacheMode;
    const bool rtAllowed = surfaceMode == kIOMapRealTimeCache &&
        (wcTarget || d.usage == MTLTextureUsageRenderTarget || capabilities::drawableView(d.usage, d.pixelFormat));
    if (cache == MTLCPUCacheModeDefaultCache && alignedLayout &&
        ((surfaceMode == kIOSurfaceMapWriteCombineCache && wcTarget) || rtAllowed))
        cache = MTLCPUCacheModeWriteCombined;
    const bool shaderUsage = (d.usage & (MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite)) != 0;
    const bool stageEligible = d.cpuCacheMode == MTLCPUCacheModeDefaultCache &&
        (displayRotation || (tenBitView && !alignedLayout && surfaceMode == kIOSurfaceMapDefaultCache) ||
         (d.pixelFormat == MTLPixelFormatBGR10A2Unorm ? false :
          (rgb10 || rgb8 || shaderUsage || drawableRenderTarget || (paddedColorRows && !alignedLayout) ||
           (allowStagedColor && !alignedLayout && surfaceMode == kIOSurfaceMapWriteCombineCache))));
    // A raw uint4 write view must not supply a BGRA8 sampling lease.
    const bool shareable = !bgraUintView &&
                           (stageEligible || (cache == MTLCPUCacheModeWriteCombined && (wcTarget || rtAllowed))) &&
                           d.hazardTrackingMode != MTLHazardTrackingModeUntracked;
    // Retain one lease, mapping and hazard owner for multiple CA views
    // of an already imported real-time render target (including framebufferOnly
    // -> non-framebufferOnly transitions on usage=RenderTarget|ShaderRead).
    // Avoid broadening staging, explicit WC, read-only, drawable or untracked access.
    const bool rvFormatOK = d.pixelFormat == MTLPixelFormatRGBA16Float ||
                            d.pixelFormat == MTLPixelFormatBGRA8Unorm ||
                            d.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB;
    const size_t rvElementBytes = d.pixelFormat == MTLPixelFormatRGBA16Float ? 8u : 4u;
    const bool renderView = renderViewEligible && shareable && alignedLayout && surfaceMode == kIOMapRealTimeCache &&
        d.cpuCacheMode == MTLCPUCacheModeDefaultCache && rvFormatOK &&
        d.usage == (MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget) &&
        !IOSurfaceGetPlaneCount(surface) && IOSurfaceGetBytesPerElement(surface) == rvElementBytes;
    xMetalBuffer *storage = nil;
    const char *issue = !basic ? "descriptor" : !accepted ? (Video420::supports(surfaceFmt) ? "video-plane" : "drawable") : "bind";
    // An exact-height RT surface may lack the last two GMEM rows. Keep
    // staging and its original hazard owner for repeated CA render views.
    const bool stagedRenderView = renderViewEligible && shareable && offscreen && !displayRotation &&
        !alignedLayout && surfaceMode == kIOMapRealTimeCache && d.cpuCacheMode == MTLCPUCacheModeDefaultCache &&
        d.pixelFormat == MTLPixelFormatBGRA8Unorm && surfaceFmt == bgra && (d.height & 3) &&
        d.width == IOSurfaceGetWidth(surface) && d.height == IOSurfaceGetHeight(surface) &&
        !(IOSurfaceGetBytesPerRow(surface) & 63) && !(IOSurfaceGetAllocSize(surface) % page) &&
        !IOSurfaceGetPlaneCount(surface) && IOSurfaceGetBytesPerElement(surface) == 4;
    const bool reuse = renderView || stagedRenderView || (shareable && sampleOnly);
    // bindClaim releases the session mutex before the first texture can
    // publish its weak backing. Serialize eligible imports through that
    // publication so a simultaneous reader never observes a partial lease.
    static std::mutex importLocks[64];
    std::unique_lock<std::mutex> importGuard;
    const bool videoRead = video && sampleOnly && !video.rgb8 && !video.rgb10();
    if (accepted && offscreen && shareable && stageEligible && !displayRotation &&
        ((!video && !plane) || videoRead) && surfaceMode == kIOSurfaceMapDefaultCache) {
        const auto index = IOSurfaceGetID(surface) % std::size(importLocks);
        importGuard = std::unique_lock<std::mutex>(importLocks[index]);
    }
    // CoreVideo may expose the active picture (e.g. 1280/640 rows) on
    // a taller y420 carrier (1282/641). Own the complete validated plane
    // once, keeping the descriptor height as the view and sampling bound.
    // Only independent, read-only R8 planes enter this path.
    const size_t backingHeight = planar8 && accepted ? IOSurfaceGetHeightOfPlane(surface, plane) : d.height;
    if (planar8 && (!d.height || d.height > backingHeight)) {
        issue = "planar-height";
        accepted = false;
    }
    const auto status = accepted ? SurfaceImport::bind(*session, surface, d.width, backingHeight, fmt,
        cache, buffer, pitch, granted, stageEligible, reuse ? &storage : nullptr,
        packedEligible,&issue,renderView,allowStagedColor && (!alignedLayout || partialTailSample),publishEligible,
        sampleOnly,allowExactHeight,paddedColorRows,video,displayRotation,stagedRenderView,bgraUintView) : kIOReturnUnsupported;
    if (status) reportSurfaceIssue(issue,status,surface,d,plane,slice);
#if defined(XMETAL_DRIVER_BUNDLE)
    enum { Direct, WriteCombined, Uncached, Staged, AlignedSource, Alias, RenderAlias, Rotated, StagedRenderAlias, PathCount };
    static constexpr const char *names[]{"direct","wc","uncached","staged","aligned-source","alias","render-alias","rotated",
                                         "staged-render-alias"};
    static dispatch_once_t observed[PathCount][2];
    const auto aliasPath = stagedRenderView ? StagedRenderAlias : renderView ? RenderAlias : Alias;
    const auto path = flags.rotation ? Rotated : storage && !status ? aliasPath :
        !SurfaceImport::staged(buffer.get()) ?
            (surfaceMode == kIOSurfaceMapWriteCombineCache ? WriteCombined :
             surfaceMode == kIOMapRealTimeCache ? Uncached : Direct) :
        IOSurfaceGetAllocSize(surface) % page ? Staged : AlignedSource;
    dispatch_once(&observed[path][status != 0], ^{
        os_log(OS_LOG_DEFAULT, "xMetal IOSurface %{public}zux%{public}zu pitch=%{public}zu alloc=%{public}zu "
            "format=%{public}x usage=%{public}lu storage=%{public}lu cache=%{public}lu "
            "surfaceCache=%{public}x drawable=%{public}d framebufferOnly=%{public}d descriptor=%{public}d bind=%{public}x "
            "basic=%{public}d layout=%{public}d pixel=%{public}lu options=%{public}lx rotation=%{public}lu "
            "forceIndex=%{public}d protection=%{public}lu binding=%{public}s",
            IOSurfaceGetWidth(surface), IOSurfaceGetHeight(surface),
            IOSurfaceGetBytesPerRow(surface), IOSurfaceGetAllocSize(surface), IOSurfaceGetPixelFormat(surface),
            (unsigned long)d.usage, (unsigned long)d.storageMode, (unsigned long)d.cpuCacheMode,
            surfaceMode, flags.drawable, flags.framebufferOnly, accepted, unsigned(status), basic, layout,
            (unsigned long)d.pixelFormat, (unsigned long)d.resourceOptions, (unsigned long)flags.rotation,
            flags.forceIndex, (unsigned long)flags.protection,
            status ? "rejected" : names[path]);
        if (!basic) {
            const auto sw = d.swizzle;
            os_log_error(OS_LOG_DEFAULT, "xMetal texture type=%{public}lu depth=%{public}lu array=%{public}lu "
                "samples=%{public}lu levels=%{public}lu compression=%{public}lu sparse=%{public}lu "
                "swizzle=%{public}u,%{public}u,%{public}u,%{public}u",
                (unsigned long)d.textureType, (unsigned long)d.depth, (unsigned long)d.arrayLength,
                (unsigned long)d.sampleCount, (unsigned long)d.mipmapLevelCount, (unsigned long)d.compressionType,
                (unsigned long)d.placementSparsePageSize, unsigned(sw.red), unsigned(sw.green),
                unsigned(sw.blue), unsigned(sw.alpha));
        }
    });
#endif
    if (status) {
        if (planar8) notePlanar(PlanarOp::Refused, unsigned(plane));
        return nil;
    }
    const bool reopened = planar8 && storage;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    if (buffer && shareable && flags.drawable && !flags.framebufferOnly && !flags.rotation &&
        d.cpuCacheMode == MTLCPUCacheModeDefaultCache && surfaceMode == kIOMapRealTimeCache &&
        d.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB && fmt == bgra &&
        d.usage == (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead))
        SurfaceImport::poolDrawable(*buffer);
#endif
    if (d.hazardTrackingMode == MTLHazardTrackingModeUntracked)
        granted |= MTLResourceHazardTrackingModeUntracked;
    if (!storage) storage = [[xMetalBuffer alloc] initWithDevice:self buffer:std::move(buffer) options:granted];
    if (!storage) return refused("storage", kIOReturnNoMemory);
    if (storage.device != self) return refused("storage-device", kIOReturnBadArgument);
    auto texture = [[xMetalTexture alloc] initWithStorage:storage descriptor:d bytesPerRow:pitch iosurface:YES];
    if (!texture) return refused("texture", kIOReturnNoMemory);
    if (texture) {
        if (planar8) {
            xmetal::videotrace::note(xmetal::videotrace::Imported);
#if __has_include("System/LibraryTrace.hpp")
            xmetal::libtrace::atImport();
#endif
            if (reopened) notePlanar(PlanarOp::Reopened, unsigned(plane));
            if (backingHeight > d.height) notePlanar(PlanarOp::Cropped, unsigned(plane));
        }
        const bool aliasable = !displayRotation && shareable && (!texture.isFramebufferOnly || texture.displayShaderRead);
        if (aliasable || !SurfaceImport::staged(storage.backing))
            SurfaceImport::publishSample(storage, aliasable);
#if defined(XMETAL_DRIVER_BUNDLE)
        if (video) {
            static dispatch_once_t imported[7][5];
            const unsigned kind = fullChroma ? (surfaceFmt == Video420::video444 ? 6 : 5) :
                planar8 ? 2 : tenBit ? (surfaceFmt == Video420::video10 ? 4 : 3) : surfaceFmt == Video420::video;
            dispatch_once(&imported[kind][rgb10 ? 4 : rgb8 ? 3 : combined ? 2 : plane], ^{
                os_log(OS_LOG_DEFAULT, "xMetal video ready format=%{public}x plane=%{public}zu combined=%{public}d "
                       "size=%{public}zux%{public}zu row=%{public}zu gpuRow=%{public}zu",
                       surfaceFmt,size_t(plane),int(combined || rgb8 || rgb10),size_t(d.width),size_t(d.height),video.row[plane],pitch);
            });
        }
        // Positive evidence only after both staging and texture creation.
        if ((path == Staged || path == AlignedSource) &&
            (((fmt == bgra || fmt == rgba || fmt == rgha) && surfaceMode == kIOSurfaceMapWriteCombineCache) ||
             (fmt == l10r && surfaceMode == kIOSurfaceMapDefaultCache))) {
            static dispatch_once_t stagedReady[2];
            dispatch_once(&stagedReady[fmt == l10r], ^{
                os_log(OS_LOG_DEFAULT, "xMetal IOSurface staged ready size=%{public}lux%{public}lu "
                       "format=%{public}x surfaceCache=%{public}x usage=%{public}lu",
                       (unsigned long)d.width, (unsigned long)d.height, fmt, surfaceMode, (unsigned long)d.usage);
            });
        }
#endif
    }
    return texture;
}
@end

@implementation xMetalTexture (UbwcPreparation)
- (xMetalBuffer *)prepareUbwcCompanion
{
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    auto logMiss = [&](const char *reason, uint32_t sFmt = 0) {
#if defined(XMETAL_DRIVER_BUNDLE)
        if (self.width != 1272 || self.height != 2772) return;
        static std::atomic<uint64_t> seen[16]{};
        uint64_t h = 14695981039346656037ull;
        for (const char *c = reason; *c; ++c) h = (h ^ uint8_t(*c)) * 1099511628211ull;
        const uint64_t key = h ? h : 1ull;
        for (auto &slot : seen) {
            uint64_t old = slot.load(std::memory_order_relaxed);
            if (old == key) return;
            if (!old && slot.compare_exchange_strong(old, key, std::memory_order_relaxed)) {
                os_log(OS_LOG_DEFAULT,
                       "xMetal UBWC miss reason=%{public}s fmt=%{public}lu sfmt=%{public}x "
                       "pitch=%{public}lu usage=%{public}lu ubwcDraw=%{public}d fbOnly=%{public}d eligible=%{public}d",
                       reason, (unsigned long)self.pixelFormat, sFmt,
                       (unsigned long)self.bytesPerRow, (unsigned long)self.usage,
                       self.ubwcDrawable, self.isFramebufferOnly, self.ubwcStorage.ubwcEligible);
                return;
            }
        }
#else
        (void)reason; (void)sFmt;
#endif
    };
    if (!self.isIOSurfaceBacked) { logMiss("not-iosurface"); return nil; }
    if (!self.ubwcDrawable) { logMiss("not-ubwc-drawable"); return nil; }
    if (self.parentTexture || self.mipRoot) { logMiss("parent-or-mip"); return nil; }
    if (self.textureType != MTLTextureType2D || self.sampleCount != 1) { logMiss("not-2d-or-msaa"); return nil; }
    if (self.width != 1272 || self.height != 2772) return nil;
    if (self.pixelFormat != MTLPixelFormatBGRA8Unorm && self.pixelFormat != MTLPixelFormatBGRA8Unorm_sRGB) {
        logMiss("pixel-format");
        return nil;
    }
    if (!dpuUbwcEnabled()) { logMiss("ubwc-disabled"); return nil; }
    auto surface = self.iosurface;
    if (!surface) { logMiss("no-surface"); return nil; }
    const uint32_t sFmt = IOSurfaceGetPixelFormat(surface);
    if (sFmt != bgra || IOSurfaceGetPlaneCount(surface)) { logMiss("surface-format", sFmt); return nil; }
    if (IOSurfaceGetWidth(surface) != self.width || IOSurfaceGetHeight(surface) != self.height) {
        logMiss("surface-size", sFmt);
        return nil;
    }
    if (IOSurfaceGetBytesPerRow(surface) != self.bytesPerRow || self.bytesPerRow != 5120) {
        logMiss("surface-pitch", sFmt);
        return nil;
    }
    if (SurfaceImport::staged(self.backing)) { logMiss("staged", sFmt); return nil; }
    @synchronized (self.ubwcStorage ?: self) {
        if (auto companion = self.ubwcCompanion) return companion;
        auto *session = self.device.session;
        std::unique_ptr<Buffer> buffer;
        if (!session) { logMiss("no-session", sFmt); return nil; }
        const IOReturn bindErr = SurfaceImport::bindUbwcCompanion(*session, *self.backing, self.pixelFormat,
                                                                  1272, 2772, buffer);
        if (bindErr) {
            logMiss(bindErr == kIOReturnNotFound ? "dpuq-notfound" : "bind-failed", sFmt);
            return nil;
        }
        auto companion = [[xMetalBuffer alloc] initWithDevice:self.device buffer:std::move(buffer)
            options:MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined];
        if (companion) [self attachUbwcCompanion:companion];
        return companion;
    }
#else
    return nil;
#endif
}
@end

@implementation xMetalTexture (IOSurfaceStorage)
- (IOSurfaceRef)iosurface
{
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    return SurfaceImport::borrowed([self anchorBacking]);
#else
    return SurfaceImport::borrowed(self.backing);
#endif
}
- (NSUInteger)iosurfacePlane
{
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    return SurfaceImport::plane([self anchorBacking]);
#else
    return SurfaceImport::plane(self.backing);
#endif
}
@end

#include "System/SharedTexture.inc"

namespace {
void checkCPUCopy(xMetalTexture *t, MTLRegion region, size_t level, size_t slice,
                  const void *source, void *destination, size_t row, size_t image)
{
    TextureAccess::Transfer info;
    const auto result = TextureAccess::copy(t, region, level, slice, source, destination, row, image, info);
    if (!result) return;
    // Reporting and exception delivery must happen outside the session and
    // registry locks. Only include the shape, never addresses or pixel data.
    const bool invalid = result == kIOReturnBadArgument || result == kIOReturnUnsupported;
#if defined(XMETAL_DRIVER_BUNDLE)
    static std::atomic<uint32_t> refusals{0};
    const uint32_t count = refusals.fetch_add(1, std::memory_order_relaxed) + 1;
    if (count <= 12 || !(count & (count - 1))) {
        os_log_error(OS_LOG_DEFAULT, "xMetal CPU texture rejected reason=%{public}s status=%{public}x "
            "n=%{public}u upload=%{public}d fmt=%{public}lu type=%{public}lu size=%{public}lux%{public}lu "
            "levels=%{public}lu level=%{public}zu slice=%{public}zu origin=%{public}lu,%{public}lu "
            "region=%{public}lux%{public}lu row=%{public}zu min=%{public}zu image=%{public}zu "
            "pitch=%{public}zu usage=%{public}lx options=%{public}lx",
            info.reason, unsigned(result), count, source != nullptr, (unsigned long)t.pixelFormat,
            (unsigned long)t.textureType, (unsigned long)t.width, (unsigned long)t.height,
            (unsigned long)t.mipmapLevelCount, level, slice, (unsigned long)region.origin.x,
            (unsigned long)region.origin.y, (unsigned long)region.size.width, (unsigned long)region.size.height,
            row, info.minimum, image, info.pitch, (unsigned long)t.usage, (unsigned long)t.resourceOptions);
    }
#endif
    [NSException raise:invalid ? NSInvalidArgumentException : NSInternalInconsistencyException
                format:@"xMetal shared texture access failed (0x%08x), %s", unsigned(result), info.reason];
}
}

@implementation xMetalTexture (SharedAccess)
- (void)getBytes:(void *)bytes bytesPerRow:(NSUInteger)row fromRegion:(MTLRegion)region
     mipmapLevel:(NSUInteger)level
{
    [self getBytes:bytes bytesPerRow:row bytesPerImage:0 fromRegion:region mipmapLevel:level slice:0];
}
- (void)getBytes:(void *)bytes bytesPerRow:(NSUInteger)row bytesPerImage:(NSUInteger)image
      fromRegion:(MTLRegion)region mipmapLevel:(NSUInteger)level slice:(NSUInteger)slice
{
    checkCPUCopy(self, region, level, slice, nullptr, bytes, row, image);
}
- (void)replaceRegion:(MTLRegion)region mipmapLevel:(NSUInteger)level
            withBytes:(const void *)bytes bytesPerRow:(NSUInteger)row
{
    [self replaceRegion:region mipmapLevel:level slice:0 withBytes:bytes bytesPerRow:row bytesPerImage:0];
}
- (void)replaceRegion:(MTLRegion)region mipmapLevel:(NSUInteger)level slice:(NSUInteger)slice
            withBytes:(const void *)bytes bytesPerRow:(NSUInteger)row bytesPerImage:(NSUInteger)image
{
    checkCPUCopy(self, region, level, slice, bytes, nullptr, row, image);
}
@end

#include "xMetalHeap.inc"
