// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "xMetalScanout.hpp"
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
#import "xMetalRender.h"
#include "NativeSession.hpp"
#include "NativeCompute.hpp"
#include "xMetalAir.hpp"
#import "RecordedWork.hpp"

@interface xMetalDevice (ScanoutSession)
- (xmetal::driver::Session *)session;
@end
#endif
#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#include <IOKit/IOKitLib.h>
#include <TargetConditionals.h>
#include <mach/mach_time.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <os/log.h>
#include <pthread.h>
#include <sys/sysctl.h>
#include <unistd.h>
#if defined(XMETAL_DRIVER_BUNDLE) && TARGET_OS_IOS
#include <dlfcn.h>
#include <libkern/OSCacheControl.h>
#include <mach/vm_map.h>
#if __has_include(<ptrauth.h>)
#include <ptrauth.h>
#endif
#endif
#include <algorithm>
#include <atomic>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>

#if __has_include("../GopFramebuffer/NativeGOPWire.h")
#include "../GopFramebuffer/NativeGOPWire.h"
#else
enum { NGP_BGRX8888 = 1, NGP_RGBA16F_LINEAR = 2, NGP_RGBA16F_ENCODED = 3, NGP_VERSION = 1 };
struct NGPMode { uint32_t version, format; uint64_t width, height, stride, bytes; };
enum { NGP_METHOD_MODE = 0, NGP_METHOD_PRESENT = 1, NGP_METHOD_WAIT_SWAP = 2, NGP_METHOD_COMPLETE_SWAP = 3 };
struct NGPWait { uint64_t timeout_ms; };
struct NGPSwap { uint64_t sequence, address, bytes, stride; uint32_t width, height, format, reserved; };
struct NGPComplete { uint64_t sequence; uint32_t status, reserved; };
static_assert(sizeof(NGPMode) == 40 && sizeof(NGPWait) == 8 && sizeof(NGPSwap) == 48 && sizeof(NGPComplete) == 16,
              "GOP hand-off ABI");
#endif

#include "../GopFramebuffer/NativeHalfCodes.h"

#if __has_include("xMetalScanoutLib.inc")
#include "xMetalScanoutLib.inc"
#endif

namespace xmetal {
namespace scanout {

const void *embeddedMetallib(size_t *length)
{
#if __has_include("xMetalScanoutLib.inc")
    if (length) *length = sizeof(kXMetalScanoutMetallib);
    return kXMetalScanoutMetallib;
#else
    if (length) *length = 0;
    return nullptr;
#endif
}

bool bootArgPresent(const char *args, const char *key)
{
    if (!args || !key || !key[0]) return false;
    const size_t len = std::strlen(key);
    for (const char *at = args; (at = std::strstr(at, key)) != nullptr; at += len) {
        const bool leftOk = (at == args || at[-1] == ' ' || at[-1] == '\t');
        const char next = at[len];
        const bool rightOk = (next == '\0' || next == ' ' || next == '\t');
        if (leftOk && rightOk) return true;
    }
    return false;
}

const char *configureClientImages(const char *process, CAImageOptions options)
{
    if (!process || std::strcmp(process, "SpringBoard") != 0) return "unrelated";
    if (!options.name || !options.get || !options.set) return "unavailable";
    // CA::Render::copy_image asks the image provider for a compressed surface
    // independently of framebuffer compression. Let ImageIO choose its normal
    // output before decoding. Apple lossless planes cannot be imported as 420f.
    for (int i = 0; i < 1024; ++i) {
        const char *name = options.name(i);
        if (!name || std::strcmp(name, "CA_DISABLE_COMPRESSED_CG_IMAGES") != 0) continue;
        if (options.get(i)) return "already-disabled";
        options.set(i, true);
        return options.get(i) ? "disabled" : "rejected";
    }
    return "unknown-option";
}

#if TARGET_OS_IOS || !defined(XMETAL_DRIVER_BUNDLE)
namespace {
id redirectDefaultATX(id self, SEL)
{
    return ((id (*)(id, SEL))objc_msgSend)(self, @selector(png));
}

id redirectATXWithBlockSize(id self, SEL, NSUInteger, BOOL)
{
    return ((id (*)(id, SEL))objc_msgSend)(self, @selector(png));
}

std::mutex gPosterMutex;
bool gPosterRedirected = false;
} // namespace

bool redirectPosterATXFormat()
{
    std::lock_guard<std::mutex> guard(gPosterMutex);
    if (gPosterRedirected) return true;
    Class cls = objc_getClass("PUIImageOnDiskFormat");
    if (!cls) return false;
    if (!class_getClassMethod(cls, @selector(png))) return false;
    Method defMethod = class_getClassMethod(cls, @selector(defaultATX));
    Method blkMethod = class_getClassMethod(cls, @selector(atxWithBlockSize:twiddling:));
    if (!defMethod && !blkMethod) return false;
    if (defMethod) method_setImplementation(defMethod, reinterpret_cast<IMP>(redirectDefaultATX));
    if (blkMethod) method_setImplementation(blkMethod, reinterpret_cast<IMP>(redirectATXWithBlockSize));
    gPosterRedirected = true;
    os_log(OS_LOG_DEFAULT, "xMetal poster: redirected PUIImageOnDiskFormat ATX -> PNG");
    return true;
}
#else
bool redirectPosterATXFormat() { return false; }
#endif

bool planImport(ImportSpan &r, const void *base, uint32_t width, uint32_t height,
                size_t stride, size_t pixel, size_t authorized, size_t mapped, size_t vmPage)
{
    r = {};
    r.authorized = authorized;
    r.mapped = mapped;
    constexpr size_t page = 4096; // NativeAdrenoAbiBoImport, independent of the task VM.
    const auto addr = reinterpret_cast<uintptr_t>(base);
    if (!addr || addr % page || vmPage < page || (vmPage & (vmPage - 1)) ||
        !width || !height || width > 16384 || height > 16384 || (pixel != 4 && pixel != 8) ||
        stride % 4 || stride < width * pixel || stride > (SIZE_MAX - (page - 1)) / height ||
        authorized > UINTPTR_MAX - addr || mapped > UINTPTR_MAX - addr) return false;
    r.logical = stride * height;
    r.visible = r.logical - stride + width * pixel;
    r.imported = (r.logical + page - 1) & ~(page - 1);
    return r.imported <= authorized && r.imported <= mapped;
}

void WaitParts::split(uint64_t committing, uint64_t waiting, uint64_t finished,
                      const std::array<uint64_t,count-1> &marks, uint64_t reacquired,
                      const std::array<uint64_t,cleanupCount-1> &cleanup) noexcept
{
    *this = {};
    if (!committing || committing > waiting || waiting > finished ||
        (finished-waiting)/1000 > UINT32_MAX || marks.front() < committing ||
        marks.back() > finished || !std::is_sorted(marks.begin(),marks.end())) return;
    // Round cumulative boundaries, so the eight durations sum to the
    // original integer wait_us even for a sub-microsecond first phase.
    uint32_t prior = 0;
    for (unsigned i=0; i<count; ++i) {
        const auto end = i < marks.size() ? std::max(waiting,marks[i]) : finished;
        const auto boundary = uint32_t((end-waiting)/1000);
        us[i] = boundary-prior;
        prior = boundary;
    }
    valid = true;
    if (marks[5] <= reacquired && reacquired <= marks[6]) {
        const auto begin = (std::max(waiting,marks[5])-waiting)/1000;
        const auto end = (std::max(waiting,reacquired)-waiting)/1000;
        relockUs = uint32_t(end-begin);
        retirementValid = true;
        if (cleanup.front() < reacquired || cleanup.back() > marks[6] ||
            !std::is_sorted(cleanup.begin(),cleanup.end())) return;
        uint32_t previous = uint32_t(end);
        for (unsigned i=0; i<cleanupCount; ++i) {
            const auto time = i < cleanup.size() ? cleanup[i] : marks[6];
            const auto boundary = uint32_t((std::max(waiting,time)-waiting)/1000);
            cleanupUs[i] = boundary-previous;
            previous = boundary;
        }
        cleanupValid = true;
    }
}

bool TimingWindow::record(const Diagnostics &d, uint64_t elapsedNs, Report &out) noexcept
{
    if (d.status || d.quarantined || !d.path || d.commitNs > elapsedNs ||
        d.waitNs > elapsedNs - d.commitNs || elapsedNs / 1000 > UINT32_MAX) return false;
    if (!used) path = d.path;
    else if (std::strcmp(path,d.path)) path = "mixed";
    frames[used++] = {uint32_t(elapsedNs/1000), uint32_t(d.commitNs/1000), uint32_t(d.waitNs/1000)};
    if (d.parts.valid) {
        uint64_t sum = 0;
        for (auto us:d.parts.us) sum += us;
        if (sum == d.waitNs/1000) {
            for (unsigned i=0; i<WaitParts::count; ++i) phases[i][measured] = d.parts.us[i];
            ++measured;
            if (d.parts.retirementValid && d.parts.relockUs <= d.parts.us[6]) {
                relock[retirementMeasured] = d.parts.relockUs;
                cleanup[retirementMeasured] = d.parts.us[6] - d.parts.relockUs;
                if (d.parts.cleanupValid) {
                    uint64_t total = 0;
                    for (auto us:d.parts.cleanupUs) total += us;
                    if (total == cleanup[retirementMeasured]) {
                        for (unsigned i=0; i<WaitParts::cleanupCount; ++i)
                            detail[i][cleanupMeasured] = d.parts.cleanupUs[i];
                        ++cleanupMeasured;
                    }
                }
                ++retirementMeasured;
            }
        }
    }
    if (used != samples) return false;

    // Nearest-rank quantiles. Sort only after the successful COMPLETE,
    // with fixed storage and no per-frame log or dynamic allocation.
    auto summarize = [&](auto value) -> Stage {
        uint64_t total = 0;
        for (auto &frame : frames) total += value(frame);
        std::sort(frames,frames+samples,[&](auto a,auto b) { return value(a)<value(b); });
        auto p = [&](unsigned n) { return value(frames[(samples*n+99)/100-1]); };
        return {uint32_t(total/samples),p(50),p(90),p(95),p(99),p(100)};
    };
    out = {path, summarize([](Frame f) { return f.client; }),
           summarize([](Frame f) { return f.commit; }),
           summarize([](Frame f) { return f.wait; }),
           summarize([](Frame f) { return f.client - f.commit - f.wait; })};
    out.measured = measured;
    auto summarizePhase = [](uint32_t (&a)[samples]) -> Report::Pair {
        uint64_t sum = 0;
        for (auto us:a) sum += us;
        std::sort(a,a+samples);
        return {uint32_t(sum/samples),a[(samples*95+99)/100-1]};
    };
    if (measured == samples)
        for (unsigned i=0; i<WaitParts::count; ++i) out.parts[i] = summarizePhase(phases[i]);
    out.retirementMeasured = retirementMeasured;
    if (retirementMeasured == samples) {
        out.relock = summarizePhase(relock);
        out.cleanup = summarizePhase(cleanup);
    }
    out.cleanupMeasured = cleanupMeasured;
    if (cleanupMeasured == samples)
        for (unsigned i=0; i<WaitParts::cleanupCount; ++i) out.detail[i] = summarizePhase(detail[i]);
    cleanupMeasured = retirementMeasured = measured = used = 0;
    return true;
}

struct Presenter::Impl {
    static constexpr unsigned kSources = 4;

    struct SourceSlot {
        uint32_t mapping = 0;
        const void *base = nullptr;
        size_t bytes = 0;
        uint64_t used = 0;
        id<MTLBuffer> buffer = nil;
        id<MTLTexture> texture = nil;
        MTLPixelFormat texFormat = MTLPixelFormatInvalid;
        uint32_t texWidth = 0;
        uint32_t texHeight = 0;
        size_t texStride = 0;
        ImportSpan span{};
    };

    id<MTLDevice> device_ = nil;
    ScanoutSurface scanout_{};
    id<MTLCommandQueue> queue_ = nil;
    id<MTLBuffer> target_ = nil;
    id<MTLFence> fence_ = nil;
    id<MTLLibrary> library_ = nil;
    id<MTLComputePipelineState> encodedPipeline_ = nil;
    id<MTLComputePipelineState> opaquePipeline_ = nil;
    id<MTLComputePipelineState> opaqueVec4Pipeline_ = nil;
    id<MTLComputePipelineState> opaqueStridedPipeline_ = nil;
    bool triedOpaqueStrided_ = false;
    struct StridedKey {
        uint32_t rowElems = 0, srcStrideElems = 0, dstStrideElems = 0, rows = 0, elemBytes = 0;
        bool operator==(const StridedKey &o) const {
            return rowElems == o.rowElems && srcStrideElems == o.srcStrideElems &&
                   dstStrideElems == o.dstStrideElems && rows == o.rows && elemBytes == o.elemBytes;
        }
    };
    StridedKey stridedKey_{};
    id<MTLComputePipelineState> stridedDirectPipeline_ = nil;
    id<MTLRenderPipelineState> convertRenderPipeline_ = nil;
    id<MTLRenderPipelineState> opaqueRenderPipeline_ = nil;
    id<MTLTexture> stagingTex_ = nil;
    id<MTLBuffer> packedBGRA_ = nil;
    id<MTLBuffer> tables_[2] = {nil, nil};
    SourceSlot sources_[kSources]{};
    uint64_t uses_ = 0;
    bool initializedPipelines_ = false;

    Diagnostics diag_{};
    uint64_t lastSequence_ = 0;

    PresentResult fail(PresentResult result, const char *stage, IOReturn status)
    {
        if (!diag_.status) {
            diag_.stage = stage;
            diag_.status = status;
        }
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        if (session_ && session_->scanoutFailure()) diag_.quarantined = true;
#endif
        return result;
    }

    bool importBuffer(void *base, ImportSpan &span, bool target, id<MTLBuffer> __strong &out,
                      bool *borrowed = nullptr)
    {
        if (borrowed) *borrowed = false;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        const char *stage = nullptr;
        bool aliased = false;
        const auto kr = importGOP(device_, base, span, target, out, aliased, stage);
        if (!kr) {
            if (borrowed) *borrowed = aliased;
            return true;
        }
        fail(PresentResult::NoResource, stage, kr);
#else
        (void)target;
        // Standalone Apple reference runs on VM-page allocations.
        const auto page = static_cast<size_t>(getpagesize());
        if (!(reinterpret_cast<uintptr_t>(base) % page) && !(span.authorized % page) &&
            span.authorized <= span.mapped)
            out = [device_ newBufferWithBytesNoCopy:base length:span.authorized
                                           options:MTLResourceStorageModeShared deallocator:nil];
        if (out) return true;
        fail(PresentResult::NoResource, "reference-import", kIOReturnNoResources);
#endif
        return false;
    }

#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    driver::Session *session_ = nullptr; // device_ keeps the session alive
#endif
    Impl(id<MTLDevice> device, const ScanoutSurface &scanout) : device_(device), scanout_(scanout)
    {
        diag_.generation = scanout.generation;
        const size_t mapped = !scanout.generation && !scanout.mappedBytes ? scanout.bytes : scanout.mappedBytes;
        if (!device_ || !planImport(diag_.target, scanout.base, scanout.width, scanout.height,
                                    scanout.stride, 4, scanout.bytes, mapped, getpagesize())) {
            fail(PresentResult::BadScanout, "target-range", kIOReturnBadArgument);
            return;
        }
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        if (object_getClass(device_) != xMetalDevice.class || !(session_ = [(xMetalDevice *)device_ session])) {
            fail(PresentResult::BadScanout, "device", kIOReturnNotOpen);
            return;
        }
#endif
        queue_ = [device_ newCommandQueue];
        if (!queue_) {
            fail(PresentResult::NoResource, "queue", kIOReturnNoResources);
            return;
        }
        if (!importBuffer(scanout.base, diag_.target, true, target_)) return;
        if ([device_ respondsToSelector:@selector(newFence)]) fence_ = [device_ newFence];
        initPipelines();
    }

    ~Impl()
    {
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        if (session_) session_->trimScanoutPages();
#endif
    }

    bool ready() const { return target_ && queue_ && !diag_.quarantined; }

    PresentResult finish(id<MTLCommandBuffer> cb)
    {
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        if (object_getClass(cb) != xMetalCommandBuffer.class)
            return fail(PresentResult::GpuFailed, "command", kIOReturnBadArgument);
        const auto token = (__bridge const void *)cb;
        if (auto error = session_->beginScanout(token))
            return fail(PresentResult::GpuFailed, "begin", error);
#endif
        const auto committing = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        [cb commit];
        const auto waiting = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        [cb waitUntilCompleted];
        const auto finished = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        diag_.commitNs += waiting - committing;
        diag_.waitNs += finished - waiting;
        const char *stage = "completion";
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        const auto receipt = session_->endScanout(token);
        const bool single = !diag_.fence && !receipt.multiple;
        diag_.fence = receipt.fence;
        diag_.descriptors = receipt.descriptors;
        diag_.quarantined = receipt.failure || (receipt.fence && !receipt.retired);
        stage = receipt.stage;
#endif
        if (cb.status != MTLCommandBufferStatusCompleted || cb.error) {
            NSError *cause = cb.error.userInfo[NSUnderlyingErrorKey];
            IOReturn error = kIOReturnError;
            if ([cb.error.domain isEqualToString:MTLCommandBufferErrorDomain] &&
                [cause isKindOfClass:NSError.class] && [cause.domain isEqualToString:NSMachErrorDomain] &&
                cause.code && cause.code >= INT32_MIN && cause.code <= NSInteger(UINT32_MAX))
                error = static_cast<IOReturn>(cause.code);
            return fail(PresentResult::GpuFailed, stage, error);
        }
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        if (receipt.failure || !receipt.retired || !receipt.fence ||
            receipt.fence != [(xMetalCommandBuffer *)cb submittedFence]) {
            diag_.quarantined = true;
            return fail(PresentResult::GpuFailed, "receipt",
                        receipt.failure ? receipt.failure : kIOReturnBadMessageID);
        }
        // Multiple command buffers or multiple physical receipts have no
        // single timeline. Keep their original totals, mark the split absent.
        diag_.parts = {};
        if (single) diag_.parts.split(committing,waiting,finished,
            {receipt.enteredNs,receipt.lockedNs,receipt.submitNs,receipt.acceptedNs,
             receipt.waitNs,receipt.returnedNs,receipt.retiredNs}, receipt.reacquiredNs, receipt.cleanupNs);
#endif
        return PresentResult::Ok;
    }

    void initPipelines()
    {
        if (initializedPipelines_) return;
        initializedPipelines_ = true;

        size_t libBytes = 0;
        const void *libPtr = embeddedMetallib(&libBytes);
        if (!libPtr || !libBytes) return;
        if (![device_ respondsToSelector:@selector(newLibraryWithData:error:)]) return;

        dispatch_data_t data = dispatch_data_create(libPtr, libBytes, nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        NSError *error = nil;
        library_ = [device_ newLibraryWithData:data error:&error];
        if (!library_) return;

        if ([device_ respondsToSelector:@selector(newComputePipelineStateWithFunction:error:)]) {
            if (id<MTLFunction> fn = [library_ newFunctionWithName:@"scanout_encoded"]) {
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
                encodedPipeline_ = encodedPipeline(fn);
#else
                error = nil;
                encodedPipeline_ = [device_ newComputePipelineStateWithFunction:fn error:&error];
#endif
            }
            if (id<MTLFunction> fn = [library_ newFunctionWithName:@"scanout_opaque_vec4"]) {
                error = nil;
                opaqueVec4Pipeline_ = [device_ newComputePipelineStateWithFunction:fn error:&error];
            }
            if (id<MTLFunction> fn = [library_ newFunctionWithName:@"scanout_opaque"]) {
                error = nil;
                opaquePipeline_ = [device_ newComputePipelineStateWithFunction:fn error:&error];
            }
        }

        if ([device_ respondsToSelector:@selector(newRenderPipelineStateWithDescriptor:error:)]) {
            id<MTLFunction> vs = [library_ newFunctionWithName:@"scanout_vs"];
            id<MTLFunction> convertFs = [library_ newFunctionWithName:@"scanout_convert_fs"];
            id<MTLFunction> opaqueFs = [library_ newFunctionWithName:@"scanout_opaque_fs"];
            auto makeRenderPipeline = [&](id<MTLFunction> fs) -> id<MTLRenderPipelineState> {
                if (!vs || !fs) return nil;
                MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
                pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
                NSError *rpErr = nil;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
                // Use the same driver-local descriptor path in the bundle
                // and the host PM4 tests. Apple reference runs use SDK slots.
                if (object_getClass(device_) == xMetalDevice.class) {
                    return (id<MTLRenderPipelineState>)[(xMetalDevice *)device_
                        newRenderPipelineStateWithDescriptor:pd
                                              vertexFunction:(xMetalFunction *)vs
                                            fragmentFunction:(xMetalFunction *)fs
                                                       error:&rpErr];
                }
#endif
                pd.vertexFunction = vs;
                pd.fragmentFunction = fs;
                return [device_ newRenderPipelineStateWithDescriptor:pd error:&rpErr];
            };
            convertRenderPipeline_ = makeRenderPipeline(convertFs);
            opaqueRenderPipeline_ = makeRenderPipeline(opaqueFs);
        }
    }

    id<MTLTexture> ensureStagingTexture()
    {
        if (stagingTex_) return stagingTex_;
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                      width:scanout_.width
                                                                                     height:scanout_.height
                                                                                  mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageRenderTarget;
        stagingTex_ = [device_ newTextureWithDescriptor:td];
        return stagingTex_;
    }

    id<MTLBuffer> ensureHalfTable(bool encoded)
    {
        const unsigned idx = encoded ? 1u : 0u;
        if (tables_[idx]) return tables_[idx];
        id<MTLBuffer> buf = [device_ newBufferWithLength:65536u * sizeof(uint16_t)
                                                 options:MTLResourceStorageModeShared];
        if (!buf || !buf.contents) return nil;
        uint16_t *entries = static_cast<uint16_t *>(buf.contents);
        for (uint32_t bits = 0; bits < 65536u; ++bits) {
            entries[bits] = static_cast<uint16_t>(native_half::code(static_cast<uint16_t>(bits), encoded));
        }
        tables_[idx] = buf;
        return buf;
    }

    SourceSlot *slotFor(const FrameOffer &frame, id<MTLBuffer> __strong &ephemeral)
    {
        // A new mapping generation may reuse a previous virtual range.
        // Drop both the texture and its BO before the driver attempts to
        // reserve that range again, including for uncached one-shot offers.
        const auto begin = reinterpret_cast<uintptr_t>(frame.base);
        for (auto &s : sources_) {
            if (!s.buffer) continue;
            const auto old = reinterpret_cast<uintptr_t>(s.base);
            if (s.mapping == frame.mapping && s.base == frame.base && s.bytes == frame.bytes &&
                s.span.logical == diag_.source.logical && s.span.authorized == diag_.source.authorized) {
                diag_.source.requested = s.span.requested;
                diag_.source.granted = s.span.granted;
                s.used = ++uses_;
                return &s;
            }
            if (s.mapping == frame.mapping || (begin < old + s.bytes && old < begin + frame.bytes))
                s = {};
        }
        if (!frame.mapping) {
            importBuffer(const_cast<void *>(frame.base), diag_.source, false, ephemeral);
            return nullptr;
        }
        unsigned victim = 0;
        for (unsigned i = 0; i < kSources; ++i) {
            if (!sources_[i].buffer || sources_[i].used < sources_[victim].used) victim = i;
        }
        sources_[victim] = {};
        id<MTLBuffer> buf = nil;
        bool borrowed = false;
        if (!importBuffer(const_cast<void *>(frame.base), diag_.source, false, buf, &borrowed)) return nullptr;
        if (borrowed) {
            ephemeral = buf;
            return nullptr;
        }
        sources_[victim] = {frame.mapping, frame.base, frame.bytes, ++uses_, buf, nil,
                            MTLPixelFormatInvalid, 0, 0, 0, diag_.source};
        return &sources_[victim];
    }

    id<MTLTexture> linearTextureFor(SourceSlot *slot, id<MTLBuffer> buffer,
                                    MTLPixelFormat pixelFormat, const FrameOffer &frame)
    {
        if (slot && slot->texture && slot->texFormat == pixelFormat &&
            slot->texWidth == frame.width && slot->texHeight == frame.height &&
            slot->texStride == frame.stride) {
            return slot->texture;
        }
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        id<MTLTexture> tex = sourceTexture(device_, buffer, pixelFormat,
                                           frame.width, frame.height, frame.stride);
#else
        const NSUInteger alignment = [device_ minimumLinearTextureAlignmentForPixelFormat:pixelFormat];
        if (!alignment || frame.stride % alignment) return nil;
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pixelFormat
                                                                                      width:frame.width
                                                                                     height:frame.height
                                                                                  mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> tex = [buffer newTextureWithDescriptor:td offset:0 bytesPerRow:frame.stride];
#endif
        if (slot && tex) {
            slot->texture = tex;
            slot->texFormat = pixelFormat;
            slot->texWidth = frame.width;
            slot->texHeight = frame.height;
            slot->texStride = frame.stride;
        }
        return tex;
    }

    PresentResult dispatchCompute(id<MTLBuffer> source, id<MTLComputePipelineState> state,
                                  size_t elemBytes, size_t totalBytes, size_t inputBytes = 0)
    {
        if (!inputBytes) inputBytes = elemBytes;
        diag_.path = inputBytes == elemBytes ? "opaque_cs" : "encoded_cs";
        const NSUInteger maxTg = state.maxTotalThreadsPerThreadgroup;
        if (!maxTg)
            return fail(PresentResult::NoResource, "threads", kIOReturnUnsupported);
        const NSUInteger tg = maxTg < 64u ? maxTg : 64u;
        const size_t groupBytes = static_cast<size_t>(tg) * elemBytes;
        if (totalBytes < groupBytes || (totalBytes % elemBytes) != 0 ||
            totalBytes > target_.length || totalBytes / elemBytes > source.length / inputBytes)
            return fail(PresentResult::NoResource, "dispatch-size", kIOReturnUnsupported);

        id<MTLCommandBuffer> cb = [queue_ commandBuffer];
        id<MTLComputeCommandEncoder> ce = cb ? [cb computeCommandEncoder] : nil;
        if (!ce)
            return fail(PresentResult::NoResource, "compute-encoder", kIOReturnNoResources);

        const NSUInteger mainGroups = static_cast<NSUInteger>(totalBytes / groupBytes);
        [ce setComputePipelineState:state];
        [ce setBuffer:source offset:0 atIndex:0];
        [ce setBuffer:target_ offset:0 atIndex:1];
        [ce dispatchThreadgroups:MTLSizeMake(mainGroups, 1, 1) threadsPerThreadgroup:MTLSizeMake(tg, 1, 1)];

        if (totalBytes % groupBytes != 0) {
            // Use the last full group, never the page padding. Inputs are
            // immutable and the overlap recomputes identical output words.
            const NSUInteger start = totalBytes / elemBytes - tg;
            [ce setBuffer:source offset:start * inputBytes atIndex:0];
            [ce setBuffer:target_ offset:start * elemBytes atIndex:1];
            [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(tg, 1, 1)];
        }

        [ce endEncoding];
        return finish(cb);
    }

    id<MTLComputePipelineState> ensureStridedPipeline(const StridedKey &key)
    {
        if (stridedDirectPipeline_ && stridedKey_ == key) return stridedDirectPipeline_;
        if (!library_ || !key.rowElems || !key.rows || (key.elemBytes != 4u && key.elemBytes != 16u))
            return nil;
        MTLFunctionConstantValues *cv = [MTLFunctionConstantValues new];
        [cv setConstantValue:&key.rowElems type:MTLDataTypeUInt atIndex:0];
        [cv setConstantValue:&key.srcStrideElems type:MTLDataTypeUInt atIndex:1];
        [cv setConstantValue:&key.dstStrideElems type:MTLDataTypeUInt atIndex:2];
        [cv setConstantValue:&key.rows type:MTLDataTypeUInt atIndex:3];
        NSString *name = key.elemBytes == 16u ? @"scanout_opaque_strided_vec4" : @"scanout_opaque_strided_u32";
        NSError *err = nil;
        id<MTLFunction> fn = [library_ newFunctionWithName:name constantValues:cv error:&err];
        if (!fn || err) return nil;
        id<MTLComputePipelineState> state = nil;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        state = stridedPipeline(fn);
#else
        err = nil;
        state = [device_ newComputePipelineStateWithFunction:fn error:&err];
#endif
        if (state) {
            stridedKey_ = key;
            stridedDirectPipeline_ = state;
        }
        return state;
    }

    PresentResult dispatchStridedDirectCompute(id<MTLBuffer> source, id<MTLComputePipelineState> state,
                                               const StridedKey &key)
    {
        diag_.path = "opaque_strided_cs";
        const NSUInteger maxTg = state.maxTotalThreadsPerThreadgroup;
        if (!maxTg)
            return fail(PresentResult::NoResource, "threads", kIOReturnUnsupported);
        const NSUInteger tg = maxTg < 64u ? maxTg : 64u;
        const uint64_t totalElems = uint64_t(key.rows) * key.rowElems;
        const uint64_t groups = (totalElems + tg - 1u) / tg;
        if (!groups || groups > UINT32_MAX)
            return fail(PresentResult::NoResource, "dispatch-size", kIOReturnUnsupported);

        id<MTLCommandBuffer> cb = [queue_ commandBuffer];
        id<MTLComputeCommandEncoder> ce = cb ? [cb computeCommandEncoder] : nil;
        if (!ce)
            return fail(PresentResult::NoResource, "compute-encoder", kIOReturnNoResources);

        [ce setComputePipelineState:state];
        [ce setBuffer:source offset:0 atIndex:0];
        [ce setBuffer:target_ offset:0 atIndex:1];
        [ce dispatchThreadgroups:MTLSizeMake(static_cast<NSUInteger>(groups), 1, 1)
           threadsPerThreadgroup:MTLSizeMake(tg, 1, 1)];
        [ce endEncoding];
        return finish(cb);
    }

    id<MTLComputePipelineState> ensureOpaqueStridedPipeline()
    {
        if (opaqueStridedPipeline_ || triedOpaqueStrided_) return opaqueStridedPipeline_;
        triedOpaqueStrided_ = true;
        if (!library_ || ![device_ respondsToSelector:@selector(newComputePipelineStateWithFunction:error:)])
            return nil;
        if (id<MTLFunction> fn = [library_ newFunctionWithName:@"scanout_opaque_strided"]) {
            NSError *error = nil;
            opaqueStridedPipeline_ = [device_ newComputePipelineStateWithFunction:fn error:&error];
        }
        return opaqueStridedPipeline_;
    }

    PresentResult dispatchStridedCompute(id<MTLBuffer> source, const FrameOffer &frame)
    {
        struct StridedParams {
            uint32_t width;
            uint32_t height;
            uint32_t srcStrideWords;
            uint32_t dstStrideWords;
        };
        diag_.path = "opaque_strided_cs";
        const NSUInteger maxTg = opaqueStridedPipeline_.maxTotalThreadsPerThreadgroup;
        if (!maxTg || (frame.stride & 3u) || (scanout_.stride & 3u))
            return fail(PresentResult::NoResource, "strided-layout", kIOReturnUnsupported);
        const size_t row = static_cast<size_t>(frame.width) * 4u;
        const size_t srcRequired = frame.stride * (frame.height - 1) + row;
        const size_t dstRequired = scanout_.stride * (frame.height - 1) + row;
        if (srcRequired > source.length || dstRequired > target_.length ||
            frame.stride / 4u > UINT32_MAX || scanout_.stride / 4u > UINT32_MAX)
            return fail(PresentResult::NoResource, "strided-range", kIOReturnUnsupported);

        id<MTLCommandBuffer> cb = [queue_ commandBuffer];
        id<MTLComputeCommandEncoder> ce = cb ? [cb computeCommandEncoder] : nil;
        if (!ce)
            return fail(PresentResult::NoResource, "compute-encoder", kIOReturnNoResources);

        const NSUInteger tgW = maxTg >= 16u ? 16u : maxTg;
        const NSUInteger tgH = (maxTg / tgW) >= 8u ? 8u : std::max<NSUInteger>(1u, maxTg / tgW);
        const NSUInteger groupsX = (frame.width + tgW - 1u) / tgW;
        const NSUInteger groupsY = (frame.height + tgH - 1u) / tgH;
        const StridedParams params{
            frame.width,
            frame.height,
            static_cast<uint32_t>(frame.stride / 4u),
            static_cast<uint32_t>(scanout_.stride / 4u)
        };
        [ce setComputePipelineState:opaqueStridedPipeline_];
        [ce setBuffer:source offset:0 atIndex:0];
        [ce setBuffer:target_ offset:0 atIndex:1];
        [ce setBytes:&params length:sizeof(params) atIndex:2];
        [ce dispatchThreadgroups:MTLSizeMake(groupsX, groupsY, 1)
           threadsPerThreadgroup:MTLSizeMake(tgW, tgH, 1)];
        [ce endEncoding];
        return finish(cb);
    }

    PresentResult dispatchRenderToScanout(id<MTLRenderPipelineState> pipeline,
                                          id<MTLTexture> srcTex, id<MTLBuffer> lutBuf)
    {
        diag_.path = lutBuf ? "convert_fs" : "opaque_fs";
        id<MTLTexture> staging = ensureStagingTexture();
        if (!staging || !pipeline || !srcTex)
            return fail(PresentResult::NoResource, "render-state", kIOReturnNoResources);

        id<MTLCommandBuffer> cb = [queue_ commandBuffer];
        if (!cb)
            return fail(PresentResult::NoResource, "render-command", kIOReturnNoResources);

        MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
        rpd.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rpd.colorAttachments[0].storeAction = MTLStoreActionStore;

        id<MTLRenderCommandEncoder> re = nil;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        if (object_getClass(device_) == xMetalDevice.class) {
            re = (id<MTLRenderCommandEncoder>)[(xMetalCommandBuffer *)cb
                renderCommandEncoderWithDescriptor:rpd colorTexture:(xMetalTexture *)staging];
        } else
#endif
        {
            rpd.colorAttachments[0].texture = staging;
            re = [cb renderCommandEncoderWithDescriptor:rpd];
        }
        if (!re)
            return fail(PresentResult::NoResource, "render-encoder", kIOReturnNoResources);
        [re setRenderPipelineState:pipeline];
        [re setFragmentTexture:srcTex atIndex:0];
        if (lutBuf) [re setFragmentBuffer:lutBuf offset:0 atIndex:0];
        [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        if (fence_) [re updateFence:fence_ afterStages:MTLRenderStageFragment];
        [re endEncoding];

        if (fence_) {
            id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
            if (!be)
                return fail(PresentResult::NoResource, "blit-encoder", kIOReturnNoResources);
            [be waitForFence:fence_];
            [be copyFromTexture:staging sourceSlice:0 sourceLevel:0
                   sourceOrigin:MTLOriginMake(0, 0, 0)
                     sourceSize:MTLSizeMake(scanout_.width, scanout_.height, 1)
                       toBuffer:target_ destinationOffset:0
         destinationBytesPerRow:scanout_.stride destinationBytesPerImage:0];
            [be endEncoding];
            return finish(cb);
        }

        const auto rendered = finish(cb);
        if (rendered != PresentResult::Ok) return rendered;
        id<MTLCommandBuffer> cb2 = [queue_ commandBuffer];
        id<MTLBlitCommandEncoder> be = cb2 ? [cb2 blitCommandEncoder] : nil;
        if (!be) return fail(PresentResult::NoResource, "blit-encoder", kIOReturnNoResources);
        [be copyFromTexture:staging sourceSlice:0 sourceLevel:0
               sourceOrigin:MTLOriginMake(0, 0, 0)
                 sourceSize:MTLSizeMake(scanout_.width, scanout_.height, 1)
                   toBuffer:target_ destinationOffset:0
     destinationBytesPerRow:scanout_.stride destinationBytesPerImage:0];
        [be endEncoding];
        return finish(cb2);
    }

    PresentResult presentBGRA(const FrameOffer &frame)
    {
        const size_t row = static_cast<size_t>(frame.width) * 4;

        id<MTLBuffer> ephemeral = nil;
        SourceSlot *slot = slotFor(frame, ephemeral);
        id<MTLBuffer> source = slot ? slot->buffer : ephemeral;
        if (!source) return fail(PresentResult::NoResource, "source-import", kIOReturnNoResources);

        const size_t totalBytes = frame.stride * (frame.height - 1) + row;
        if (frame.stride == row && scanout_.stride == row &&
            totalBytes <= source.length && totalBytes <= target_.length) {
            if (opaqueVec4Pipeline_ && totalBytes >= 1024u && (totalBytes % 16u) == 0) {
                return dispatchCompute(source, opaqueVec4Pipeline_, 16u, totalBytes);
            }
            if (opaquePipeline_ && totalBytes >= 256u && (totalBytes % 4u) == 0) {
                return dispatchCompute(source, opaquePipeline_, 4u, totalBytes);
            }
        }

        if ((frame.stride & 3u) == 0 && (scanout_.stride & 3u) == 0) {
            const size_t dstBytes = scanout_.stride * (frame.height - 1) + row;
            if (totalBytes <= source.length && dstBytes <= target_.length) {
                const uint32_t elemBytes = ((row | frame.stride | scanout_.stride) & 15u) == 0 ? 16u : 4u;
                const uint64_t rowElems = row / elemBytes;
                const uint64_t srcStrideElems = frame.stride / elemBytes;
                const uint64_t dstStrideElems = scanout_.stride / elemBytes;
                if (rowElems && rowElems <= UINT32_MAX && srcStrideElems <= UINT32_MAX &&
                    dstStrideElems <= UINT32_MAX) {
                    const StridedKey key{uint32_t(rowElems), uint32_t(srcStrideElems),
                                         uint32_t(dstStrideElems), frame.height, elemBytes};
                    bool directStrided = true;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
                    auto *srcBuf = [(xMetalBuffer *)source backing];
                    auto *dstBuf = [(xMetalBuffer *)target_ backing];
                    const air::StridedLayout layout{key.rowElems, key.srcStrideElems,
                                                    key.dstStrideElems, key.rows, key.elemBytes};
                    directStrided = srcBuf && dstBuf && driver::stridedScanoutBuffers(*srcBuf, *dstBuf, layout);
#endif
                    if (directStrided) {
                        if (id<MTLComputePipelineState> state = ensureStridedPipeline(key))
                            return dispatchStridedDirectCompute(source, state, key);
                    }
                }
                if (ensureOpaqueStridedPipeline())
                    return dispatchStridedCompute(source, frame);
            }
        }

        if (opaqueRenderPipeline_) {
            if (id<MTLTexture> srcTex = linearTextureFor(slot, source, MTLPixelFormatBGRA8Unorm, frame)) {
                return dispatchRenderToScanout(opaqueRenderPipeline_, srcTex, nil);
            }
        }

        // A buffer-only path for unsupported linear views. A raw blit
        // would preserve compositor alpha, which can hide the whole frame.
        const size_t packedBytes = row * frame.height;
        if (scanout_.stride != row || packedBytes < 256 || !opaquePipeline_)
            return fail(PresentResult::NoResource, "packed-layout", kIOReturnUnsupported);
        if (!packedBGRA_) {
            packedBGRA_ = [device_ newBufferWithLength:packedBytes options:MTLResourceStorageModeShared];
            if (!packedBGRA_)
                return fail(PresentResult::NoResource, "packed-buffer", kIOReturnNoResources);
        }
        id<MTLCommandBuffer> cb = [queue_ commandBuffer];
        id<MTLBlitCommandEncoder> blit = cb ? [cb blitCommandEncoder] : nil;
        if (!blit)
            return fail(PresentResult::NoResource, "packed-encoder", kIOReturnNoResources);
        for (uint32_t y = 0; y < frame.height; ++y) {
            [blit copyFromBuffer:source
                    sourceOffset:static_cast<NSUInteger>(y) * frame.stride
                        toBuffer:packedBGRA_
               destinationOffset:static_cast<NSUInteger>(y) * row size:row];
        }
        [blit endEncoding];
        const auto packed = finish(cb);
        if (packed != PresentResult::Ok) return packed;
        if (opaqueVec4Pipeline_ && packedBytes >= 1024u && !(packedBytes % 16u))
            return dispatchCompute(packedBGRA_, opaqueVec4Pipeline_, 16u, packedBytes);
        return dispatchCompute(packedBGRA_, opaquePipeline_, 4u, packedBytes);
    }

    PresentResult presentRGBA16F(const FrameOffer &frame)
    {
        const bool encoded = (frame.format == NGP_RGBA16F_ENCODED);
        id<MTLBuffer> ephemeral = nil;
        SourceSlot *slot = slotFor(frame, ephemeral);
        id<MTLBuffer> source = slot ? slot->buffer : ephemeral;
        if (!source) return fail(PresentResult::NoResource, "source-import", kIOReturnNoResources);

        // Only the already-encoded GOP format and two tight, non-aliasing
        // spans can be treated as one grid. Linear-light or padded rows
        // retain the LUT render path. Never retry an ambiguous submission.
        const size_t row = size_t(frame.width) * 4;
        const size_t bytes = row * frame.height;
        bool direct = encoded && encodedPipeline_ && encodedPipeline_.maxTotalThreadsPerThreadgroup >= 64 &&
                      frame.stride == 2*row && scanout_.stride == row && bytes >= 64*4 &&
                      source.length >= 2*bytes && target_.length >= bytes;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        if (direct) {
            auto *src = [(xMetalBuffer *)source backing], *dst = [(xMetalBuffer *)target_ backing];
            direct = src && dst && driver::encodedScanoutBuffers(*src,*dst,frame.width,frame.height);
        }
#endif
        if (direct) return dispatchCompute(source, encodedPipeline_, 4u, bytes, 8u);
        if (!convertRenderPipeline_)
            return fail(PresentResult::NoResource, "half-pipeline", kIOReturnUnsupported);
        id<MTLBuffer> lutBuf = ensureHalfTable(encoded);
        if (!lutBuf)
            return fail(PresentResult::NoResource, "half-table", kIOReturnNoResources);
        id<MTLTexture> srcTex = linearTextureFor(slot, source, MTLPixelFormatRGBA16Float, frame);
        if (!srcTex)
            return fail(PresentResult::NoResource, "half-view", kIOReturnUnsupported);
        return dispatchRenderToScanout(convertRenderPipeline_, srcTex, lutBuf);
    }

    PresentResult present(FrameOffer frame)
    {
        if (!ready()) return PresentResult::BadScanout;
        diag_.stage = nullptr;
        diag_.path = "-";
        diag_.commitNs = diag_.waitNs = 0;
        diag_.parts = {};
        diag_.status = kIOReturnSuccess;
        diag_.fence = 0;
        diag_.descriptors = {};
        diag_.sequence = frame.sequence;
        diag_.source = {};
        const bool bgra = frame.format == NGP_BGRX8888;
        if (frame.generation != scanout_.generation ||
            (scanout_.generation && frame.sequence <= lastSequence_))
            return fail(PresentResult::StaleOffer, "generation", kIOReturnNotReady);
        lastSequence_ = frame.sequence;
        if (!bgra && frame.format != NGP_RGBA16F_LINEAR && frame.format != NGP_RGBA16F_ENCODED)
            return fail(PresentResult::BadFrame, "format", kIOReturnUnsupported);
        // WAIT_SWAP returns the descriptor's mapped span for this generation.
        // A larger adjacent VM region does not extend this authorization.
        if (!planImport(diag_.source, frame.base, frame.width, frame.height, frame.stride,
                        bgra ? 4 : 8, frame.bytes, frame.bytes, getpagesize()) ||
            frame.width != scanout_.width || frame.height != scanout_.height)
            return fail(PresentResult::BadFrame, "source-range", kIOReturnBadArgument);
        const uintptr_t address = reinterpret_cast<uintptr_t>(frame.base);
        const uintptr_t target = reinterpret_cast<uintptr_t>(scanout_.base);
        frame.bytes = diag_.source.imported;
        if (address < target + diag_.target.imported && target < address + frame.bytes)
            return fail(PresentResult::BadFrame, "alias", kIOReturnBadArgument);
        PresentResult result;
        @autoreleasepool {
            result = bgra ? presentBGRA(frame) : presentRGBA16F(frame);
        }
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
        // A one-shot source or an evicted slot may have failed BoFree.
        if (const auto error = session_->frameFailure())
            return fail(PresentResult::GpuFailed, "release", error);
#endif
        return result;
    }
};

Presenter::Presenter(id<MTLDevice> device, const ScanoutSurface &scanout)
    : impl_(new (std::nothrow) Impl(device, scanout))
{}

Presenter::~Presenter()
{
    delete impl_;
    impl_ = nullptr;
}

Diagnostics Presenter::diagnostics() const
{
    if (impl_) return impl_->diag_;
    Diagnostics d{};
    d.stage = "presenter";
    d.status = kIOReturnNoMemory;
    return d;
}
bool Presenter::ready() const { return impl_ && impl_->ready(); }
PresentResult Presenter::present(const FrameOffer &frame)
{
    return impl_ ? impl_->present(frame) : PresentResult::BadScanout;
}
bool Presenter::hasOpaqueCompute() const
{
    return impl_ && (impl_->opaqueVec4Pipeline_ != nil || impl_->opaquePipeline_ != nil ||
                     impl_->ensureOpaqueStridedPipeline() != nil);
}
bool Presenter::hasConvertRender() const { return impl_ && impl_->convertRenderPipeline_ != nil; }
bool Presenter::hasOpaqueRender() const { return impl_ && impl_->opaqueRenderPipeline_ != nil; }

} // namespace scanout

#if defined(XMETAL_DRIVER_BUNDLE) && TARGET_OS_IOS
namespace {
constexpr uint32_t kHandoffOpenType = 0x4148u;
constexpr uint32_t kTunnelMagic = 0x4e544e4cu;
constexpr uint32_t kTunnelProbe = 0xffffffffu;
constexpr uint32_t kGopMethodBase = 0x7000u;
constexpr uint32_t kScanoutMemoryType = 0x5343u;

bool bootArgEnabled(const char *key)
{
    char args[1100] = {};
    size_t size = sizeof(args) - 1;
    if (sysctlbyname("kern.bootargs", args, &size, nullptr, 0) != 0) return false;
    return scanout::bootArgPresent(args, key);
}

bool isProcess(const char *expected)
{
    const char *prog = getprogname();
    return prog && std::strcmp(prog, expected) == 0;
}

void applyBackboarddWorkarounds()
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const bool fbBgra = bootArgEnabled("fb-bgra=1");
        bool forceTriple = true;
        if (bootArgEnabled("ca-triple-buffer=0")) {
            forceTriple = false;
        } else if (bootArgEnabled("ca-triple-buffer=1")) {
            forceTriple = true;
        } else if (const char *envTriple = std::getenv("CA_FORCE_TRIPLE_BUFFERED_LATENCY");
                   envTriple && envTriple[0]) {
            forceTriple = std::strcmp(envTriple, "0") != 0;
        }
        setenv("CA_DISABLE_FRAMEBUFFER_COMPRESSION", "1", 1);
        setenv("CA_FORCE_TRIPLE_BUFFERED_LATENCY", forceTriple ? "1" : "0", 1);
        if (fbBgra) {
            setenv("CA_DISPLAY_EDR_HEADROOM", "1", 1);
            setenv("CA_FP16_MIN_HEADROOM", "1e30", 1);
            setenv("CA_ALLOW_EDR_MIRRORING", "0", 1);
        }
        CFPreferencesSetAppValue(CFSTR("CAEnableFramebufferCompression"), kCFBooleanFalse,
                                 kCFPreferencesCurrentApplication);
        CFPreferencesSetAppValue(CFSTR("CAEnableIOSurfaceCompression"), kCFBooleanFalse,
                                 kCFPreferencesCurrentApplication);

        using GetNameFn = const char *(*)(int);
        using SetValFloatFn = void (*)(int, float);
        using SetOptFn = void (*)(int, bool);

        unsigned valSet = 0, optSet = 0;
        bool tripleBuffered = false;
        const char *patchStatus = fbBgra ? "skipped" : "disabled";

        void *getValSym = dlsym(RTLD_DEFAULT, "CAGetDebugValueEnvVariableName");
        void *setValSym = dlsym(RTLD_DEFAULT, "CASetDebugValueFloat");
        if (fbBgra && getValSym && setValSym) {
            auto getValName = reinterpret_cast<GetNameFn>(getValSym);
            auto setValFloat = reinterpret_cast<SetValFloatFn>(setValSym);
            for (int i = 0; i < 1024 && valSet < 2u; ++i) {
                const char *name = getValName(i);
                if (!name) continue;
                if (std::strcmp(name, "CA_DISPLAY_EDR_HEADROOM") == 0) {
                    setValFloat(i, 1.0f);
                    ++valSet;
                } else if (std::strcmp(name, "CA_FP16_MIN_HEADROOM") == 0) {
                    setValFloat(i, 1e30f);
                    ++valSet;
                }
            }
        }

        void *getOptSym = dlsym(RTLD_DEFAULT, "CAGetDebugOptionEnvVariableName");
        void *setOptSym = dlsym(RTLD_DEFAULT, "CASetDebugOption");
        if (getOptSym && setOptSym) {
            auto getOptName = reinterpret_cast<GetNameFn>(getOptSym);
            auto setOpt = reinterpret_cast<SetOptFn>(setOptSym);
            const unsigned targetOpts = fbBgra ? 3u : 2u;
            for (int i = 0; i < 1024 && optSet < targetOpts; ++i) {
                const char *name = getOptName(i);
                if (!name) continue;
                if (std::strcmp(name, "CA_DISABLE_FRAMEBUFFER_COMPRESSION") == 0) {
                    setOpt(i, true);
                    ++optSet;
                } else if (std::strcmp(name, "CA_FORCE_TRIPLE_BUFFERED_LATENCY") == 0) {
                    setOpt(i, forceTriple);
                    tripleBuffered = forceTriple;
                    ++optSet;
                } else if (fbBgra && std::strcmp(name, "CA_ALLOW_EDR_MIRRORING") == 0) {
                    setOpt(i, false);
                    ++optSet;
                }
            }
        }

        if (fbBgra) {
            if (!getValSym) {
                patchStatus = "no-sym";
            } else {
                const void *rawSym = getValSym;
#if defined(__PTRAUTH_INTRINSICS__)
                rawSym = ptrauth_strip(rawSym, ptrauth_key_function_pointer);
#endif
                Dl_info symInfo{};
                if (!dladdr(rawSym, &symInfo) || !symInfo.dli_fname ||
                    !std::strstr(symInfo.dli_fname, "QuartzCore")) {
                    patchStatus = "no-qc";
                } else {
                    const intptr_t slide = reinterpret_cast<intptr_t>(rawSym) -
                                           static_cast<intptr_t>(0x184786888ULL);
                    const uintptr_t patchAddr = static_cast<uintptr_t>(
                        static_cast<intptr_t>(0x184461928ULL) + slide);
                    Dl_info patchInfo{};
                    if ((patchAddr & 3u) != 0 ||
                        !dladdr(reinterpret_cast<const void *>(patchAddr), &patchInfo) ||
                        patchInfo.dli_fbase != symInfo.dli_fbase) {
                        patchStatus = "addr-oob";
                    } else {
                        const uint32_t insn = *reinterpret_cast<const uint32_t *>(patchAddr);
                        if (insn == 0xd503201fu) {
                            patchStatus = "already-nop";
                        } else if (insn != 0x37000608u) {
                            patchStatus = "mismatch";
                        } else {
                            const vm_size_t pageSize = static_cast<vm_size_t>(getpagesize());
                            const vm_address_t page = static_cast<vm_address_t>(patchAddr) & ~(pageSize - 1);
                            const kern_return_t kr = vm_protect(
                                mach_task_self(), page, pageSize, FALSE,
                                VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
                            if (kr == KERN_SUCCESS) {
                                *reinterpret_cast<uint32_t *>(patchAddr) = 0xd503201fu;
                                (void)vm_protect(mach_task_self(), page, pageSize, FALSE,
                                                 VM_PROT_READ | VM_PROT_EXECUTE);
                                sys_icache_invalidate(reinterpret_cast<void *>(patchAddr), 4);
                                patchStatus = "patched";
                            } else {
                                patchStatus = "vm-protect-failed";
                            }
                        }
                    }
                }
            }
        }
        os_log(OS_LOG_DEFAULT,
               "xMetal backboardd BGRA8: val=%{public}u opt=%{public}u triple=%{public}d patch=%{public}s",
               valSet, optSet, int(tripleBuffered), patchStatus);
    });
}

struct HandoffTunnel {
    io_connect_t conn = IO_OBJECT_NULL;
    uint32_t selector = UINT32_MAX;

    bool probe()
    {
        const uint32_t header[2] = {kTunnelMagic, kTunnelProbe};
        for (uint32_t s = 0; s < 256u; ++s) {
            if (IOConnectCallStructMethod(conn, s, header, sizeof(header), nullptr, nullptr) == KERN_SUCCESS) {
                selector = s;
                return true;
            }
        }
        return false;
    }

    kern_return_t callGop(uint32_t method, const void *in, size_t inSize, void *out, size_t outSize) const
    {
        uint8_t buf[8 + 128];
        if (inSize > sizeof(buf) - 8) return KERN_INVALID_ARGUMENT;
        const uint32_t header[2] = {kTunnelMagic, kGopMethodBase + method};
        std::memcpy(buf, header, 8);
        if (inSize) std::memcpy(buf + 8, in, inSize);
        size_t outLen = outSize;
        const kern_return_t kr = IOConnectCallStructMethod(conn, selector, buf, 8 + inSize,
                                                           outSize ? out : nullptr,
                                                           outSize ? &outLen : nullptr);
        if (kr != KERN_SUCCESS) return kr;
        if (outSize && outLen != outSize) return kIOReturnUnderrun;
        return KERN_SUCCESS;
    }
};

struct ScanoutThreadArg {
    CFTypeRef deviceRef;
    mach_port_t port;
};

// The worker is serial. Keep admission bounded even if every swap fails,
// while retaining the first instance of each distinct failure per connection.
struct PresentLog {
    struct Key { const char *stage; IOReturn status; };
    Key seen[12]{};
    unsigned count = 0;
    void report(const scanout::Diagnostics &d, uint32_t format, size_t stride, size_t targetStride)
    {
        if (!d.status || !d.stage || count == sizeof(seen) / sizeof(seen[0])) return;
        for (unsigned i = 0; i < count; ++i)
            if (seen[i].status == d.status && !strcmp(seen[i].stage, d.stage)) return;
        seen[count++] = {d.stage, d.status};
        const auto &s = d.source;
        const auto &t = d.target;
        os_log_error(OS_LOG_DEFAULT,
            "xMetal scanout gen=%{public}llu seq=%{public}llu stage=%{public}s status=%{public}x "
            "fence=%{public}llu quarantine=%{public}d fmt=%{public}u pitch=%{public}zu/%{public}zu page=%{public}d "
            "src(visible/logical/auth/map/bo)=%{public}zu/%{public}zu/%{public}zu/%{public}zu/%{public}zu "
            "cache=%{public}s/%{public}s dst=%{public}zu/%{public}zu/%{public}zu/%{public}zu/%{public}zu "
            "cache=%{public}s/%{public}s",
            d.generation, d.sequence, d.stage, unsigned(d.status), d.fence, int(d.quarantined),
            format, stride, targetStride, getpagesize(),
            s.visible, s.logical, s.authorized, s.mapped, s.imported, s.requested, s.granted,
            t.visible, t.logical, t.authorized, t.mapped, t.imported, t.requested, t.granted);
    }
};

IOReturn serveFrames(id<MTLDevice> device, const HandoffTunnel &tunnel,
                     const scanout::ScanoutSurface &surface, bool &quarantined)
{
    PresentLog log;
    scanout::Presenter presenter(device, surface);
    if (!presenter.ready()) {
        const auto d = presenter.diagnostics();
        log.report(d, 0, 0, surface.stride);
        quarantined = d.quarantined;
        return d.status;
    }
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    // This is the private GOP service, after a successful target import.
    // Destroying the Presenter disables and trims its per-session pages.
    [(xMetalDevice *)device session]->startComposition();
#endif
    const auto target = presenter.diagnostics().target;
    os_log(OS_LOG_DEFAULT, "xMetal scanout ready gen=%{public}llu %ux%u pitch=%zu page=%d "
           "auth/map/bo=%zu/%zu/%zu cache=%{public}s/%{public}s opaque_cs=%d convert_fs=%d opaque_fs=%d",
           surface.generation, surface.width, surface.height, surface.stride, getpagesize(),
           target.authorized, target.mapped, target.imported, target.requested, target.granted,
           int(presenter.hasOpaqueCompute()), int(presenter.hasConvertRender()), int(presenter.hasOpaqueRender()));

    uint64_t frames = 0, failures = 0, totalUs = 0;
    const bool dpuDirect = bootArgEnabled("dpu-scanout=2");
    uint64_t idleWaitMs = dpuDirect ? 5000u : 500u;
    bool interactiveQos = !dpuDirect;
    if (dpuDirect) {
        pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
    }
    scanout::TimingWindow timing;
    for (;;) {
        @autoreleasepool {
            const NGPWait wait{idleWaitMs};
            NGPSwap swap{};
            const auto kr = tunnel.callGop(NGP_METHOD_WAIT_SWAP, &wait, sizeof(wait), &swap, sizeof(swap));
            if (kr == kIOReturnTimeout) {
                if (dpuDirect) {
                    if (idleWaitMs < 30000u) idleWaitMs = 30000u;
                    if (interactiveQos) {
                        pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
                        interactiveQos = false;
                    }
                }
                continue;
            }
            if (kr != KERN_SUCCESS) {
                os_log_error(OS_LOG_DEFAULT, "xMetal scanout gen=%{public}llu stage=wait-swap status=%{public}x",
                             surface.generation, unsigned(kr));
                return kr;
            }
            if (dpuDirect) {
                idleWaitMs = 5000u;
                if (!interactiveQos) {
                    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
                    interactiveQos = true;
                }
            }
            const uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            const scanout::FrameOffer offer{
                reinterpret_cast<const void *>(uintptr_t(swap.address)), size_t(swap.bytes),
                size_t(swap.stride), swap.width, swap.height, swap.reserved, swap.format,
                surface.generation, swap.sequence};
            const auto result = presenter.present(offer);
            const auto d = presenter.diagnostics();
            const uint64_t elapsedNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start;
            const uint64_t elapsedUs = elapsedNs / 1000;
            totalUs += elapsedUs;
            if (result != scanout::PresentResult::Ok) {
                ++failures;
                log.report(d, swap.format, swap.stride, surface.stride);
                // COMPLETE can return the source and the display slot to producers.
                // An ambiguous submit/wait cannot certify either one safe for reuse.
                if (d.quarantined) {
                    quarantined = true;
                    return d.status;
                }
            }
            // A stale WAIT must never complete a different owner's slot.
            if (result == scanout::PresentResult::StaleOffer) return d.status;
            const NGPComplete done{swap.sequence, result == scanout::PresentResult::Ok ? 0u :
                                   unsigned(d.status ? d.status : kIOReturnError), 0u};
            const auto complete = tunnel.callGop(NGP_METHOD_COMPLETE_SWAP, &done, sizeof(done), nullptr, 0);
            if (complete) {
                os_log_error(OS_LOG_DEFAULT,
                             "xMetal scanout gen=%{public}llu seq=%{public}llu stage=complete status=%{public}x",
                             surface.generation, swap.sequence, unsigned(complete));
                return complete;
            }
            if (result != scanout::PresentResult::Ok) continue;
            ++frames;
            scanout::TimingWindow::Report r{};
            if (timing.record(d,elapsedNs,r)) {
                // mean / p50 / p90 / p95 / p99 / maximum, in microseconds.
                os_log(OS_LOG_DEFAULT, "xMetal scanout timing gen=%llu seq=%llu n=%u path=%{public}s "
                       "client_us=%u/%u/%u/%u/%u/%u commit_us=%u/%u/%u/%u/%u/%u "
                       "wait_us=%u/%u/%u/%u/%u/%u other_us=%u/%u/%u/%u/%u/%u",
                       surface.generation,swap.sequence,scanout::TimingWindow::samples,r.path,
                       r.client.mean,r.client.p50,r.client.p90,r.client.p95,r.client.p99,r.client.peak,
                       r.commit.mean,r.commit.p50,r.commit.p90,r.commit.p95,r.commit.p99,r.commit.peak,
                       r.wait.mean,r.wait.p50,r.wait.p90,r.wait.p95,r.wait.p99,r.wait.peak,
                       r.other.mean,r.other.p50,r.other.p90,r.other.p95,r.other.p99,r.other.peak);
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
                // Separate line preserves the old reader. CPU mean/p95 in us.
                // Submit spans retries. Order includes earlier FIFO work, retire
                // includes lock reacquisition, and notify ends at the caller.
                const auto &tables = d.descriptors;
                os_log(OS_LOG_DEFAULT, "xMetal compositor tables gen=%llu seq=%llu draws=%llu hit_draws=%llu "
                       "pages=%llu hits=%llu excess=%llu pending=%u peak=%u idle=%u packed=%llu",
                       surface.generation,swap.sequence,tables.draws,tables.hitDraws,
                       tables.pages,tables.hits,tables.excess,tables.pending,tables.peak,tables.idle,tables.packed);
                os_log(OS_LOG_DEFAULT, "xMetal compositor reads gen=%llu seq=%llu shared=%llu producer=%llu output=%llu imported=%llu",
                       surface.generation,swap.sequence,tables.readShared,tables.readProducer,tables.readOutput,tables.readImport);
                constexpr auto n = scanout::TimingWindow::samples;
                // CPU wall time. Relock includes scheduling. Cleanup ends at
                // the existing retirement receipt, before handler notification.
                if (r.cleanupMeasured == n) {
                    const auto &c = r.detail;
                    os_log(OS_LOG_DEFAULT, "xMetal scanout retire gen=%llu seq=%llu n=%u path=%{public}s valid=%u "
                           "relock_us=%u/%u cleanup_us=%u/%u detail=%u "
                           "status_us=%u/%u stage_us=%u/%u sync_us=%u/%u release_us=%u/%u",
                           surface.generation,swap.sequence,n,r.path,r.retirementMeasured,
                           r.relock.mean,r.relock.p95,r.cleanup.mean,r.cleanup.p95,r.cleanupMeasured,
                           c[0].mean,c[0].p95,c[1].mean,c[1].p95,c[2].mean,c[2].p95,c[3].mean,c[3].p95);
                } else if (r.retirementMeasured == n) {
                    os_log(OS_LOG_DEFAULT, "xMetal scanout retire gen=%llu seq=%llu n=%u path=%{public}s valid=%u "
                           "relock_us=%u/%u cleanup_us=%u/%u detail=%u missing_detail=%u",
                           surface.generation,swap.sequence,n,r.path,r.retirementMeasured,
                           r.relock.mean,r.relock.p95,r.cleanup.mean,r.cleanup.p95,r.cleanupMeasured,n-r.cleanupMeasured);
                } else {
                    os_log(OS_LOG_DEFAULT, "xMetal scanout retire gen=%llu seq=%llu n=%u path=%{public}s valid=%u missing=%u "
                           "detail=%u missing_detail=%u",
                           surface.generation,swap.sequence,n,r.path,r.retirementMeasured,n-r.retirementMeasured,
                           r.cleanupMeasured,n-r.cleanupMeasured);
                }
                const auto &p = r.parts;
                if (r.measured == n) {
                    os_log(OS_LOG_DEFAULT, "xMetal scanout wait gen=%llu seq=%llu n=%u path=%{public}s valid=%u "
                           "dispatch_us=%u/%u lock_us=%u/%u prepare_us=%u/%u submit_us=%u/%u "
                           "order_us=%u/%u fence_us=%u/%u retire_us=%u/%u notify_us=%u/%u",
                           surface.generation,swap.sequence,n,r.path,r.measured,
                           p[0].mean,p[0].p95,p[1].mean,p[1].p95,p[2].mean,p[2].p95,p[3].mean,p[3].p95,
                           p[4].mean,p[4].p95,p[5].mean,p[5].p95,p[6].mean,p[6].p95,p[7].mean,p[7].p95);
                } else {
                    os_log(OS_LOG_DEFAULT, "xMetal scanout wait gen=%llu seq=%llu n=%u path=%{public}s valid=%u missing=%u",
                           surface.generation,swap.sequence,n,r.path,r.measured,n-r.measured);
                }
#endif
            }
            if (frames == 1 || !(frames % 120)) {
                os_log(OS_LOG_DEFAULT,
                       "xMetal scanout gen=%llu seq=%llu fence=%llu frames=%llu failures=%llu fmt=%u "
                       "pitch=%llu src=%zu/%zu/%zu cache=%{public}s/%{public}s last_us=%llu mean_us=%llu path=%{public}s",
                       surface.generation, swap.sequence, d.fence, frames, failures, swap.format, swap.stride,
                       d.source.authorized, d.source.mapped, d.source.imported, d.source.requested,
                       d.source.granted, elapsedUs, totalUs / (frames + failures), d.path);
            }
        }
    }
}

IOReturn runConnection(id<MTLDevice> device, mach_port_t port, uint64_t generation, bool &quarantined)
{
    HandoffTunnel tunnel;
    auto kr = IOServiceOpen(port, mach_task_self(), kHandoffOpenType, &tunnel.conn);
    if (kr || !tunnel.conn) {
        os_log_error(OS_LOG_DEFAULT, "xMetal scanout gen=%llu stage=open status=%x",
                     generation, unsigned(kr ? kr : kIOReturnNotOpen));
        return kr ? kr : kIOReturnNotOpen;
    }
    mach_vm_address_t addr = 0;
    mach_vm_size_t mapped = 0;
    auto serve = [&]() -> IOReturn {
        if (!tunnel.probe()) {
            os_log_error(OS_LOG_DEFAULT, "xMetal scanout gen=%llu stage=probe", generation);
            return kIOReturnUnsupported;
        }
        NGPMode mode{};
        kr = tunnel.callGop(NGP_METHOD_MODE, nullptr, 0, &mode, sizeof(mode));
        if (kr || mode.version != NGP_VERSION || mode.format != NGP_BGRX8888 ||
            !mode.width || !mode.height || mode.width > 16384 || mode.height > 16384 ||
            mode.stride < mode.width * 4 || mode.stride > mode.bytes / mode.height) {
            os_log_error(OS_LOG_DEFAULT, "xMetal scanout gen=%llu stage=mode status=%x fmt=%u %llux%llu",
                         generation, unsigned(kr ? kr : kIOReturnBadArgument), mode.format, mode.width, mode.height);
            return kr ? kr : kIOReturnBadArgument;
        }
        kr = IOConnectMapMemory64(tunnel.conn, kScanoutMemoryType, mach_task_self(), &addr, &mapped,
                                  kIOMapAnywhere | kIOMapInhibitCache);
        if (kr || !addr) {
            os_log_error(OS_LOG_DEFAULT, "xMetal scanout gen=%llu stage=map status=%x auth=%llu map=%llu",
                         generation, unsigned(kr ? kr : kIOReturnNoMemory), mode.bytes, mapped);
            return kr ? kr : kIOReturnNoMemory;
        }
        const scanout::ScanoutSurface surface{reinterpret_cast<void *>(uintptr_t(addr)),
            size_t(mode.bytes), size_t(mode.stride), uint32_t(mode.width), uint32_t(mode.height),
            size_t(mapped), generation};
        return serveFrames(device, tunnel, surface, quarantined);
    };

    IOReturn status;
    // Drain all Objective-C wrappers and BO frees before returning the mapping.
    @autoreleasepool { status = serve(); }
    auto *session = [(xMetalDevice *)device session];
    const auto failure = session->scanoutFailure();
    if (quarantined || failure) {
        // Hold this single send right and mapping until task exit. Neither
        // close nor a new generation is an acknowledged GPU retirement.
        quarantined = true;
        return failure ? failure : status;
    }
    const auto unmap = addr ? IOConnectUnmapMemory64(tunnel.conn, kScanoutMemoryType, mach_task_self(), addr)
                            : KERN_SUCCESS;
    const auto closed = IOServiceClose(tunnel.conn);
    if (unmap || closed) {
        quarantined = true;
        os_log_error(OS_LOG_DEFAULT, "xMetal scanout gen=%llu stage=cleanup unmap=%x close=%x",
                     generation, unsigned(unmap), unsigned(closed));
        return unmap ? unmap : closed;
    }
    return status;
}

void *scanoutThreadMain(void *raw)
{
    std::unique_ptr<ScanoutThreadArg> arg(static_cast<ScanoutThreadArg *>(raw));
    pthread_setname_np("xmetal-scanout");
    pthread_set_qos_class_self_np(bootArgEnabled("dpu-scanout=2") ? QOS_CLASS_UTILITY : QOS_CLASS_USER_INTERACTIVE, 0);
    @autoreleasepool {
        id<MTLDevice> device = CFBridgingRelease(arg->deviceRef);
        scanout::ReconnectPolicy retries;
        for (uint64_t generation = 1; ; ++generation) {
            bool quarantined = false;
            const auto kr = runConnection(device, arg->port, generation, quarantined);
            const auto delay = retries.delayUs(quarantined);
            os_log_error(OS_LOG_DEFAULT,
                         "xMetal scanout gen=%{public}llu stopped status=%{public}x quarantine=%d retry_us=%u",
                         generation, unsigned(kr), int(quarantined), delay);
            if (!delay) break;
            usleep(delay);
        }
        IOObjectRelease(arg->port);
    }
    return nullptr;
}

__attribute__((constructor)) static void xMetalScanoutConstructor()
{
    applyProcessWorkarounds();
}
} // namespace

void applyProcessWorkarounds()
{
    static dispatch_once_t compressionOnce;
    dispatch_once(&compressionOnce, ^{
        CFPreferencesSetAppValue(CFSTR("CAEnableIOSurfaceCompression"), kCFBooleanFalse,
                                 kCFPreferencesCurrentApplication);
        CFPreferencesSetAppValue(CFSTR("CAEnableFramebufferCompression"), kCFBooleanFalse,
                                 kCFPreferencesCurrentApplication);
    });
    if (isProcess("backboardd")) {
        applyBackboarddWorkarounds();
    }
    if (isProcess("SpringBoard")) {
        static dispatch_once_t imagesOnce;
        dispatch_once(&imagesOnce, ^{
            using API = scanout::CAImageOptions;
            const char *status = scanout::configureClientImages(getprogname(), {
                reinterpret_cast<decltype(API::name)>(dlsym(RTLD_DEFAULT, "CAGetDebugOptionEnvVariableName")),
                reinterpret_cast<decltype(API::get)>(dlsym(RTLD_DEFAULT, "CAGetDebugOption")),
                reinterpret_cast<decltype(API::set)>(dlsym(RTLD_DEFAULT, "CASetDebugOption"))
            });
            os_log(OS_LOG_DEFAULT, "xMetal SpringBoard CGImage compressed request=%{public}s", status);
        });
    }
    if (isProcess("SpringBoard") || isProcess("MercuryPosterExtension") ||
        isProcess("PosterBoard") || objc_getClass("PUIImageOnDiskFormat") != Nil) {
        scanout::redirectPosterATXFormat();
    }
}

void startNativeScanoutIfEnabled(id<MTLDevice> device, mach_port_t acceleratorPort)
{
    if (!device || acceleratorPort == MACH_PORT_NULL) return;
    if (!isProcess("backboardd") || !bootArgEnabled("fb-gpu=1")) return;

    static dispatch_once_t once;
    dispatch_once(&once, ^{
        IOObjectRetain(acceleratorPort);
        auto *arg = new (std::nothrow) ScanoutThreadArg{CFBridgingRetain(device), acceleratorPort};
        if (!arg) {
            IOObjectRelease(acceleratorPort);
            return;
        }
        pthread_attr_t attr;
        pthread_attr_init(&attr);
        pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
        pthread_attr_setstacksize(&attr, 1u << 20);
        pthread_t tid{};
        if (pthread_create(&tid, &attr, scanoutThreadMain, arg) != 0) {
            CFRelease(arg->deviceRef);
            IOObjectRelease(arg->port);
            delete arg;
            os_log_error(OS_LOG_DEFAULT, "xMetal scanout: failed to spawn presenter thread");
        }
        pthread_attr_destroy(&attr);
    });
}
#else
void applyProcessWorkarounds() {}
void startNativeScanoutIfEnabled(id<MTLDevice>, mach_port_t) {}
#endif

} // namespace xmetal
